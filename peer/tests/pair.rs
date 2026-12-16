use anyhow::Result;
use std::{fs, net::TcpListener, thread};
use steno_peer::Device;

#[derive(PartialEq, Eq, Copy, Clone)]
enum Scenario {
    Normal,
    LoseReceipt,
    Corrupt,
    Unknown,
}

fn exchange(
    listener: &TcpListener,
    a: &mut Device,
    b: &mut Device,
    scenario: Scenario,
) -> Vec<Vec<u8>> {
    let mut frames = vec![];
    thread::scope(|scope| {
        let relay = scope.spawn(|| {
            steno_relay::forward_pair(listener, |bytes| {
                frames.push(bytes.to_vec());
                if scenario == Scenario::Corrupt && frames.len() == 3 {
                    bytes[0] ^= 1;
                }
                !(scenario == Scenario::LoseReceipt && frames.len() == 6)
            })
        });
        let sender = scope.spawn(|| a.sync(true));
        let result = b.sync(false);
        let sent = sender.join().unwrap();
        let forwarded = relay.join().unwrap();
        match scenario {
            Scenario::Normal => {
                sent.unwrap();
                result.unwrap();
                forwarded.unwrap();
            }
            Scenario::LoseReceipt => {
                assert!(sent.is_err());
                result.unwrap();
            }
            Scenario::Corrupt | Scenario::Unknown => assert!(sent.is_err() && result.is_err()),
        }
    });
    frames
}

fn excludes(bytes: &[u8], needle: &str) {
    assert!(!bytes.windows(needle.len()).any(|w| w == needle.as_bytes()));
}

#[test]
fn paired_websockets() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let alice = dir.path().join("a.db");
    let bob = dir.path().join("b.db");
    let ka = Device::new_key()?;
    let kb = Device::new_key()?;
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let addr = listener.local_addr()?;
    let mut a = Device::open(&alice, &ka, addr, true)?;
    let mut b = Device::open(&bob, &kb, addr, true)?;
    let mut other = Device::open(
        &dir.path().join("untrusted.db"),
        &*Device::new_key()?,
        addr,
        true,
    )?;
    let (pa, pb) = (a.public(), b.public());
    assert_ne!(pa, pb);
    assert!(a.post(1, false, "before pairing").is_err());
    assert!(a.pair(other.public(), pb).is_err());
    a.pair(pb, pb)?;
    b.pair(pa, pa)?;
    other.pair(pa, pa)?;
    assert!(a.pair(other.public(), other.public()).is_err());
    let spoken = std::env::var("STENO_FIXTURE_PHRASE")
        .unwrap_or_else(|_| "The train leaves tomorrow morning.".into());
    assert_eq!(spoken.to_lowercase(), "the train leaves tomorrow morning.");
    let earlier = std::env::var("STENO_FIXTURE_FIRST")
        .unwrap_or_else(|_| "The quick brown fox jumps over the lazy dog.".into());
    assert_eq!(
        earlier.to_lowercase(),
        "the quick brown fox jumps over the lazy dog."
    );
    let typed = "Fictional orchard rendezvous";
    let note = a.post(101, false, typed)?;
    let speech = b.post(101, true, &spoken)?;
    let rejected = exchange(&listener, &mut a, &mut other, Scenario::Unknown);
    assert_eq!(rejected.len(), 1);
    assert!(other.timeline()?.is_empty());
    let corrupt = exchange(&listener, &mut a, &mut b, Scenario::Corrupt);
    assert_eq!(corrupt.len(), 3);
    assert_eq!(b.timeline()?.len(), 1);
    let lost = exchange(&listener, &mut a, &mut b, Scenario::LoseReceipt);
    assert!(a.has_pending()?);
    assert_eq!(b.timeline()?.len(), 2);
    let wire = exchange(&listener, &mut a, &mut b, Scenario::Normal);
    assert_eq!(wire.len(), 6);
    assert_ne!(lost[2], wire[2]);
    for frame in lost.iter().chain(wire.iter()) {
        excludes(frame, typed);
        excludes(frame, &spoken);
        excludes(frame, "revision");
    }
    assert_eq!(a.timeline()?, b.timeline()?);
    let initial = a.timeline()?;
    assert_eq!(initial.len(), 2);
    assert!(initial[0].0 < initial[1].0);
    assert!(initial
        .iter()
        .any(|(key, e)| *key == pb && e.speech && e.text.as_deref() == Some(spoken.as_str())));
    assert!(initial
        .iter()
        .any(|(key, e)| *key == pa && !e.speech && e.text.as_deref() == Some(typed)));
    assert!(!a.has_pending()? && !b.has_pending()?);
    println!("Verified Noise peer pins, rejected unknown key and altered frame, retried lost receipt without duplicates");
    drop(b);
    a.revise(note, Some("Corrected meeting place"))?;
    a.post(99, true, &earlier)?;
    drop(a);
    for path in [&alice, &bob] {
        let bytes = fs::read(path)?;
        for secret in ["SQLite format 3", typed, &spoken, "Corrected meeting place"] {
            excludes(&bytes, secret);
        }
    }
    assert!(Device::open(&alice, &kb, addr, false).is_err());
    assert!(Device::open(&alice, &ka, "127.0.0.1:0".parse()?, false).is_err());
    let mut a = Device::open(&alice, &ka, addr, false)?;
    let mut b = Device::open(&bob, &kb, addr, false)?;
    assert_eq!((a.public(), b.public()), (pa, pb));
    assert!(a.has_pending()?);
    b.revise(speech, Some("The train leaves at eight."))?;
    let retry = exchange(&listener, &mut a, &mut b, Scenario::Normal);
    for frame in retry {
        excludes(&frame, &earlier);
        excludes(&frame, "Corrected meeting place");
    }
    assert_eq!(a.timeline()?, b.timeline()?);
    let edited = b.timeline()?;
    assert_eq!(edited[0].1.wall_ms, 99);
    assert_eq!(edited[0].1.text.as_deref(), Some(earlier.as_str()));
    assert!(edited[0].1.speech && edited[0].0 == pa);
    assert!(edited[1..].iter().all(|(_, e)| e.revision == 2));
    assert!(edited
        .iter()
        .any(|(_, e)| e.text.as_deref() == Some("Corrected meeting place")));
    b.revise(speech, None)?;
    a.revise(note, None)?;
    assert!(b.revise(speech, Some("Restore")).is_err());
    exchange(&listener, &mut a, &mut b, Scenario::Normal);
    assert_eq!(a.timeline()?, b.timeline()?);
    assert!(a.timeline()?[1..].iter().all(|(_, e)| e.text.is_none()));
    for i in 0..10 {
        a.post(200 + i, false, "Batch fixture")?;
    }
    exchange(&listener, &mut a, &mut b, Scenario::Normal);
    assert!(a.has_pending()?);
    exchange(&listener, &mut a, &mut b, Scenario::Normal);
    assert!(!a.has_pending()?);
    assert_eq!(b.timeline()?.len(), 13);
    drop(b);
    let b = Device::open(&bob, &kb, addr, false)?;
    assert_eq!(a.timeline()?, b.timeline()?);
    let totals = steno_relay::telemetry::METRICS.snapshot();
    let counts = &totals["counts"];
    assert_eq!(counts["active"], 0);
    assert_eq!(counts["pairs_interrupted"], 1);
    assert_eq!(counts["pair_failures"], 2);
    assert_eq!(counts["pairs_closed"], 5);
    assert_eq!(counts["frames_forwarded"], 39);
    assert!(counts["bytes_forwarded"].as_u64().unwrap() > 0);
    for secret in [typed, &spoken, &earlier, "127.0.0.1", "revision"] {
        excludes(totals.to_string().as_bytes(), secret);
    }
    eprintln!("{totals}");
    println!("Verified independent SQLCipher stores, restart, offline outbox, stable ordering, edits, tombstones and bounded sync");
    Ok(())
}
