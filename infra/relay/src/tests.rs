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
fn workspace_probe_is_only_a_direct_invocation() {
    let probe = json!({"check":"workspace"});
    assert!(matches!(
        serde_json::from_value::<Invocation>(probe.clone()),
        Ok(Invocation::Probe(Probe::Workspace {}))
    ));
    assert!(parse(&probe.to_string()).is_err());
    for invalid in [
        json!({"check":"workspace","requestContext":{}}),
        json!({"check":"workspace","body":null}),
        json!({"check":"workspace","table":"other"}),
        json!({"check":"members"}),
        json!({"action":"workspace"}),
    ] {
        assert!(serde_json::from_value::<Invocation>(invalid).is_err());
    }
    let wrapper = json!({"requestContext":{"apiId":"id","stage":"pilot","connectionId":"socket","routeKey":"$default"},"body":probe.to_string(),"check":"workspace"});
    assert!(matches!(
        serde_json::from_value::<Invocation>(wrapper),
        Ok(Invocation::Gateway(_))
    ));
}

#[test]
fn workspace_probe_requires_a_consistent_saved_roster_and_discloses_no_data() {
    let mut w = setup();
    w.version = 9;
    let mut roster = serde_json::to_value(w).unwrap();
    // Existing deployments predate document subscriptions and incarnations.
    for member in roster["members"].as_object_mut().unwrap().values_mut() {
        member.as_object_mut().unwrap().remove("documents");
        member.as_object_mut().unwrap().remove("incarnation");
    }
    let mut row = key("workspace", "v1");
    row.insert("data".into(), A::S(roster.to_string()));
    row.insert("revision".into(), A::N("9".into()));
    let report = |item: &HashMap<String, A>| check_workspace(decode_workspace(item).map(Some), 45);
    assert_eq!(
        report(&row),
        json!({"healthy":true,"documents":1,"scopedSync":1,"retentionDays":45})
    );
    let unhealthy = json!({"healthy":false,"documents":1,"scopedSync":1,"retentionDays":45});
    assert_eq!(check_workspace(Ok(None), 45), unhealthy);
    assert_eq!(check_workspace(Err("read"), 45), unhealthy);
    row.insert("revision".into(), A::N("10".into()));
    assert_eq!(report(&row), unhealthy);
    row.insert("revision".into(), A::N("9".into()));
    roster["owner"] = json!(digest("absent"));
    row.insert("data".into(), A::S(roster.to_string()));
    assert_eq!(report(&row), unhealthy);
    row.insert("data".into(), A::S("invalid".into()));
    assert_eq!(report(&row), unhealthy);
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
    w.apply(
        &a,
        &Action::Revoke {
            id: digest("B"),
            version: None,
        },
        7,
    )
    .unwrap();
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
    let revoke = Action::Revoke {
        id: b.clone(),
        version: None,
    };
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

// Keep these at the model boundary. No cloud credentials, clocks, or hardware.
pub(super) fn document() -> (Workspace, Document, Change) {
    let mut w = setup();
    let a = digest("A");
    let b = digest("B");
    w.disconnect("a");
    w.connect("again", &user("A"), "", 10).unwrap();
    w.apply(&a, &Action::Documents(DocumentPage::default()), 10)
        .unwrap();
    let room = digest("doc");
    let op =
        serde_json::from_value(json!({"action":"record","room":room,"readers":[a,b]})).unwrap();
    let Effect::Record(doc) = w.apply(&a, &op, 11).unwrap() else {
        panic!()
    };
    let change = Change {
        id: digest("phrase"),
        room,
        base: 0,
        deleted: false,
        order: 1_776_112_000_000,
        boxes: [(a, BASE64.encode(&[1; 48])), (b, BASE64.encode(&[2; 64]))].into(),
    };
    (w, doc, change)
}

#[test]
fn member_removal_is_owner_only_and_guarded_by_the_displayed_roster() {
    let mut w = setup();
    let (a, b, c) = (digest("A"), digest("B"), digest("C"));
    assert_eq!(w.view(&a)["guardedRemoval"], true);
    assert_eq!(w.view(&b)["guardedRemoval"], false);
    let approval = |id: &str, v: u64| Action::Revoke {
        id: id.to_owned(),
        version: Some(v),
    };
    let task = approval(&b, w.version);
    assert!(w.apply(&c, &task, 4).is_err());
    assert!(w.apply(&a, &approval(&a, w.version), 4).is_err());
    let old = w.version;
    w.version += 1;
    assert!(matches!(w.apply(&a, &task, 4), Ok(Effect::Sync(None))));
    assert_eq!(w.actor("b", 5).unwrap(), b);
    assert!(matches!(
        w.apply(&a, &approval(&b, w.version), 6),
        Ok(Effect::Notify)
    ));
    assert!(w.actor("b", 6).is_err());
    // A fresh enrollment of the same account is a new decision.
    w.apply(
        &a,
        &Action::Invite {
            digest: digest(&user("B").code),
        },
        7,
    )
    .unwrap();
    w.connect("new", &user("B"), "", 8).unwrap();
    w.version += 2;
    assert!(matches!(
        w.apply(&a, &approval(&b, old + 1), 9),
        Ok(Effect::Sync(None))
    ));
    assert_eq!(w.actor("new", 9).unwrap(), b);
}

#[test]
fn missed_recording_hint_is_private_and_survives_reconnect() {
    let (mut w, _, _) = document();
    let (a, b, c) = (digest("A"), digest("B"), digest("C"));
    assert_eq!(w.view(&a)["received"], 0);
    assert_eq!(w.view(&b)["received"], 1);
    assert_eq!(w.view(&c)["received"], 0);
    for m in w.view(&c)["members"].as_array().unwrap() {
        assert!(m.get("received").is_none());
    }
    w.connect("again", &user("B"), "", 12).unwrap();
    assert_eq!(w.view(&b)["received"], 1);
    // Existing deployments lack the optional counter.
    let mut old = serde_json::to_value(w).unwrap();
    old["members"][&b]
        .as_object_mut()
        .unwrap()
        .remove("received");
    let mut restored: Workspace = serde_json::from_value(old).unwrap();
    assert_eq!(restored.view(&b)["received"], 0);
    restored
        .apply(
            &c,
            &Action::Record {
                room: digest("second"),
                readers: vec![c.clone(), b.clone()],
            },
            13,
        )
        .unwrap();
    assert_eq!(restored.view(&b)["received"], 1);
    assert_eq!(restored.view(&a)["received"], 0);
}

#[test]
fn opt_in_room_isolation_and_independent_recordings() {
    let (mut w, d, c) = document();
    let (a, b, other) = (digest("A"), digest("B"), digest("C"));
    assert_eq!(w.view(&a)["documents"], 1);
    assert_eq!(w.view(&a)["retentionDays"], 30);
    assert_eq!(w.view(&a)["rooms"][0]["recorder"], a);
    assert_eq!(w.view(&b)["rooms"], json!([]));
    w.apply(&b, &Action::Documents(DocumentPage::default()), 12)
        .unwrap();
    w.apply(&other, &Action::Documents(DocumentPage::default()), 12)
        .unwrap();
    assert_eq!(w.view(&other)["rooms"], json!([]));
    assert_eq!(w.view(&b)["rooms"][0]["room"], d.room);
    assert!(d.advance(&w, &b, &c, None, 12).is_err());
    assert!(d.advance(&w, &other, &c, None, 12).is_err());
    assert!(w
        .apply(
            &a,
            &Action::Send {
                room: d.room.clone(),
                id: c.id.clone(),
                boxes: [(b.clone(), c.boxes[&b].clone())].into()
            },
            12
        )
        .is_err());
    w.apply(
        &b,
        &Action::Record {
            room: digest("different"),
            readers: vec![a.clone(), b.clone()],
        },
        12,
    )
    .unwrap();
    assert_eq!(w.view(&a)["rooms"].as_array().unwrap().len(), 2);
    assert!(w
        .apply(
            &b,
            &Action::Join {
                room: d.room.clone()
            },
            13
        )
        .is_err());
    assert!(d.advance(&w, &a, &c, None, 14).is_ok());
}

#[test]
fn recorder_departure_ends_recording_while_readers_can_still_revise() {
    let (mut w, d, c) = document();
    let (a, b) = (digest("A"), digest("B"));
    let first = d.advance(&w, &a, &c, None, 11).unwrap();
    w.apply(&b, &Action::Documents(DocumentPage::default()), 12)
        .unwrap();
    w.apply(
        &b,
        &Action::Join {
            room: d.room.clone(),
        },
        12,
    )
    .unwrap();
    for disconnect in [false, true] {
        let mut next = w.clone();
        if disconnect {
            assert!(next.disconnect("again"));
        } else {
            next.apply(
                &a,
                &Action::Leave {
                    room: d.room.clone(),
                },
                13,
            )
            .unwrap();
        }
        assert_eq!(next.view(&b)["rooms"], json!([]));
        assert!(next
            .apply(
                &a,
                &Action::Join {
                    room: d.room.clone()
                },
                14
            )
            .is_err());
        assert!(d.advance(&next, &a, &c, None, 14).is_err());
        let mut edit = c.clone();
        edit.base = 1;
        assert!(d.advance(&next, &b, &edit, Some(&first), 14).is_ok());
    }
}

#[test]
fn after_leave_reader_cas_and_final_redaction() {
    let (mut w, d, mut c) = document();
    let (a, b, other) = (digest("A"), digest("B"), digest("C"));
    let first = d.advance(&w, &a, &c, None, 14).unwrap();
    let delivered = d.projections(&a, &c, &first);
    assert_eq!(first.revision, 1);
    assert_eq!(delivered[&b].sealed, c.boxes[&b]);
    assert!(delivered[&b].frame()["phrase"].get("deleted").is_none());
    assert_ne!(delivered[&b].sealed, delivered[&a].sealed);
    assert_eq!(delivered[&b].expires, 11 + 30 * 86400);
    w.apply(
        &a,
        &Action::Leave {
            room: d.room.clone(),
        },
        15,
    )
    .unwrap();
    assert_eq!(w.view(&a)["rooms"], json!([]));
    assert!(d.advance(&w, &a, &c, None, 16).is_err());
    assert!(d.advance(&w, &a, &c, Some(&first), 16).is_err());
    c.base = 1;
    let updated = d.advance(&w, &b, &c, Some(&first), 16).unwrap();
    assert_eq!(updated.revision, 2);
    assert!(d.advance(&w, &a, &c, Some(&updated), 17).is_err());
    assert!(d.advance(&w, &other, &c, Some(&first), 17).is_err());
    c.order += 1;
    assert!(d.advance(&w, &a, &c, Some(&first), 17).is_err());
    c.order -= 1;
    c.base = 2;
    let boxes = std::mem::take(&mut c.boxes);
    assert!(d.advance(&w, &a, &c, Some(&updated), 18).is_err());
    c.deleted = true;
    assert!(d.advance(&w, &a, &c, Some(&updated), 18).is_err());
    c.boxes.insert(a.clone(), BASE64.encode(&[11; 40]));
    assert!(d.advance(&w, &a, &c, Some(&updated), 18).is_err());
    c.boxes.insert(b.clone(), BASE64.encode(&[12; 40]));
    let redacted = d.advance(&w, &a, &c, Some(&updated), 18).unwrap();
    assert_eq!(redacted.revision, 3);
    let tombstones = d.projections(&a, &c, &redacted);
    for (id, entry) in &tombstones {
        assert_eq!(entry.cursor(), delivered[id].cursor());
        assert_eq!(entry.expires, delivered[id].expires);
        assert_eq!(entry.frame()["phrase"]["deleted"], true);
        assert_eq!(entry.frame()["phrase"]["sealed"], c.boxes[id]);
        assert_ne!(entry.sealed, delivered[id].sealed);
    }
    c.boxes = boxes;
    c.deleted = false;
    for base in [0, 1, 2, 3] {
        c.base = base;
        assert!(d.advance(&w, &b, &c, Some(&redacted), 19).is_err());
    }
}

#[test]
fn readmission_does_not_restore_access() {
    let (mut w, d, mut c) = document();
    let (a, b) = (digest("A"), digest("B"));
    let head = d.advance(&w, &a, &c, None, 13).unwrap();
    let original = w.inbox(&b).unwrap();
    w.connect("replacement", &user("B"), "", 14).unwrap();
    assert_eq!(original, w.inbox(&b).unwrap());
    w.apply(
        &a,
        &Action::Revoke {
            id: b.clone(),
            version: None,
        },
        15,
    )
    .unwrap();
    assert!(!d.authorized(&w, &b));
    w.apply(&a, &invite(&user("B")), 16).unwrap();
    w.connect("other", &user("B"), "", 17).unwrap();
    assert_ne!(w.inbox(&b).unwrap(), original);
    c.base = 1;
    assert!(d.advance(&w, &b, &c, Some(&head), 19).is_err());
    assert!(d.advance(&w, &a, &c, Some(&head), 19).is_err());
    c.deleted = true;
    c.boxes.insert(a.clone(), BASE64.encode(&[11; 40]));
    c.boxes.insert(b.clone(), BASE64.encode(&[12; 40]));
    assert!(d.advance(&w, &a, &c, Some(&head), 19).unwrap().redacted);
    assert!(d.advance(&w, &b, &c, Some(&head), 19).is_err());
}

#[test]
fn document_expiry_ends_presence_independently_of_auth_and_mail() {
    let (mut w, d, c) = document();
    let a = digest("A");
    let mut auth = user("A");
    auth.until = d.expires + 300;
    w.connect("refreshed", &auth, "", 14).unwrap();
    w.apply(&a, &Action::Documents(DocumentPage::default()), 15)
        .unwrap();
    w.retention_days = Some(1);
    w.prune(d.expires - 1);
    assert_eq!(w.view(&a)["rooms"][0]["room"], d.room);
    assert!(w.prune(d.expires));
    assert_eq!(w.view(&a)["rooms"], json!([]));
    assert_eq!(w.actor("refreshed", d.expires).unwrap(), a);
    assert!(d.advance(&w, &a, &c, None, d.expires).is_err());
    assert_eq!(MAIL_LIFETIME, 7 * 86400);
    assert!(w.disconnect("refreshed"));
    assert!(!w.subscribed(&a));
    assert_eq!(w.view(&a)["subscribed"], false);
}

#[test]
fn malformed_policy_and_order_cannot_create_documents_or_entries() {
    let (mut w, d, mut c) = document();
    let a = digest("A");
    for order in [0, 253_402_300_800_000, u64::MAX] {
        c.order = order;
        assert!(d.advance(&w, &a, &c, None, 14).is_err());
    }
    w.apply(
        &a,
        &Action::Leave {
            room: d.room.clone(),
        },
        14,
    )
    .unwrap();
    for days in [0, 366, u64::MAX] {
        w.retention_days = Some(days);
        assert!(w
            .apply(
                &a,
                &Action::Record {
                    room: digest("policy"),
                    readers: vec![a.clone(), digest("B")]
                },
                15
            )
            .is_err());
        assert_eq!(w.view(&a)["rooms"], json!([]));
    }
}

#[test]
fn only_valid_envelopes_and_unexpired_rows() {
    let (mut w, d, c) = document();
    let a = digest("A");
    let mut bad = c.clone();
    bad.boxes.remove(&a);
    assert!(d.advance(&w, &a, &bad, None, 22).is_err());
    for value in [
        "too short".to_owned(),
        BASE64.encode(&[0; 27]),
        BASE64.encode(&[0; 4096]),
    ] {
        bad.boxes.insert(a.clone(), value);
        assert!(d.advance(&w, &a, &bad, None, 22).is_err());
    }
    bad.boxes.clear();
    assert!(d.advance(&w, &a, &bad, None, 22).is_err());
    let head = d.advance(&w, &a, &c, None, 22).unwrap();
    assert!(d.advance(&w, &a, &c, None, d.expires).is_err());
    bad.base = 1;
    assert!(d.advance(&w, &a, &bad, Some(&head), d.expires).is_err());
    let cursor = d.projections(&a, &c, &head)[&a].cursor();
    assert!(valid_cursor(&cursor));
    for invalid in ["", "pk=workspace", &cursor[1..], &format!("{cursor}#more")] {
        assert!(w
            .apply(
                &a,
                &Action::Documents(DocumentPage {
                    after: Some(invalid.into()),
                    ..Default::default()
                }),
                20
            )
            .is_err());
    }
    assert!(parse(r#"{"action":"documents","recipient":"another user"}"#).is_err());
    assert!(parse(r#"{"action":"phrase","text":"not encrypted","room":"x","id":"y","base":0,"order":1,"boxes":{}}"#).is_err());
    w.retention_days = Some(3);
    assert_eq!(d.expires, 11 + 30 * 86400);
    w.disconnect("again");
    let Effect::Record(second) = w
        .apply(
            &digest("B"),
            &Action::Record {
                room: digest("second"),
                readers: vec![a, digest("B")],
            },
            20,
        )
        .unwrap()
    else {
        panic!()
    };
    assert_eq!(second.expires, 20 + 3 * 86400);
}

#[test]
fn only_the_interrupted_recorder_can_drain_without_live_presence() {
    let (mut w, d, c) = document();
    let (a, b) = (digest("A"), digest("B"));
    assert!(w.disconnect("again"));
    assert!(d.advance(&w, &a, &c, None, 14).is_err());
    w.connect("new", &user("A"), "", 15).unwrap();
    w.apply(&a, &Action::Documents(DocumentPage::default()), 16)
        .unwrap();
    assert_eq!(w.view(&a)["interrupted"], d.room);
    assert_eq!(w.view(&b)["interrupted"], Value::Null);
    assert_eq!(w.view(&a)["rooms"], json!([]));
    let head = d.advance(&w, &a, &c, None, 17).unwrap();
    assert!(d.advance(&w, &a, &c, Some(&head), 18).is_err());
    assert!(d.advance(&w, &b, &c, None, 18).is_err());
    assert!(d.advance(&w, &a, &c, None, d.expires).is_err());
    let mut revoked = w.clone();
    revoked
        .apply(
            &a,
            &Action::Revoke {
                id: b.clone(),
                version: None,
            },
            19,
        )
        .unwrap();
    assert!(d.advance(&revoked, &a, &c, None, 19).is_err());
    w.apply(
        &a,
        &Action::Leave {
            room: d.room.clone(),
        },
        19,
    )
    .unwrap();
    assert!(d.advance(&w, &a, &c, None, 20).is_err());
    assert_eq!(w.view(&a)["interrupted"], Value::Null);
}

#[test]
fn retry_hints_are_correlated_and_exclude_the_sealed_payload() {
    let (_, d, c) = document();
    let id = c.id.clone();
    let room = d.room.clone();
    let request = digest("request");
    assert_eq!(
        Action::Phrase(c).retry_hint().unwrap(),
        json!({"type":"retry","room":room,"id":id,"base":0})
    );
    let page = DocumentPage {
        request: Some(request.clone()),
        ..Default::default()
    };
    assert_eq!(
        Action::Documents(page).retry_hint(),
        Some(json!({"type":"retry","request":request}))
    );
    assert!(Action::Documents(DocumentPage::default())
        .retry_hint()
        .is_none());
    assert!(Action::Record {
        room,
        readers: Vec::new()
    }
    .retry_hint()
    .is_none());
    assert!(Action::Invite { digest: request }.retry_hint().is_none());
}

#[test]
fn scoped_pages_are_bound_to_one_room_and_request() {
    let (mut w, d, c) = document();
    let a = digest("A");
    let request = digest("request");
    assert_eq!(w.view(&a)["scopedSync"], 1);
    assert_eq!(w.view(&a)["subscribed"], true);
    let page = DocumentPage {
        room: Some(d.room.clone()),
        after: Some(c.cursor()),
        request: Some(request.clone()),
    };
    assert!(page.valid());
    assert_eq!(page.frame(&[], None)["request"], request);
    assert_eq!(
        DocumentPage::default().frame(&[], None),
        json!({"type":"documents","phrases":[],"next":null})
    );
    for invalid in [
        DocumentPage {
            room: Some(digest("other")),
            ..page.clone()
        },
        DocumentPage {
            request: Some(String::new()),
            ..page.clone()
        },
        DocumentPage {
            room: Some("abc".into()),
            ..page.clone()
        },
    ] {
        assert!(w.apply(&a, &Action::Documents(invalid), 20).is_err());
    }
    assert!(parse(r#"{"action":"documents","room":"example","partition":"bogus"}"#).is_err());
}

#[test]
fn a_retry_acknowledges_only_the_identical_committed_projection() {
    let (w, d, mut c) = document();
    let a = digest("A");
    let head = d.advance(&w, &a, &c, None, 22).unwrap();
    let row = &d.projections(&a, &c, &head)[&a];
    assert!(c.replay(&a, row));
    assert!(!c.replay(&digest("B"), row));
    c.deleted = true;
    assert!(!c.replay(&a, row));
    c.deleted = false;
    c.boxes.insert(a.clone(), "other".into());
    assert!(!c.replay(&a, row));
}

#[test]
fn variable_size_pages_obey_frame_limit_and_resume_after_the_last_sent_item() {
    let (w, d, c) = document();
    let a = digest("A");
    let h = d.advance(&w, &a, &c, None, 22).unwrap();
    let mut row = d.projections(&a, &c, &h)[&a].clone();
    row.sealed = "x".repeat(4096);
    row.readers = (0..8).map(|i| digest(&i.to_string())).collect();
    let query = DocumentPage {
        request: Some(digest("id")),
        ..Default::default()
    };
    let rows: Vec<_> = (0..query.limit())
        .map(|i| Phrase {
            order: i as u64 + 10,
            ..row.clone()
        })
        .collect();
    let end = rows.last().unwrap().cursor();
    for next in [None, Some(end.as_str())] {
        let page = query.frame(&rows, next);
        let sent = page["phrases"].as_array().unwrap().len();
        assert!((1..rows.len()).contains(&sent));
        assert!(page.to_string().len() < 32 * 1024);
        assert_eq!(page["next"], rows[sent - 1].cursor());
    }
    assert_eq!(DocumentPage::default().limit(), 5);
}
