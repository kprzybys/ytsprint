//! `ytsprint doctor [check...]`: checks the installation, one line per check with a hint when it fails.
//! Exits with 1 when any check fails (a warning does not). install.sh runs single checks
//! (`ytsprint doctor yt-dlp`) to decide what it has to download.

use anyhow::{Result, bail};
use std::path::{Path, PathBuf};
use std::process::Command;

enum Outcome {
    Ok(String),
    Warn(String),
    Fail(String),
}

type Check = fn() -> Outcome;

const CHECKS: [(&str, Check); 7] = [
    ("yt-dlp", yt_dlp),
    ("updates", updates),
    ("deno", deno),
    ("firefox", firefox),
    ("service", service),
    ("mpv", mpv),
    ("fzf", fzf),
];

pub fn run(names: &[String]) -> Result<()> {
    if let Some(bad) = names.iter().find(|n| !CHECKS.iter().any(|(c, _)| c == n)) {
        let all: Vec<_> = CHECKS.iter().map(|(c, _)| *c).collect();
        bail!("unknown check {bad:?} (checks: {})", all.join(", "));
    }
    let mut failed = 0;
    for (name, check) in CHECKS {
        if !names.is_empty() && !names.iter().any(|n| n == name) {
            continue;
        }
        let (mark, text) = match check() {
            Outcome::Ok(t) => ("ok  ", t),
            Outcome::Warn(t) => ("WARN", t),
            Outcome::Fail(t) => {
                failed += 1;
                ("FAIL", t)
            }
        };
        println!("{mark} {name:<8} {text}");
    }
    if failed > 0 {
        bail!("{failed} check(s) failed");
    }
    Ok(())
}

const NEWER_YTDLP: &str = "update yt-dlp; if it is already the latest, it changed inside: update ytsprint \
                           (sh ~/.local/share/ytsprint/install.sh), or report it";

fn yt_dlp() -> Outcome {
    match crate::locate::yt_dlp() {
        // having ejs is not enough: the player variant and the clients come from it too
        Ok(y) => match y.settings() {
            // and its solver must load the way ytsprint-jsd loads it (without deno yet: the deno check says so)
            Ok(s) => match crate::locate::deno().map(|_| crate::jsc::check_ejs(&y.ejs_dir)) {
                Ok(Err(e)) => Outcome::Fail(format!("{e:#} — {NEWER_YTDLP}")),
                _ => Outcome::Ok(format!(
                    "{} (ejs solver: {}; player: {})",
                    y.bin.display(),
                    y.ejs_dir.display(),
                    s.player_js
                )),
            },
            Err(e) => Outcome::Fail(format!("{e:#} — {NEWER_YTDLP}")),
        },
        Err(e) => Outcome::Fail(format!("{e:#}")),
    }
}

/// YouTube changes are fixed by yt-dlp updates, so install.sh's copy must update itself.
fn updates() -> Outcome {
    let Ok(y) = crate::locate::yt_dlp() else {
        return Outcome::Warn("no usable yt-dlp (see above)".into());
    };
    if crate::locate::private_copy("yt-dlp").as_deref() != Some(y.bin.as_path()) {
        return Outcome::Ok("yt-dlp is your own: keep it up to date, YouTube changes are fixed there".into());
    }
    match Command::new("systemctl")
        .args(["--user", "is-active", "--quiet", "ytsprint-update.timer"])
        .status()
    {
        Ok(s) if s.success() => Outcome::Ok("the installer's yt-dlp is updated daily (ytsprint-update.timer)".into()),
        _ => Outcome::Warn("ytsprint-update.timer is not active — rerun install.sh".into()),
    }
}

fn deno() -> Outcome {
    let bin = match crate::locate::deno() {
        Ok(b) => b,
        Err(e) => return Outcome::Fail(format!("{e:#}")),
    };
    match crate::locate::run(Command::new(&bin).arg("--version")) {
        Ok((st, out, _)) if st.success() => {
            Outcome::Ok(format!("{} ({})", bin.display(), out.lines().next().unwrap_or("?")))
        }
        Ok((st, ..)) => Outcome::Fail(format!("{} --version failed: {st}", bin.display())),
        Err(e) => Outcome::Fail(format!("{e:#}")),
    }
}

fn firefox() -> Outcome {
    match crate::cookies::firefox_youtube() {
        Ok((c, db)) if crate::cookies::logged_in(&c) => Outcome::Ok(format!("logged in to YouTube ({})", db.display())),
        // the [yt] profile always asks for the login, and ytsprint does not quietly play without it
        Ok((_, db)) => Outcome::Fail(format!(
            "not logged in to YouTube in {} — log in to YouTube in Firefox (`yt` and the [yt] profile use that login)",
            db.display()
        )),
        Err(e) => Outcome::Fail(format!(
            "{e:#} — ytsprint reads the YouTube login from Firefox; start Firefox once and log in to YouTube \
             (or set YTSPRINT_FIREFOX_PROFILE)"
        )),
    }
}

fn service() -> Outcome {
    match crate::jsc::ping() {
        Ok(sock) => Outcome::Ok(format!("ytsprint-jsd answers on {}", sock.display())),
        Err(e) => Outcome::Fail(format!(
            "{e:#} — run `ytsprint install-service`; logs: journalctl --user -u ytsprint-jsd"
        )),
    }
}

/// The [yt] profile in mpv.conf must call this very binary.
fn mpv() -> Outcome {
    if crate::locate::in_path("mpv").is_empty() {
        return Outcome::Fail("mpv not found in PATH — install it with your package manager".into());
    }
    let conf = match mpv_conf() {
        Ok(c) => c,
        Err(e) => return Outcome::Fail(format!("{e:#}")),
    };
    let exe = std::env::current_exe().ok();
    let text = std::fs::read_to_string(&conf).unwrap_or_default();
    let paths = yt_profile_paths(&text);
    if paths.iter().any(|p| same_file(Path::new(p), exe.as_deref())) {
        Outcome::Ok(format!("profile [yt] in {} calls this ytsprint", conf.display()))
    } else if let Some(p) = paths.iter().find(|p| Path::new(p).is_file()) {
        Outcome::Warn(format!(
            "profile [yt] in {} calls {p}, not this ytsprint (fine when it is your own wrapper)",
            conf.display()
        ))
    } else {
        Outcome::Fail(format!(
            "no [yt] profile calling {} in {} — rerun install.sh, or see the README",
            exe.as_deref().map_or("ytsprint".into(), |e| e.display().to_string()),
            conf.display()
        ))
    }
}

/// Only `yt` needs fzf (to pick search results), so a missing one is a warning.
fn fzf() -> Outcome {
    match crate::locate::in_path("fzf").into_iter().next() {
        Some(p) => Outcome::Ok(format!("{} (for picking in `yt`)", p.display())),
        None => Outcome::Warn(
            "fzf not found in PATH — `yt <words>` and `yt -H` need it to pick; install it with your package manager"
                .into(),
        ),
    }
}

/// The `ytdl_path` values in the [yt] profile of mpv.conf.
fn yt_profile_paths(conf: &str) -> Vec<String> {
    let mut in_yt = false;
    let mut out = vec![];
    for l in conf.lines().map(str::trim) {
        if l.starts_with('[') {
            in_yt = l == "[yt]";
        } else if in_yt && let Some(p) = l.strip_prefix("script-opts-append=ytdl_hook-ytdl_path=") {
            out.push(p.trim().to_string());
        }
    }
    out
}

fn same_file(a: &Path, b: Option<&Path>) -> bool {
    let canon = |p: &Path| std::fs::canonicalize(p).ok();
    b.is_some_and(|b| canon(a).is_some() && canon(a) == canon(b))
}

fn mpv_conf() -> Result<PathBuf> {
    let config = match crate::fsutil::env_path("XDG_CONFIG_HOME") {
        Some(d) => d,
        None => PathBuf::from(std::env::var("HOME")?).join(".config"),
    };
    Ok(config.join("mpv/mpv.conf"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ytdl_path_only_from_the_yt_profile() {
        let conf = "script-opts-append=ytdl_hook-ytdl_path=/global\n[other]\nscript-opts-append=ytdl_hook-ytdl_path=/x\n\
                    [yt]\nvideo=no\n  script-opts-append=ytdl_hook-ytdl_path=/y \n[last]\n";
        assert_eq!(yt_profile_paths(conf), ["/y"]);
        assert!(yt_profile_paths("[ytx]\nscript-opts-append=ytdl_hook-ytdl_path=/z").is_empty());
    }
}
