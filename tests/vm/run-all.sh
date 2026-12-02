#!/bin/sh
# Full VM test cycle for each distro: create the VM, wait for cloud-init, tests before reboot, shutdown + start,
# tests after reboot, delete the VM and its disks. Results in $WORK/<distro>.out.
#
#   tests/vm/run-all.sh WORK [distro...]      (default: ubuntu debian fedora arch, one at a time)
#
# WORK needs: <distro>.img (cloud images, qcow2), ytsprint (static binary). Uses libvirt (qemu:///system, network
# and pool "default"), virt-install, ssh, python3; no root, no graphics. VMs are named ytsprint-test-<distro>.
set -u
HERE=$(dirname "$(readlink -f "$0")")
REPO=$(readlink -f "$HERE/../..")
WORK=$(readlink -f "$1") || exit 1
shift
export WORK
C="virsh -c qemu:///system"
cd "$WORK" || exit 1

[ -f key ] || ssh-keygen -q -t ed25519 -N '' -C ytsprint-vm-test -f key
rm -rf local && mkdir local && cp ytsprint "$REPO/yt" "$REPO/install.sh" local/ || exit 1
python3 - <<'EOF' || exit 1
# synthetic Firefox databases: "fake" looks logged in to YouTube, "empty" does not
import os, sqlite3
for name, rows in (("fake", ["LOGIN_INFO", "SAPISID"]), ("empty", [])):
    f = name + "-cookies.sqlite"
    if os.path.exists(f):
        os.remove(f)
    db = sqlite3.connect(f)
    db.execute("CREATE TABLE moz_cookies (id INTEGER PRIMARY KEY, originAttributes TEXT NOT NULL DEFAULT '', name TEXT, "
               "value TEXT, host TEXT, path TEXT, expiry INTEGER, lastAccessed INTEGER, creationTime INTEGER, "
               "isSecure INTEGER, isHttpOnly INTEGER)")
    for n in rows:
        db.execute("INSERT INTO moz_cookies (name, value, host, path, expiry, lastAccessed, creationTime, isSecure, "
                   "isHttpOnly) VALUES (?, 'test', '.youtube.com', '/', 4102444800, 1, 1, 1, 0)", (n,))
    db.commit()
    db.close()
EOF

cleanup() { # of the current $d / $b
	$C destroy ytsprint-test-$d >/dev/null 2>&1; $C undefine ytsprint-test-$d --remove-all-storage >/dev/null 2>&1
	$C vol-delete --pool default $b >/dev/null 2>&1
}

cycle() {
	d=$1; o=$WORK/$d.out; : >"$o"
	b=ytsprint-base-$d.qcow2
	sed "s|@KEY@|$(cat key.pub)|" "$HERE/ud-$d.yaml" >"ud-$d.yaml"
	$C vol-create-as default $b "$(stat -c %s $d.img)" --format qcow2 >/dev/null && $C vol-upload --pool default $b $d.img &&
	$C vol-create-as default ytsprint-$d.qcow2 12G --format qcow2 --backing-vol $b --backing-vol-format qcow2 >/dev/null &&
	virt-install --connect qemu:///system --name ytsprint-test-$d --memory 2048 --vcpus 2 --import \
		--disk vol=default/ytsprint-$d.qcow2,bus=virtio --osinfo detect=on,require=off \
		--network network=default,model=virtio --graphics none --video none --sound none --noautoconsole \
		--cloud-init user-data="$WORK/ud-$d.yaml" >/dev/null 2>&1 || { echo "VM creation failed" >>"$o"; cleanup; return; }
	t=0; until r=$("$HERE/vm.sh" $d cat /var/lib/ytsprint-ready 2>/dev/null) || [ $t -ge 360 ]; do sleep 5; t=$((t+1)); done
	echo "setup exit=${r:-timeout} after ~$((t*5))s" >>"$o"
	if [ "$r" != 0 ]; then
		"$HERE/vm.sh" $d 'cloud-init status --long; tail -15 /var/log/ytsprint-setup.log; ps -eo etime,args | grep -E "dnf|apt|pacman" | head' >>"$o" 2>&1
	fi
	if [ "$r" = 0 ]; then
		cp "$HERE/tests.sh" . && tar cf - local fake-cookies.sqlite empty-cookies.sqlite tests.sh | "$HERE/vm.sh" $d 'tar xf -'
		"$HERE/vm.sh" $d 'sh tests.sh before-reboot' >>"$o" 2>&1
		$C shutdown ytsprint-test-$d >/dev/null; t=0
		until $C domstate ytsprint-test-$d | grep -q "shut off" || [ $t -ge 60 ]; do sleep 2; t=$((t+1)); done
		$C start ytsprint-test-$d >/dev/null; t=0
		until "$HERE/vm.sh" $d true 2>/dev/null || [ $t -ge 60 ]; do sleep 5; t=$((t+1)); done
		echo "--- after reboot" >>"$o"; "$HERE/vm.sh" $d 'sh tests.sh after-reboot' >>"$o" 2>&1
	fi
	cleanup
	echo "--- VM removed" >>"$o"
}
for d in "${@:-ubuntu debian fedora arch}"; do for x in $d; do cycle "$x"; done; done
grep -H -E '^(FAIL|RESULT|VM creation|setup)' ./*.out
# both phases of every distro must have finished without a failure
for o in ./*.out; do [ "$(grep -c '^RESULT: 0 failed' "$o")" = 2 ] || exit 1; done
echo "all passed"
