#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# Exercise the opt-in compressed backing path on a disposable zram/loop pair.
set -eu

SKIP=4
id=
loop=
tmp=
sys=

cleanup()
{
	if [ -n "$sys" ] && [ -e "$sys/reset" ]; then
		echo 1 > "$sys/reset" 2>/dev/null || true
	fi
	if [ -n "$id" ]; then
		echo "$id" > /sys/class/zram-control/hot_remove 2>/dev/null || true
	fi
	if [ -n "$loop" ]; then
		losetup -d "$loop" 2>/dev/null || true
	fi
	if [ -n "$tmp" ]; then
		rm -rf "$tmp"
	fi
}
trap cleanup EXIT

skip()
{
	echo "SKIP: $*"
	exit "$SKIP"
}

[ "$(id -u)" -eq 0 ] || skip "root required"
[ "$(getconf PAGESIZE)" -eq 4096 ] || skip "4 KiB pages required"
if [ ! -r /sys/class/zram-control/hot_add ]; then
	command -v modprobe >/dev/null || skip "zram device control unavailable"
	modprobe zram num_devices=0 || skip "zram module unavailable"
fi
[ -r /sys/class/zram-control/hot_add ] || skip "zram device control unavailable"
command -v losetup >/dev/null || skip "losetup required"
command -v truncate >/dev/null || skip "truncate required"

id=$(cat /sys/class/zram-control/hot_add)
sys="/sys/block/zram$id"
[ -e "$sys/compressed_writeback" ] || skip "compressed writeback unavailable"
tmp=$(mktemp -d)
# Create a private device node rather than relying on udev ordering.
IFS=: read -r major minor < "$sys/dev"
mknod "$tmp/zram" b "$major" "$minor"
truncate -s 16M "$tmp/backing"
loop=$(losetup --find --show "$tmp/backing") || skip "no free loop device"

[ "$(cat "$sys/compressed_writeback")" = 0 ]
echo 1 > "$sys/compressed_writeback"
echo "$loop" > "$sys/backing_dev"
echo 16M > "$sys/disksize"
if echo 0 > "$sys/compressed_writeback" 2>/dev/null; then
	echo "FAIL: mode changed after initialization"
	exit 1
fi

# A repeated non-uniform 256-byte pattern compresses, but is not SAME.
dd if=/dev/urandom of="$tmp/pattern" bs=256 count=1 status=none
for i in $(seq 1 16); do cat "$tmp/pattern"; done > "$tmp/expected"
# The second page is incompressible and should take the raw readback path.
dd if=/dev/urandom bs=4096 count=1 status=none >> "$tmp/expected"
dd if="$tmp/expected" of="$tmp/zram" bs=4096 count=2 oflag=direct status=none

echo all > "$sys/idle"
echo idle > "$sys/writeback"
read -r blocks reads writes < "$sys/bd_stat"
[ "$blocks" -ge 2 ] && [ "$writes" -ge 2 ]
dd if="$tmp/zram" of="$tmp/actual" bs=4096 count=2 iflag=direct status=none
cmp "$tmp/expected" "$tmp/actual"
read -r blocks reads writes < "$sys/bd_stat"
[ "$reads" -ge 2 ]

# Reuse a previously written-back slot, then write it back again.
dd if=/dev/urandom of="$tmp/replacement" bs=4096 count=1 status=none
dd if="$tmp/replacement" of="$tmp/zram" bs=4096 count=1 oflag=direct status=none
echo page_index=0 > "$sys/writeback"
dd if="$tmp/zram" of="$tmp/actual" bs=4096 count=1 iflag=direct status=none
cmp "$tmp/replacement" "$tmp/actual"

echo 1 > "$sys/reset"
[ "$(cat "$sys/compressed_writeback")" = 0 ]
echo "PASS: compressed and raw readback, slot reuse, and reset"
