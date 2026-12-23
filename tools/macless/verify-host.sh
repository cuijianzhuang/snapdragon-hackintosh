#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# verify-host.sh: read-only preflight for the macless install (docs/zh-CN/macless-install.md).
# Checks this host can run build-disk-linux.sh and shows the target partition candidates.
# It NEVER writes to any disk, never loads modules, never installs anything: the dd commands
# at the end are printed for you to run by hand after re-checking the partition numbers.
#
#   tools/macless/verify-host.sh [--disk /dev/nvme0n1] [--out DIR] [--password-file FILE]
#
# Exit: 0 all hard checks pass, 1 a hard check failed, 2 wrong usage.
set -uo pipefail
DISK=/dev/nvme0n1; OUT=$HOME/macless-out; PWFILE=
while [ $# -gt 0 ]; do
  case "$1" in
    --disk) DISK=${2:?}; shift 2;;
    --out) OUT=${2:?}; shift 2;;
    --password-file) PWFILE=${2:?}; shift 2;;
    -h|--help) sed -n '3,/^set /{/^#/!d;s/^# \{0,1\}//;p;}' "$0"; exit 0;;
    *) echo "verify-host: unknown option $1 (try --help)" >&2; exit 2;;
  esac
done
fail=0
ok()   { echo "OK   $*"; }
bad()  { echo "FAIL $*"; fail=1; }
warn() { echo "WARN $*"; }

# 1. architecture: the disk is assembled on the Yoga itself, aarch64 Linux
arch=$(uname -m)
if [ "$arch" = aarch64 ]; then ok "architecture $arch"; else bad "architecture $arch, need aarch64 (run this on the Yoga's Linux)"; fi

# 2. kernel + headers (apfs.ko is built for the running kernel in the deps stage)
krel=$(uname -r); echo "     kernel $krel, page size $(getconf PAGESIZE 2>/dev/null || echo '?')"
if [ -d "/lib/modules/$krel/build" ]; then ok "kernel headers /lib/modules/$krel/build"
else bad "kernel headers missing: install linux-headers-$krel (or use --install-deps)"; fi
# apfs.ko compilability is only graded, not attempted: a real build needs the fetched driver tree.
if command -v gcc >/dev/null && command -v make >/dev/null; then ok "gcc/make present (apfs.ko build not attempted here)"
else bad "gcc/make missing (build-essential)"; fi

# 3. tools build-disk-linux.sh needs
for t in git python3 curl rsync sgdisk flock losetup modinfo lsmod df stat; do
  if command -v "$t" >/dev/null; then ok "tool $t"; else bad "tool $t missing"; fi
done
if python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' 2>/dev/null; then ok "python3 >= 3.10"
else bad "python3 older than 3.10"; fi

# 4. passwordless sudo (the build calls sudo -n); only probed, nothing run as root
if sudo -n true 2>/dev/null; then ok "sudo -n works"; else warn "sudo -n failed: the build needs passwordless sudo"; fi

# 5. free space: work dir peaks around 28 GB, mac.img is sparse (~24 GB actual)
probe=$OUT; while [ ! -d "$probe" ] && [ "$probe" != / ]; do probe=$(dirname "$probe"); done
free=$(df -BG --output=avail "$probe" 2>/dev/null | tail -1 | tr -dc 0-9)
if [ -n "$free" ] && [ "$free" -ge 30 ]; then ok "free space ${free} GB at $probe (>= 30 GB)"
else bad "free space ${free:-?} GB at $probe, need >= 30 GB for the ~28 GB peak"; fi

# 6. password file permissions, if given
if [ -n "$PWFILE" ]; then
  if [ -f "$PWFILE" ]; then
    perm=$(stat -c %a "$PWFILE")
    if [ "$perm" = 600 ]; then ok "password file permissions 600"; else bad "password file permissions $perm, need 600"; fi
  else bad "password file $PWFILE not found"; fi
fi

# 7. target partitions, read-only: APFS (pA) immediately followed by 501 MiB iSC (pI)
if [ -b "$DISK" ]; then
  echo "     partitions on $DISK (read-only):"
  lsblk -o NAME,SIZE,PARTTYPENAME,PARTLABEL "$DISK" 2>/dev/null | sed 's/^/       /' || warn "lsblk failed on $DISK"
  if command -v sgdisk >/dev/null; then sgdisk -p "$DISK" 2>/dev/null | sed 's/^/       /' || warn "sgdisk -p failed on $DISK (may need root to read)"; fi
  warn "confirm by eye: pA = APFS partition, pI = the 501 MiB partition right after it"
else
  warn "$DISK is not a block device here (expected on a non-Yoga host); partition check skipped"
fi

echo
echo "Write step (printed only, NOT executed; re-check partition numbers first):"
echo "  sudo losetup -Pf --show $OUT/mac.img   # assume it prints /dev/loop0"
echo "  sudo dd if=/dev/loop0p1 of=${DISK}pA bs=4M conv=fsync status=progress"
echo "  sudo dd if=/dev/loop0p2 of=${DISK}pI bs=4M conv=fsync status=progress"
echo "  sudo losetup -d /dev/loop0"
[ "$fail" = 0 ] && echo "verify-host: all hard checks pass" || echo "verify-host: hard checks FAILED above"
exit "$fail"
