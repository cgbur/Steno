//! Status listener vocabulary. The isolated peer experiment uses its own encrypted channel.
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Status {
    Probe,
    Ready,
}
impl Status {
    pub fn wire(self) -> &'static str {
        match self {
            Self::Probe => "steno/1/probe",
            Self::Ready => "steno/1/ready",
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        [Self::Probe, Self::Ready]
            .into_iter()
            .find(|v| v.wire() == s)
    }
}
#[test]
fn exact_only() {
    assert_eq!(Status::parse("steno/1/probe more"), None);
    for s in [Status::Ready, Status::Probe] {
        assert_eq!(Status::parse(s.wire()), Some(s));
    }
}
