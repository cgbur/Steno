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
            &digest("non-member"),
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
    let mut d = user("D");
    d.until = 100_000;
    w.apply(&digest("B"), &invite(&d), 3).unwrap();
    assert!(w.actor("a", 2700).is_err());
    assert!(w.prune(2700));
    assert_eq!(w.live(2700).count(), 0);
    // A guest with a fresh login can join while the issuer is offline.
    assert!(w.clone().connect("d", &d, "", 86_402).is_ok());
    assert_eq!(w.connect("d", &d, "", 86_403), Err("invite"));
}

fn invite(guest: &Admission) -> Action {
    Action::Invite {
        digest: digest(&guest.code),
    }
}

#[test]
fn independent_issuers_rotate_only_their_own_link_and_cannot_replay() {
    let mut w = setup();
    let (a, b, c) = (digest("A"), digest("B"), digest("C"));
    let (d, e, f) = (user("D"), user("E"), user("F"));
    let before = w.view(&a);
    w.apply(&b, &invite(&d), 5).unwrap();
    w.apply(&c, &invite(&e), 6).unwrap();
    assert!(w.apply(&a, &invite(&e), 7).is_err());
    w.apply(&b, &invite(&f), 8).unwrap();
    assert_eq!(before, w.view(&a));
    // Lambda reloads a fresh snapshot on each request and on revision conflicts.
    let mut w: Workspace = serde_json::from_value(serde_json::to_value(w).unwrap()).unwrap();
    assert!(w.connect("d", &d, "", 10).is_err());
    w.connect("e", &e, "", 11).unwrap();
    let mut replay = user("G");
    replay.code = e.code;
    assert!(w.connect("g", &replay, "", 12).is_err());
    w.connect("f", &f, "", 13).unwrap();
    assert_eq!(w.view(&e.id)["rooms"], json!([]));
    assert_eq!(w.view(&f.id)["owner"], false);
}

#[test]
fn owner_revocation_invalidates_only_the_removed_members_invite() {
    let mut w = setup();
    let (a, b, c) = (digest("A"), digest("B"), digest("C"));
    w.apply(&b, &invite(&user("D")), 4).unwrap();
    w.apply(&c, &invite(&user("E")), 5).unwrap();
    let revoke = Action::Revoke { id: b.clone() };
    assert!(w.apply(&c, &revoke, 6).is_err());
    w.apply(&a, &revoke, 7).unwrap();
    assert!(w.apply(&b, &invite(&user("F")), 8).is_err());
    assert!(w.connect("d", &user("D"), "", 9).is_err());
    w.connect("e", &user("E"), "", 10).unwrap();
}

#[test]
fn legacy_owner_invite_keeps_its_deadline_and_single_use_semantics() {
    let d = user("D");
    let mut old = serde_json::to_value(setup()).unwrap();
    old.as_object_mut().unwrap().remove("invites");
    old["invite"] = json!([digest(&d.code), 903]);
    let mut w: Workspace = serde_json::from_value(old).unwrap();
    assert_eq!(w.clone().connect("d", &d, "", 903), Err("invite"));
    w.apply(&digest("B"), &invite(&user("E")), 5).unwrap();
    let mut rotated = w.clone();
    rotated.apply(&digest("A"), &invite(&user("F")), 6).unwrap();
    assert!(rotated.connect("d", &d, "", 7).is_err());
    w.connect("d", &d, "", 902).unwrap();
    let mut replay = user("G");
    replay.code = d.code;
    assert!(w.connect("g", &replay, "", 902).is_err());
    w.connect("e", &user("E"), "", 903).unwrap();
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

#[test]
fn retry_only_confirmed_roster_conflicts() {
    use aws_sdk_dynamodb::types::{error::TransactionCanceledException, CancellationReason};
    let cancelled = |codes: &[&str]| {
        let reasons = codes
            .iter()
            .map(|c| CancellationReason::builder().code(*c).build())
            .collect();
        TransactWriteItemsError::TransactionCanceledException(
            TransactionCanceledException::builder()
                .set_cancellation_reasons(Some(reasons))
                .build(),
        )
    };
    assert!(roster_conflict(&cancelled(&[
        "ConditionalCheckFailed",
        "None"
    ])));
    assert!(roster_conflict(&cancelled(&[
        "TransactionConflict",
        "None"
    ])));
    assert!(!roster_conflict(&cancelled(&[
        "None",
        "ConditionalCheckFailed"
    ])));
    assert!(!roster_conflict(&cancelled(&[
        "ConditionalCheckFailed",
        "ConditionalCheckFailed"
    ])));
    assert!(!roster_conflict(&cancelled(&[])));
}
