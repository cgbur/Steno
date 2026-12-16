//! Disposable paired preview. The Swift bridge carries only commands and the
//! two local views. This code cannot select a history path, microphone or host.
use anyhow::{ensure, Result};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    ffi::{c_char, CStr, CString},
    net::TcpListener,
    sync::{mpsc, Mutex},
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use steno_peer::{
    local::{comparison, LocalPair},
    Device,
};

const SCRIPT: [[&str; 4]; 2] = [
    [
        "Shall we take the ferry over on Saturday?",
        "I’ll meet you at the little café by the terminal.",
        "Let’s take the trail up to the lighthouse.",
        "I’ll bring the map and a picnic.",
    ],
    [
        "The first boat leaves at nine.",
        "Coffee at eight thirty, then?",
        "There’s a quiet beach on the way back.",
        "Perfect. I’ll bring the camera.",
    ],
];

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase", deny_unknown_fields)]
enum Action {
    Start,
    Approve {
        side: usize,
        code: String,
    },
    Advance {
        side: usize,
    },
    Edit {
        side: usize,
        number: i64,
        text: String,
    },
    Redact {
        side: usize,
        number: i64,
    },
    Disconnect,
    Reconnect,
    End,
}

struct Preview {
    expected: [steno_peer::PublicKey; 2],
    codes: [String; 2],
    accepted: [bool; 2],
    deadline: Instant,
    step: [usize; 2],
    started: i64,
    online: bool,
}

impl Preview {
    fn new(devices: &[Device; 2]) -> Self {
        Self {
            expected: devices.each_ref().map(Device::public),
            codes: [0, 1].map(|i| comparison(devices[i].public(), devices[1 - i].public(), i == 0)),
            accepted: [false; 2],
            deadline: Instant::now() + Duration::from_secs(300),
            step: [0; 2],
            started: 0,
            online: false,
        }
    }

    fn apply(&mut self, devices: [&Device; 2], action: Action) -> Result<()> {
        let now = i64::try_from(SystemTime::now().duration_since(UNIX_EPOCH)?.as_millis())?;
        if !self.accepted.iter().all(|v| *v) {
            match action {
                Action::Start if self.accepted == [false; 2] => return Ok(()),
                Action::Approve { side, code } => {
                    ensure!(side < 2 && !self.accepted[side] && Instant::now() < self.deadline);
                    ensure!(code == self.codes[side] && self.codes[0] == self.codes[1]);
                    ensure!(devices.each_ref().map(|d| d.public()) == self.expected);
                    self.accepted[side] = true;
                    if self.accepted == [true; 2] {
                        // The local fixture supplies the full peer key. A
                        // comparison string alone never replaces that pin.
                        for i in 0..2 {
                            let key = devices[1 - i].public();
                            ensure!(comparison(devices[i].public(), key, i == 0) == self.codes[i]);
                            devices[i].pair(key, self.expected[1 - i])?;
                        }
                        // The preview replays a short script, independent of click speed.
                        self.started = now - 60_000;
                        self.online = true;
                    }
                    return Ok(());
                }
                _ => anyhow::bail!("approval required"),
            }
        }
        match action {
            Action::Advance { side } if side < 2 && self.step[side] < SCRIPT[side].len() => {
                let cue = [2, 9, 15, 22, 29, 36, 45, 53][self.step[0] + self.step[1]];
                devices[side].post(
                    self.started + cue * 1000,
                    true,
                    SCRIPT[side][self.step[side]],
                )?;
                self.step[side] += 1;
            }
            Action::Edit { side, number, text } if side < 2 => {
                devices[side].revise(number, Some(text.trim()))?
            }
            Action::Redact { side, number } if side < 2 => devices[side].revise(number, None)?,
            Action::Disconnect if self.online => self.online = false,
            Action::Reconnect if !self.online => self.online = true,
            _ => anyhow::bail!("unexpected preview action"),
        }
        Ok(())
    }

    fn snapshot(&self, devices: [&Device; 2]) -> Result<Value> {
        let mut copies = Vec::new();
        for (i, d) in devices.iter().enumerate() {
            let rows = d
                .timeline()?
                .into_iter()
                .map(|(key, e)| {
                    let author = if key == d.public() { i } else { 1 - i };
                    json!({"author":author,"number":e.number,"text":e.text,"wall":e.wall_ms,
                    "revision":e.revision})
                })
                .collect::<Vec<_>>();
            copies.push(
                json!({"approved":self.accepted[i],"code":self.codes[i],"rows":rows,
                "pending":d.has_pending()?,"more":self.step[i]<SCRIPT[i].len()}),
            );
        }
        Ok(json!({"copies":copies,"online":self.online,"started":self.started}))
    }
}

type Reply = mpsc::Sender<Option<Value>>;
type Request = (Action, Reply);

fn next(rx: &mpsc::Receiver<Request>, state: &mut Preview, devices: [&Device; 2]) -> Option<Reply> {
    while let Ok((action, reply)) = rx.recv() {
        if state.apply(devices, action).is_ok() {
            return Some(reply);
        }
        let _ = reply.send(None);
    }
    None
}

// A single worker owns the disposable files and both ends of each WebSocket.
// The UI schedules requests on its own serial queue, never the main thread.
fn run(rx: mpsc::Receiver<Request>) -> Result<()> {
    let temp = tempfile::tempdir()?;
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let open = |label: &str| {
        Device::open(
            &temp.path().join(label),
            &*Device::new_key()?,
            listener.local_addr()?,
            true,
        )
    };
    let mut devices = [open("maya.db")?, open("leo.db")?];
    let mut state = Preview::new(&devices);
    while let Some(reply) = next(&rx, &mut state, devices.each_ref()) {
        if !state.online {
            let _ = reply.send(Some(state.snapshot(devices.each_ref())?));
            continue;
        }
        let Ok(mut pair) = LocalPair::connect(&listener, &mut devices) else {
            state.online = false;
            let _ = reply.send(Some(state.snapshot(devices.each_ref())?));
            continue;
        };
        let mut pending_reply = reply;
        loop {
            if pair.drain().is_err() {
                state.online = false
            }
            let _ = pending_reply.send(Some(state.snapshot(pair.devices())?));
            if !state.online {
                break;
            }
            let Some(reply) = next(&rx, &mut state, pair.devices()) else {
                return Ok(());
            };
            if !state.online {
                let _ = reply.send(Some(state.snapshot(pair.devices())?));
                break;
            }
            pending_reply = reply;
        }
    }
    Ok(())
}

struct Worker(mpsc::Sender<Request>, thread::JoinHandle<()>);
static WORKER: Mutex<Option<Worker>> = Mutex::new(None);

fn request(action: Action) -> Option<Value> {
    let mut slot = WORKER.lock().ok()?;
    if matches!(action, Action::Start | Action::End) {
        if let Some(Worker(sender, worker)) = slot.take() {
            drop(sender);
            let _ = worker.join();
        }
        if matches!(action, Action::End) {
            return Some(json!({}));
        }
        let (sender, rx) = mpsc::channel();
        let worker = thread::Builder::new()
            .name("steno-preview".into())
            .spawn(move || {
                let _ = run(rx);
            })
            .ok()?;
        *slot = Some(Worker(sender, worker));
    }
    let (reply, out) = mpsc::channel();
    slot.as_ref()?.0.send((action, reply)).ok()?;
    out.recv().ok()?
}

/// # Safety
/// Borrow a NUL-terminated UTF-8 JSON string. Release the reply with st_free.
#[no_mangle]
pub unsafe extern "C" fn st_pair_demo(input: *const c_char) -> *mut c_char {
    if input.is_null() {
        return std::ptr::null_mut();
    }
    let bytes = CStr::from_ptr(input).to_bytes();
    if bytes.len() > 8192 {
        return std::ptr::null_mut();
    }
    serde_json::from_slice(bytes)
        .ok()
        .and_then(request)
        .and_then(|value| CString::new(value.to_string()).ok())
        .map_or(std::ptr::null_mut(), CString::into_raw)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn approval_fails_for_expired_or_changed_identity() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let open = |name: &str| {
            Device::open(
                &dir.path().join(name),
                &*Device::new_key()?,
                "127.0.0.1:12345".parse()?,
                true,
            )
        };
        let mut devices = [open("left")?, open("right")?];
        let mut preview = Preview::new(&devices);
        let code = preview.codes[0].clone();
        preview.apply(
            devices.each_ref(),
            Action::Approve {
                side: 0,
                code: code.clone(),
            },
        )?;
        let mut expired = Preview::new(&devices);
        expired.deadline = Instant::now();
        assert!(expired
            .apply(
                devices.each_ref(),
                Action::Approve {
                    side: 0,
                    code: code.clone()
                }
            )
            .is_err());
        devices[1] = open("replacement")?;
        assert!(preview
            .apply(devices.each_ref(), Action::Approve { side: 1, code })
            .is_err());
        assert!(!preview.online);
        assert!(devices[0].post(1, true, "blocked").is_err());
        Ok(())
    }

    #[test]
    fn two_approvals_retry_and_terminal_redaction() {
        use Action::*;
        let initial = request(Start).unwrap();
        let code = initial["copies"][0]["code"].as_str().unwrap().to_owned();
        assert_eq!(initial["copies"][1]["code"], code);
        let approve = |side| Approve {
            side,
            code: code.clone(),
        };
        assert!(request(Approve {
            side: 0,
            code: "invalid".into()
        })
        .is_none());
        assert!(request(Advance { side: 1 }).is_none());
        assert_eq!(request(approve(0)).unwrap()["online"], false);
        assert!(request(approve(0)).is_none());
        assert!(request(Advance { side: 0 }).is_none());
        assert_eq!(request(approve(1)).unwrap()["online"], true);
        let first = request(Advance { side: 0 }).unwrap();
        assert_eq!(first["copies"][0]["rows"], first["copies"][1]["rows"]);
        assert!(request(Redact { side: 1, number: 1 }).is_none());
        assert!(request(Advance { side: 3 }).is_none());
        assert_eq!(request(Disconnect).unwrap()["online"], false);
        let edited = request(Edit {
            side: 0,
            number: 1,
            text: "Meet at ten.".into(),
        })
        .unwrap();
        assert_eq!(edited["copies"][0]["rows"][0]["text"], "Meet at ten.");
        assert_eq!(edited["copies"][1]["rows"][0]["text"], SCRIPT[0][0]);
        let offline = request(Advance { side: 1 }).unwrap();
        for copy in offline["copies"].as_array().unwrap() {
            assert_eq!(copy["pending"], true);
        }
        let synced = request(Reconnect).unwrap();
        assert_eq!(synced["copies"][0]["rows"], synced["copies"][1]["rows"]);
        assert_eq!(synced["copies"][1]["rows"][0]["text"], "Meet at ten.");
        request(Disconnect).unwrap();
        let removed = request(Redact { side: 0, number: 1 }).unwrap();
        assert_eq!(removed["copies"][1]["rows"][0]["text"], "Meet at ten.");
        assert!(request(Edit {
            side: 0,
            number: 1,
            text: "Restore".into()
        })
        .is_none());
        let final_view = request(Reconnect).unwrap();
        assert!(!final_view.to_string().contains("Meet at ten."));
        for copy in final_view["copies"].as_array().unwrap() {
            assert_eq!(copy["pending"], false);
            assert_eq!(copy["rows"][0]["text"], Value::Null);
            assert_eq!(copy["rows"][1]["author"], 1);
        }
        request(End).unwrap();
        assert!(request(Reconnect).is_none());
        assert_ne!(request(Start).unwrap()["copies"][0]["code"], code);
        assert!(request(approve(1)).is_none());
        request(End).unwrap();
    }
}
