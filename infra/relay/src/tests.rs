use super::*;
use data_encoding::BASE64;
fn user(name: &str) -> Admission {
    Admission {
        id: digest(name),
        name: name.into(),
        key: BASE64.encode(&[name.as_bytes()[0]; 32]),
        until: 2700,
        code: digest(&format!("secret {name}")),
    }
}
fn setup() -> Workspace {
    let mut w = Workspace::default();
    let a = user("A");
    w.connect("a", &a, &digest(&a.code), 1).unwrap();
    for s in ["B", "C"] {
        let b = user(s);
        w.apply(
            &a.id,
            &Action::Invite {
                digest: digest(&b.code),
            },
            1,
        )
        .unwrap();
        w.connect(&s.to_lowercase(), &b, "", 2).unwrap();
    }
    w.apply(
        &a.id,
        &Action::Start {
            room: digest("r"),
            readers: vec![a.id.clone(), digest("B")],
        },
        3,
    )
    .unwrap();
    w
}
fn send(to: &str) -> Action {
    Action::Send {
        room: digest("r"),
        id: digest("phrase"),
        boxes: [(digest(to), BASE64.encode(&[4; 80]))].into(),
    }
}
#[test]
fn one_time_invite_and_device_binding() {
    let mut w = setup();
    let mut d = user("D");
    d.code = user("C").code;
    assert!(w.connect("d", &d, "", 3).is_err());
    d.code = user("A").code;
    assert!(w.connect("d", &d, &digest(&d.code), 3).is_err());
    let mut a = user("A");
    a.key = d.key;
    assert!(w.connect("new", &a, "", 3).is_err());
    assert!(w
        .apply(
            &digest("B"),
            &Action::Invite {
                digest: digest("x")
            },
            3
        )
        .is_err());
}
#[test]
fn no_history_or_activity_outside_room() {
    let mut w = setup();
    let c = digest("C");
    assert_eq!(w.view(&c)["rooms"], json!([]));
    assert!(w.apply(&c, &Action::Join { room: digest("r") }, 3).is_err());
    assert!(w.apply(&digest("A"), &send("C"), 4).is_err());
    assert!(w.apply(&digest("B"), &send("A"), 4).is_err());
    let before = w.view(&digest("B"));
    assert!(w.apply(&digest("A"), &send("B"), 5).is_ok());
    assert_eq!(before, w.view(&digest("B")));
}
#[test]
fn stale_socket_and_revocation() {
    let mut w = setup();
    let a = digest("A");
    w.connect("fresh", &user("A"), "", 4).unwrap();
    assert!(!w.disconnect("a"));
    assert!(w.actor("a", 5).is_err());
    assert_eq!(w.actor("fresh", 6), Ok(a.clone()));
    w.apply(&a, &Action::Revoke { id: digest("B") }, 7).unwrap();
    assert!(w.actor("b", 7).is_err());
    assert!(w.apply(&a, &send("B"), 7).is_err());
    assert_eq!(w.view(&a)["rooms"], json!([]));
    assert!(w.connect("b", &user("B"), "", 8).is_err());
}
#[test]
fn offline_mail_and_last_leave() {
    let mut w = setup();
    assert!(w.disconnect("b"));
    let Effect::Send(p) = w.apply(&digest("A"), &send("B"), 42).unwrap() else {
        panic!()
    };
    assert_eq!(p.len(), 1);
    assert_eq!(p[0].recipient, digest("B"));
    assert_eq!(p[0].created, 42);
    assert!(w.disconnect("a"));
    assert_eq!(w.view(&digest("B"))["rooms"], json!([]));
}
#[test]
fn expirations() {
    let mut w = setup();
    let a = digest("A");
    w.apply(
        &a,
        &Action::Invite {
            digest: digest(&user("D").code),
        },
        3,
    )
    .unwrap();
    assert!(w.connect("d", &user("D"), "", 904).is_err());
    assert!(w.actor("a", 2700).is_err());
    assert!(w.prune(2700));
    assert_eq!(w.live(2700).count(), 0);
}
#[test]
fn reject_unexpected_fields_and_oversize() {
    assert!(parse(&" ".repeat(24577)).is_err());
    assert!(parse(r#"{"action":"sync","text":"unexpected"}"#).is_err());
    assert!(parse(r#"{"action":"ack","id":"xx","recipient":"someone else"}"#).is_err());
    assert!(parse(r#"{"action":"sync"}"#).is_ok());
    let mut w = setup();
    let mut op = send("B");
    if let Action::Send { boxes, .. } = &mut op {
        boxes.insert(digest("B"), "b".repeat(4097));
    }
    assert!(w.apply(&digest("A"), &op, 7).is_err());
}

#[test]
fn mailbox_cursor_never_selects_a_partition() {
    let mut w = setup();
    let id = digest("B");
    let valid = parse(&json!({"action":"sync","after":digest("last row")}).to_string()).unwrap();
    assert!(matches!(w.apply(&id, &valid, 5), Ok(Effect::Sync(Some(_)))));
    let bad = parse(r#"{"action":"sync","after":"arbitrary"}"#).unwrap();
    assert!(w.apply(&id, &bad, 5).is_err());
    assert!(parse(r#"{"action":"sync","pk":"another user"}"#).is_err());
}
