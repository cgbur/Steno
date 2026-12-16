//! Stateless one-to-one routing for a future WebSocket gateway adapter.
//!
//! The server receives a trusted connection ID separately from the text frame.
//! It never accepts a client-provided sender or concrete connection target.
//! The relay cannot tell whether bytes are actually encrypted. Endpoints must
//! authenticate the peer, room and membership epoch before accepting content.

use crate::telemetry::{Outcome, METRICS};
use data_encoding::BASE64;
use serde::{Deserialize, Serialize};

/// Leave headroom below 32 KiB even after base64 and JSON expansion.
pub const MAX_FRAME: usize = 32 * 1024 - 1;
pub const MAX_CIPHERTEXT: usize = 23 * 1024;

/// Deliberately content-free. Never log parser errors, frames or connection IDs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    Invalid,
    Oversize,
    Denied,
    Throttled,
    Unavailable,
}

#[derive(Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
enum Action {
    Send,
    Deliver,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Frame<'a> {
    v: u8,
    action: Action,
    room: &'a str,
    epoch: u64,
    // Recipient on send, server-verified sender on delivery.
    peer: &'a str,
    ciphertext: &'a str,
}

fn valid_id(id: &str) -> bool {
    (1..=64).contains(&id.len())
        && id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
}

impl<'a> Frame<'a> {
    fn valid_header(&self) -> bool {
        self.v == 1 && self.epoch > 0 && valid_id(self.room) && valid_id(self.peer)
    }

    fn serialize(&self) -> Result<String, Error> {
        if !self.valid_header() {
            return Err(Error::Invalid);
        }
        let json = serde_json::to_string(self).map_err(|_| Error::Invalid)?;
        if json.len() > MAX_FRAME {
            return Err(Error::Oversize);
        }
        Ok(json)
    }

    fn parse(body: &'a str, action: Action) -> Result<(Self, Vec<u8>), Error> {
        if body.len() > MAX_FRAME {
            return Err(Error::Oversize);
        }
        let frame: Self = serde_json::from_str(body).map_err(|_| Error::Invalid)?;
        if !frame.valid_header() || frame.action != action {
            return Err(Error::Invalid);
        }
        let bytes = BASE64
            .decode(frame.ciphertext.as_bytes())
            .map_err(|_| Error::Invalid)?;
        if bytes.len() > MAX_CIPHERTEXT {
            return Err(Error::Oversize);
        }
        // Some decoders accept multiple padded base64 blocks as one string.
        if bytes.is_empty() || BASE64.encode(&bytes) != frame.ciphertext {
            return Err(Error::Invalid);
        }
        Ok((frame, bytes))
    }
}

/// Encode a single opaque peer packet as one gateway text frame.
pub fn encode(room: &str, epoch: u64, recipient: &str, ciphertext: &[u8]) -> Result<String, Error> {
    if ciphertext.is_empty() {
        return Err(Error::Invalid);
    }
    if ciphertext.len() > MAX_CIPHERTEXT {
        return Err(Error::Oversize);
    }
    Frame {
        v: 1,
        action: Action::Send,
        room,
        epoch,
        peer: recipient,
        ciphertext: &BASE64.encode(ciphertext),
    }
    .serialize()
}

/// Extract the transport bytes for an expected peer. The caller must still
/// verify them with the end-to-end protocol before use.
pub fn decode(body: &str, room: &str, epoch: u64, sender: &str) -> Result<Vec<u8>, Error> {
    let (frame, bytes) = Frame::parse(body, Action::Deliver)?;
    if (frame.room, frame.epoch, frame.peer) != (room, epoch, sender) {
        return Err(Error::Denied);
    }
    Ok(bytes)
}

pub struct Principal {
    pub device: String,
    pub generation: u64,
    pub expires_at: u64,
}

/// Resolve a registered, authenticated socket and enforce account quotas on
/// every send. Time and connection ID must come from trusted gateway context.
pub trait Authorizer {
    fn authorize(&self, connection: &str, frame_bytes: usize, now: u64)
        -> Result<Principal, Error>;
}

pub struct Member {
    pub device: String,
    pub approved: bool,
    pub joined: bool,
    pub connection: String,
    pub generation: u64,
    pub expires_at: u64,
}

pub struct Pair {
    pub room: String,
    pub epoch: u64,
    pub members: [Member; 2],
}

/// Read the current pair, device approvals and latest connection leases in
/// one consistent snapshot. Missing or revoked rooms must fail closed.
pub trait RouteStore {
    fn current_pair(&self, room: &str) -> Result<Pair, Error>;
}

/// Use immediately for a callback. A route decision is not a delivery receipt.
pub struct Delivery {
    pub connection: String,
    pub body: String,
}

pub fn route(
    auth: &impl Authorizer,
    store: &impl RouteStore,
    connection: &str,
    now: u64,
    body: &str,
) -> Result<Delivery, Error> {
    let mut operation = METRICS.begin(Outcome::RouteUnavailable);
    operation.inbound = body.len() as u64;
    let result = resolve(auth, store, connection, now, body);
    if let Ok(delivery) = &result {
        operation.approved = delivery.body.len() as u64;
    }
    operation.outcome = match &result {
        Ok(_) => Outcome::RouteAllowed,
        Err(Error::Invalid | Error::Oversize) => Outcome::RouteInvalid,
        Err(Error::Denied) => Outcome::RouteDenied,
        Err(Error::Throttled) => Outcome::RouteThrottled,
        Err(Error::Unavailable) => Outcome::RouteUnavailable,
    };
    result
}

fn resolve(
    auth: &impl Authorizer,
    store: &impl RouteStore,
    connection: &str,
    now: u64,
    body: &str,
) -> Result<Delivery, Error> {
    if body.len() > MAX_FRAME {
        return Err(Error::Oversize);
    }
    let principal = auth.authorize(connection, body.len(), now)?;
    if principal.expires_at <= now || principal.generation == 0 || !valid_id(&principal.device) {
        return Err(Error::Denied);
    }
    let (frame, _) = Frame::parse(body, Action::Send)?;
    let pair = store.current_pair(frame.room)?;
    if pair.room != frame.room
        || pair.epoch != frame.epoch
        || frame.peer == principal.device
        || pair.members.iter().any(|m| {
            !m.approved
                || !m.joined
                || m.expires_at <= now
                || m.connection.is_empty()
                || m.generation == 0
        })
    {
        return Err(Error::Denied);
    }
    let [a, b] = pair.members;
    let (sender, recipient) = if a.device == principal.device {
        (a, b)
    } else {
        (b, a)
    };
    if sender.device != principal.device
        || sender.connection != connection
        || sender.generation != principal.generation
        || recipient.device != frame.peer
        || recipient.connection == connection
    {
        return Err(Error::Denied);
    }
    let body = Frame {
        action: Action::Deliver,
        peer: &sender.device,
        ..frame
    }
    .serialize()?;
    Ok(Delivery {
        connection: recipient.connection,
        body,
    })
}
