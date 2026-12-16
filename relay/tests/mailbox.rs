use steno_relay::{gateway::MAX_CIPHERTEXT, mailbox::*};
const T: ThreadId = [4; 16];
const A: DeviceId = [1; 32];
const B: DeviceId = [2; 32];
const C: DeviceId = [3; 32];
fn v(revision: i64) -> Version {
    Version {
        thread: T,
        author: A,
        number: 1,
        revision,
        expires: 100 + RETENTION,
    }
}
fn mail() -> [Envelope; 2] {
    [B, C].map(|recipient| Envelope {
        recipient,
        ciphertext: vec![42; 50],
    })
}

#[test]
fn durable_fanout_exact_ack_and_expiry() -> Result<(), Error> {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("service");
    let mut service = Mailbox::open(&path)?;
    service.create(T, &[(A, true), (B, true), (C, false)])?;
    service.put(A, v(1), &mail(), 100)?;
    service.ack(B, &[v(1)])?;
    drop(service);
    let mut service = Mailbox::open(&path)?;
    service.put(A, v(1), &mail(), 103)?;
    assert!(service.fetch(B, T, 103)?.is_empty());
    assert_eq!(service.fetch(C, T, 103)?.len(), 1);
    assert_eq!(
        service.put(
            A,
            Version {
                expires: 200,
                ..v(2)
            },
            &mail(),
            104
        ),
        Err(Error::Invalid)
    );
    service.put(A, v(2), &mail(), 104)?;
    service.ack(C, &[v(1)])?;
    service.put(A, v(1), &mail(), 104)?;
    assert_eq!(service.fetch(C, T, 105)?[0].version.revision, 2);
    assert_eq!(service.fetch(B, T, 105)?[0].version.revision, 2);
    assert_eq!(service.fetch(C, T, v(1).expires - 1)?.len(), 1);
    assert!(service.fetch(C, T, v(1).expires)?.is_empty());
    assert_eq!(service.expire(v(1).expires)?, 2);
    assert_eq!(
        service.put(A, v(1), &mail(), v(1).expires),
        Err(Error::Invalid)
    );
    Ok(())
}

#[test]
fn closed_audience_no_partial_deposits() -> Result<(), Error> {
    let mut service = Mailbox::open(":memory:".as_ref())?;
    service.create(T, &[(A, true), (B, true), (C, false)])?;
    assert_eq!(
        service.create(T, &[(A, true), (B, true)]),
        Err(Error::Denied)
    );
    assert_eq!(service.put(C, v(1), &mail(), 100), Err(Error::Denied));
    assert_eq!(
        service.put(
            C,
            Version { author: C, ..v(1) },
            &[A, B].map(|recipient| Envelope {
                recipient,
                ciphertext: vec![1]
            }),
            100
        ),
        Err(Error::Denied)
    );
    assert_eq!(service.put(A, v(1), &mail()[..1], 100), Err(Error::Denied));
    let mut bad = mail();
    bad[1].recipient = B;
    assert_eq!(service.put(A, v(1), &bad, 100), Err(Error::Denied));
    bad[1].recipient = [8; 32];
    assert_eq!(service.put(A, v(1), &bad, 100), Err(Error::Denied));
    let mut large = mail();
    large[1].ciphertext = vec![0; MAX_CIPHERTEXT + 1];
    assert_eq!(service.put(A, v(1), &large, 100), Err(Error::Invalid));
    assert_eq!(service.put(A, v(1), &mail(), 99), Err(Error::Invalid));
    assert!(service.fetch(B, T, 100)?.is_empty());
    assert!(matches!(service.fetch([9; 32], T, 100), Err(Error::Denied)));
    service.put(A, v(1), &mail(), 100)?;
    service.revoke(T, C)?;
    assert!(matches!(service.fetch(C, T, 101), Err(Error::Denied)));
    assert_eq!(service.put(A, v(2), &mail(), 101), Err(Error::Denied));
    assert_eq!(service.fetch(B, T, 101)?[0].version.revision, 1);
    Ok(())
}

#[test]
fn sweep_on_service_start_and_aggregate_stats() -> Result<(), Error> {
    let mut service = Mailbox::open(":memory:".as_ref())?;
    service.create(T, &[(A, true), (B, true), (C, false)])?;
    service.put(A, v(1), &mail(), 100)?;
    assert!(service.session(B).exchange(Request::Fetch(T))?.is_empty());
    assert_eq!(service.expire(i64::MAX)?, 0);
    assert!(service
        .session([9; 32])
        .exchange(Request::Fetch(T))
        .is_err());
    let snapshot = steno_relay::telemetry::METRICS.snapshot();
    assert!(snapshot["counts"]["mail_expired"].as_u64().unwrap() >= 2);
    assert!(snapshot["counts"]["mail_rejected"].as_u64().unwrap() >= 1);
    assert!(snapshot["counts"]
        .as_object()
        .unwrap()
        .values()
        .all(|n| n.is_u64()));
    Ok(())
}
