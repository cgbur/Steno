//! One local author per session. IDs are scoped to the session.
use std::{
    collections::BTreeSet,
    time::{Instant, SystemTime, UNIX_EPOCH},
};
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Typed,
    Speech,
}
pub struct Event {
    pub id: u64,
    pub ms: u64,
    pub unix_ms: u64,
    pub pending: bool,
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
        if text.trim().is_empty() {
            return None;
        }
        self.insert(text, speech_ms, false)
    }
    pub fn begin_phrase(&mut self, ms: u64) -> Option<u64> {
        self.insert("", Some(ms), true)
    }
    fn insert(&mut self, text: &str, speech_ms: Option<u64>, pending: bool) -> Option<u64> {
        if self.end.is_some() {
            return None;
        }
        let id = self.next;
        self.next += 1;
        let now = self.elapsed();
        let ms = speech_ms.unwrap_or(now).min(now);
        let wall = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default();
        let event = Event {
            id,
            ms,
            unix_ms: (wall.as_millis() as u64).saturating_sub(now - ms),
            pending,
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
    pub fn finish_phrase(&mut self, id: u64, text: &str) {
        if self.end.is_some() {
            return;
        }
        if let Some(event) = self.events.iter_mut().find(|e| e.id == id && e.pending) {
            if text.trim().is_empty() {
                self.events.retain(|e| e.id != id);
            } else {
                event.text = text.trim().into();
                event.pending = false;
            }
        }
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
            unix_ms: 0,
            pending: false,
            kind: Kind::Typed,
            text: "Café".into(),
        });
        assert_eq!(s.search("").count(), 0);
    }
    #[test]
    fn pending_speech_keeps_capture_time_and_position() {
        let mut s = Session::default();
        s.start -= std::time::Duration::from_secs(3);
        let id = s.begin_phrase(100).unwrap();
        let wall = s.events[0].unix_ms;
        s.add("typed", None);
        assert!(s.events[1].unix_ms >= wall + 2800);
        s.finish_phrase(id, "spoken");
        s.finish_phrase(id, "duplicate");
        assert_eq!(s.events[0].unix_ms, wall);
        assert_eq!(s.events[0].text, "spoken");
        let noise = s.begin_phrase(200).unwrap();
        s.finish_phrase(noise, "");
        assert_eq!(s.events.len(), 2);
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
