#!/bin/sh
# WORK=... vm.sh <distro> <command...>: ssh into the test VM as tester (IP from libvirt's DHCP leases)
d=$1; shift
ip=$(virsh -c qemu:///system domifaddr "ytsprint-test-$d" 2>/dev/null | awk '/ipv4/ {sub(/\/.*/, "", $4); print $4; exit}')
[ -n "$ip" ] || { echo "no IP yet for $d" >&2; exit 255; }
# -F none: the personal ssh config (e.g. KexAlgorithms) must not decide whether a VM is reachable
exec ssh -F none -o LogLevel=ERROR -i "$WORK/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o BatchMode=yes "tester@$ip" "$@"
