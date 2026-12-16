use anyhow::Result;
use steno_peer::{mailbox::Reader, Device};
use steno_relay::mailbox::{Mailbox, PAGE};

#[test]
fn two_writers_close_before_third_device_reads() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let path = |name: &str| dir.path().join(name);
    let t = [9; 16];
    let keys = [Device::new_key()?, Device::new_key()?, Device::new_key()?];
    let open = |index: usize, create| {
        Reader::identity(&path(&format!("device-{index}")), &keys[index], create)
    };
    let (a, b, c) = (open(0, true)?, open(1, true)?, open(2, true)?);
    let roster = [(a.public(), true), (b.public(), true), (c.public(), false)];
    let mut db = Mailbox::open(&path("service"))?;
    db.create(t, &roster)?;
    drop(Reader::bind(c, t, &roster)?);
    let a = Reader::bind(a, t, &roster)?;
    let mut b = Reader::bind(b, t, &roster)?;
    let first = a.post(30, "unconfirmed location")?;
    let secret = a.post(60, "discard before pickup")?;
    a.flush(&mut db.session(a.public()))?;
    assert_eq!(b.drain(&mut db.session(b.public()))?, 2);
    b.post(10, "Earlier on the other clock")?;
    b.flush(&mut db.session(b.public()))?;
    a.revise(first, Some("Revised location"))?;
    a.revise(secret, None)?;
    for i in 0..PAGE {
        a.post(100 + i as i64, "page test")?;
    }
    drop(a);
    let mut a = Reader::bind(open(0, false)?, t, &roster)?;
    assert_eq!(a.flush(&mut db.session(a.public()))?, PAGE + 2);
    a.drain(&mut db.session(a.public()))?;
    b.drain(&mut db.session(b.public()))?;
    let expected = b.timeline()?;
    assert_eq!(a.timeline()?, expected);
    drop((a, b, db));
    let bytes = std::fs::read(path("service"))?;
    for word in ["unconfirmed", "discard", "Revised", "Earlier", "page test"] {
        assert!(!bytes.windows(word.len()).any(|s| s == word.as_bytes()));
    }
    let mut db = Mailbox::open(&path("service"))?;
    let mut altered = roster;
    altered[2].1 = true;
    assert!(Reader::bind(open(2, false)?, t, &altered).is_err());
    assert!(Reader::bind(open(2, false)?, [8; 16], &roster).is_err());
    let mut c = Reader::bind(open(2, false)?, t, &roster)?;
    assert!(c.post(3, "not allowed").is_err());
    assert_eq!(c.drain(&mut db.session(c.public()))?, PAGE + 3);
    assert_eq!(c.drain(&mut db.session(c.public()))?, 0);
    drop(c);
    let c = Reader::bind(open(2, false)?, t, &roster)?;
    let rows = c.timeline()?;
    assert_eq!(rows, expected);
    assert_eq!(
        rows[0].1.text.as_deref(),
        Some("Earlier on the other clock")
    );
    assert_eq!(rows[1].1.text.as_deref(), Some("Revised location"));
    assert_eq!(rows[2].1.text, None);
    Ok(())
}

// A private, already authenticated channel per client. Test-only framing.
// The child sees one pinned device ID and the service database, never store keys.
use std::{
    io::{BufRead, BufReader, Write},
    os::{
        fd::{AsFd, OwnedFd},
        unix::net::UnixStream,
    },
    process::{Command, Stdio},
};
use steno_relay::mailbox::{Delivery, Endpoint, Error, Request};

struct Channel(BufReader<UnixStream>, std::process::Child);
impl Endpoint for Channel {
    fn exchange(&mut self, request: Request) -> std::result::Result<Vec<Delivery>, Error> {
        serde_json::to_writer(self.0.get_mut(), &request).unwrap();
        self.0.get_mut().write_all(b"\n").unwrap();
        let mut line = String::new();
        self.0.read_line(&mut line).unwrap();
        serde_json::from_str(&line).unwrap()
    }
}
impl Channel {
    fn start(path: &std::path::Path, device: [u8; 32]) -> Result<Self> {
        let (client, server) = UnixStream::pair()?;
        let timeout = Some(std::time::Duration::from_secs(10));
        client.set_read_timeout(timeout)?;
        client.set_write_timeout(timeout)?;
        let child = Command::new(std::env::current_exe()?)
            .args(["--exact", "isolated_service_restart"])
            .env("STENO_TEST_MAILBOX_DB", path)
            .env(
                "STENO_TEST_MAILBOX_PRINCIPAL",
                serde_json::to_string(&device)?,
            )
            .stdin(Stdio::from(OwnedFd::from(server)))
            .stdout(Stdio::null())
            .spawn()?;
        Ok(Self(BufReader::new(client), child))
    }
    fn stop(mut self) -> Result<()> {
        drop(self.0);
        assert!(self.1.wait()?.success());
        Ok(())
    }
}

#[test]
fn isolated_service_restart() -> Result<()> {
    if let Some(path) = std::env::var_os("STENO_TEST_MAILBOX_DB") {
        let id = serde_json::from_str(&std::env::var("STENO_TEST_MAILBOX_PRINCIPAL")?)?;
        let mut socket = UnixStream::from(std::io::stdin().as_fd().try_clone_to_owned()?);
        let mut service = Mailbox::open(path.as_ref())?;
        let mut session = service.session(id);
        for line in BufReader::new(socket.try_clone()?).lines() {
            let reply = session.exchange(serde_json::from_str(&line?)?);
            serde_json::to_writer(&socket, &reply)?;
            socket.write_all(b"\n")?;
        }
        return Ok(());
    }
    let dir = tempfile::tempdir()?;
    let service = dir.path().join("service");
    let path = |s: &str| dir.path().join(s);
    let t = [3; 16];
    let key = Device::new_key()?;
    let a = Reader::identity(&path("sender"), &*Device::new_key()?, true)?;
    let b = Reader::identity(&path("second"), &*Device::new_key()?, true)?;
    let c = Reader::identity(&path("reader"), &key, true)?;
    let pins = [(a.public(), true), (b.public(), true), (c.public(), false)];
    Mailbox::open(&service)?.create(t, &pins)?;
    drop(Reader::bind(c, t, &pins)?);
    let a = Reader::bind(a, t, &pins)?;
    let b = Reader::bind(b, t, &pins)?;
    let mut first = Channel::start(&service, a.public())?;
    let mut second = Channel::start(&service, b.public())?;
    let n = a.post(10, "Original")?;
    assert!(a.flush(&mut second).is_err());
    assert_eq!(a.flush(&mut first)?, 1);
    b.post(30, "Agreed")?;
    b.flush(&mut second)?;
    a.revise(n, Some("Corrected"))?;
    a.flush(&mut first)?;
    first.stop()?;
    second.stop()?;
    drop((a, b));
    let mut c = Reader::bind(Reader::identity(&path("reader"), &key, false)?, t, &pins)?;
    let mut third = Channel::start(&service, c.public())?;
    assert_eq!(c.drain(&mut third)?, 2);
    third.stop()?;
    let rows = c.timeline()?;
    assert_eq!(rows[0].1.text.as_deref(), Some("Corrected"));
    assert_eq!(rows[1].1.text.as_deref(), Some("Agreed"));
    Ok(())
}
