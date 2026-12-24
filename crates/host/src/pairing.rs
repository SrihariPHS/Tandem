//! Letting a new device in. Either the person at the computer says yes to a
//! request, or the new device shows it has seen a code on the computer's screen.

use crate::store::{Permissions, now, random_hex, same};
use parking_lot::Mutex;
use serde::Serialize;
use std::net::IpAddr;

const CODE_LIFE: u64 = 5 * 60;
const REQUEST_LIFE: u64 = 3 * 60;
const COOL_DOWN: u64 = 60;
const MAX_TRIES: u32 = 5;
const MAX_WAITING: usize = 5;

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Code {
    /// Six digits, for typing.
    pub digits: String,
    /// Unguessable, for the QR code.
    pub secret: String,
    pub expires: u64,
    pub permissions: Permissions,
    /// Link the new device with all your others.
    pub link: bool,
    #[serde(skip)]
    tries: u32,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    pub id: String,
    pub name: String,
    pub expires: u64,
    #[serde(skip)]
    ticket: String,
    #[serde(skip)]
    node: String,
    #[serde(skip)]
    addr: Option<IpAddr>,
    #[serde(skip)]
    outcome: Option<Outcome>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Outcome {
    Allowed { grant: String, token: String },
    Denied,
}

/// The request expired, was answered already, or never existed.
#[derive(Debug, PartialEq)]
pub struct Gone;

#[derive(Debug, PartialEq)]
pub enum Refusal {
    Busy,
    CoolDown,
}

#[derive(Default)]
struct State {
    code: Option<Code>,
    requests: Vec<Request>,
    denied: Vec<(String, u64)>,
}

#[derive(Default)]
pub struct Pairing(Mutex<State>);

impl Pairing {
    pub fn new_code(&self, permissions: Permissions, link: bool) -> Code {
        let n = u32::from_str_radix(&random_hex(4), 16).expect("hex") % 1_000_000;
        let code = Code { digits: format!("{n:06}"), secret: random_hex(16), expires: now() + CODE_LIFE, permissions, link, tries: 0 };
        self.0.lock().code = Some(code.clone());
        code
    }

    pub fn code(&self) -> Option<Code> {
        self.0.lock().code.clone().filter(|c| c.expires > now())
    }

    pub fn cancel_code(&self) {
        self.0.lock().code = None;
    }

    pub fn clear(&self) {
        *self.0.lock() = State::default();
    }

    /// Uses up the code when it matches. Too many wrong tries use it up as well.
    pub fn redeem(&self, attempt: &str) -> Option<(Permissions, bool)> {
        let mut state = self.0.lock();
        let code = state.code.as_mut().filter(|c| c.expires > now())?;
        let attempt: String = attempt.chars().filter(|c| c.is_ascii_alphanumeric()).collect();
        if same(&attempt, &code.digits) || same(&attempt, &code.secret) {
            return state.code.take().map(|c| (c.permissions, c.link));
        }
        code.tries += 1;
        if code.tries >= MAX_TRIES {
            state.code = None;
        }
        None
    }

    /// Asks the person at the computer. Asking again replaces the old question.
    pub fn ask(&self, name: &str, node: &str, addr: Option<IpAddr>) -> Result<String, Refusal> {
        let mut state = self.0.lock();
        let t = now();
        state.requests.retain(|r| r.expires > t && r.node != node);
        state.denied.retain(|(_, until)| *until > t);
        if state.denied.iter().any(|(n, _)| n == node) {
            return Err(Refusal::CoolDown);
        }
        if state.requests.len() >= MAX_WAITING {
            return Err(Refusal::Busy);
        }
        let ticket = random_hex(32);
        state.requests.push(Request {
            id: random_hex(8),
            name: name.into(),
            expires: t + REQUEST_LIFE,
            ticket: ticket.clone(),
            node: node.into(),
            addr,
            outcome: None,
        });
        Ok(ticket)
    }

    pub fn waiting(&self) -> Vec<Request> {
        self.0.lock().requests.iter().filter(|r| r.outcome.is_none() && r.expires > now()).cloned().collect()
    }

    /// The node behind a request that is still open.
    pub fn node(&self, id: &str) -> Option<(String, String, Option<IpAddr>)> {
        self.waiting().into_iter().find(|r| r.id == id).map(|r| (r.name, r.node, r.addr))
    }

    pub fn answer(&self, id: &str, outcome: Outcome) {
        let mut state = self.0.lock();
        let Some(r) = state.requests.iter_mut().find(|r| r.id == id) else { return };
        r.outcome = Some(outcome.clone());
        let node = r.node.clone();
        if outcome == Outcome::Denied {
            state.denied.push((node, now() + COOL_DOWN));
        }
    }

    /// `Ok(None)` while undecided, [`Gone`] once the ticket means nothing. An
    /// answer is handed over once, and only to the node that asked.
    pub fn collect(&self, ticket: &str, node: &str) -> Result<Option<Outcome>, Gone> {
        let mut state = self.0.lock();
        let i = state
            .requests
            .iter()
            .position(|r| same(&r.ticket, ticket) && r.node == node && r.expires > now())
            .ok_or(Gone)?;
        if state.requests[i].outcome.is_none() {
            return Ok(None);
        }
        Ok(state.requests.remove(i).outcome)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_code_works_once() {
        let p = Pairing::default();
        let code = p.new_code(Permissions::default(), false);
        assert!(p.redeem(&code.digits).is_some());
        assert!(p.redeem(&code.digits).is_none());
        let code = p.new_code(Permissions::default(), false);
        assert!(p.redeem(&code.secret).is_some());
    }

    #[test]
    fn guessing_burns_the_code() {
        let p = Pairing::default();
        let code = p.new_code(Permissions::default(), false);
        for _ in 0..MAX_TRIES {
            assert!(p.redeem("not-it").is_none());
        }
        assert!(p.redeem(&code.digits).is_none());
        assert!(p.redeem("").is_none());
    }

    #[test]
    fn an_answer_reaches_only_the_device_that_asked_and_only_once() {
        let p = Pairing::default();
        let ticket = p.ask("Phone", "node-a", None).unwrap();
        assert_eq!(p.collect(&ticket, "node-a"), Ok(None));
        let id = p.waiting()[0].id.clone();
        let yes = Outcome::Allowed { grant: "g".into(), token: "t".into() };
        p.answer(&id, yes.clone());
        assert_eq!(p.collect(&ticket, "node-b"), Err(Gone));
        assert_eq!(p.collect(&ticket, "node-a"), Ok(Some(yes)));
        assert_eq!(p.collect(&ticket, "node-a"), Err(Gone));
    }

    #[test]
    fn a_denied_device_cannot_nag() {
        let p = Pairing::default();
        p.ask("Phone", "node-a", None).unwrap();
        p.answer(&p.waiting()[0].id.clone(), Outcome::Denied);
        assert_eq!(p.ask("Phone", "node-a", None), Err(Refusal::CoolDown));
        assert!(p.ask("Laptop", "node-b", None).is_ok());
    }
}
