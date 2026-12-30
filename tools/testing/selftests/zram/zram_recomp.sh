#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# Optional secondary compression and age tracking, on a disposable device.
set -eu

id=
sys=
tmp=
loop=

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
	exit 4
}

[ "$(id -u)" -eq 0 ] || skip "root required"
[ "$(getconf PAGESIZE)" -eq 4096 ] || skip "4 KiB pages required"
command -v python3 >/dev/null || skip "python3 required"
if [ ! -r /sys/class/zram-control/hot_add ]; then
	modprobe zram num_devices=0 || skip "zram unavailable"
fi
id=$(cat /sys/class/zram-control/hot_add)
sys="/sys/block/zram$id"
[ -e "$sys/recomp_algorithm" ] || skip "secondary compression unavailable"
[ -e "$sys/idle_age_tracking" ] || skip "age tracking unavailable"
tmp=$(mktemp -d)
IFS=: read -r major minor < "$sys/dev"
mknod "$tmp/zram" b "$major" "$minor"

[ "$(cat "$sys/idle_age_tracking")" = 0 ]
[ "$(cat "$sys/recomp_algorithm")" = none ]
echo lz4 > "$sys/comp_algorithm" || skip "lz4 unavailable"
echo algo=zstd > "$sys/recomp_algorithm" || skip "zstd unavailable"
echo 1 > "$sys/idle_age_tracking"
if [ -e "$sys/compressed_writeback" ] && command -v losetup >/dev/null; then
	truncate -s 16M "$tmp/backing"
	loop=$(losetup --find --show "$tmp/backing") || loop=
	if [ -n "$loop" ]; then
		echo 1 > "$sys/compressed_writeback"
		echo "$loop" > "$sys/backing_dev"
	fi
fi
echo 16M > "$sys/disksize"

# Build varied, compressible but non-SAME pages; LZ4 and ZSTD should differ.
python3 - "$tmp/expected" <<'PYTHON'
import random
import sys
random.seed(86)
words = ["red", "orange", "yellow", "green", "blue", "violet",
         "one", "two", "three", "four", "five", "six", "seven",
         "eight", "nine", "ten", "north", "south", "east", "west"]
with open(sys.argv[1], "wb") as f:
    for _ in range(32):
        data = " ".join(random.choices(words, k=1500)).encode()
        f.write(data[:4096])
PYTHON
dd if="$tmp/expected" of="$tmp/zram" bs=4096 count=32 oflag=direct status=none
read -r _ before _ < "$sys/mm_stat"

# An impossible age must not select any pages, even at the integer limit.
echo 18446744073709551615 > "$sys/idle"
echo type=idle > "$sys/recompress"
read -r _ unchanged _ < "$sys/mm_stat"
[ "$unchanged" = "$before" ]

sleep 2
echo 1 > "$sys/idle"
echo type=idle > "$sys/recompress"
read -r _ after _ < "$sys/mm_stat"
[ "$after" -lt "$before" ] || { echo "FAIL: no compression gain"; exit 1; }
dd if="$tmp/zram" of="$tmp/actual" bs=4096 count=32 iflag=direct status=none
cmp "$tmp/expected" "$tmp/actual"

if [ -n "$loop" ]; then
	# This also tests a secondary-compressed page surviving compressed WB.
	echo all > "$sys/idle"
	echo idle > "$sys/writeback"
	read -r blocks _ _ < "$sys/bd_stat"
	[ "$blocks" -ge 32 ]
	dd if="$tmp/zram" of="$tmp/actual" bs=4096 count=32 iflag=direct status=none
	cmp "$tmp/expected" "$tmp/actual"
fi

echo 1 > "$sys/reset"
[ "$(cat "$sys/idle_age_tracking")" = 0 ]
[ "$(cat "$sys/recomp_algorithm")" = none ]
echo "PASS: aged idle cutoff, recompression, readback and reset"
