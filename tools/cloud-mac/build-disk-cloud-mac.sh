#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# build-disk-cloud-mac.sh: build the macOS system disk for Snapdragon-Hackintosh (Yoga Slim 7x / YOGA Air 14s,
# 83ED) on a rented, dedicated Apple Silicon Mac (e.g. a Scaleway Mac mini M4/512GB), following the official
# install.md section 4.2 flow end to end: tart restores the IPSW through Apple's own installer
# (Virtualization.framework), xnulinux's mk-macvm-disk.sh customises the Data volume, this script then applies
# the install.md section-8 fresh-disk checklist and packages mac.img for resumable transfer home.
# macOS comes from Apple's own update server, onto this rented host only; nothing Apple is stored in this
# repository, and nothing is uploaded anywhere by this script.
#
#   tools/cloud-mac/build-disk-cloud-mac.sh --out DIR [options] [STAGE...]
#
# Required:
#   --out DIR             work/output directory on the rented Mac (needs ~150 GB free on its volume)
# Options (each also as the environment variable in brackets):
#   --macos NAME          macOS build profile [X1E_CLOUD_MACOS, default 27.3-26C62; 27.3-26C60 also bundled].
#                         Profiles are shared with tools/macless (macos-<NAME>.json) so the IPSW URL/filesize
#                         never drift between the two paths. The trustcache and kernel built later on the Yoga
#                         must be made from the SAME build.
#   --vm-name NAME        tart VM name [X1E_CLOUD_VM, default x1e-mac]
#   --disk-size-gib N     tart VM disk size [X1E_CLOUD_DISK_GIB, default 100]. Must not exceed the APFS
#                         partition (pA) created in install.md section 3.
#   --gpu-bundle DIR      a prebuilt NativeAdrenoMetalV2.bundle to preset into Data (optional; without it the
#                         first boot uses the safe CPU-rendering entry and the bundle is installed later per
#                         install.md section 8). A bundle built by this repo's stage4 scripts or the fork's
#                         gpu-bundle Actions workflow both fit.
#   --absentd FILE        a prebuilt, signed x1e-absentd binary to preset (optional; on this Mac it can be
#                         built with tools/stage4-absentd/build.sh before running, then passed here)
#   --part-size SIZE      package split size for transfer [X1E_CLOUD_PART_SIZE, default 2G]
#   --force STAGE         run STAGE again even if it is done (repeatable)
#   --cleanup             delete the tart VM and the downloaded IPSW, then exit. Explicit only: the script
#                         never deletes them on its own. Run it after the transfer package is safely home,
#                         before deleting the rented machine.
#   -h, --help            this text
#
# Stages, in order; with none named, all run. Each is skipped when it is done and its check still passes, so a
# run that stopped can simply be started again with the same options.
#   preflight   host checks only, changes nothing: macOS host version must be >= the target macOS version
#               (Virtualization.framework cannot restore a guest newer than the host; upgrade the rented
#               host first and re-check), arm64, >=150 GB free, sudo usable without a password prompt
#               (mk-macvm-disk.sh uses sudo -n throughout).
#   deps        tart + zstd via Homebrew (prints the official Homebrew install command and stops if brew is
#               missing), and xnulinux cloned at a pinned commit for mk-macvm-disk.sh (GPL-2.0-only, fetched
#               and run, never vendored into this repository).
#   ipsw        downloads the profile's official IPSW from Apple with curl -C - (resumable), verifies the
#               exact filesize from the shared profile.
#   tart-create tart create --from-ipsw (Apple's installer builds the iSC/APFS/Recovery layout). Slow; the
#               stage is done when ~/.tart/vms/<name>/disk.img exists.
#   customize   SRC=<tart disk.img> OUT_DIR=<out>/customized mk-macvm-disk.sh (local user + autologin, Setup
#               Assistant done, cryptex merge, mac.conf ROOT_UUID/BOOT_UUID), then this script mounts the
#               Data volume and applies install.md section 8: watchdogd disabled (and the hosted-only
#               bluetooth/audio disables mk-macvm-disk.sh set are removed again -- this machine has that
#               hardware), WindowServer CAEnable*=0, SoftwareUpdate auto-update keys=0, optional GPU
#               bundle / x1e-absentd preset.
#   package     zstd-compresses mac.img (sparse-aware in effect: the zero regions compress away), splits it
#               into parts, writes SHA256SUMS + mac.conf + TRANSFER.md into <out>/transfer/.
#   report      prints the transfer commands (rsync/scp, resumable), verification, reassembly + dd reminder,
#               and the delete-the-rented-machine warning. Always runs.
#
# Identity note: no serial number / MLB / ECID is created or needed here. Machine identity is generated on the
# Yoga side (tools/gen-identity.py, install.md section 5) and never touches the rented Mac. Passwords are
# never taken on the command line; the local user mk-macvm-disk.sh creates is xnulinux's gui-user default --
# change it after first boot if you keep the disk.
#
# Exit: 0 done, 1 a stage or its check failed, 2 wrong usage or a missing input, 3 this host cannot.
# Errors go to stderr and say what to fix. Each stage's full output is in OUT/logs/STAGE.log.
#
# Status: written 2026-12-24, NOT yet verified on a real rented Mac. The pieces are the documented official
# flow (install.md 4.2, measured by the maintainer on a local Mac); the staging, section-8 fixups and
# packaging around them still need a first rented-machine run (see docs/zh-CN/cloud-mac-install.md).
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
PROG=build-disk-cloud-mac
STAGES="preflight deps ipsw tart-create customize package report"
XNULINUX_URL=https://github.com/AFK-surf/xnulinux.git
XNULINUX_COMMIT=4dd4027498bb24ceaf84b9903b94004a89b9d973

show_help() { sed -n '3,/^set /{/^#/!d;s/^# \{0,1\}//;p;}' "$0"; }
say() { echo "$PROG: $*"; }
err() { echo "$PROG: $*" >&2; }
die() { err "$1"; exit "${2:-1}"; }
usage_error() { err "$*"; err "try: $0 --help"; exit 2; }

OUT=${X1E_CLOUD_OUT:-}; MACOS=${X1E_CLOUD_MACOS:-27.3-26C62}; VM=${X1E_CLOUD_VM:-x1e-mac}
SIZE=${X1E_CLOUD_DISK_GIB:-100}; BUNDLE=${X1E_CLOUD_GPU_BUNDLE:-}; ABSENTD=${X1E_CLOUD_ABSENTD:-}
PART_SIZE=${X1E_CLOUD_PART_SIZE:-2G}; FORCE=" "; RUN=""; CLEANUP=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) show_help; exit 0;;
    --out) OUT=${2:?}; shift 2;;
    --macos) MACOS=${2:?}; shift 2;;
    --vm-name) VM=${2:?}; shift 2;;
    --disk-size-gib) SIZE=${2:?}; shift 2;;
    --gpu-bundle) BUNDLE=${2:?}; shift 2;;
    --absentd) ABSENTD=${2:?}; shift 2;;
    --part-size) PART_SIZE=${2:?}; shift 2;;
    --force) FORCE="$FORCE${2:?} "; shift 2;;
    --cleanup) CLEANUP=1; shift;;
    -*) usage_error "unknown option $1";;
    *) case " $STAGES " in *" $1 "*) RUN="$RUN $1";; *) usage_error "unknown stage '$1' (stages: $STAGES)";; esac; shift;;
  esac
done
[ -n "$OUT" ] || usage_error "--out DIR is required"
case "$SIZE" in ''|*[!0-9]*) usage_error "--disk-size-gib takes a whole number";; esac
{ [ "$SIZE" -ge 32 ] && [ "$SIZE" -le 480 ]; } || usage_error "--disk-size-gib must be between 32 and 480"
case "$VM" in ''|*[!A-Za-z0-9._-]*) usage_error "--vm-name takes letters, digits, dot, underscore, dash";; esac
for f in $FORCE; do case " $STAGES " in *" $f "*) ;; *) usage_error "--force: unknown stage '$f'";; esac; done
[ -n "$RUN" ] || RUN=$STAGES

PROFILE=$REPO/tools/macless/macos-$MACOS.json
[ -f "$PROFILE" ] || usage_error "no bundled profile for --macos $MACOS (looked for $PROFILE; bundled: 27.3-26C62, 27.3-26C60)"
command -v python3 >/dev/null || die "python3 is required (Xcode Command Line Tools provide it)" 3
PY=(python3 "$HERE/cloud_mac.py")
TARGET_VERSION=$("${PY[@]}" profile-field "$PROFILE" version) || die "cannot parse $PROFILE" 2
TARGET_BUILD=$("${PY[@]}" profile-field "$PROFILE" buildid) || die "cannot parse $PROFILE" 2
IPSW_URL=$("${PY[@]}" profile-field "$PROFILE" url) || die "cannot parse $PROFILE" 2
IPSW_SIZE=$("${PY[@]}" profile-field "$PROFILE" filesize) || die "cannot parse $PROFILE" 2
IPSW_NAME=$(basename "$IPSW_URL")

mkdir -p "$OUT/logs" "$OUT/.build-state" || die "cannot create $OUT" 2
OUT=$(cd "$OUT" && pwd); STATE=$OUT/.build-state
IPSW=$OUT/$IPSW_NAME
XNU=$OUT/xnulinux
CUSTOMIZED=$OUT/customized
TRANSFER=$OUT/transfer
TART_DISK=$HOME/.tart/vms/$VM/disk.img

if [ "$CLEANUP" = 1 ]; then
  say "cleanup: deleting tart VM '$VM' and $IPSW_NAME (the transfer package in $TRANSFER is kept)"
  if command -v tart >/dev/null && tart list 2>/dev/null | grep -qw "$VM"; then
    tart delete "$VM" || die "tart delete $VM failed" 1
  else
    say "cleanup: no tart VM named '$VM' (or tart not installed), nothing to delete there"
  fi
  rm -f "$IPSW" "$IPSW.part"
  rm -f "$STATE/ipsw.done" "$STATE/tart-create.done"
  say "cleanup done. Now delete the rented machine itself in the provider console to stop billing."
  exit 0
fi

# --- what each stage must leave behind ---------------------------------------------------------------
check_preflight() { [ -e "$STATE/preflight.done" ]; }
check_deps() {
  command -v tart >/dev/null && command -v zstd >/dev/null &&
    [ "$(git -C "$XNU" rev-parse HEAD 2>/dev/null)" = "$XNULINUX_COMMIT" ]
}
check_ipsw() { [ -f "$IPSW" ] && [ "$(stat -f %z "$IPSW" 2>/dev/null || stat -c %s "$IPSW")" = "$IPSW_SIZE" ]; }
check_tart_create() { [ -s "$TART_DISK" ]; }
check_customize() {
  [ -s "$CUSTOMIZED/mac.img" ] && [ -s "$CUSTOMIZED/mac.conf" ] &&
    grep -q '^ROOT_UUID=' "$CUSTOMIZED/mac.conf" && grep -q '^BOOT_UUID=' "$CUSTOMIZED/mac.conf" &&
    [ -e "$STATE/customize.done" ]
}
check_package() { [ -s "$TRANSFER/SHA256SUMS" ] && [ -s "$TRANSFER/mac.conf" ] && ls "$TRANSFER"/mac.img.zst.part-* >/dev/null 2>&1; }
check_report() { return 1; } # always runs: it only prints

# --- stages ------------------------------------------------------------------------------------------
stage_preflight() {
  [ "$(uname -s)" = Darwin ] || die "this script runs on the rented Apple Silicon Mac itself (uname says $(uname -s)); rent the machine, ssh in, clone this repo there and re-run" 3
  [ "$(uname -m)" = arm64 ] || die "host architecture is $(uname -m), not arm64: tart needs an Apple Silicon Mac" 3
  local host_version
  host_version=$(sw_vers -productVersion)
  if ! "${PY[@]}" version-ge "$host_version" "$TARGET_VERSION"; then
    die "host macOS is $host_version but the target is $TARGET_VERSION ($TARGET_BUILD): Virtualization.framework cannot restore a guest newer than the host. Upgrade the rented host to macOS $TARGET_VERSION or newer first (System Settings > General > Software Update, or softwareupdate -ia), verify with sw_vers, then re-run. Do not continue on this host version." 3
  fi
  say "host macOS $host_version >= target $TARGET_VERSION ($TARGET_BUILD): ok"
  local free_kb
  free_kb=$(df -Pk "$OUT" | awk 'NR==2 {print $4}')
  [ "$free_kb" -ge $((150 * 1024 * 1024)) ] || die "only $((free_kb / 1024 / 1024)) GB free on the volume holding $OUT; need >=150 GB (IPSW ~26 GB + tart disk + mac.img + transfer package). Rent the 512 GB tier." 3
  say "free space $((free_kb / 1024 / 1024)) GB: ok"
  sudo -n true 2>/dev/null || die "passwordless sudo is required (mk-macvm-disk.sh uses sudo -n throughout). On a rented Mac where you are admin, run 'sudo -v' once and re-run within the timestamp window, or add a NOPASSWD sudoers entry for your user; then re-run." 3
  [ -z "$BUNDLE" ] || [ -d "$BUNDLE" ] || die "--gpu-bundle $BUNDLE: no such directory" 2
  [ -z "$ABSENTD" ] || [ -f "$ABSENTD" ] || die "--absentd $ABSENTD: no such file" 2
  touch "$STATE/preflight.done"
}

stage_deps() {
  if ! command -v brew >/dev/null; then
    err "Homebrew is not installed. Install it with the official command, then re-run:"
    # shellcheck disable=SC2016 # printed literally for the user to run
    err '  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
    die "no brew" 3
  fi
  command -v tart >/dev/null || brew install cirruslabs/cli/tart || die "brew install cirruslabs/cli/tart failed" 1
  command -v zstd >/dev/null || brew install zstd || die "brew install zstd failed" 1
  if [ ! -d "$XNU/.git" ]; then
    git clone "$XNULINUX_URL" "$XNU" || die "git clone xnulinux failed" 1
  fi
  git -C "$XNU" fetch --quiet origin "$XNULINUX_COMMIT" || die "fetching pinned xnulinux commit failed" 1
  git -C "$XNU" checkout --quiet "$XNULINUX_COMMIT" || die "checking out pinned xnulinux commit failed" 1
  say "tart $(tart --version 2>/dev/null || echo '?'), zstd ok, xnulinux at $XNULINUX_COMMIT"
}

stage_ipsw() {
  say "downloading $IPSW_NAME from Apple ($IPSW_SIZE bytes, resumable; a partial file is kept and continued)"
  curl -fL -C - --retry 5 --retry-delay 10 -o "$IPSW.part" "$IPSW_URL" || die "IPSW download failed; re-run to resume from the partial file" 1
  local got
  got=$(stat -f %z "$IPSW.part")
  [ "$got" = "$IPSW_SIZE" ] || die "downloaded $got bytes, profile says $IPSW_SIZE; not moving it into place (re-run to resume, or delete $IPSW.part if it is corrupt)" 1
  mv "$IPSW.part" "$IPSW"
  say "IPSW complete and size-verified against the shared profile"
}

stage_tart_create() {
  if tart list 2>/dev/null | grep -qw "$VM"; then
    die "tart VM '$VM' already exists but $TART_DISK is missing/empty; inspect with 'tart list', delete it with 'tart delete $VM' or pick another --vm-name, then re-run" 1
  fi
  say "tart create $VM --from-ipsw $IPSW_NAME --disk-size $SIZE (Apple's installer; this is the slow stage)"
  tart create "$VM" --from-ipsw "$IPSW" --disk-size "$SIZE" || die "tart create failed; if the host was upgraded mid-rental, re-check sw_vers against $TARGET_VERSION" 1
  [ -s "$TART_DISK" ] || die "tart create reported success but $TART_DISK is missing" 1
}

stage_customize() {
  if [ -e "$CUSTOMIZED" ]; then
    local aside
    aside="$CUSTOMIZED.prev-$(date +%Y%m%d%H%M%S)"
    say "moving previous $CUSTOMIZED aside to $aside (mk-macvm-disk.sh refuses an existing OUT_DIR)"
    mv "$CUSTOMIZED" "$aside" || die "cannot move $CUSTOMIZED aside" 1
  fi
  say "mk-macvm-disk.sh: SRC=$TART_DISK OUT_DIR=$CUSTOMIZED (no GPU bundle passed: the Adreno bundle is preset below under its own name)"
  ( cd "$XNU" && SRC="$TART_DISK" OUT_DIR="$CUSTOMIZED" bash scripts/mk-macvm-disk.sh ) \
    || die "mk-macvm-disk.sh failed; its output is in $OUT/logs/customize.log" 1
  if [ ! -s "$CUSTOMIZED/mac.img" ] || [ ! -s "$CUSTOMIZED/mac.conf" ]; then die "customize produced no mac.img/mac.conf" 1; fi
  cat "$CUSTOMIZED/mac.conf"

  # Section-8 fixups on the Data volume of the produced mac.img.
  local dev data_vol mount_dir
  dev=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$CUSTOMIZED/mac.img" 2>/dev/null | awk '/GUID_partition_scheme/{print $1}')
  [ -n "$dev" ] || die "hdiutil attach of mac.img failed" 1
  sleep 3 # the containers' synthesized disks appear after the attach returns
  data_vol=""
  local v
  for v in $(diskutil list | awk '/APFS Volume/ {print $NF}'); do
    diskutil info "$v" | grep -q "APFS Physical Store: *$(basename "$dev")s2$" || continue
    if diskutil info "$v" | grep -q "Volume Name: *Data$"; then data_vol=$v; break; fi
  done
  if [ -z "$data_vol" ]; then hdiutil detach "$dev" -force >/dev/null 2>&1; die "no Data volume found in mac.img main container (${dev}s2)" 1; fi
  mount_dir=$OUT/.data-mount
  mkdir -p "$mount_dir"
  diskutil mount -mountPoint "$mount_dir" "$data_vol" >/dev/null || { hdiutil detach "$dev" -force >/dev/null 2>&1; die "mounting Data volume failed" 1; }
  sudo -n diskutil enableOwnership "$mount_dir" >/dev/null 2>&1 || true
  local rc=0
  sudo -n "${PY[@]}" fix-data "$mount_dir" || rc=1
  if [ "$rc" = 0 ] && [ -n "$BUNDLE" ]; then
    sudo -n mkdir -p "$mount_dir/Library/GPUBundles" &&
    sudo -n rm -rf "$mount_dir/Library/GPUBundles/$(basename "$BUNDLE")" &&
    sudo -n ditto "$BUNDLE" "$mount_dir/Library/GPUBundles/$(basename "$BUNDLE")" &&
    sudo -n touch "$mount_dir/Library/GPUBundles/NativeAdrenoMetal.publish" &&
    sudo -n chown -R root:wheel "$mount_dir/Library/GPUBundles" || rc=1
    [ "$rc" = 0 ] && say "preset GPU bundle $(basename "$BUNDLE") into /Library/GPUBundles"
  fi
  if [ "$rc" = 0 ] && [ -n "$ABSENTD" ]; then
    sudo -n mkdir -p "$mount_dir/usr/local/libexec" &&
    sudo -n install -o root -g wheel -m 755 "$ABSENTD" "$mount_dir/usr/local/libexec/x1e-absentd" || rc=1
    [ "$rc" = 0 ] && say "preset x1e-absentd into /usr/local/libexec"
  fi
  sync
  diskutil unmount "$mount_dir" >/dev/null || rc=1
  hdiutil detach "$dev" >/dev/null || rc=1
  [ "$rc" = 0 ] || die "section-8 fixups on the Data volume failed (see log); mac.img is left in $CUSTOMIZED for inspection" 1
  [ -n "$BUNDLE" ] || say "note: no GPU bundle preset; first boot uses the safe CPU-rendering entry, install the bundle later (install.md section 8)"
  [ -n "$ABSENTD" ] || say "note: no x1e-absentd preset; build it here with tools/stage4-absentd/build.sh and re-run with --absentd, or install it after first boot"
  touch "$STATE/customize.done"
}

stage_package() {
  rm -rf "$TRANSFER"
  mkdir -p "$TRANSFER" || die "cannot create $TRANSFER" 1
  say "compressing mac.img with zstd and splitting into $PART_SIZE parts (sparse zero regions compress away)"
  zstd -3 -T0 -c "$CUSTOMIZED/mac.img" | split -b "$PART_SIZE" - "$TRANSFER/mac.img.zst.part-" \
    || die "zstd/split failed" 1
  cp "$CUSTOMIZED/mac.conf" "$TRANSFER/mac.conf"
  {
    echo "macOS $TARGET_VERSION ($TARGET_BUILD) system disk for Snapdragon-Hackintosh, built on a rented Mac"
    echo "via tools/cloud-mac/build-disk-cloud-mac.sh (official install.md 4.2 flow)."
    echo "ROOT_UUID/BOOT_UUID are in mac.conf. Reassemble and verify:"
    echo "  shasum -a 256 -c SHA256SUMS"
    echo "  cat mac.img.zst.part-* | zstd -d -o mac.img"
    echo "Then on the Yoga's Linux, dd image partition 2 -> pA (APFS) and partition 1 -> pI (iSC),"
    echo "per install.md 4.2 step 3. The trustcache/kernel must be built from the same $TARGET_BUILD IPSW."
  } > "$TRANSFER/TRANSFER.md"
  ( cd "$TRANSFER" && shasum -a 256 mac.img.zst.part-* mac.conf TRANSFER.md > SHA256SUMS ) \
    || die "writing SHA256SUMS failed" 1
  local part_count
  part_count=$(find "$TRANSFER" -name 'mac.img.zst.part-*' | wc -l | tr -d ' ')
  say "transfer package: $(du -sh "$TRANSFER" | awk '{print $1}') in $TRANSFER ($part_count parts)"
}

stage_report() {
  cat <<EOF
$PROG: done. Transfer package is in $TRANSFER
  mac.conf: $(tr '\n' ' ' < "$TRANSFER/mac.conf" 2>/dev/null)

Pull it home (resumable; run on your own machine, replace the host):
  rsync -avP <user>@<rented-mac-host>:$TRANSFER/ ~/mac-transfer/
  # or: scp -r <user>@<rented-mac-host>:$TRANSFER ~/mac-transfer/
Verify and reassemble at home:
  cd ~/mac-transfer && shasum -a 256 -c SHA256SUMS
  cat mac.img.zst.part-* | zstd -d -o mac.img
Then follow install.md 4.2 step 3 on the Yoga (dd p2->pA, p1->pI; re-check partition numbers first),
fill ROOT_UUID/BOOT_UUID from mac.conf into config/machine.env (section 5), and build the
trustcache/kernel from the same $TARGET_BUILD IPSW (section 6).

Before deleting the rented machine, optionally free its disk:
  $0 --out $OUT --cleanup
Then DELETE the rented machine in the provider console -- billing runs until you do.
EOF
}

# --- runner ------------------------------------------------------------------------------------------
for stage in $RUN; do
  fn=stage_$(echo "$stage" | tr '-' '_')
  check=check_$(echo "$stage" | tr '-' '_')
  case " $FORCE " in
    *" $stage "*) ;;
    *) if $check; then say "$stage: already done, skipping (use --force $stage to redo)"; continue; fi;;
  esac
  say "$stage: running (log: $OUT/logs/$stage.log)"
  if [ "$stage" = report ]; then
    $fn || die "stage $stage failed" 1
  else
    # Run in a subshell so a stage's die() exit code (1/2/3) reaches us instead of killing the runner
    # before the log tail is shown.
    ( $fn ) >"$OUT/logs/$stage.log" 2>&1; rc=$?
    if [ "$rc" != 0 ]; then
      tail -n 30 "$OUT/logs/$stage.log" >&2
      err "stage $stage failed (exit $rc); full log: $OUT/logs/$stage.log"
      exit "$rc"
    fi
    tail -n 5 "$OUT/logs/$stage.log"
  fi
  say "$stage: done"
done
