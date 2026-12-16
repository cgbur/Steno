// Real WebSockets, Noise and SQLCipher. Only the gateway credentials and
// membership snapshot are fixtures. Socket identities come from the harness.
use std::{
    net::{TcpListener, TcpStream},
    thread,
};
use steno_peer::{Device, PairSession, Route};
use steno_relay::{accept_pair, gateway::*, telemetry::METRICS};
use tungstenite::{Message, WebSocket};

const NAMES: [&str; 2] = ["alice", "bob"];
const SOCKETS: [&str; 2] = ["one", "two"];

struct Directory {
    epoch: u64,
    revoked: bool,
}
impl Authorizer for Directory {
    fn authorize(&self, connection: &str, _bytes: usize, _now: u64) -> Result<Principal, Error> {
        let i = SOCKETS
            .iter()
            .position(|c| *c == connection)
            .ok_or(Error::Denied)?;
        Ok(Principal {
            device: NAMES[i].into(),
            generation: 1,
            expires_at: 100,
        })
    }
}
impl RouteStore for Directory {
    fn current_pair(&self, room: &str) -> Result<Pair, Error> {
        if room != "lake" {
            return Err(Error::Denied);
        }
        Ok(Pair {
            room: room.into(),
            epoch: self.epoch,
            members: [0, 1].map(|i| Member {
                device: NAMES[i].into(),
                approved: !(i == 1 && self.revoked),
                joined: true,
                connection: SOCKETS[i].into(),
                generation: 1,
                expires_at: 100,
            }),
        })
    }
}
struct Gateway {
    sockets: [WebSocket<TcpStream>; 2],
    directory: Directory,
    frames: usize,
}
impl Gateway {
    fn send(&mut self, i: usize) -> Result<(), Error> {
        let Message::Text(body) = self.sockets[i].read().unwrap() else {
            panic!("expected text")
        };
        assert!(body.len() <= MAX_FRAME);
        assert!(!body.contains("orchard") && !body.contains("revision"));
        let d = route(&self.directory, &self.directory, SOCKETS[i], 1, &body)?;
        assert_eq!(d.connection, SOCKETS[1 - i]);
        self.sockets[1 - i].send(Message::text(d.body)).unwrap();
        self.frames += 1;
        Ok(())
    }
}

fn connect<'a>(
    listener: &TcpListener,
    a: &'a mut Device,
    b: &'a mut Device,
    epoch: u64,
) -> (
    Gateway,
    anyhow::Result<PairSession<'a>>,
    anyhow::Result<PairSession<'a>>,
) {
    let config = |i: usize| {
        Some(Route {
            room: "lake".into(),
            epoch,
            local: NAMES[i].into(),
            peer: NAMES[1 - i].into(),
        })
    };
    thread::scope(|scope| {
        let first = scope.spawn(|| a.connect(true, config(0)));
        let second = scope.spawn(|| b.connect(false, config(1)));
        let mut gateway = Gateway {
            sockets: accept_pair(listener).unwrap(),
            directory: Directory {
                epoch,
                revoked: false,
            },
            frames: 0,
        };
        gateway.send(0).unwrap();
        gateway.send(1).unwrap();
        (gateway, first.join().unwrap(), second.join().unwrap())
    })
}

#[test]
fn live_pair() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let key = Device::new_key()?;
    let alice = dir.path().join("a.db");
    let mut a = Device::open(&alice, &key, listener.local_addr()?, true)?;
    let mut b = Device::open(
        &dir.path().join("b.db"),
        &*Device::new_key()?,
        listener.local_addr()?,
        true,
    )?;
    a.pair(b.public(), b.public())?;
    b.pair(a.public(), a.public())?;
    {
        let (mut gw, x, y) = connect(&listener, &mut a, &mut b, 7);
        let (mut x, mut y) = (x?, y?);
        assert!(!x.flush()? && !y.flush()?);
        let n = x.device().post(10, true, "orchard west")?;
        y.device().post(12, true, "orchard east")?;
        assert!(x.flush()? && y.flush()?);
        // An in-flight receipt for revision 1 cannot clear revision 2.
        x.device().revise(n, Some("orchard north"))?;
        assert!(!x.flush()?);
        for _ in 0..2 {
            gw.send(0).unwrap();
            gw.send(1).unwrap();
            x.receive_next()?;
            y.receive_next()?;
        }
        assert!(x.device().has_pending()? && !y.device().has_pending()?);
        let mut deliver = |x: &mut PairSession, y: &mut PairSession| {
            assert!(x.flush().unwrap());
            gw.send(0).unwrap();
            y.receive_next().unwrap();
            gw.send(1).unwrap();
            x.receive_next().unwrap();
        };
        deliver(&mut x, &mut y);
        assert_eq!(
            y.device().timeline()?[0].1.text.as_deref(),
            Some("orchard north")
        );
        x.device().revise(n, None)?;
        deliver(&mut x, &mut y);
        assert_eq!(y.device().timeline()?[0].1.text, None);
        // An eight-row JSON batch could exceed the gateway after escaping.
        for i in 0..8 {
            x.device().post(50 + i, true, &"\u{1}".repeat(1024))?;
        }
        for _ in 0..3 {
            deliver(&mut x, &mut y);
        }
        assert!(!x.device().has_pending()?);
        assert_eq!(x.device().timeline()?, y.device().timeline()?);
        assert_eq!(gw.frames, 16); // two handshake frames and seven update/receipt pairs
        gw.directory.revoked = true;
        x.device().post(99, true, "orchard blocked")?;
        assert!(x.flush()?);
        assert_eq!(gw.send(0), Err(Error::Denied));
        drop(gw);
        assert!(x.receive_next().is_err());
        assert!(x.flush().is_err());
        assert!(x.device().has_pending()?);
        assert_eq!(y.device().timeline()?.len(), 10);
    }
    drop(a);
    let mut a = Device::open(&alice, &key, listener.local_addr()?, false)?;
    // Even a freshly authenticated pair cannot cross a membership boundary.
    let (_, x, y) = connect(&listener, &mut a, &mut b, 8);
    assert!(x.is_err() && y.is_err());
    drop((x, y));
    let (mut gw, x, y) = connect(&listener, &mut a, &mut b, 7);
    let (mut x, mut y) = (x?, y?);
    assert!(x.flush()?);
    gw.send(0).unwrap();
    y.receive_next()?;
    gw.send(1).unwrap();
    x.receive_next()?;
    assert_eq!(x.device().timeline()?, y.device().timeline()?);
    assert!(!x.device().has_pending()?);
    let report = METRICS.snapshot();
    assert_eq!(report["counts"]["route_allowed"], 22);
    assert_eq!(report["counts"]["route_denied"], 1);
    assert!(report["counts"]["route_bytes_in"].as_u64().unwrap() > 48 * 1024);
    assert!(report["counts"]["route_bytes_approved"].as_u64().unwrap() > 48 * 1024);
    assert!(!report.to_string().contains("orchard"));
    println!("{report}");
    Ok(())
}
