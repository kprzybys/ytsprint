//! n/sig challenges via ytsprint-jsd (src/jsd.js): a long-running deno with the yt-dlp ejs solver and
//! players loaded in memory. jsd has no file access; this client sends it the ejs scripts and the player
//! when it asks, and stores the prepared player in the cache. No fallback: when jsd is down, it is an error.

use crate::fsutil;
use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

const JSD_SOURCE: &str = include_str!("jsd.js");
/// Preparing a new player takes ~1.2 s; anything near this limit means jsd is stuck.
const SOCKET_TIMEOUT: Duration = Duration::from_secs(15);

pub fn socket_path() -> Result<PathBuf> {
    match fsutil::env_path("YTSPRINT_JSD_SOCKET") {
        Some(p) => Ok(p),
        None => Ok(fsutil::runtime_dir()?.join("ytsprint-jsd.sock")),
    }
}

pub struct Ejs {
    pub dir: PathBuf,
    /// Identifies this ejs version: part of the prepared player's cache name and of jsd's state, so that
    /// after a yt-dlp update (new ejs) the player is prepared again by the new solver.
    pub tag: String,
}

impl Ejs {
    /// The tag comes from the files' size and mtime (a stat, no hashing on every play) and the player JS variant:
    /// a player prepared from another variant must not be reused.
    pub fn at(dir: PathBuf, player_js: &str) -> Result<Ejs> {
        use sha1::{Digest, Sha1};
        let mut h = Sha1::new();
        h.update(format!("{player_js};").as_bytes());
        for f in ["lib.min.js", "core.min.js"] {
            let p = dir.join(f);
            let m = std::fs::metadata(&p).with_context(|| format!("ejs: {}", p.display()))?;
            h.update(format!("{}:{}:{}.{};", p.display(), m.size(), m.mtime(), m.mtime_nsec()).as_bytes());
        }
        let tag = h.finalize().iter().take(4).map(|b| format!("{b:02x}")).collect();
        Ok(Ejs { dir, tag })
    }

    fn scripts(&self) -> Result<Value> {
        let read = |f: &str| {
            let p = self.dir.join(f);
            std::fs::read_to_string(&p).with_context(|| format!("ejs: {}", p.display()))
        };
        Ok(json!({"lib": read("lib.min.js")?, "core": read("core.min.js")?}))
    }
}

/// Loads the ejs scripts in `dir` in deno the way ytsprint-jsd does and runs the solver once (jsd.js `--check`):
/// an incompatible ejs (yt-dlp 2026.12.06 changed how it loads its parser) fails here and not on every play.
/// deno gets no permissions at all: the scripts arrive on stdin.
pub fn check_ejs(dir: &Path) -> Result<()> {
    let scripts = Ejs {
        dir: dir.to_path_buf(),
        tag: String::new(),
    }
    .scripts()?;
    let script = fsutil::cache_dir()?.join("jsd-check.js");
    fsutil::write_atomic(&script, JSD_SOURCE.as_bytes())?;
    let deno = crate::locate::deno()?;
    let (_, out, err) = crate::locate::run_with_input(
        Command::new(&deno)
            .args([
                "run",
                "--no-prompt",
                "--no-config",
                "--no-lock",
                "--no-npm",
                "--no-remote",
            ])
            .arg(&script)
            .arg("--check"),
        Some(scripts.to_string().into_bytes()),
    )?;
    let v: Value = out
        .lines()
        .find_map(|l| serde_json::from_str(l).ok())
        .with_context(|| {
            format!(
                "ejs check: no answer from deno: {}",
                err.trim().lines().last().unwrap_or("")
            )
        })?;
    if v["ok"] != true {
        let e = v["error"].as_str().unwrap_or("?");
        bail!(
            "the ejs solver in {} does not load: {}",
            dir.display(),
            e.lines().next().unwrap_or(e)
        );
    }
    Ok(())
}

/// `ytsprint jsd`: starts the service (exec deno with the embedded jsd.js). Run from systemd (ytsprint-jsd.service).
pub fn run_daemon() -> Result<()> {
    let sock = socket_path()?;
    let sock_s = sock.to_str().context("socket path is not UTF-8")?;
    if sock_s.contains(',') {
        bail!("socket path must not contain ',' (deno permission syntax): {sock_s}");
    }
    let script = fsutil::runtime_dir()?.join("ytsprint-jsd.js");
    fsutil::write_atomic(&script, JSD_SOURCE.as_bytes())?;
    match std::fs::remove_file(&sock) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e).with_context(|| format!("remove stale {sock_s}")),
    }
    let deno = crate::locate::deno()?;
    // access to the socket only: the YouTube player that runs inside jsd cannot touch any file
    let err = Command::new(&deno)
        .args([
            "run",
            "--no-prompt",
            "--no-config",
            "--no-lock",
            "--no-npm",
            "--no-remote",
        ])
        .arg(format!("--allow-net=unix:{sock_s}"))
        .arg(format!("--allow-read={sock_s}"))
        .arg(format!("--allow-write={sock_s}"))
        .arg(&script)
        .arg(sock_s)
        .exec();
    bail!("exec {}: {err}", deno.display())
}

/// Quoting for a systemd unit value: "…" with \ and " escaped, % doubled. Not for ExecStart arguments, where
/// $ would need doubling too; the executable path and Environment= do not expand it.
fn unit_quote(s: &str) -> Result<String> {
    if s.chars().any(char::is_control) {
        bail!("control character in {s:?}");
    }
    let escaped = s.replace('\\', "\\\\").replace('"', "\\\"").replace('%', "%%");
    Ok(format!("\"{escaped}\""))
}

/// `ytsprint install-service`: writes ~/.config/systemd/user/ytsprint-jsd.service with absolute paths
/// (systemd does not see the shell PATH) and enables it.
pub fn install_service() -> Result<()> {
    let exe = std::env::current_exe()?;
    // the path from PATH, not canonicalized: package managers keep it stable across upgrades
    // (Homebrew: .../bin/deno -> Cellar/deno/<version>/...)
    let deno = crate::locate::deno()?;
    let config = match std::env::var("XDG_CONFIG_HOME") {
        Ok(d) if !d.is_empty() => PathBuf::from(d),
        _ => PathBuf::from(std::env::var("HOME").context("HOME is not set")?).join(".config"),
    };
    let dir = config.join("systemd/user");
    std::fs::create_dir_all(&dir)?;
    let unit = dir.join("ytsprint-jsd.service");
    let text = format!(
        "# generated by `ytsprint install-service`; rerun it after moving ytsprint or deno\n\
         [Unit]\n\
         Description=ytsprint-jsd: deno with the YouTube player in memory (n/sig challenges for ytsprint)\n\n\
         [Service]\n\
         Environment={}\n\
         ExecStart={} jsd\n\
         Restart=always\n\
         RestartSec=2\n\
         # deno itself only gets the socket (see jsd.js); these limit the process further\n\
         NoNewPrivileges=yes\n\
         MemoryMax=1G\n\
         LockPersonality=yes\n\
         RestrictRealtime=yes\n\
         RestrictSUIDSGID=yes\n\n\
         [Install]\n\
         WantedBy=default.target\n",
        unit_quote(&format!("YTSPRINT_DENO={}", deno.display()))?,
        unit_quote(&exe.display().to_string())?,
    );
    fsutil::write_atomic(&unit, text.as_bytes())?;
    for args in [
        &["--user", "daemon-reload"][..],
        &["--user", "enable", "--now", "ytsprint-jsd"],
        &["--user", "restart", "ytsprint-jsd"],
    ] {
        let st = Command::new("systemctl")
            .args(args)
            .status()
            .context("run systemctl (the service needs systemd)")?;
        if !st.success() {
            bail!("systemctl {} failed", args.join(" "));
        }
    }
    println!(
        "{} -> deno {}, ytsprint {}",
        unit.display(),
        deno.display(),
        exe.display()
    );
    Ok(())
}

pub struct Player<'a> {
    pub id: &'a str,
    pub ejs: &'a Ejs,
    /// prepared player in the cache (written here after jsd prepares a raw one)
    pub pre_path: &'a Path,
    /// raw base.js when there is no prepared player yet
    pub raw: Option<&'a str>,
}

fn restart_stuck_jsd() -> &'static str {
    if fsutil::env_path("YTSPRINT_JSD_SOCKET").is_some() {
        return "ytsprint-jsd is stuck (custom socket: restart it yourself)";
    }
    let st = Command::new("systemctl")
        .args(["--user", "restart", "ytsprint-jsd"])
        .status();
    if st.is_ok_and(|s| s.success()) {
        "ytsprint-jsd was stuck and has been restarted"
    } else {
        "ytsprint-jsd is stuck and could not be restarted"
    }
}

fn exchange(sock: &Path, req: &Value) -> Result<Value> {
    let mut conn = UnixStream::connect(sock).with_context(|| {
        format!(
            "ytsprint-jsd is not running ({}); systemctl --user status ytsprint-jsd",
            sock.display()
        )
    })?;
    conn.set_read_timeout(Some(SOCKET_TIMEOUT))?;
    conn.set_write_timeout(Some(SOCKET_TIMEOUT))?;
    conn.write_all(format!("{req}\n").as_bytes())
        .context("ytsprint-jsd: sending the request")?;
    let mut line = String::new();
    if let Err(e) = BufReader::new(conn).read_line(&mut line) {
        use std::io::ErrorKind::{TimedOut, WouldBlock};
        let stuck = matches!(e.kind(), TimedOut | WouldBlock);
        let err = anyhow!(e).context("ytsprint-jsd: no response");
        // player code in an endless loop blocks jsd for good; this play fails, the next one gets a fresh jsd
        return Err(if stuck { err.context(restart_stuck_jsd()) } else { err });
    }
    if line.is_empty() {
        bail!("ytsprint-jsd: exited while answering; journalctl --user -u ytsprint-jsd");
    }
    serde_json::from_str(&line).context("ytsprint-jsd: invalid response")
}

/// Checks that jsd answers: an empty request is rejected as a protocol error without touching its state.
pub fn ping() -> Result<PathBuf> {
    let sock = socket_path()?;
    let v = exchange(&sock, &json!({}))?;
    if v["type"] != "error" || v["kind"] != "protocol" {
        bail!("ytsprint-jsd: unexpected answer to a ping: {v}");
    }
    Ok(sock)
}

/// Solves the requests. The first message is small; ejs and the player are sent only when jsd asks
/// for them (after a restart, a new player or a new ejs) — that is protocol, not a retry.
pub fn solve(p: &Player, requests: &[Value]) -> Result<Vec<Value>> {
    let sock = socket_path()?;
    let mut req = json!({
        "player_key": format!("{}-ejs{}", p.id, p.ejs.tag),
        "ejs_tag": p.ejs.tag,
        "requests": requests,
    });
    if let Some(raw) = p.raw {
        req["raw"] = json!(raw);
    }
    let mut v = exchange(&sock, &req)?;
    if v["type"] == "need" {
        for what in v["what"].as_array().context("ytsprint-jsd: bad 'need'")? {
            match what.as_str() {
                Some("ejs") => req["ejs"] = p.ejs.scripts()?,
                Some("player") => {
                    let pre = std::fs::read_to_string(p.pre_path)
                        .with_context(|| format!("prepared player {}", p.pre_path.display()))?;
                    req["pre"] = json!(pre);
                }
                other => bail!("ytsprint-jsd asks for unknown {other:?}"),
            }
        }
        v = exchange(&sock, &req)?;
    }
    match v["type"].as_str() {
        Some("result") => {}
        Some("error") if v["kind"] == "bad_prepared" => {
            // a damaged cache file would fail every play: remove it so the next run prepares it again
            let removed = std::fs::remove_file(p.pre_path).is_ok();
            bail!(
                "ytsprint-jsd: {} ({}; {})",
                v["error"].as_str().unwrap_or("?"),
                p.pre_path.display(),
                if removed {
                    "removed, the next play prepares it again"
                } else {
                    "could not remove it"
                }
            );
        }
        Some("error") => bail!("ytsprint-jsd: {}", v["error"].as_str().unwrap_or("?")),
        _ => bail!("ytsprint-jsd: unexpected response {}", v["type"]),
    }
    if let Some(pre) = v["preprocessed_player"].as_str() {
        fsutil::write_atomic(p.pre_path, pre.as_bytes())?;
    }
    v["responses"]
        .as_array()
        .context("ytsprint-jsd: no responses")?
        .iter()
        .map(|r| match r["type"].as_str() {
            Some("result") => Ok(r["data"].clone()),
            _ => Err(anyhow!("ejs: {}", r["error"].as_str().unwrap_or("?"))),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unit_values_are_quoted() {
        assert_eq!(unit_quote("/a b/x").unwrap(), "\"/a b/x\"");
        assert_eq!(unit_quote("50%$\"\\").unwrap(), "\"50%%$\\\"\\\\\"");
        assert!(unit_quote("/a\nExecStartPre=x").is_err());
    }
}
