//! `tandem`: the host without a window, for servers and for testing.

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::sync::Arc;
use tandem_host::{Host, data_dir, server, store::Permissions};

const HELP: &str = "\
tandem — reach this computer from your own devices, over Tailscale

  tandem run                 Share this computer until you press Ctrl+C
  tandem pair [--commands]   Show a code for a new device (while Tandem is running)
  tandem status              Show who is connected and who is allowed
  tandem allow ID            Say yes to a device that is asking
  tandem revoke ID           Remove a device and disconnect it now
  tandem stop                Disconnect everyone and refuse new connections
  tandem start               Accept connections again
";

fn port() -> u16 {
    std::env::var("TANDEM_PORT").ok().and_then(|p| p.parse().ok()).unwrap_or(server::PORT)
}

fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::try_from_env("TANDEM_LOG").unwrap_or_else(|_| "warn,tandem_host=info".into()))
        .with_writer(std::io::stderr)
        .init();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build()?;
    rt.block_on(async {
        match args.as_slice() {
            ["run"] => run().await,
            ["pair", rest @ ..] => pair(rest.contains(&"--commands")).await,
            ["status"] => status().await,
            ["allow", id] => act(json!({"do": "allow", "request": id, "permissions": Permissions::default()})).await,
            ["revoke", id] => act(json!({"do": "revoke", "device": id})).await,
            ["stop"] => act(json!({"do": "enable", "on": false})).await,
            ["start"] => act(json!({"do": "enable", "on": true})).await,
            _ => {
                print!("{HELP}");
                Ok(())
            }
        }
    })
}

async fn run() -> Result<()> {
    let host = Host::open(&data_dir())?;
    let announce: Arc<Host> = host.clone();
    tokio::spawn(async move {
        let mut changes = announce.changes();
        let mut before: Vec<String> = vec![];
        while changes.changed().await.is_ok() {
            let now: Vec<String> = announce.sessions().into_iter().map(|s| format!("{}{}", s.name, if s.viewing { " is viewing this screen" } else { " is connected" })).collect();
            if now != before {
                eprintln!("{}", if now.is_empty() { "Nobody is connected.".into() } else { now.join("\n") });
                before = now;
            }
            for r in announce.pairing.waiting() {
                eprintln!("{} wants to connect. To allow it: tandem allow {}", r.name, r.id);
            }
        }
    });
    eprintln!("Tandem is running. Press Ctrl+C to stop.");
    tokio::select! {
        r = server::serve(host, port()) => r.context("Tandem could not start. Is it already running?"),
        _ = tokio::signal::ctrl_c() => Ok(()),
    }
}

/// Talks to the running host over loopback, proving we are the same user.
async fn call(method: &str, path: &str, body: Option<Value>) -> Result<Value> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let raw = std::fs::read(data_dir().join("tandem.json")).context("Tandem has not been set up on this computer yet")?;
    let token = serde_json::from_slice::<Value>(&raw)?["adminToken"].as_str().context("settings are damaged")?.to_owned();
    let mut s = tokio::net::TcpStream::connect(("127.0.0.1", port())).await.context("Tandem is not running")?;
    let body = body.map(|b| b.to_string()).unwrap_or_default();
    let head = format!(
        "{method} /api/admin{path} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    s.write_all((head + &body).as_bytes()).await?;
    let mut reply = String::new();
    s.read_to_string(&mut reply).await?;
    let (_, body) = reply.split_once("\r\n\r\n").context("no answer")?;
    let v: Value = serde_json::from_str(body)?;
    if let Some(m) = v["message"].as_str() {
        bail!("{m}");
    }
    Ok(v)
}

async fn act(action: Value) -> Result<()> {
    call("POST", "/do", Some(action)).await?;
    println!("Done.");
    Ok(())
}

async fn pair(commands: bool) -> Result<()> {
    call("POST", "/do", Some(json!({"do": "newCode", "permissions": Permissions { commands, ..Default::default() }}))).await?;
    let state = call("GET", "/state", None).await?;
    let url = state["code"]["url"].as_str().context("no code")?;
    let code = qrcode::QrCode::new(url).map_err(|e| anyhow::anyhow!("{e}"))?;
    println!("{}", code.render::<qrcode::render::unicode::Dense1x2>().build());
    println!("Scan this with your phone's camera, or open\n  http://{}:{}\nand enter {}. It works once, for five minutes.", state["address"].as_str().unwrap_or("localhost"), port(), state["code"]["digits"].as_str().unwrap_or_default());
    Ok(())
}

async fn status() -> Result<()> {
    let s = call("GET", "/state", None).await?;
    println!("{} — {}", s["name"].as_str().unwrap_or_default(), if s["enabled"] == true { "accepting connections" } else { "switched off" });
    for (title, key, id) in [("Connected", "sessions", "id"), ("Asking", "requests", "id"), ("Allowed", "devices", "id")] {
        for d in s[key].as_array().into_iter().flatten() {
            println!("  {title}: {} ({})", d["name"].as_str().unwrap_or_default(), d[id].as_str().unwrap_or_default());
        }
    }
    Ok(())
}
