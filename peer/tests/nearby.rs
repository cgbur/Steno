use serde_json::Value;
use std::{net::Ipv4Addr, thread, time::Duration};
use steno_peer::nearby::{Action::*, Nearby};

fn poll(client: &mut Nearby) -> Value {
    for _ in 0..200 {
        let value = client.request(Poll);
        if !value.is_null() {
            return value;
        }
        thread::sleep(Duration::from_millis(5));
    }
    panic!("no change");
}

fn setup() -> (Nearby, Nearby, String, String) {
    let mut a = Nearby::default();
    let mut b = Nearby::default();
    let host = a.request(Host {
        ip: Ipv4Addr::LOCALHOST,
    });
    let invite = host["invite"].as_str().unwrap().to_string();
    assert_eq!(
        b.request(Inspect {
            invite: invite.clone()
        })["address"],
        host["address"]
    );
    let (left, right) = thread::scope(|scope| {
        let guest = scope.spawn(|| {
            b.request(Join {
                invite: invite.clone(),
            })
        });
        (poll(&mut a), guest.join().unwrap())
    });
    assert_eq!(left["phase"], "verify");
    assert_eq!(right["phase"], "verify");
    let code = left["code"].as_str().unwrap().to_string();
    assert_eq!(right["code"], code);
    (a, b, code, invite)
}

fn phrase(text: &str) -> steno_peer::nearby::Action {
    Phrase {
        text: text.into(),
        wall: 0,
    }
}

#[test]
fn approved_once() {
    let (mut a, mut b, code, invite) = setup();
    let mut replay = Nearby::default();
    assert_eq!(replay.request(Join { invite })["phase"], "closed");
    assert_eq!(a.request(Approve { code: code.clone() })["phase"], "verify");
    assert_eq!(poll(&mut b)["remoteApproved"], true);
    assert_eq!(b.request(Approve { code })["phase"], "live");
    assert_eq!(poll(&mut a)["phase"], "live");
    assert_eq!(a.request(phrase("original"))["pending"], true);
    let edited = a.request(Edit {
        id: 2,
        text: "corrected".into(),
    });
    assert_eq!(edited["rows"][0]["text"], "corrected");
    assert_eq!(poll(&mut b)["rows"][0]["text"], "original");
    assert_eq!(poll(&mut a)["pending"], true);
    assert_eq!(poll(&mut b)["rows"][0]["text"], "corrected");
    assert_eq!(poll(&mut a)["pending"], false);
    b.request(phrase("reply"));
    assert_eq!(poll(&mut a)["rows"].as_array().unwrap().len(), 2);
    assert_eq!(poll(&mut b)["pending"], false);
    a.request(Redact { id: 2 });
    let redacted = poll(&mut b);
    assert!(!redacted.to_string().contains("corrected"));
    assert!(redacted.to_string().contains("reply"));
    assert_eq!(poll(&mut a)["pending"], false);
    assert_eq!(a.request(Leave)["phase"], "ended");
    assert_eq!(poll(&mut b)["phase"], "ended");
}
#[test]
fn wrong_code_and_early_speech_close() {
    let (mut a, mut b, code, _) = setup();
    assert_eq!(
        b.request(Approve {
            code: "wrong".into()
        })["phase"],
        "closed"
    );
    assert_eq!(poll(&mut a)["phase"], "closed");
    let (mut a, mut b, next, _) = setup();
    assert_ne!(code, next);
    a.request(Approve { code: next });
    assert_eq!(a.request(phrase("blocked"))["phase"], "closed");
    let view = poll(&mut b);
    assert!(view["rows"].is_null());
}
#[test]
fn interrupted_redaction_is_not_acknowledged() {
    let (mut a, mut b, code, _) = setup();
    b.request(Approve { code: code.clone() });
    a.request(Approve { code });
    assert_eq!(poll(&mut a)["phase"], "live");
    assert_eq!(poll(&mut b)["phase"], "live");
    a.request(phrase("example"));
    poll(&mut b);
    poll(&mut a);
    assert_eq!(a.request(Redact { id: 2 })["pending"], true);
    drop(b);
    let stopped = poll(&mut a);
    assert_eq!(stopped["phase"], "closed");
    assert_eq!(stopped["pending"], true);
    assert!(!stopped.to_string().contains("example"));
}
