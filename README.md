# ytsprint

Fast YouTube audio for [mpv](https://mpv.io): a drop-in replacement for yt-dlp in mpv's `ytdl_hook`
for single videos, playlists and search, using your YouTube Premium session from Firefox.

| | time to stream URL |
|---|---|
| yt-dlp (with cookies) | ~5.5 s |
| ytsprint, empty cache, new YouTube player or new yt-dlp | ~3–5 s |
| ytsprint, first run of the hour | ~1–2 s |
| ytsprint, warm | **0.2–0.6 s** (almost all of it is the YouTube API round trip) |

Measured on a laptop with a Premium account in November 2026; your network decides most of the remaining time.
Without Premium, add the pre-roll ad (see [Requirements](#requirements)).

## What it does — and does not

ytsprint handles itself:
- a single video → best audio-only format (JSON in the yt-dlp schema that mpv's `ytdl_hook` reads),
- playlists, including *Liked videos* (`list=LL`) and private playlists (unavailable entries are skipped;
  up to 5000 entries, a longer list is cut with a `WARN` in the log),
- search (`ytsprint search`).

Deliberately **routed to yt-dlp** (same arguments): live streams, other sites, any yt-dlp option it does not know
(also `--help` and `--version`). It returns no subtitles, video, chapters or comments.

**No hidden fallbacks.** When ytsprint fails on something it does handle, it does not quietly retry
or hand over to yt-dlp: it exits with an error that mpv shows and writes `ERROR` to its log.
You find out immediately when YouTube changes something.

## Requirements

- **Linux with systemd** (a normal login session: user services and `XDG_RUNTIME_DIR`), x86_64 or aarch64.
  Distributions without systemd are not supported.
- **mpv** from your package manager (tested with 0.35–0.42), and **fzf** for picking search results in `yt`.
- **Firefox** (native, Flatpak or Snap) logged in to YouTube, default container only. Other browsers are not read.
  Without an account, take `cookies-from-browser` out of the mpv profile.
- **YouTube Premium is strongly recommended**: without it YouTube blocks the stream (HTTP 403) during a pre-roll ad.
  ytsprint waits for the ad's full length, typically 6–7 s, so it works, just slower.

The installer takes care of the rest: **yt-dlp with its ejs solver** (always needed: the solver, the player variant
and the client definitions are used for every video, playlist and search, and live streams are routed to it) and
**[deno](https://deno.com)** (runs the solver). If you already have them — a yt-dlp
[onedir release](https://github.com/yt-dlp/yt-dlp/releases) or `pip install "yt-dlp[default]"`, and deno in `PATH` —
yours are used. Otherwise the installer puts its own copies in `~/.local/share/ytsprint`; they are looked for after
`PATH`. Old distribution packages of yt-dlp without `yt-dlp-ejs` are skipped.

## Install

```sh
curl -fsSL https://github.com/kprzybys/ytsprint/releases/latest/download/install.sh | sh
```

Or download [install.sh](install.sh), read it, and run `sh install.sh`. It runs as your user and asks once before
changing anything (`--yes` skips the question). Then it:

1. installs missing **mpv** and **fzf** from your distribution (apt, dnf, pacman or zypper) — the only step that uses
   `sudo`, which asks for your password; `--no-packages` skips it and the installer just prints the command,
2. installs the static `ytsprint` binary and the `yt` player from the latest release to `~/.local/bin`
   (sha256-checked; a `yt` of another program already there is left alone),
3. downloads yt-dlp and deno into `~/.local/share/ytsprint` only if your system has no suitable ones (sha256-checked),
   and keeps that yt-dlp up to date with a daily systemd user timer (`ytsprint-update.timer`),
4. sets up and starts the systemd user service `ytsprint-jsd`,
5. adds a `[yt]` profile to the end of `~/.config/mpv/mpv.conf`, between `# >>> ytsprint` and `# <<< ytsprint`
   (the first time the previous file is kept as `mpv.conf.before-ytsprint`; a `[yt]` profile of your own is left alone),
6. runs `ytsprint doctor`, which checks all of it — run it again any time something does not play.

Rerun it to update. To remove everything it installed: `sh ~/.local/share/ytsprint/install.sh --uninstall`
(mpv and fzf stay: other programs may use them)
(your own yt-dlp, deno, mpv and Firefox stay, and so does `yt`'s history).

<details><summary>From source instead</summary>

Needs Rust ≥ 1.89 ([rustup](https://rustup.rs); distribution packages are often older), deno and a yt-dlp with ejs
in `PATH`:

```sh
cargo install --locked --git https://github.com/kprzybys/ytsprint
ytsprint install-service     # writes and enables ~/.config/systemd/user/ytsprint-jsd.service
```

`install-service` records the absolute paths of `ytsprint` and `deno` (systemd does not see your shell `PATH`),
and restarts the service. Run it again after moving either of them and after upgrading ytsprint.

mpv must find `yt-dlp` in its own `PATH`; when you start mpv from a desktop launcher, that may lack
`~/.local/bin` — set `YTSPRINT_YTDLP` then. For the player, copy `yt` from the repository next to the binary.

mpv profile (`~/.config/mpv/mpv.conf`, profiles at the end of the file); check it with `ytsprint doctor`:

```ini
[yt]
profile-desc=YouTube audio via ytsprint
video=no
ytdl-format=bestaudio/best
script-opts-append=ytdl_hook-try_ytdl_first=yes
script-opts-append=ytdl_hook-ytdl_path=/home/<you>/.cargo/bin/ytsprint
ytdl-raw-options-append=cookies-from-browser=firefox
```

To remove it:

```sh
systemctl --user disable --now ytsprint-jsd
rm ~/.config/systemd/user/ytsprint-jsd.service && systemctl --user daemon-reload
cargo uninstall ytsprint
rm -r ~/.cache/ytsprint ~/.local/state/ytsprint
```

Then remove the `[yt]` profile from `mpv.conf`.

</details>

## Usage

`yt` is the simple way in — music in the terminal:

```
yt                 resume what you played last (from where you quit)
yt <words>         search, pick from the list (Tab = several), play
yt -d <words>      the same, only recordings longer than an hour
yt <URL>           play a video or a playlist (also private ones of your account)
yt -p              your liked videos, shuffled
yt -H              history: pick and play
yt -V              versions of ytsprint and yt-dlp
```

In mpv, `h` prints the keys. `yt` keeps its history in `~/.local/state/yt/history`. Underneath it is plain mpv:

```sh
mpv --profile=yt 'https://www.youtube.com/watch?v=...'
mpv --profile=yt --shuffle 'https://www.youtube.com/playlist?list=LL'   # liked videos

ytsprint search 15 'dark ambient'            # id<TAB>seconds<TAB>title, e.g. for fzf
ytsprint --url <id|URL> --cookies            # debugging: stream URL on stdout, timings on stderr
ytsprint doctor                              # checks yt-dlp, deno, Firefox login, the service, the mpv profile
ytsprint check-ytdlp <path to yt-dlp>        # does this ytsprint work with that yt-dlp (no cache, offline)
ytsprint version                             # this ytsprint's version (--version answers as yt-dlp does)
ytsprint install-service                     # write, enable and restart the systemd user service
ytsprint jsd                                 # what the service runs
```

Search runs without your account by default: with it, YouTube personalises the results so much that
the same query returns a different list every time. Add `--cookies` if you want that.

## How it works

1. Reads the YouTube cookies from Firefox's `cookies.sqlite` (~10 ms) and signs requests (SAPISIDHASH).
2. Session data (visitor data, current player ID, account IDs, Premium or not) from a YouTube page, cached for 1 h.
3. `/youtubei/v1/player` as the `web_creator` client for Premium accounts, `tv_samsung` otherwise — neither needs a
   PO token in that case (client definitions are read from your yt-dlp).
4. The `n`/`sig` challenges are solved by **ytsprint-jsd**: a resident deno process running
   [yt-dlp's ejs solver](https://github.com/yt-dlp/ejs) with the YouTube player kept in memory (1–3 ms per video
   instead of ~0.45 s). A new player (every few days) or a new ejs version is prepared once.
   **Sandboxed:** deno may access its socket and nothing else — the YouTube player code it runs cannot read or
   write any file or use the network. ytsprint sends it the solver scripts and the player over the socket when it asks for them.
5. Where the client returns no title (`tv_samsung`), it comes from oEmbed, requested in parallel.

Details: [docs/architecture.md](docs/architecture.md). Background, rejected alternatives and measurements:
[docs/design.md](docs/design.md).

## Updates

- **YouTube player changes**: automatic (prepared once, ~1–3 s; of the older ones only the previous player is kept).
- **yt-dlp / ejs updates**: automatic — a new ejs is reloaded and the new yt-dlp is asked once (~0.6 s, offline) for its
  player JS variant and client definitions.
- **The installer's yt-dlp copy**: updated daily by `ytsprint-update.timer`; the previous version is kept.
  A new version is switched on only when `ytsprint check-ytdlp` passes (its settings can be read and its ejs solver
  loads); otherwise the old one stays, the timer's unit shows as failed, and a ytsprint update is needed.
  The repository checks the latest stable and nightly yt-dlp daily (`.github/workflows/ytdlp-compat.yml`).
  Your own yt-dlp is yours to update.
- **ytsprint and the installer's deno copy**: run the installer again (safe to rerun; what is current is not
  downloaded again).
- **Your own deno upgraded**: `systemctl --user restart ytsprint-jsd`.
- **Built from source**: `cargo install ...` again, then `ytsprint install-service` (the unit may have changed too).
- **YouTube rejects a client** (`web_creator` / `tv_samsung` / `web` version): you get an error; the fix
  arrives with a yt-dlp update, because the definitions are read from your yt-dlp.
- **yt-dlp from a git checkout** (editable install): ytsprint does not notice `git pull`; delete
  `~/.cache/ytsprint/ytdlp-settings.json` afterwards.

So keep yt-dlp up to date: when YouTube breaks something, ytsprint fails until a yt-dlp release fixes it.

## Troubleshooting

Run `ytsprint doctor`. Then look at `~/.local/state/ytsprint/log` and `systemctl --user status ytsprint-jsd`.

| Message or symptom | What to do |
|---|---|
| `ytsprint-jsd is not running` | `ytsprint install-service`, or `systemctl --user start ytsprint-jsd` |
| `ytsprint-jsd was stuck and has been restarted` | play again; that one play failed, the service is fresh |
| `ytsprint-jsd:` + a JavaScript error, `n challenge: …` | YouTube's new player is not supported by the solver yet: update yt-dlp (the installer's copy: `systemctl --user start ytsprint-update`) |
| `yt-dlp not found in PATH`, `no yt-dlp with the ejs solver` | install a current yt-dlp (see Requirements) or set `YTSPRINT_YTDLP` |
| `cannot read its settings (incompatible yt-dlp?)` | yt-dlp is too old, or changed internally: update yt-dlp, then ytsprint |
| `the ejs solver in … does not load` | yt-dlp changed how its solver loads: update ytsprint (`sh ~/.local/share/ytsprint/install.sh`) |
| `yt-dlp X does not work with this ytsprint; kept yt-dlp Y` (update timer) | nothing breaks; update ytsprint when a release supports X |
| `cookies.sqlite not found`, `no YouTube login in the Firefox cookies`, `LOGGED_IN=false` | log in to YouTube in Firefox; several profiles: set `YTSPRINT_FIREFOX_PROFILE` |
| `cannot tell whether the account has Premium` | YouTube changed its page: an update of ytsprint is needed |
| `waiting N s for the pre-roll ad` | no Premium in the cookies, or no `cookies-from-browser` in the mpv profile |
| slow start, `yt-dlp (arguments not handled)` in the log | mpv passed an option ytsprint does not know, e.g. another `ytdl-format` or a subtitle language |
| `playabilityStatus …` | YouTube's own reason (private, removed, region) |
| `playabilityStatus ERROR: "This video is restricted…"` (often only live streams) | your network forces YouTube's Restricted Mode, usually through DNS: `getent ahostsv4 www.youtube.com` shows `216.239.38.119` or `216.239.38.120`; change it there |

## Environment variables

| Variable | Default |
|---|---|
| `YTSPRINT_YTDLP` | first `yt-dlp` in `PATH` that ships ejs, then the installer's copy |
| `YTSPRINT_EJS_DIR` | the ejs solver of that yt-dlp |
| `YTSPRINT_DENO` | `deno` in `PATH`, then the installer's copy |
| `YTSPRINT_FIREFOX_PROFILE` | the profile with the most recently modified `cookies.sqlite` |
| `YTSPRINT_JSD_SOCKET` | `$XDG_RUNTIME_DIR/ytsprint-jsd.sock` |
| `YTSPRINT_FORCE_YTDLP=1` | always use yt-dlp (for comparisons) |
| `YTSPRINT_NO_WAIT=1` | `--url`: do not wait for the pre-roll ad |
| `YTSPRINT_DUMP=<dir>` | save raw API responses in an existing directory (debugging; private account data) |

An empty value counts as unset. `XDG_CACHE_HOME`, `XDG_STATE_HOME`, `XDG_CONFIG_HOME` and `XDG_DATA_HOME` are respected;
`XDG_RUNTIME_DIR` is required.

Files: cache in `~/.cache/ytsprint/`, log (timings, `ERROR`, `WARN`, routing to yt-dlp) in
`~/.local/state/ytsprint/log` (rotated to `log.1` at 1 MiB). Both directories are 0700 and the files 0600: the cache
holds account session data, and the log lists what you played. All files: [docs/architecture.md](docs/architecture.md#files).

## Development

`cargo test` needs deno (it runs the service with a stub solver) but no YouTube account and no network.
CI runs fmt, clippy, the tests and shellcheck on stable Rust and `cargo check` on the oldest supported one (1.89).
`tests/vm/run-all.sh` tests the installer end to end in headless libvirt VMs (see its header).
To try a build in mpv without installing it:
`mpv --profile=yt --script-opts-append=ytdl_hook-ytdl_path=$PWD/target/release/ytsprint URL`.

## Disclaimer

Not affiliated with YouTube or Google. Meant for personal playback of content you have access to.
Your cookies are read locally and ytsprint sends them only to `www.youtube.com`; for routed requests yt-dlp reads
them itself. YouTube's terms may restrict
third-party clients; using this is your decision.

## Credits

The InnerTube client definitions, the SAPISIDHASH scheme and the pre-roll ad handling follow
[yt-dlp](https://github.com/yt-dlp/yt-dlp); the JS challenges are solved by yt-dlp's
[ejs](https://github.com/yt-dlp/ejs). Both are released under the Unlicense, like this project.

## License

[Unlicense](LICENSE) — public domain.
