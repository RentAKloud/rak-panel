use std::{
    collections::HashMap,
    io::Read,
    sync::Mutex,
    time::{Duration, Instant},
};

/// 256 random bits as hex.
pub fn token() -> String {
    let mut buf = [0u8; 32];
    std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut buf)).expect("/dev/urandom");
    buf.iter().map(|b| format!("{b:02x}")).collect()
}

/// Comparison that doesn't stop at the first difference.
pub fn same(a: &str, b: &str) -> bool {
    a.len() == b.len() && a.bytes().zip(b.bytes()).fold(0, |acc, (x, y)| acc | (x ^ y)) == 0
}

#[derive(Clone)]
pub struct Session {
    pub user: String,
    pub admin: bool,
    created: Instant,
    seen: Instant,
}

pub struct Store {
    idle: Duration,
    max: Duration,
    sessions: Mutex<HashMap<String, Session>>,
    /// One-time sign-in tokens (user, issued).
    tickets: Mutex<HashMap<String, (String, Instant)>>,
}

const TICKET_TTL: Duration = Duration::from_secs(60);

impl Store {
    pub fn new(idle: Duration, max: Duration) -> Self {
        Self { idle, max, sessions: Mutex::default(), tickets: Mutex::default() }
    }

    pub fn create(&self, user: &str, admin: bool) -> String {
        let id = token();
        let now = Instant::now();
        self.sessions.lock().unwrap().insert(id.clone(), Session { user: user.into(), admin, created: now, seen: now });
        id
    }

    pub fn get(&self, id: &str) -> Option<Session> {
        let mut map = self.sessions.lock().unwrap();
        let now = Instant::now();
        match map.get_mut(id) {
            Some(s) if now - s.seen < self.idle && now - s.created < self.max => {
                s.seen = now;
                Some(s.clone())
            }
            Some(_) => {
                map.remove(id);
                None
            }
            None => None,
        }
    }

    pub fn remove(&self, id: &str) {
        self.sessions.lock().unwrap().remove(id);
    }

    /// Ends every session of a user (deleted account, changed password).
    pub fn remove_user(&self, user: &str, except: Option<&str>) {
        self.sessions.lock().unwrap().retain(|id, s| s.user != user || Some(id.as_str()) == except);
    }

    pub fn ticket(&self, user: &str) -> String {
        let id = token();
        self.tickets.lock().unwrap().insert(id.clone(), (user.into(), Instant::now()));
        id
    }

    pub fn redeem(&self, id: &str) -> Option<String> {
        let (user, at) = self.tickets.lock().unwrap().remove(id)?;
        (at.elapsed() < TICKET_TTL).then_some(user)
    }

    pub fn sweep(&self) {
        let now = Instant::now();
        self.sessions.lock().unwrap().retain(|_, s| now - s.seen < self.idle && now - s.created < self.max);
        self.tickets.lock().unwrap().retain(|_, (_, at)| at.elapsed() < TICKET_TTL);
    }
}

/// Counts failed sign-ins per key (address, user name).
pub struct Limiter {
    window: Duration,
    max: u32,
    hits: Mutex<HashMap<String, (u32, Instant)>>,
}

impl Limiter {
    pub fn new(window: Duration, max: u32) -> Self {
        Self { window, max, hits: Mutex::default() }
    }

    pub fn blocked(&self, key: &str) -> bool {
        matches!(self.hits.lock().unwrap().get(key), Some((n, at)) if *n >= self.max && at.elapsed() < self.window)
    }

    pub fn fail(&self, key: &str) {
        let mut map = self.hits.lock().unwrap();
        let e = map.entry(key.into()).or_insert((0, Instant::now()));
        if e.1.elapsed() >= self.window {
            *e = (0, Instant::now());
        }
        e.0 += 1;
    }

    pub fn clear(&self, key: &str) {
        self.hits.lock().unwrap().remove(key);
    }

    pub fn sweep(&self) {
        self.hits.lock().unwrap().retain(|_, (_, at)| at.elapsed() < self.window);
    }
}
