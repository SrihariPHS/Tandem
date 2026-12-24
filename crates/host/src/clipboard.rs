//! The computer's clipboard. One thread keeps it open once used: on Linux,
//! copied text lives only as long as the program that offered it.

#[cfg(target_os = "android")]
mod platform {
    use anyhow::{Context, Result, bail};

    pub async fn set(text: String) -> Result<()> {
        crate::phone::phone().context("The phone’s clipboard is unavailable")?.copy(&text);
        Ok(())
    }

    pub async fn get() -> Result<String> {
        bail!("Android only lets the app you’re using read what was copied. Copy it to this phone instead.")
    }
}

#[cfg(not(target_os = "android"))]
mod platform {
    use anyhow::{Context, Result};
    use std::sync::{OnceLock, mpsc};
    use tokio::sync::oneshot;

    enum Command {
        Set(String, oneshot::Sender<Result<(), arboard::Error>>),
        Get(oneshot::Sender<Result<String, arboard::Error>>),
    }

    fn sender() -> &'static mpsc::Sender<Command> {
        static TX: OnceLock<mpsc::Sender<Command>> = OnceLock::new();
        TX.get_or_init(|| {
            let (tx, rx) = mpsc::channel();
            std::thread::Builder::new().name("tandem-clipboard".into()).spawn(move || serve(rx)).expect("starting the clipboard thread");
            tx
        })
    }

    fn serve(rx: mpsc::Receiver<Command>) {
        let mut open: Option<arboard::Clipboard> = None;
        while let Ok(command) = rx.recv() {
            let clipboard = match open.take().map_or_else(arboard::Clipboard::new, Ok) {
                Ok(c) => open.insert(c),
                Err(e) => {
                    match command {
                        Command::Set(_, reply) => drop(reply.send(Err(e))),
                        Command::Get(reply) => drop(reply.send(Err(e))),
                    }
                    continue;
                }
            };
            match command {
                Command::Set(text, reply) => drop(reply.send(clipboard.set_text(text))),
                Command::Get(reply) => drop(reply.send(match clipboard.get_text() {
                    // Nothing copied, or a picture: nothing to share as text.
                    Err(arboard::Error::ContentNotAvailable) => Ok(String::new()),
                    other => other,
                })),
            }
        }
    }

    pub async fn set(text: String) -> Result<()> {
        let (tx, rx) = oneshot::channel();
        let _ = sender().send(Command::Set(text, tx));
        rx.await?.context("The computer’s clipboard is unavailable")
    }

    pub async fn get() -> Result<String> {
        let (tx, rx) = oneshot::channel();
        let _ = sender().send(Command::Get(tx));
        rx.await?.context("The computer’s clipboard is unavailable")
    }
}

pub use platform::{get, set};
