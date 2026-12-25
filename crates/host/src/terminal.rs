//! Shells that outlive the connection. Closing the phone, changing network or
//! switching device leaves them running; reattaching replays recent output.

use anyhow::{Result, bail};
use parking_lot::Mutex;
use portable_pty::{ChildKiller, CommandBuilder, MasterPty, PtySize, native_pty_system};
use serde::Serialize;
use std::{
    collections::VecDeque,
    io::{Read, Write},
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::sync::broadcast;

const HISTORY: usize = 256 * 1024;
const PER_GRANT: usize = 8;
const LAST_OUTPUT: Duration = Duration::from_millis(500);

#[derive(Clone, Debug)]
pub enum Output {
    Data(Arc<[u8]>),
    Exit,
}

#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct Info {
    pub id: u32,
    pub title: String,
}

pub struct Terminal {
    pub id: u32,
    grant: String,
    history: Mutex<VecDeque<u8>>,
    output: broadcast::Sender<Output>,
    writer: Mutex<Box<dyn Write + Send>>,
    master: Mutex<Box<dyn MasterPty + Send>>,
    killer: Mutex<Box<dyn ChildKiller + Send + Sync>>,
}

// Evict before appending so a full ring never doubles its allocation.
fn remember(history: &mut VecDeque<u8>, data: &[u8]) {
    let tail = &data[data.len().saturating_sub(HISTORY)..];
    let extra = (history.len() + tail.len()).saturating_sub(HISTORY);
    history.drain(..extra);
    history.extend(tail.iter().copied());
}

impl Terminal {
    /// History and live output from one instant, so nothing is lost or doubled.
    pub fn attach(&self) -> (Vec<u8>, broadcast::Receiver<Output>) {
        let history = self.history.lock();
        let (front, back) = history.as_slices();
        let mut replay = Vec::with_capacity(history.len());
        replay.extend_from_slice(front);
        replay.extend_from_slice(back);
        (replay, self.output.subscribe())
    }

    pub fn write(&self, data: &[u8]) -> std::io::Result<()> {
        let mut w = self.writer.lock();
        w.write_all(data)?;
        w.flush()
    }

    pub fn resize(&self, cols: u16, rows: u16) {
        let size = PtySize { cols: cols.clamp(2, 1000), rows: rows.clamp(2, 1000), pixel_width: 0, pixel_height: 0 };
        let _ = self.master.lock().resize(size);
    }

    pub fn kill(&self) {
        let _ = self.killer.lock().kill();
    }

    fn record(&self, data: &[u8]) {
        let mut history = self.history.lock();
        remember(&mut history, data);
        let _ = self.output.send(Output::Data(data.into()));
    }
}

#[derive(Default)]
pub struct Terminals {
    open: Mutex<Vec<Arc<Terminal>>>,
    next: AtomicU32,
}

fn shell() -> CommandBuilder {
    #[cfg(windows)]
    let mut cmd = CommandBuilder::new("powershell.exe");
    #[cfg(not(windows))]
    let mut cmd = {
        #[cfg(not(test))]
        let mut c = CommandBuilder::new_default_prog();
        // Tests must not touch the shell history of whoever runs them.
        #[cfg(test)]
        let mut c = CommandBuilder::new("/bin/sh");
        #[cfg(test)]
        c.env("HISTFILE", "/dev/null");
        c.env("TERM", "xterm-256color");
        c.env("COLORTERM", "truecolor");
        if std::env::var_os("LANG").is_none() {
            c.env("LANG", "en_US.UTF-8");
        }
        c
    };
    if let Some(home) = std::env::home_dir() {
        cmd.cwd(home);
    }
    cmd
}

impl Terminals {
    pub fn open(self: &Arc<Self>, grant: &str, cols: u16, rows: u16) -> Result<Arc<Terminal>> {
        if self.list(grant).len() >= PER_GRANT {
            bail!("Close a terminal first. {PER_GRANT} are already open.");
        }
        let size = PtySize { cols: cols.clamp(2, 1000), rows: rows.clamp(2, 1000), pixel_width: 0, pixel_height: 0 };
        let pair = native_pty_system().openpty(size)?;
        let mut child = pair.slave.spawn_command(shell())?;
        drop(pair.slave);
        let mut reader = pair.master.try_clone_reader()?;
        let terminal = Arc::new(Terminal {
            id: self.next.fetch_add(1, Ordering::Relaxed) + 1,
            grant: grant.into(),
            history: Mutex::default(),
            output: broadcast::channel(256).0,
            writer: Mutex::new(pair.master.take_writer()?),
            master: Mutex::new(pair.master),
            killer: Mutex::new(child.clone_killer()),
        });
        self.open.lock().push(terminal.clone());

        let term = terminal.clone();
        let reading = std::thread::Builder::new().name("tandem-pty".into()).spawn(move || {
            let mut buf = [0u8; 16 * 1024];
            while let Ok(n @ 1..) = reader.read(&mut buf) {
                term.record(&buf[..n]);
            }
        })?;
        let (all, term) = (self.clone(), terminal.clone());
        std::thread::Builder::new().name("tandem-pty-wait".into()).spawn(move || {
            let _ = child.wait();
            // Its last output may still be on the way. Not for ever: something it started can keep the terminal open,
            // and Windows never ends the output by itself.
            let end = Instant::now() + LAST_OUTPUT;
            while !reading.is_finished() && Instant::now() < end {
                std::thread::sleep(Duration::from_millis(5));
            }
            all.open.lock().retain(|t| t.id != term.id);
            let _ = term.output.send(Output::Exit);
        })?;
        Ok(terminal)
    }

    /// A terminal is only ever visible to the device that opened it.
    pub fn get(&self, grant: &str, id: u32) -> Option<Arc<Terminal>> {
        self.open.lock().iter().find(|t| t.id == id && t.grant == grant).cloned()
    }

    pub fn list(&self, grant: &str) -> Vec<Info> {
        self.open.lock().iter().filter(|t| t.grant == grant).map(|t| Info { id: t.id, title: format!("Terminal {}", t.id) }).collect()
    }

    pub fn kill_all(&self, grant: &str) {
        for t in self.open.lock().iter().filter(|t| t.grant == grant) {
            t.kill();
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    fn wait_for(t: &Terminal, needle: &str) -> bool {
        let end = Instant::now() + Duration::from_secs(10);
        while Instant::now() < end {
            if String::from_utf8_lossy(&t.attach().0).contains(needle) {
                return true;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        false
    }

    #[test]
    fn bounded_history_keeps_the_tail_without_growing() {
        let mut ring = VecDeque::from(vec![1; HISTORY]);
        let cap = ring.capacity();
        remember(&mut ring, &[2; 17]);
        assert_eq!(ring.capacity(), cap);
        assert_eq!(ring.len(), HISTORY);
        assert_eq!(ring[HISTORY - 18], 1);
        assert_eq!(ring[HISTORY - 17], 2);
        remember(&mut ring, &vec![3; HISTORY + 1]);
        assert_eq!(ring, vec![3; HISTORY]);
    }

    #[test]
    fn a_shell_keeps_running_and_replays_its_output() {
        let all = Arc::new(Terminals::default());
        let t = all.open("phone", 80, 24).unwrap();
        t.write(b"echo mark-$((40+2))\n").unwrap();
        assert!(wait_for(&t, "mark-42"), "{:?}", String::from_utf8_lossy(&t.attach().0));
        let again = all.get("phone", t.id).unwrap();
        assert!(String::from_utf8_lossy(&again.attach().0).contains("mark-42"));
        assert!(all.get("someone-else", t.id).is_none());
        t.kill();
    }

    #[test]
    fn revoking_ends_only_that_devices_shells() {
        let all = Arc::new(Terminals::default());
        all.open("a", 80, 24).unwrap();
        let b = all.open("b", 80, 24).unwrap();
        all.kill_all("a");
        let end = Instant::now() + Duration::from_secs(10);
        while !all.list("a").is_empty() && Instant::now() < end {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(all.list("a").is_empty());
        assert_eq!(all.list("b").len(), 1);
        b.kill();
    }

    #[tokio::test]
    async fn the_last_output_comes_before_the_end() {
        let all = Arc::new(Terminals::default());
        let t = all.open("phone", 80, 24).unwrap();
        t.write(b"echo ready-$((40+2))\n").unwrap();
        assert!(wait_for(&t, "ready-42"));
        let mut live = t.attach().1;
        {
            // A busy computer: the shell is gone before its last words have been passed on.
            let _busy = t.history.lock();
            t.write(b"echo last-$((40+2)); exit\n").unwrap();
            std::thread::sleep(Duration::from_millis(100));
        }
        let mut seen = String::new();
        while let Ok(Ok(Output::Data(d))) = tokio::time::timeout(Duration::from_secs(10), live.recv()).await {
            seen += &String::from_utf8_lossy(&d);
        }
        assert!(seen.contains("last-42"), "{seen:?}");
    }
}
