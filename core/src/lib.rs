//! One local author per session. IDs are scoped to the session.
use std::{collections::BTreeSet, time::Instant};
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Typed,
    Speech,
}
pub struct Event {
    pub id: u64,
    pub ms: u64,
    pub kind: Kind,
    pub text: String,
}
pub struct Session {
    start: Instant,
    end: Option<u64>,
    next: u64,
    events: Vec<Event>,
    removed: BTreeSet<u64>,
}
impl Default for Session {
    fn default() -> Self {
        Self {
            start: Instant::now(),
            end: None,
            next: 1,
            events: vec![],
            removed: BTreeSet::new(),
        }
    }
}
impl Session {
    pub fn elapsed(&self) -> u64 {
        self.end
            .unwrap_or_else(|| self.start.elapsed().as_millis() as u64)
    }
    pub fn end(&mut self) {
        self.end = Some(self.elapsed());
    }
    pub fn add(&mut self, text: &str, speech_ms: Option<u64>) -> Option<u64> {
        if self.end.is_some() || text.trim().is_empty() {
            return None;
        }
        let id = self.next;
        self.next += 1;
        let now = self.elapsed();
        let event = Event {
            id,
            ms: speech_ms.unwrap_or(now).min(now),
            kind: if speech_ms.is_some() {
                Kind::Speech
            } else {
                Kind::Typed
            },
            text: text.trim().into(),
        };
        self.apply(event);
        Some(id)
    }
    // Replay is internal until there is an authenticated source of events.
    fn apply(&mut self, event: Event) {
        if self.removed.contains(&event.id) || self.events.iter().any(|e| e.id == event.id) {
            return;
        }
        let index = self
            .events
            .partition_point(|e| (e.ms, e.id) < (event.ms, event.id));
        self.events.insert(index, event);
    }
    pub fn redact(&mut self, id: u64) {
        if id > 0 && id < self.next {
            self.removed.insert(id);
            self.events.retain(|e| e.id != id);
        }
    }
    pub fn search<'a>(&'a self, q: &str) -> impl Iterator<Item = &'a Event> {
        let q = q.trim().to_lowercase();
        self.events
            .iter()
            .filter(move |e| q.is_empty() || e.text.to_lowercase().contains(&q))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn late_speech_and_ties() {
        let mut s = Session::default();
        s.start -= std::time::Duration::from_secs(3);
        s.add("typed", None);
        s.add("first", Some(100));
        s.add("second", Some(100));
        assert_eq!(s.search("").map(|e| e.id).collect::<Vec<_>>(), [2, 3, 1]);
    }
    #[test]
    fn removal_beats_replay() {
        let mut s = Session::default();
        let id = s.add("Café", None).unwrap();
        assert_eq!(s.search("CAFÉ").count(), 1);
        s.redact(id);
        s.redact(id);
        s.apply(Event {
            id,
            ms: 0,
            kind: Kind::Typed,
            text: "Café".into(),
        });
        assert_eq!(s.search("").count(), 0);
    }
    #[test]
    fn ended_is_read_only() {
        let mut s = Session::default();
        assert!(s.add(" ", None).is_none());
        s.end();
        assert!(s.add("late", Some(0)).is_none());
        assert!(s.add("typed", None).is_none());
    }
}
