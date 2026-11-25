#!/bin/sh
# ytsprint end-to-end tests in a VM, run over ssh as a normal user (terminal only: mpv without video, ao=null).
#   sh tests.sh before-reboot | after-reboot
# Prints PASS/FAIL per check and "RESULT: n failed".
#
# The VM has no real YouTube account. Playback therefore goes through a test-only mpv shim that drops
# cookies-from-browser (ytsprint then plays anonymously, with the pre-roll wait); the Firefox checks use
# synthetic cookies.sqlite files (fake-cookies = "logged in", empty-cookies = Firefox without a login).
set -u
cd "$HOME" || exit 1
Y=$HOME/.local/bin/ytsprint
YT=$HOME/.local/bin/yt
LOG=$HOME/.local/state/ytsprint/log
VIDEO='https://www.youtube.com/watch?v=dQw4w9WgXcQ'
PLAYLIST='https://www.youtube.com/playlist?list=PLbpi6ZahtOH4cg45WlyD_o0zX6qYUmJk_'
LIVE='https://www.youtube.com/watch?v=4t4AQ15yj1M'
INSTALL='cat local/install.sh | sh -s -- --yes --local ./local'
FAILED=0

check() { # name command...
	name=$1
	shift
	if "$@" >/tmp/t.out 2>&1; then
		echo "PASS $name"
	else
		echo "FAIL $name"
		tail -6 /tmp/t.out | sed 's/^/     | /'
		FAILED=$((FAILED + 1))
	fi
}

firefox_profile() { # fake | empty | none
	rm -rf .mozilla .config/mozilla
	[ "$1" = none ] && return
	mkdir -p .config/mozilla/firefox/t.default-release
	cp "$1-cookies.sqlite" .config/mozilla/firefox/t.default-release/cookies.sqlite
}

before_reboot() {
	printf 'tools:'
	for t in curl wget unzip python3 mpv fzf; do command -v $t >/dev/null && printf ' %s' $t; done
	printf ' | %s\n' "$(mpv --version | head -1 | cut -d' ' -f1-2)"
	mkdir -p .config/mpv
	printf 'volume=70\nao=null\nend=3\n[other]\nmute=yes\n' >.config/mpv/mpv.conf
	cp .config/mpv/mpv.conf mpv.conf.orig

	# --- install (piped like curl | sh), no Firefox yet
	check "install (piped like curl | sh)" sh -c "$INSTALL >install.log 2>&1"
	for c in yt-dlp updates deno service mpv; do check "doctor $c" "$Y" doctor $c; done
	check "doctor firefox fails without Firefox" sh -c "! '$Y' doctor firefox"
	check "installer without Firefox: says to fix the FAIL lines" grep -q 'fix the FAIL lines' install.log
	firefox_profile empty
	check "doctor firefox fails when not logged in" sh -c "'$Y' doctor firefox | grep -q '^FAIL firefox.*not logged in'"
	firefox_profile fake
	check "doctor firefox finds a logged-in XDG profile" "$Y" doctor firefox
	if command -v fzf >/dev/null; then
		check "doctor fzf" "$Y" doctor fzf
		check "installer, all ready: says how to play" sh -c "$INSTALL >rerun1.log 2>&1; grep -q 'Done. Play something:  yt <words>' rerun1.log"
	else
		check "doctor fzf warns when missing" sh -c "'$Y' doctor fzf | grep -q '^WARN fzf'"
		check "installer without fzf: prints the install command" sh -c "$INSTALL >rerun1.log 2>&1; grep -q 'Still missing: fzf' rerun1.log && grep -qE 'sudo (apt install|dnf install|pacman -S|zypper install) fzf' rerun1.log"
	fi
	firefox_profile none

	# --- playback, anonymous (the test shim drops the Firefox cookies; see the header)
	mkdir -p shim
	printf '#!/bin/sh\nexec /usr/bin/mpv "$@" --ytdl-raw-options-remove=cookies-from-browser\n' >shim/mpv
	chmod +x shim/mpv
	PATH="$HOME/shim:$PATH"
	export PATH

	check "stream URL" sh -c "YTSPRINT_NO_WAIT=1 '$Y' --url dQw4w9WgXcQ | grep -q '^https://.*googlevideo.com/videoplayback'"
	check "search returns 3 rows" sh -c "'$Y' search 3 'lofi hip hop' | awk -F'\t' 'NF == 3' | wc -l | grep -qx 3"
	check "playlist JSON (mpv's arguments)" sh -c "'$Y' --no-warnings -J --flat-playlist --format bestaudio -- '$PLAYLIST' | grep -q '\"ie_key\": *\"Youtube\"'"
	check "mpv plays a video" sh -c "timeout 120 mpv --profile=yt '$VIDEO' 2>&1 | grep -q 'Exiting... (End of file)'"
	check "mpv used ytsprint itself (not routed to yt-dlp)" sh -c "grep -q ' ok dQw4w9WgXcQ cookies=false' '$LOG' && ! grep -q 'arguments not handled' '$LOG'"
	check "mpv plays playlist entries" sh -c "timeout 90 mpv --profile=yt --end=2 '$PLAYLIST' >mpv-pl.log 2>&1; [ \$(grep -c '^Playing: https://www.youtube.com/watch' mpv-pl.log) -ge 2 ] && grep -q ' ok playlist ' '$LOG'"
	check "live stream routed to yt-dlp" sh -c "'$Y' --no-warnings -J --flat-playlist --format bestaudio -- '$LIVE' | grep -q '\"is_live\": *true' && grep -q 'yt-dlp 4t4AQ15yj1M' '$LOG'"

	check "yt -h" sh -c "'$YT' -h | grep -q 'resume what you played last'"
	check "yt <URL> plays and records history" sh -c "timeout 120 '$YT' '$VIDEO' >yt1.log 2>&1 </dev/null; grep -q 'Exiting... (End of file)' yt1.log && grep -q 'dQw4w9WgXcQ' .local/state/yt/history"
	if command -v fzf >/dev/null; then
		check "yt -d <words> plays the picks (fzf --filter)" sh -c "FZF_DEFAULT_OPTS='--filter=Rani' timeout 300 '$YT' -d hania rani >yt2.log 2>&1 </dev/null; grep -q 'Exiting... (End of file)' yt2.log && ! grep -q 'ytsprint:' yt2.log && [ \$(wc -l <.local/state/yt/history) -ge 2 ]"
		check "yt -H plays from the history (fzf --filter)" sh -c "FZF_DEFAULT_OPTS='--filter=dQw4w9WgXcQ' timeout 120 '$YT' -H >yt3.log 2>&1 </dev/null; grep -q 'Rick Astley' yt3.log && grep -q 'Exiting... (End of file)' yt3.log && tail -1 .local/state/yt/history | grep -q dQw4w9WgXcQ"
	else
		check "yt <words> without fzf says what is missing" sh -c "! '$YT' hania rani >yt2.log 2>&1 && grep -q 'needs fzf' yt2.log"
	fi
	check "yt resumes the last one" sh -c "timeout 120 '$YT' >yt4.log 2>&1 </dev/null; grep -q 'Resuming' yt4.log && grep -q 'Exiting... (End of file)' yt4.log"

	check "yt-dlp copy: update timer active" systemctl --user is-active ytsprint-update.timer
	check "yt-dlp copy: update service runs" systemctl --user start ytsprint-update.service
	check "yt-dlp copy: an older version is updated, the previous one kept" sh -c "cd .local/share/ytsprint && cur=\$(readlink yt-dlp) && mv \$cur yt-dlp-2000.01.01 && ln -sfn yt-dlp-2000.01.01 yt-dlp && rm yt-dlp/yt-dlp && printf '#!/bin/sh\necho 2000.01.01\n' >yt-dlp/yt-dlp && chmod +x yt-dlp/yt-dlp && systemctl --user start ytsprint-update.service && [ \$(readlink yt-dlp) = \$cur ] && [ -d yt-dlp-2000.01.01 ]"
	check "search after the yt-dlp swap" sh -c "'$Y' search 1 'lofi' | grep -q ."
	check "mpv.conf: an unclosed block stops the installer, nothing changed" sh -c "cp .config/mpv/mpv.conf c.bak; grep -v '^# <<<' c.bak >.config/mpv/mpv.conf; printf '[mine]\nmute=yes\n' >>.config/mpv/mpv.conf; cp .config/mpv/mpv.conf c.open; ! sh -c \"$INSTALL\" >unclosed.log 2>&1 && grep -q 'not closed' unclosed.log && cmp .config/mpv/mpv.conf c.open; r=\$?; cp c.bak .config/mpv/mpv.conf; exit \$r"
	check "rerun: nothing downloaded, one [yt] block" sh -c "$INSTALL >rerun.log 2>&1 && ! grep -q downloading rerun.log && [ \"\$(grep -c '^# >>> ytsprint' .config/mpv/mpv.conf)\" = 1 ] && [ \"\$(grep -c '^\[yt\]' .config/mpv/mpv.conf)\" = 1 ]"
	check "no ERROR in the ytsprint log" sh -c "! grep ERROR '$LOG'"
}

after_reboot() {
	check "service started by itself after reboot + login" systemctl --user is-active ytsprint-jsd
	check "doctor service" "$Y" doctor service
	check "stream URL after reboot" sh -c "YTSPRINT_NO_WAIT=1 '$Y' --url dQw4w9WgXcQ | grep -q '^https://.*googlevideo.com/videoplayback'"
	check "uninstall" sh local/install.sh --uninstall --yes
	check "uninstall: files gone" sh -c '! ls .local/bin/yt .local/bin/ytsprint .local/share/ytsprint .config/systemd/user/ytsprint-jsd.service .config/systemd/user/ytsprint-update.timer .cache/ytsprint .local/state/ytsprint 2>/dev/null | grep -q .'
	check "uninstall: service gone" sh -c '! systemctl --user is-active ytsprint-jsd'
	check "uninstall: mpv.conf byte-identical to the original" cmp .config/mpv/mpv.conf mpv.conf.orig
	check "uninstall: no leftovers next to mpv.conf" sh -c '! ls .config/mpv/*ytsprint* 2>/dev/null | grep -q .'
	check "uninstall: yt history kept" test -s .local/state/yt/history
	rm -f .config/mpv/mpv.conf
	check "install + uninstall without an mpv.conf leaves none" sh -c "sh local/install.sh --yes --local ./local >nomc.log 2>&1 && grep -q '^\[yt\]' .config/mpv/mpv.conf && sh local/install.sh --uninstall --yes >>nomc.log && ! ls .config/mpv/* 2>/dev/null | grep -q ."
	printf '#!/bin/sh\necho foreign\n' >.local/bin/yt
	chmod +x .local/bin/yt
	check "install leaves another program's yt alone" sh -c "sh local/install.sh --yes --local ./local >foreign.log 2>&1; grep -q 'another program' foreign.log && [ \"\$(.local/bin/yt)\" = foreign ]"
	check "uninstall leaves another program's yt alone" sh -c "sh local/install.sh --uninstall --yes >/dev/null && [ \"\$(.local/bin/yt)\" = foreign ]"
}

case ${1:-} in
before-reboot) before_reboot ;;
after-reboot) after_reboot ;;
*) echo "usage: sh tests.sh before-reboot|after-reboot" >&2; exit 2 ;;
esac
echo "RESULT: $FAILED failed"
[ "$FAILED" = 0 ]
