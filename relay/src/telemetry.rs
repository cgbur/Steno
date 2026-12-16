//! Process totals only. No request strings, peer identifiers or raw errors.
use serde::Serialize;
use std::{
    sync::{LazyLock, Mutex},
    time::{Instant, SystemTime, UNIX_EPOCH},
};

#[derive(Default, Serialize)]
struct Counts {
    active: u64,
    peak_active: u64,
    probes_ok: u64,
    probes_rejected: u64,
    probe_failures: u64,
    accept_failures: u64,
    pairs_closed: u64,
    pairs_interrupted: u64,
    pair_failures: u64,
    mail_queued: u64,
    mail_fetched: u64,
    mail_cleared: u64,
    mail_expired: u64,
    mail_rejected: u64,
    mail_failures: u64,
    route_allowed: u64,
    route_bytes_in: u64,
    route_bytes_approved: u64,
    route_denied: u64,
    route_invalid: u64,
    route_throttled: u64,
    route_unavailable: u64,
    frames_forwarded: u64,
    bytes_forwarded: u64,
    // Non-cumulative buckets for completed operations, including failures.
    duration_le_10ms: u64,
    duration_le_100ms: u64,
    duration_le_1s: u64,
    duration_over_1s: u64,
}

#[derive(Default)]
pub struct Telemetry(Mutex<Counts>);

pub static METRICS: LazyLock<Telemetry> = LazyLock::new(Telemetry::default);

pub(crate) enum Outcome {
    ProbeOk,
    ProbeRejected,
    ProbeFailure,
    PairClosed,
    PairInterrupted,
    RouteAllowed,
    RouteDenied,
    RouteInvalid,
    RouteThrottled,
    RouteUnavailable,
    PairFailure,
}

pub(crate) struct Operation<'a> {
    metrics: &'a Telemetry,
    start: Instant,
    pub outcome: Outcome,
    pub frames: u64,
    pub bytes: u64,
    pub inbound: u64,
    pub approved: u64,
}

impl Telemetry {
    fn counts(&self) -> std::sync::MutexGuard<'_, Counts> {
        self.0.lock().unwrap_or_else(|poison| poison.into_inner())
    }

    pub(crate) fn mail_queued(&self, n: usize) {
        self.counts().mail_queued += n as u64;
    }
    pub(crate) fn mail_fetched(&self, n: usize) {
        self.counts().mail_fetched += n as u64;
    }
    pub(crate) fn mail_cleared(&self, n: usize) {
        self.counts().mail_cleared += n as u64;
    }
    pub(crate) fn mail_expired(&self, n: usize) {
        self.counts().mail_expired += n as u64;
    }
    pub(crate) fn mail_error(&self, error: &crate::mailbox::Error) {
        match error {
            crate::mailbox::Error::Unavailable => self.counts().mail_failures += 1,
            _ => self.counts().mail_rejected += 1,
        }
    }

    pub fn accept_failed(&self) {
        self.counts().accept_failures += 1;
    }

    pub(crate) fn begin(&self, failure: Outcome) -> Operation<'_> {
        let mut c = self.counts();
        c.active += 1;
        c.peak_active = c.peak_active.max(c.active);
        Operation {
            metrics: self,
            start: Instant::now(),
            outcome: failure,
            frames: 0,
            bytes: 0,
            inbound: 0,
            approved: 0,
        }
    }

    pub fn snapshot(&self) -> serde_json::Value {
        serde_json::json!({
            "event": "relay.totals",
            "schema": 1,
            "unix_s": SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs(),
            "counts": &*self.counts(),
        })
    }
}

impl Drop for Operation<'_> {
    fn drop(&mut self) {
        let mut c = self.metrics.counts();
        c.active -= 1;
        match self.outcome {
            Outcome::ProbeOk => c.probes_ok += 1,
            Outcome::ProbeRejected => c.probes_rejected += 1,
            Outcome::ProbeFailure => c.probe_failures += 1,
            Outcome::PairClosed => c.pairs_closed += 1,
            Outcome::PairInterrupted => c.pairs_interrupted += 1,
            Outcome::RouteAllowed => c.route_allowed += 1,
            Outcome::RouteDenied => c.route_denied += 1,
            Outcome::RouteInvalid => c.route_invalid += 1,
            Outcome::RouteThrottled => c.route_throttled += 1,
            Outcome::RouteUnavailable => c.route_unavailable += 1,
            Outcome::PairFailure => c.pair_failures += 1,
        }
        c.route_bytes_in += self.inbound;
        c.route_bytes_approved += self.approved;
        c.frames_forwarded += self.frames;
        c.bytes_forwarded += self.bytes;
        let elapsed = self.start.elapsed();
        match elapsed.as_micros() {
            0..=10_000 => c.duration_le_10ms += 1,
            10_001..=100_000 => c.duration_le_100ms += 1,
            100_001..=1_000_000 => c.duration_le_1s += 1,
            _ => c.duration_over_1s += 1,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn concurrent_operations_and_early_returns() {
        let metrics = Telemetry::default();
        let held = metrics.begin(Outcome::PairFailure);
        std::thread::scope(|scope| {
            for _ in 0..8 {
                scope.spawn(|| {
                    for _ in 0..100 {
                        let _operation = metrics.begin(Outcome::ProbeFailure);
                    }
                });
            }
        });
        assert_eq!(metrics.snapshot()["counts"]["active"], 1);
        drop(held);
        let counts = &metrics.snapshot()["counts"];
        assert_eq!(counts["active"], 0);
        assert_eq!(counts["probe_failures"], 800);
        assert_eq!(counts["pair_failures"], 1);
        let measured: u64 = counts
            .as_object()
            .unwrap()
            .iter()
            .filter(|(key, _)| key.starts_with("duration_"))
            .map(|(_, n)| n.as_u64().unwrap())
            .sum();
        assert_eq!(measured, 801);
    }
}
