#!/bin/sh
# ytsprint installer for Linux (systemd). No root needed; everything goes to your home directory:
#   ~/.local/bin/ytsprint                      the program (static binary from the GitHub release)
#   ~/.local/bin/yt                            the terminal player (search, pick with fzf, play) —
#                                              not if you already have another `yt` there
#   ~/.local/share/ytsprint/{yt-dlp,deno}/     yt-dlp (onedir, with the ejs solver) and deno — only when
#                                              your system has no suitable one
#   ~/.local/share/ytsprint/install.sh         this script, for the update timer
#   ~/.config/systemd/user/ytsprint-jsd.service
#   ~/.config/systemd/user/ytsprint-update.{service,timer}   daily update of our yt-dlp copy (only when there is one)
#   ~/.config/mpv/mpv.conf                     a [yt] profile between "# >>> ytsprint" / "# <<< ytsprint"
#
#   sh install.sh [--yes] [--version vX.Y.Z]                    install or update (rerun = update)
#   sh install.sh [--yes] --local DIR                           the same from DIR/{ytsprint,yt,install.sh}
#   sh install.sh --update-yt-dlp                               update our yt-dlp copy (what the timer runs)
#   sh install.sh --uninstall [--yes]                           remove all of the above
#
# Everything is inside main(), called on the last line: a download cut short under `curl ... | sh` does nothing.
set -eu

main() {

REPO=kprzybys/ytsprint
BIN_DIR=$HOME/.local/bin
YTS=$BIN_DIR/ytsprint
YT=$BIN_DIR/yt
YT_MARK='Part of ytsprint' # in the header of our yt; another `yt` is never overwritten or removed
DATA_DIR=${XDG_DATA_HOME:-$HOME/.local/share}/ytsprint
CONFIG_DIR=${XDG_CONFIG_HOME:-$HOME/.config}
MPV_CONF=$CONFIG_DIR/mpv/mpv.conf
UNITS=$CONFIG_DIR/systemd/user
MARK_BEGIN='# >>> ytsprint'
MARK_END='# <<< ytsprint'

YES=0 MODE=install VERSION=latest LOCAL='' PACKAGES=1 YTDLP_KEPT=0
while [ $# -gt 0 ]; do
	case $1 in
	-y | --yes) YES=1 ;;
	--no-packages) PACKAGES=0 ;;
	--uninstall) MODE=uninstall ;;
	--update-yt-dlp) MODE=update ;;
	--version) VERSION=${2:?--version needs a tag, e.g. v0.2.0}; shift ;;
	--local) LOCAL=${2:?--local needs a directory with ytsprint, yt and install.sh}; shift ;;
	-h | --help)
		echo "usage: sh install.sh [--yes] [--version vX.Y.Z] [--no-packages] install or update"
		echo "       (--no-packages: do not install missing mpv/fzf with the system's package manager)"
		echo "       sh install.sh [--yes] --local DIR                        the same from DIR/{ytsprint,yt,install.sh}"
		echo "       sh install.sh --update-yt-dlp                            update the installer's yt-dlp copy"
		echo "       sh install.sh --uninstall [--yes]"
		exit 0
		;;
	*) echo "install.sh: unknown option $1 (see --help)" >&2; exit 2 ;;
	esac
	shift
done

case $MODE in
install) do_install ;;
update) do_update ;;
uninstall) do_uninstall ;;
esac
}

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

missing_packages() { # mpv and fzf come from the distribution (root), not from this script
	m=''
	for p in mpv fzf; do have $p || m="$m $p"; done
	echo "${m# }"
}

package_command() { # packages...: the distribution's install command, empty if unknown
	if have apt-get; then echo "apt-get install -y $*"
	elif have dnf; then echo "dnf install -y $*"
	elif have pacman; then echo "pacman -S --needed --noconfirm $*"
	elif have zypper; then echo "zypper --non-interactive install $*"
	fi
}

install_packages() { # packages...: asked for in the plan; failure is reported, not fatal
	cmd=$(package_command "$@")
	[ -n "$cmd" ] || { say "unknown package manager: install $* yourself"; return 0; }
	in=/dev/null
	(: </dev/tty) 2>/dev/null && in=/dev/tty # sudo's password prompt (curl | sh: stdin is the script)
	if [ "$(id -u)" = 0 ]; then sudo=''
	elif ! have sudo; then say "no sudo: install $* as root:  $cmd"; return 0
	elif [ "$in" = /dev/tty ]; then sudo='sudo'
	else sudo='sudo -n' # no terminal for a password (--yes without one): works only if sudo needs none
	fi
	step "packages: $*"
	# shellcheck disable=SC2086 # $cmd is a command line built from fixed words and package names
	if $sudo $cmd <"$in"; then
		say "-> $*"
	else
		say "installing $* failed; run it yourself:  sudo $cmd"
	fi
}
ours() { [ -f "$1" ] && grep -q "$YT_MARK" "$1"; }

# Questions go to the terminal even under `curl ... | sh`, where stdin is the script itself.
ask() {
	[ "$YES" = 1 ] && return 0
	(: </dev/tty) 2>/dev/null || die "no terminal to ask on; rerun with --yes"
	printf '%s [Y/n] ' "$1" >/dev/tty
	read -r answer </dev/tty || answer=n
	case $answer in '' | [Yy]*) return 0 ;; *) return 1 ;; esac
}

fetch() { # url file
	if have curl; then
		curl -fsSL --connect-timeout 20 -o "$2" "$1" || die "download failed: $1"
	elif have wget; then
		wget -q --tries=1 --timeout=20 -O "$2" "$1" || die "download failed: $1"
	else
		die "needs curl or wget"
	fi
}

latest_tag() { # owner/repo -> tag of its latest release (from the redirect, no API rate limit)
	if have curl; then
		url=$(curl -fsSLI --connect-timeout 20 -o /dev/null -w '%{url_effective}' "https://github.com/$1/releases/latest")
	else
		url=$(wget -q -S --spider --tries=1 --timeout=20 "https://github.com/$1/releases/latest" 2>&1 | sed -n 's/^ *[Ll]ocation: *//p' | tail -1)
	fi
	tag=${url##*/}
	case $tag in '' | latest) die "cannot find the latest release of $1" ;; esac
	printf '%s\n' "$tag"
}

place() { # src dest: copy next to dest, then rename there (atomic; TMP may be on another filesystem, e.g. tmpfs)
	cp "$1" "$2.ytsprint-new"
	mv -f "$2.ytsprint-new" "$2"
}

verify() { # file name sums-file: the sums file must list `name` with the file's sha256
	expected=$(awk -v n="$2" '$2 == n || $2 == "*" n { print $1; exit }' "$3")
	[ -n "$expected" ] || die "$2 is not listed in its checksum file"
	actual=$(sha256sum "$1" | cut -d' ' -f1)
	[ "$expected" = "$actual" ] || die "checksum mismatch for $2 — download damaged or tampered with"
}

unzip_to() { # zip dir
	if have unzip; then
		unzip -q "$1" -d "$2"
	elif have python3; then
		python3 -m zipfile -e "$1" "$2"
	else
		die "needs unzip (or python3) to unpack $1"
	fi
}

# Our block in mpv.conf must be closed and not nested. Otherwise removing it would take the user's own settings
# after it, so nothing is changed.
mpv_block_ok() {
	[ -f "$MPV_CONF" ] || return 0
	awk -v b="$MARK_BEGIN" -v e="$MARK_END" '
		index($0, b) == 1 { if (open) bad = 1; open = 1 }
		index($0, e) == 1 { if (!open) bad = 1; open = 0 }
		END { exit (bad || open) }' "$MPV_CONF"
}

remove_mpv_block() { # prints mpv.conf without our block and without trailing blank lines
	awk -v b="$MARK_BEGIN" -v e="$MARK_END" '
		index($0, b) == 1 { skip = 1 }
		!skip && /^[[:space:]]*$/ { blank = blank $0 "\n"; next }
		!skip { printf "%s%s\n", blank, $0; blank = "" }
		index($0, e) == 1 { skip = 0 }' "$MPV_CONF"
}

check_system() {
[ "$(uname -s)" = Linux ] || die "Linux only"
case $(uname -m) in
x86_64 | amd64) ARCH=x86_64 ;;
aarch64 | arm64) ARCH=aarch64 ;;
*) die "no binary for $(uname -m) (x86_64 and aarch64 only); build from source: cargo install --git https://github.com/$REPO" ;;
esac
[ -n "${HOME:-}" ] || die "HOME is not set"
}

do_uninstall() {
	say "This removes ytsprint: $YTS, $YT, $DATA_DIR, its systemd units, the [yt] block in"
	say "$MPV_CONF, and ytsprint's cache and log. Your own yt-dlp, deno, mpv and Firefox stay,"
	say "and so does yt's history (${XDG_STATE_HOME:-$HOME/.local/state}/yt)."
	ask "Remove ytsprint?" || exit 1
	if have systemctl; then
		systemctl --user disable --now ytsprint-update.timer ytsprint-jsd 2>/dev/null || true
	fi
	rm -f "$UNITS/ytsprint-jsd.service" "$UNITS/ytsprint-update.service" "$UNITS/ytsprint-update.timer"
	if have systemctl; then systemctl --user daemon-reload 2>/dev/null || true; fi
	left=0
	if ! mpv_block_ok; then
		say "$MPV_CONF: the ytsprint block is not closed ('$MARK_END' is missing); left unchanged, remove it by hand"
		left=1
	elif [ -f "$MPV_CONF" ] && grep -q "^$MARK_BEGIN" "$MPV_CONF"; then
		remove_mpv_block >"$MPV_CONF.ytsprint-tmp"
		cat "$MPV_CONF.ytsprint-tmp" >"$MPV_CONF" # in place: mpv.conf may be a symlink (dotfiles)
		rm -f "$MPV_CONF.ytsprint-tmp"
		# what we created ourselves: an mpv.conf that did not exist before, a backup equal to the file again
		if [ -f "$MPV_CONF.created-by-ytsprint" ] && ! [ -s "$MPV_CONF" ]; then rm -f "$MPV_CONF"; fi
		if [ -f "$MPV_CONF.before-ytsprint" ] && [ -f "$MPV_CONF" ] && cmp -s "$MPV_CONF" "$MPV_CONF.before-ytsprint"; then
			rm -f "$MPV_CONF.before-ytsprint"
		fi
		rm -f "$MPV_CONF.created-by-ytsprint"
	fi
	rm -f "$YTS"
	if ours "$YT"; then rm -f "$YT"; fi
	rm -rf "$DATA_DIR" "${XDG_CACHE_HOME:-$HOME/.cache}/ytsprint" "${XDG_STATE_HOME:-$HOME/.local/state}/ytsprint"
	say "ytsprint removed."
	exit $left
}

# yt-dlp updates itself daily, ytsprint does not, and ytsprint reads yt-dlp's internals (its settings and its ejs
# solver): a new yt-dlp is switched on only when this ytsprint checks it is compatible. yt-dlp 2026.12.06 broke
# every play this way. An older ytsprint has no check-ytdlp (it hands the arguments to yt-dlp, which prints neither
# line): then there is no check.
yt_dlp_works() {
	[ -x "$YTS" ] || return 0
	out=$("$YTS" check-ytdlp "$1" 2>&1) || true
	case $out in
	*"ytsprint check-ytdlp: ok"*) return 0 ;;
	*"ytsprint check-ytdlp: FAIL"*)
		printf '%s\n' "$out" | grep 'ytsprint check-ytdlp: FAIL' >&2
		return 1
		;;
	*) return 0 ;;
	esac
}

# Our copy is $DATA_DIR/yt-dlp -> yt-dlp-<tag>/. The swap is one rename of the symlink, and the previous version
# stays, so a yt-dlp that is running right now (a live stream) keeps its files.
update_yt_dlp() {
	own=$DATA_DIR/yt-dlp/yt-dlp
	tag=$(latest_tag yt-dlp/yt-dlp)
	if [ -x "$own" ] && [ "$("$own" --version 2>/dev/null)" = "$tag" ]; then
		say "$own is up to date ($tag)"
		return 0
	fi
	case $ARCH in x86_64) asset=yt-dlp_linux ;; aarch64) asset=yt-dlp_linux_aarch64 ;; esac
	say "downloading yt-dlp $tag ($asset.zip, ~40 MB)"
	fetch "https://github.com/yt-dlp/yt-dlp/releases/download/$tag/$asset.zip" "$TMP/yt-dlp.zip"
	fetch "https://github.com/yt-dlp/yt-dlp/releases/download/$tag/SHA2-256SUMS" "$TMP/yt-dlp.sums"
	verify "$TMP/yt-dlp.zip" "$asset.zip" "$TMP/yt-dlp.sums"
	mkdir -p "$DATA_DIR"
	rm -rf "$DATA_DIR/yt-dlp.new"
	unzip_to "$TMP/yt-dlp.zip" "$DATA_DIR/yt-dlp.new"
	chmod 755 "$DATA_DIR/yt-dlp.new/$asset"
	ln -s "$asset" "$DATA_DIR/yt-dlp.new/yt-dlp"
	got=$("$DATA_DIR/yt-dlp.new/yt-dlp" --version) || die "the downloaded yt-dlp does not run"
	[ "$got" = "$tag" ] || die "the downloaded yt-dlp says $got, expected $tag"
	if ! yt_dlp_works "$DATA_DIR/yt-dlp.new/yt-dlp"; then
		if [ -x "$own" ]; then
			rm -rf "$DATA_DIR/yt-dlp.new"
			YTDLP_KEPT=1
			say "install.sh: yt-dlp $tag does not work with this ytsprint; kept yt-dlp $("$own" --version)." >&2
			say "  Plays keep working. When a ytsprint release supports $tag: sh $DATA_DIR/install.sh" >&2
			return 0
		fi
		say "install.sh: yt-dlp $tag does not work with this ytsprint and there is no older copy: installing it anyway" >&2
	fi
	previous=$(readlink "$DATA_DIR/yt-dlp" 2>/dev/null || true)
	name=yt-dlp-$tag
	# the live copy has this name (a broken copy of the same version): never delete what the link points to
	[ "$previous" = "$name" ] && name=yt-dlp-$tag-r$$
	new=$DATA_DIR/$name
	rm -rf "$new"
	mv "$DATA_DIR/yt-dlp.new" "$new"
	[ -L "$DATA_DIR/yt-dlp" ] || rm -rf "$DATA_DIR/yt-dlp"
	rm -f "$DATA_DIR/yt-dlp.link" # left by an interrupted run, ln -s would fail on it forever
	ln -s "$name" "$DATA_DIR/yt-dlp.link"
	mv -T -f "$DATA_DIR/yt-dlp.link" "$DATA_DIR/yt-dlp"
	for old in "$DATA_DIR"/yt-dlp-*; do
		case ${old##*/} in "$name" | "$previous") ;; *) rm -rf "$old" ;; esac
	done
	say "-> $own ($tag)"
}

do_update() {
	check_system
	[ -x "$DATA_DIR/yt-dlp/yt-dlp" ] || die "no yt-dlp copy of the installer in $DATA_DIR"
	TMP=$(mktemp -d)
	trap 'rm -rf "$TMP"' EXIT
	update_yt_dlp
	# the timer's unit then shows as failed (systemctl --user --failed); it tries again the next day
	[ "$YTDLP_KEPT" = 0 ] || exit 1
}

# The timer exists only when our yt-dlp copy does: the user's own yt-dlp is theirs to update.
install_update_timer() {
	if ! [ -x "$DATA_DIR/yt-dlp/yt-dlp" ]; then
		systemctl --user disable --now ytsprint-update.timer 2>/dev/null || true
		rm -f "$UNITS/ytsprint-update.service" "$UNITS/ytsprint-update.timer"
		return 0
	fi
	case $DATA_DIR in *[!A-Za-z0-9._/+-]*) die "cannot put $DATA_DIR in a systemd unit (unusual characters)" ;; esac
	mkdir -p "$UNITS"
	cat >"$UNITS/ytsprint-update.service" <<EOF
# written by ytsprint's install.sh
[Unit]
Description=Update ytsprint's copy of yt-dlp
After=network-online.target

[Service]
Type=oneshot
Environment=XDG_DATA_HOME=${DATA_DIR%/ytsprint}
ExecStart=/bin/sh $DATA_DIR/install.sh --update-yt-dlp
NoNewPrivileges=yes
EOF
	cat >"$UNITS/ytsprint-update.timer" <<EOF
# written by ytsprint's install.sh
[Unit]
Description=Daily update of ytsprint's copy of yt-dlp

[Timer]
OnCalendar=daily
RandomizedDelaySec=2h
Persistent=true

[Install]
WantedBy=timers.target
EOF
	systemctl --user daemon-reload
	systemctl --user enable --now ytsprint-update.timer 2>/dev/null || die "cannot enable ytsprint-update.timer"
	say "-> ytsprint-update.timer (daily)"
}

do_install() {
	check_system
	if ! { have systemctl && systemctl --user show-environment >/dev/null 2>&1; }; then
		die "needs a systemd user session (systemctl --user); distributions without systemd are not supported"
	fi
	[ -n "${XDG_RUNTIME_DIR:-}" ] || die "XDG_RUNTIME_DIR is not set — run this from your normal login session"
	have sha256sum || die "needs sha256sum (coreutils)"
	mpv_block_ok || die "$MPV_CONF: the ytsprint block is not closed ('$MARK_END' is missing); fix that first, nothing was changed"

	say "ytsprint installer. It will:"
	say "  - install ytsprint and yt (the terminal player) to $BIN_DIR"
	say "  - download yt-dlp and deno into $DATA_DIR if your system has no suitable ones,"
	say "    and keep that yt-dlp up to date with a daily systemd user timer"
	say "  - set up and start the systemd user service ytsprint-jsd"
	say "  - add a [yt] profile to $MPV_CONF"
	pkgs=''
	if [ "$PACKAGES" = 1 ]; then
		pkgs=$(missing_packages)
		cmd=$(package_command "$pkgs")
		if [ -n "$pkgs" ] && [ -n "$cmd" ]; then
			say "  - install $pkgs from your distribution: sudo $cmd (asks for your password)"
		fi
	fi
	ask "Continue?" || exit 1
	# shellcheck disable=SC2086 # word splitting of the package list is intended
	[ -z "$pkgs" ] || install_packages $pkgs

	TMP=$(mktemp -d)
	trap 'rm -rf "$TMP"' EXIT

	step "ytsprint and yt"
	mkdir -p "$BIN_DIR" "$DATA_DIR"
	if [ -n "$LOCAL" ]; then
		cp "$LOCAL/ytsprint" "$LOCAL/yt" "$LOCAL/install.sh" "$TMP/"
		say "from $LOCAL"
	else
		if [ "$VERSION" = latest ]; then
			base=https://github.com/$REPO/releases/latest/download
		else
			base=https://github.com/$REPO/releases/download/$VERSION
		fi
		asset=ytsprint-$ARCH-linux
		fetch "$base/SHA256SUMS" "$TMP/SHA256SUMS"
		fetch "$base/$asset" "$TMP/ytsprint"
		verify "$TMP/ytsprint" "$asset" "$TMP/SHA256SUMS"
		for f in yt install.sh; do
			fetch "$base/$f" "$TMP/$f"
			verify "$TMP/$f" "$f" "$TMP/SHA256SUMS"
		done
		say "downloaded $asset, yt and install.sh ($VERSION), checksums OK"
	fi
	chmod 755 "$TMP/ytsprint" "$TMP/yt"
	place "$TMP/ytsprint" "$YTS"
	place "$TMP/install.sh" "$DATA_DIR/install.sh"
	say "-> $YTS"
	if [ -e "$YT" ] && ! ours "$YT"; then
		say "$YT is another program (not ytsprint's yt); left unchanged, so the \`yt\` player is not installed"
	else
		place "$TMP/yt" "$YT"
		say "-> $YT"
		other=$(command -v yt || true)
		if [ -n "$other" ] && [ "$other" != "$YT" ]; then
			say "Note: \`yt\` in your PATH is $other; run $YT, or put $BIN_DIR earlier in PATH"
		fi
	fi

	# yt-dlp: our own copy is kept up to date; otherwise only when no usable yt-dlp is found
	step "yt-dlp (with the ejs solver)"
	if [ -x "$DATA_DIR/yt-dlp/yt-dlp" ] || ! "$YTS" doctor yt-dlp >/dev/null 2>&1; then
		update_yt_dlp
	fi
	install_update_timer
	"$YTS" doctor yt-dlp || die "yt-dlp check failed"

	step "deno"
	own=$DATA_DIR/deno/deno
	if [ -x "$own" ] || ! "$YTS" doctor deno >/dev/null 2>&1; then
		tag=$(latest_tag denoland/deno)
		if [ -x "$own" ] && "$own" --version 2>/dev/null | grep -q "^deno ${tag#v} "; then
			say "$own is up to date ($tag)"
		else
			asset=deno-$ARCH-unknown-linux-gnu.zip
			say "downloading deno $tag ($asset, ~45 MB)"
			fetch "https://github.com/denoland/deno/releases/download/$tag/$asset" "$TMP/deno.zip"
			fetch "https://github.com/denoland/deno/releases/download/$tag/$asset.sha256sum" "$TMP/deno.sums"
			verify "$TMP/deno.zip" "$asset" "$TMP/deno.sums"
			mkdir -p "$DATA_DIR"
			rm -rf "$DATA_DIR/deno.new"
			unzip_to "$TMP/deno.zip" "$DATA_DIR/deno.new"
			chmod 755 "$DATA_DIR/deno.new/deno"
			rm -rf "$DATA_DIR/deno"
			mv "$DATA_DIR/deno.new" "$DATA_DIR/deno"
			say "-> $own"
		fi
	fi
	"$YTS" doctor deno || die "deno check failed"

	step "service ytsprint-jsd"
	"$YTS" install-service
	# wait until the restarted service answers (its old socket file may still be there for a moment)
	i=0
	while ! "$YTS" doctor service >/dev/null 2>&1 && [ $i -lt 50 ]; do
		sleep 0.1
		i=$((i + 1))
	done

	step "mpv profile [yt]"
	mkdir -p "$(dirname "$MPV_CONF")"
	[ -e "$MPV_CONF" ] || : >"$MPV_CONF.created-by-ytsprint"
	touch "$MPV_CONF"
	remove_mpv_block >"$TMP/mpv.conf"
	if grep -q '^[[:space:]]*\[yt\][[:space:]]*$' "$TMP/mpv.conf"; then
		say "$MPV_CONF already has your own [yt] profile; left unchanged."
		say "For ytsprint it needs: script-opts-append=ytdl_hook-ytdl_path=$YTS"
	else
		[ -f "$MPV_CONF.created-by-ytsprint" ] || [ -f "$MPV_CONF.before-ytsprint" ] ||
			cp "$MPV_CONF" "$MPV_CONF.before-ytsprint"
		{
			cat "$TMP/mpv.conf"
			# profiles must come after the top-level options, so the block goes at the end
			[ -s "$TMP/mpv.conf" ] && echo
			echo "$MARK_BEGIN (written by install.sh; rerun it to update, --uninstall to remove)"
			echo "[yt]"
			echo "profile-desc=YouTube audio via ytsprint"
			echo "video=no"
			echo "ytdl-format=bestaudio/best"
			echo "script-opts-append=ytdl_hook-try_ytdl_first=yes"
			echo "script-opts-append=ytdl_hook-ytdl_path=$YTS"
			echo "ytdl-raw-options-append=cookies-from-browser=firefox"
			echo "$MARK_END"
		} >"$TMP/mpv.conf.new"
		cat "$TMP/mpv.conf.new" >"$MPV_CONF" # in place: mpv.conf may be a symlink (dotfiles)
		say "-> $MPV_CONF"
	fi

	step "check"
	"$YTS" doctor && ok=1 || ok=0

	missing=$(missing_packages)
	if [ -n "$missing" ]; then
		cmd=$(package_command "$missing")
		say ""
		say "Still missing: $missing. Install with:"
		say "  ${cmd:+sudo }${cmd:-(your package manager)}"
		missing=" $missing"
	fi

	say ""
	if [ "$ok" = 1 ] && [ -z "$missing" ]; then
		say "Done. Play something:  yt <words>     (yt -h for more)"
	elif [ "$ok" = 1 ]; then
		say "Installed; after installing$missing, play something:  yt <words>"
	else
		say "Installed, but fix the FAIL lines above (then: $YTS doctor)."
	fi
	case ":$PATH:" in
	*":$BIN_DIR:"*) ;;
	*) say "Note: $BIN_DIR is not in your PATH; add it to run \`yt\` and \`ytsprint\` by name (mpv does not need it)." ;;
	esac
}

main "$@"
