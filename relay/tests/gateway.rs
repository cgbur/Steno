use data_encoding::BASE64;
use serde_json::json;
use steno_relay::gateway::*;
use steno_relay::telemetry::METRICS;

const NOW: u64 = 200;
const ROOM: &str = "fixture-room";
const ALICE: &str = "device-alice";
const BOB: &str = "device-bob";
const A: &str = "socket-alpha";
const B: &str = "socket-beta";
const DATA: &[u8] = b"opaque-test-marker\0\xff";

struct Auth {
    expires_at: u64,
    generation: u64,
    limit: usize,
}

impl Authorizer for Auth {
    fn authorize(&self, connection: &str, bytes: usize, now: u64) -> Result<Principal, Error> {
        assert_eq!(now, NOW);
        if bytes > self.limit {
            return Err(Error::Throttled);
        }
        let device = match connection {
            A | "old-socket" => ALICE,
            B => BOB,
            "outsider" => "other-device",
            _ => return Err(Error::Denied),
        };
        Ok(Principal {
            device: device.into(),
            generation: self.generation,
            expires_at: self.expires_at,
        })
    }
}

fn auth() -> Auth {
    Auth {
        expires_at: NOW + 1,
        generation: 3,
        limit: MAX_FRAME,
    }
}

struct Store(fn(&mut Pair));

impl RouteStore for Store {
    fn current_pair(&self, room: &str) -> Result<Pair, Error> {
        if room == "unavailable" {
            return Err(Error::Unavailable);
        }
        if room != ROOM {
            return Err(Error::Denied);
        }
        let member = |device: &str, socket: &str| Member {
            device: device.into(),
            approved: true,
            joined: true,
            connection: socket.into(),
            generation: 3,
            expires_at: NOW + 1,
        };
        let mut pair = Pair {
            room: ROOM.into(),
            epoch: 7,
            members: [member(ALICE, A), member(BOB, B)],
        };
        (self.0)(&mut pair);
        Ok(pair)
    }
}

const STORE: Store = Store(|_| {});

fn message() -> String {
    encode(ROOM, 7, BOB, DATA).unwrap()
}

#[test]
fn both_directions_use_trusted_sender_without_disclosing_connection_ids() {
    for (socket, from, to, target) in [(A, ALICE, BOB, B), (B, BOB, ALICE, A)] {
        let input = encode(ROOM, 7, to, DATA).unwrap();
        let delivery = route(&auth(), &STORE, socket, NOW, &input).unwrap();
        assert_eq!(delivery.connection, target);
        assert_eq!(decode(&delivery.body, ROOM, 7, from).unwrap(), DATA);
        assert_eq!(decode(&delivery.body, ROOM, 8, from), Err(Error::Denied));
        assert_eq!(decode(&delivery.body, ROOM, 7, to), Err(Error::Denied));
        assert_eq!(decode(&delivery.body, "other", 7, from), Err(Error::Denied));
        for secret in [A, B, "opaque-test-marker"] {
            assert!(!delivery.body.contains(secret));
        }
    }
    let report = METRICS.snapshot();
    assert!(report["counts"]["route_allowed"].as_u64().unwrap() >= 2);
    for secret in [
        A,
        B,
        ALICE,
        BOB,
        ROOM,
        "opaque-test-marker",
        &BASE64.encode(DATA),
    ] {
        assert!(!report.to_string().contains(secret));
    }
}

#[test]
fn reject_expired_revoked_or_unjoined_participants_and_stale_routes() {
    let changes: &[fn(&mut Pair)] = &[
        |pair| pair.room = "wrong".into(),
        |pair| pair.epoch += 1,
        |pair| pair.members[0].approved = false,
        |pair| pair.members[1].approved = false,
        |pair| pair.members[0].joined = false,
        |pair| pair.members[1].joined = false,
        |pair| pair.members[0].expires_at = NOW,
        |pair| pair.members[1].expires_at = NOW,
        |pair| pair.members[0].generation += 1,
        |pair| pair.members[0].connection = "new-socket".into(),
        |pair| pair.members[1].connection = A.into(),
        |pair| pair.members[1].connection.clear(),
        |pair| pair.members[1].device = "replaced".into(),
    ];
    for change in changes {
        assert!(matches!(
            route(&auth(), &Store(*change), A, NOW, &message()),
            Err(Error::Denied)
        ));
    }
    for connection in ["old-socket", "outsider", "unknown"] {
        assert!(matches!(
            route(&auth(), &STORE, connection, NOW, &message()),
            Err(Error::Denied)
        ));
    }
    for (room, to) in [("other", BOB), (ROOM, ALICE), (ROOM, "outsider"), (ROOM, B)] {
        let body = encode(room, 7, to, DATA).unwrap();
        assert!(matches!(
            route(&auth(), &STORE, A, NOW, &body),
            Err(Error::Denied)
        ));
    }
    let expired = Auth {
        expires_at: NOW,
        ..auth()
    };
    assert!(matches!(
        route(&expired, &STORE, A, NOW, &message()),
        Err(Error::Denied)
    ));
    let limited = Auth {
        limit: message().len() - 1,
        ..auth()
    };
    assert!(matches!(
        route(&limited, &STORE, A, NOW, &message()),
        Err(Error::Throttled)
    ));
    let unavailable = encode("unavailable", 7, BOB, DATA).unwrap();
    assert!(matches!(
        route(&auth(), &STORE, A, NOW, &unavailable),
        Err(Error::Unavailable)
    ));
}

#[test]
fn strict_text_envelope_and_payload_bounds() {
    let data = vec![255; MAX_CIPHERTEXT];
    let mut body = encode(ROOM, 7, BOB, &data).unwrap();
    body.push_str(&" ".repeat(MAX_FRAME - body.len()));
    let output = route(&auth(), &STORE, A, NOW, &body).unwrap();
    assert!(output.body.len() <= MAX_FRAME);
    assert_eq!(decode(&output.body, ROOM, 7, ALICE).unwrap(), data);
    body.push(' ');
    assert!(matches!(
        route(&auth(), &STORE, A, NOW, &body),
        Err(Error::Oversize)
    ));
    let over = vec![0; MAX_CIPHERTEXT + 1];
    assert_eq!(encode(ROOM, 7, BOB, &over), Err(Error::Oversize));
    let mut frame: serde_json::Value = serde_json::from_str(&message()).unwrap();
    frame["ciphertext"] = json!(BASE64.encode(&over));
    assert!(matches!(
        route(&auth(), &STORE, A, NOW, &frame.to_string()),
        Err(Error::Oversize)
    ));
    for (field, value) in [
        ("v", json!(2)),
        ("action", json!("deliver")),
        ("epoch", json!(0)),
        ("ciphertext", json!("")),
        ("ciphertext", json!("!")),
        ("ciphertext", json!("Qg==YQ==")),
        ("room", json!("../room")),
        ("peer", json!("x".repeat(65))),
        ("peer", json!("")),
        ("from", json!("impersonation")),
        ("connection", json!("socket-beta")),
    ] {
        let mut frame: serde_json::Value = serde_json::from_str(&message()).unwrap();
        frame[field] = value;
        assert!(matches!(
            route(&auth(), &STORE, A, NOW, &frame.to_string()),
            Err(Error::Invalid)
        ));
    }
    let duplicate = message().replacen('{', "{\"v\":1,", 1);
    assert!(matches!(
        route(&auth(), &STORE, A, NOW, &duplicate),
        Err(Error::Invalid)
    ));
}

#[test]
fn round_trip_one_text_frame_over_loopback() {
    use std::net::{TcpListener, TcpStream};
    use std::time::Duration;
    use tungstenite::{accept, client, Message};

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let bounded = |stream: TcpStream| {
        let timeout = Some(Duration::from_secs(3));
        stream.set_read_timeout(timeout).unwrap();
        stream.set_write_timeout(timeout).unwrap();
        stream
    };
    std::thread::scope(|scope| {
        let router = scope.spawn(|| {
            let mut sender = accept(bounded(listener.accept().unwrap().0)).unwrap();
            let mut recipient = accept(bounded(listener.accept().unwrap().0)).unwrap();
            // The test assigns known socket identities in connection order.
            let Message::Text(input) = sender.read().unwrap() else {
                panic!("expected text")
            };
            let delivery = route(&auth(), &STORE, A, NOW, &input).unwrap();
            assert_eq!(delivery.connection, B);
            recipient.send(Message::text(delivery.body)).unwrap();
        });
        let connect = || {
            client(
                format!("ws://{address}/"),
                bounded(TcpStream::connect(address).unwrap()),
            )
            .unwrap()
            .0
        };
        let mut alice = connect();
        let mut bob = connect();
        let data = vec![0xff; MAX_CIPHERTEXT];
        alice
            .send(Message::text(encode(ROOM, 7, BOB, &data).unwrap()))
            .unwrap();
        let Message::Text(delivered) = bob.read().unwrap() else {
            panic!("expected text")
        };
        assert_eq!(decode(&delivered, ROOM, 7, ALICE).unwrap(), data);
        router.join().unwrap();
    });
}
