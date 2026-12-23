#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# build-disk-linux.sh: build the macOS system disk for Snapdragon-Hackintosh (Yoga Slim 7x / YOGA Air 14s, 83ED)
# on aarch64 Linux, without an Apple Silicon Mac. Adapted from mklikushin/xnulinux tools/cloud/vm/build-disk-linux.sh
# (GPL-2.0-only, commit 299d08b); see docs/zh-CN/macless-install.md for the full guide, sources and licences.
# macOS comes from Apple's own update server, onto this host only; nothing Apple is stored in this repository.
#
#   tools/macless/build-disk-linux.sh --out DIR --password-file FILE [options] [STAGE...]
#
# Required:
#   --out DIR             where the disk goes (mac.img is sparse: about 24 GB on disk whatever its size)
#   --password-file FILE  the macOS user's password on its first line. It must be readable only by its owner or by
#                         root. It is read by a root process; it is never printed and never on a command line.
# Options (each also as the environment variable in brackets):
#   --work DIR            downloads and tools, about 17 GB kept, 28 GB at the peak [X1E_DISK_WORK, default OUT-work]
#   --size-gib N          size of the main APFS container, 32 to 480 [X1E_DISK_SIZE_GIB, default 100]
#                         Must not exceed the APFS partition (pA) you created in install.md section 3.
#   --user NAME           the macOS administrator's short name [X1E_DISK_USER, default x1e]
#   --gpu-bundle DIR      a prebuilt NativeAdrenoMetalV2.bundle to preset into Data (optional; without it the
#                         first boot uses the safe CPU-rendering entry and the bundle is installed later)
#   --absentd FILE        a prebuilt, signed x1e-absentd binary to preset (optional; building/signing it needs macOS)
#   --ssh-key FILE        an ssh public key to authorise for that user [X1E_DISK_SSH_KEY]
#   --ssh on|off          Remote Login in macOS [X1E_DISK_SSH, default on with --ssh-key, else off]
#   --autologin on|off    log the user in at boot; off shows the login window [X1E_DISK_AUTOLOGIN, default on]
#   --macos NAME          the macOS build, a restore profile [X1E_DISK_MACOS, default in build-disk-linux.lock:
#                         27.3-26C62]. The trustcache and kernel must be made from the SAME build; see the doc
#                         for the 26C60 option.
#   --profile-file FILE   a restore profile JSON to use for --macos (copied into the fetched DroidVM checkout)
#   --install-deps        let the preflight stage install missing Ubuntu packages with sudo apt-get
#   --force STAGE         run STAGE again even if it is done (repeatable). --force image rebuilds mac.img.
#   -h, --help            this text
#
# Stages, in order; with none named, all run. Each is skipped when it is done and its check still passes, so a run
# that stopped can simply be started again with the same options.
#   preflight  looks at the host and the required inputs. Changes nothing (without --install-deps).
#   deps       fetches macOS-DroidVM, xnulinux (gui-user.py), the Linux APFS driver, its tools and ipsw at the
#              revisions in build-disk-linux.lock, builds mkapfs and apfs.ko for the running kernel.
#   inputs     fetches six members of Apple's restore image by HTTP ranges (about 13.8 GB of 25.6 GB), checks them
#              against Apple's manifest, decrypts the two encrypted ones.
#   image      makes mac.img in this project's layout: GPT with the main APFS container FIRST (System with the OS
#              cryptex merged in, Data, Preboot, VM, Update), then the 501 MiB iSC partition (500 MiB
#              iBootSystemContainer with iSCPreboot/xART/Hardware, last 1 MiB blank kernel log ring).
#   stage      prepares the Data volume: the user, watchdogd disabled, WindowServer/SoftwareUpdate keys, and the
#              optional GPU bundle / x1e-absentd. Safe to repeat with other options.
#   finish     corrects the block counters the Linux driver leaves wrong, writes mac.conf (ROOT_UUID/BOOT_UUID)
#              and trustcache.bin, and checks the result. Always runs.
#
# sudo is needed, without a password prompt (sudo -n), for: loading apfs.ko, loop devices, mounting, mkapfs, and
# every write into the mounted volumes; and for apt-get with --install-deps. Nothing else runs as root.
#
# Exit: 0 done, 1 a stage or its check failed, 2 wrong usage or a missing or unreadable input, 3 this host cannot.
# Errors go to stderr and say what to fix. Each stage's full output is in WORK/logs/STAGE.log.
#
# Status: adapted 2026-12-23, NOT yet verified on real hardware. The upstream xnulinux form of these stages booted
# a hosted macOS 27.2 on Ubuntu 26.04 arm64 (kernel 7.0, 4 KB pages); this bare-metal layout, the 26C62 default
# profile and the x1e Data set still need a first real-machine run (see docs/zh-CN/macless-install.md).
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROG=build-disk-linux
STAGES="preflight deps inputs image stage finish"

show_help() { sed -n '3,/^set /{/^#/!d;s/^# \{0,1\}//;p;}' "$0"; }
say() { echo "$PROG: $*"; }
err() { echo "$PROG: $*" >&2; }
die() { err "$1"; exit "${2:-1}"; }
usage_error() { err "$*"; err "try: $0 --help"; exit 2; }
onoff() { case "$2" in on|off) ;; *) usage_error "$1 takes on or off, not '$2'";; esac; }

OUT=${X1E_DISK_OUT:-}; WORK=${X1E_DISK_WORK:-}; BUNDLE=${X1E_DISK_GPU_BUNDLE:-}; PWFILE=${X1E_DISK_PASSWORD_FILE:-}
SIZE=${X1E_DISK_SIZE_GIB:-100}; GUEST_USER=${X1E_DISK_USER:-x1e}; SSH_KEY=${X1E_DISK_SSH_KEY:-}; SSH=${X1E_DISK_SSH:-}
AUTOLOGIN=${X1E_DISK_AUTOLOGIN:-on}; ABSENTD=${X1E_DISK_ABSENTD:-}; PROFILE_FILE=${X1E_DISK_PROFILE_FILE:-}
MACOS=${X1E_DISK_MACOS:-}; INSTALL_DEPS=0; FORCE=" "; RUN=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) show_help; exit 0;;
    --out) OUT=${2:?}; shift 2;;
    --work) WORK=${2:?}; shift 2;;
    --gpu-bundle) BUNDLE=${2:?}; shift 2;;
    --absentd) ABSENTD=${2:?}; shift 2;;
    --profile-file) PROFILE_FILE=${2:?}; shift 2;;
    --password-file) PWFILE=${2:?}; shift 2;;
    --size-gib) SIZE=${2:?}; shift 2;;
    --user) GUEST_USER=${2:?}; shift 2;;
    --ssh-key) SSH_KEY=${2:?}; shift 2;;
    --ssh) SSH=${2:?}; shift 2;;
    --autologin) AUTOLOGIN=${2:?}; shift 2;;
    --macos) MACOS=${2:?}; shift 2;;
    --install-deps) INSTALL_DEPS=1; shift;;
    --force) FORCE="$FORCE${2:?} "; shift 2;;
    -*) usage_error "unknown option $1";;
    *) case " $STAGES " in *" $1 "*) RUN="$RUN $1";; *) usage_error "unknown stage '$1' (stages: $STAGES)";; esac; shift;;
  esac
done
[ -n "$OUT" ] || usage_error "--out DIR is required"
[ -n "$SSH" ] || { [ -n "$SSH_KEY" ] && SSH=on || SSH=off; }
onoff --ssh "$SSH"; onoff --autologin "$AUTOLOGIN"
case "$SIZE" in ''|*[!0-9]*) usage_error "--size-gib takes a whole number";; esac
{ [ "$SIZE" -ge 32 ] && [ "$SIZE" -le 480 ]; } || usage_error "--size-gib must be between 32 and 480"
case "$GUEST_USER" in ''|*[!a-z0-9_]*|[0-9]*) usage_error "--user must be lower-case letters, digits or _, not starting with a digit";; esac
for f in $FORCE; do case " $STAGES " in *" $f "*) ;; *) usage_error "--force: unknown stage '$f'";; esac; done
[ -n "$RUN" ] || RUN=$STAGES
# shellcheck disable=SC1091
. "$HERE/build-disk-linux.lock" || die "cannot read $HERE/build-disk-linux.lock" 2
MACOS=${MACOS:-$MACOS_PROFILE}
mkdir -p "$OUT" || die "cannot create $OUT" 2
OUT=$(cd "$OUT" && pwd); WORK=${WORK:-$OUT-work}
mkdir -p "$WORK/logs" "$OUT/.build-state" || die "cannot create $WORK" 2
WORK=$(cd "$WORK" && pwd); STATE=$OUT/.build-state; DVM=$WORK/macOS-DroidVM
ART=$DVM/artifacts/x1e-$MACOS
XNU=$WORK/xnulinux	# macOS-DroidVM's tools only take paths inside their own tree
PY="python3 $HERE/disk_linux.py"

exec 9> "$OUT/.build-lock"
flock -n 9 || die "another build-disk-linux.sh is working on $OUT" 1

# --- what each stage must leave behind -----------------------------------------------------------------------------------
check_preflight() { [ -e "$STATE/preflight.done" ]; }
check_deps() {
  if [ -n "$PROFILE_FILE" ]; then
    cmp -s "$PROFILE_FILE" "$DVM/configs/macos-$MACOS.json" || return 1
  elif [ -f "$HERE/macos-$MACOS.json" ]; then
    cmp -s "$HERE/macos-$MACOS.json" "$DVM/configs/macos-$MACOS.json" || return 1
  fi
  [ "$(git -C "$XNU" rev-parse HEAD 2>/dev/null)" = "$XNULINUX_COMMIT" ] || return 1
  [ "$(git -C "$DVM" rev-parse HEAD 2>/dev/null)" = "$DROIDVM_COMMIT" ] && [ -x "$DVM/sources/apfsprogs/mkapfs/mkapfs" ] &&
    [ -x "$DVM/toolchains/ipsw/ipsw" ] && [ -e "$DVM/sources/linux-apfs-rw/apfs.ko" ] &&
    grep -q "^vermagic: *$(uname -r) " <<< "$(modinfo "$DVM/sources/linux-apfs-rw/apfs.ko" 2>/dev/null)"
}
member() { awk -F'\t' -v c="$1" '$1==c{print $2}' "$ART/members.tsv" 2>/dev/null; }
check_inputs() {
  local n
  [ -s "$ART/members.tsv" ] && [ -s "$ART/os.raw" ] || return 1
  [ -s "$ART/$(member StaticTrustCache)" ] && [ -s "$ART/$(member Cryptex1,SystemTrustCache)" ] || return 1
  [ -s "$ART/app-cryptex/$(member Cryptex1,AppTrustCache)" ] && [ -s "$ART/app-cryptex/$(member Cryptex1,AppOS)" ] || return 1
  n=$(member Cryptex1,SystemOS); [ -s "$ART/dec/${n%.aea}" ]
}
image_fingerprint() { echo "size=$SIZE macos=$MACOS"; }
check_image() { [ -s "$OUT/mac.img" ] && [ "$(cat "$STATE/image.done" 2>/dev/null)" = "$(image_fingerprint)" ] && grep -q ' iSC$' <<< "$(sgdisk -p "$OUT/mac.img" 2>/dev/null)"; }
stage_fingerprint() {
  echo "user=$GUEST_USER autologin=$AUTOLOGIN ssh=$SSH absentd=$ABSENTD"
  echo "key=$( [ -n "$SSH_KEY" ] && sha256sum < "$SSH_KEY" | cut -c1-16 )"
  echo "bundle=$(cd "$BUNDLE" 2>/dev/null && find . -type f -exec sha256sum {} + | sort -k2 | sha256sum | cut -c1-16)"
  echo "image=$(stat -c %Y "$STATE/image.done" 2>/dev/null)"
}
check_stage() { [ "$(cat "$STATE/stage.done" 2>/dev/null)" = "$(stage_fingerprint)" ]; }
check_finish() {
  grep -q '^ROOT_UUID=[0-9A-F-]\{36\}$' "$OUT/mac.conf" 2>/dev/null && grep -q '^BOOT_UUID=[0-9A-F-]\{36\}$' "$OUT/mac.conf" &&
    grep -q '^MACOS=' "$OUT/mac.conf" && [ -s "$OUT/trustcache.bin" ] && [ -s "$OUT/mac.img" ]
}

# --- the stages ----------------------------------------------------------------------------------------------------------
need_inputs() {	# the required inputs, checked before anything long runs
  [ -n "$PWFILE" ] || usage_error "--password-file FILE is required"
  if [ -n "$BUNDLE" ]; then
    [ -f "$BUNDLE/Contents/Info.plist" ] || die "$BUNDLE is not a .bundle (no Contents/Info.plist): give the bundle's own folder" 2
    case "$(basename "$BUNDLE")" in
      NativeAdrenoMetalV2.bundle|XnuCpuMetal.bundle) ;;
      *) err "note: $BUNDLE is not NativeAdrenoMetalV2.bundle; it will be preset as-is" ;;
    esac
  fi
  if [ -n "$ABSENTD" ]; then
    [ -f "$ABSENTD" ] || die "cannot find the x1e-absentd binary $ABSENTD" 2
  fi
  sudo -n true 2>/dev/null || die "sudo asks for a password: this script needs sudo without a prompt (see --help for what runs as root)" 3
  sudo -n test -f "$PWFILE" || die "cannot find the password file $PWFILE" 2
  case "$(sudo -n stat -c %a "$PWFILE")" in *00) ;; *) die "$PWFILE can be read by other users: chmod 600 it" 2;; esac
  [ "$(sudo -n head -c 1 "$PWFILE" | wc -c)" = 1 ] || die "the password file $PWFILE is empty" 2
  if [ -n "$SSH_KEY" ]; then
    [ -r "$SSH_KEY" ] || die "cannot read the ssh public key $SSH_KEY" 2
    grep -qE '^(ssh-|ecdsa-|sk-)' "$SSH_KEY" || die "$SSH_KEY does not look like an ssh PUBLIC key (the .pub file)" 2
    ! grep -q -- '-----BEGIN' "$SSH_KEY" || die "$SSH_KEY is a private key: give the .pub file" 2
  elif [ "$SSH" = on ]; then
    err "note: --ssh on without --ssh-key: logging in over ssh will need the password"
  fi
}
do_preflight() {
  local missing="" pkgs="" t free
  [ "$(uname -m)" = aarch64 ] || { err "this host is $(uname -m): an arm64 Linux host is needed"; return 3; }
  sudo -n true 2>/dev/null || { err "sudo asks for a password: this script needs sudo without a prompt (see --help for what runs as root)"; return 3; }
  for t in git:git python3:python3 curl:curl rsync:rsync sgdisk:gdisk make:build-essential gcc:build-essential flock:util-linux losetup:mount; do
    command -v "${t%%:*}" >/dev/null || { missing="$missing ${t%%:*}"; pkgs="$pkgs ${t##*:}"; }
  done
  [ -d "/lib/modules/$(uname -r)/build" ] || { missing="$missing kernel-headers"; pkgs="$pkgs linux-headers-$(uname -r)"; }
  if [ -n "$missing" ]; then
    if [ "$INSTALL_DEPS" = 1 ]; then
      say "installing:$pkgs"
      # shellcheck disable=SC2086
      if ! sudo -n apt-get update -q || ! sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y -q $pkgs; then err "apt-get failed"; return 1; fi
    else
      err "missing:$missing. Install with: sudo apt-get install -y$pkgs   (or run again with --install-deps)"; return 3
    fi
  fi
  python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' || { err "python3 is older than 3.10"; return 3; }
  free=$(df -BG --output=avail "$WORK" | tail -1 | tr -dc 0-9)
  check_inputs || [ "$free" -ge 30 ] || { err "$WORK has ${free} GB free: the downloads need about 28 GB at their peak"; return 3; }
  free=$(df -BG --output=avail "$OUT" | tail -1 | tr -dc 0-9)
  check_image || [ "$free" -ge 30 ] || { err "$OUT has ${free} GB free: the image needs about 24 GB (30 GB wanted)"; return 3; }
  say "host ok: $(uname -r), $(nproc) CPUs, sudo without a prompt, ${free} GB free in $OUT"
  touch "$STATE/preflight.done"
}
fetch_git() {	# URL COMMIT DIR
  if [ "$(git -C "$3" rev-parse HEAD 2>/dev/null)" != "$2" ]; then
    if [ ! -d "$3/.git" ]; then git init -q "$3" && git -C "$3" remote add origin "$1" || return 1; fi
    git -C "$3" fetch -q --depth 1 origin "$2" 2>/dev/null || git -C "$3" fetch -q origin || return 1
    git -C "$3" checkout -q "$2" || return 1
  fi
  [ "$(git -C "$3" rev-parse HEAD)" = "$2" ]
}
# DroidVM resolves profiles inside its checkout. Refresh the local pin even with cached tools.
install_profile() {
  if [ -n "$PROFILE_FILE" ]; then cp "$PROFILE_FILE" "$DVM/configs/macos-$MACOS.json"
  elif [ -f "$HERE/macos-$MACOS.json" ]; then cp "$HERE/macos-$MACOS.json" "$DVM/configs/"
  fi
}
do_deps() {
  local pin n
  fetch_git "$DROIDVM_URL" "$DROIDVM_COMMIT" "$DVM" || { err "could not fetch macOS-DroidVM at $DROIDVM_COMMIT from $DROIDVM_URL"; return 1; }
  fetch_git "$XNULINUX_URL" "$XNULINUX_COMMIT" "$XNU" || { err "could not fetch xnulinux at $XNULINUX_COMMIT from $XNULINUX_URL"; return 1; }
  install_profile || return 1
  [ -f "$DVM/configs/macos-$MACOS.json" ] || { err "macOS-DroidVM has no profile configs/macos-$MACOS.json (see its configs/ for the names)"; return 2; }
  for n in linux-apfs-rw:$APFS_RW_COMMIT apfsprogs:$APFSPROGS_COMMIT; do
    pin=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['sources'][sys.argv[2]]['commit'])" "$DVM/configs/sources.lock.json" "${n%%:*}")
    [ "$pin" = "${n##*:}" ] || { err "${n%%:*}: build-disk-linux.lock pins ${n##*:}, macOS-DroidVM pins $pin: update the lock file"; return 1; }
  done
  mkdir -p "$DVM/sources" "$DVM/toolchains/ipsw"
  fetch_git "$APFS_RW_URL" "$APFS_RW_COMMIT" "$DVM/sources/linux-apfs-rw" || { err "could not fetch linux-apfs-rw"; return 1; }
  fetch_git "$APFSPROGS_URL" "$APFSPROGS_COMMIT" "$DVM/sources/apfsprogs" || { err "could not fetch apfsprogs"; return 1; }
  if [ ! -x "$DVM/toolchains/ipsw/ipsw" ]; then
    curl -fsSL --retry 3 -o "$WORK/ipsw.tgz" "$IPSW_URL" || { err "could not download $IPSW_URL"; return 1; }
    echo "$IPSW_SHA256  $WORK/ipsw.tgz" | sha256sum -c --quiet - || { err "ipsw archive: wrong SHA-256 (expected $IPSW_SHA256)"; return 1; }
    tar -C "$DVM/toolchains/ipsw" -xzf "$WORK/ipsw.tgz" && rm -f "$WORK/ipsw.tgz" || return 1
  fi
  make -s -C "$DVM/sources/apfsprogs/mkapfs" -j"$(nproc)" || { err "mkapfs did not build"; return 1; }
  make -s -C "$DVM/sources/linux-apfs-rw" -j"$(nproc)" || { err "apfs.ko did not build for kernel $(uname -r) (are its headers installed?)"; return 1; }
  say "tools: macOS-DroidVM ${DROIDVM_COMMIT:0:7}, xnulinux ${XNULINUX_COMMIT:0:7}, linux-apfs-rw ${APFS_RW_COMMIT:0:7}, apfsprogs ${APFSPROGS_COMMIT:0:7}, ipsw $IPSW_VERSION"
}
fetch_member() {	# COMPONENT DIR: Apple's server resets connections now and then and the fetcher's directory read has no retry
  local try
  for try in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if (cd "$DVM" && python3 scripts/macos-fetch-member.py "$1" --profile "configs/macos-$MACOS.json" --inventory "${ART#"$DVM"/}/inventory/identities.json" \
        --identity vma2macosap --output-dir "${2#"$DVM"/}" --jobs 8) > "$WORK/logs/fetch.out" 2>&1; then
      tr '\r' '\n' < "$WORK/logs/fetch.out" | grep -v '%' | grep -v '^retry' | tail -2; return 0
    fi
    echo "fetch $1: try $try failed: $(tr '\r' '\n' < "$WORK/logs/fetch.out" | tail -1)"; sleep 10
  done
  err "could not fetch $1 from Apple's server in 12 tries (last output: $WORK/logs/fetch.out)"; return 1
}
decrypt() {	# ENCRYPTED TARGET: the key for the member comes from Apple's key server (no account)
  local key tmp ipsw=$DVM/toolchains/ipsw/ipsw
  tmp=$(mktemp -d -p "$(dirname "$2")") || return 1
  key=$("$ipsw" fw aea --key "$1" 2>/dev/null | awk '{print $NF}' | tail -1)
  [ -n "$key" ] || { err "no decryption key from Apple's key server for $(basename "$1")"; rmdir "$tmp"; return 1; }
  "$ipsw" fw aea -b "$key" -o "$tmp" "$1" >/dev/null 2>&1 && [ "$(find "$tmp" -type f | wc -l)" = 1 ] || { err "could not decrypt $(basename "$1")"; rm -rf "$tmp"; return 1; }
  mv "$tmp"/* "$2" && rmdir "$tmp" && rm -f "$1"
}
do_inputs() {
  local c n t0; t0=$(date +%s)
  mkdir -p "$ART/app-cryptex" "$ART/dec"
  if [ ! -s "$ART/inventory/identities.json" ]; then
    for c in 1 2 3 4 5 6 7 8; do	# Apple's server resets connections now and then; the inventory tool has no retry
      rm -rf "$ART/inventory"	# ... and refuses a folder that exists
      (cd "$DVM" && python3 scripts/macos-inputs.py --profile "configs/macos-$MACOS.json" --output "${ART#"$DVM"/}/inventory") > "$WORK/logs/inventory.out" 2>&1 && break
      echo "inventory: try $c failed: $(tail -1 "$WORK/logs/inventory.out")"; sleep 10
    done
    [ -s "$ART/inventory/identities.json" ] || { err "could not read the restore image's manifest from Apple's server (last output: $WORK/logs/inventory.out)"; return 1; }
  fi
  $PY names --dvm "$DVM" --inventory "$ART/inventory/identities.json" > "$ART/members.tsv.new" && mv "$ART/members.tsv.new" "$ART/members.tsv" || return 1
  for c in StaticTrustCache Cryptex1,SystemTrustCache; do [ -s "$ART/$(member $c)" ] || fetch_member "$c" "$ART" || return 1; done
  for c in Cryptex1,AppTrustCache Cryptex1,AppOS; do [ -s "$ART/app-cryptex/$(member $c)" ] || fetch_member "$c" "$ART/app-cryptex" || return 1; done
  n=$(member Cryptex1,SystemOS)
  if [ ! -s "$ART/dec/${n%.aea}" ]; then
    [ -s "$ART/dec/$n" ] || fetch_member Cryptex1,SystemOS "$ART/dec" || return 1
    decrypt "$ART/dec/$n" "$ART/dec/${n%.aea}" || return 1
  fi
  n=$(member OS)
  if [ ! -s "$ART/os.raw" ]; then
    [ -s "$ART/$n" ] || fetch_member OS "$ART" || return 1
    decrypt "$ART/$n" "$ART/os.raw" || return 1
  fi
  say "inputs: $(du -sh "$ART" | cut -f1) in $ART, $(( $(date +%s) - t0 )) s"
}
do_image() {
  if [ -e "$OUT/mac.img" ] && [ -e "$STATE/image.done" ] && [ "$(cat "$STATE/image.done")" != "$(image_fingerprint)" ] && [ "${FORCE#* image }" = "$FORCE" ]; then
    err "$OUT/mac.img was built with '$(cat "$STATE/image.done")', now '$(image_fingerprint)' is asked for."
    err "Use another --out, or add --force image to build it again (the old image is deleted)."; return 2
  fi
  rm -f "$STATE/image.done" "$STATE/stage.done"
  $PY image --dvm "$DVM" --artifacts "$ART" --out "$OUT" --size-gib "$SIZE" || return 1
  image_fingerprint > "$STATE/image.done"
}
do_stage() {
  rm -f "$STATE/stage.done"
  # shellcheck disable=SC2046
  $PY stage --dvm "$DVM" --artifacts "$ART" --out "$OUT" --repo "$XNU" --password-file "$PWFILE" --user "$GUEST_USER" \
    $( [ -n "$BUNDLE" ] && printf -- '--gpu-bundle
%s
' "$BUNDLE" ) \
    $( [ -n "$ABSENTD" ] && printf -- '--absentd
%s
' "$ABSENTD" ) \
    $( [ -n "$SSH_KEY" ] && printf -- '--ssh-key
%s
' "$SSH_KEY" ) --ssh "$SSH" --autologin "$AUTOLOGIN" || return 1
  stage_fingerprint > "$STATE/stage.done"
}
do_finish() {
  local off built
  # the iSC offset follows the size the image was actually built with, not today's --size-gib
  built=$(sed -n 's/^size=\([0-9]*\).*/\1/p' "$STATE/image.done" 2>/dev/null)
  [ -n "$built" ] && SIZE=$built
  for off in $((1 << 20)) $(( (1 << 20) + SIZE * (1 << 30) )); do
    python3 "$XNU/tools/cloud/vm/apfs-alloc-count.py" --fix --offset "$off" "$OUT/mac.img" || { err "the block counters could not be corrected"; return 1; }
    python3 "$XNU/tools/cloud/vm/apfs-alloc-count.py" --offset "$off" "$OUT/mac.img" > /dev/null || { err "the block counters still disagree after the correction"; return 1; }
  done
  $PY finish --dvm "$DVM" --artifacts "$ART" --out "$OUT" --trustcache "$ART/$(member StaticTrustCache)" || return 1
  $PY verify --dvm "$DVM" --artifacts "$ART" --out "$OUT" --user "$GUEST_USER" || { err "the finished image lacks files a boot needs (lines marked MISSING above)"; return 1; }
  rmdir "$OUT/scratch/volume" "$OUT/scratch/source" "$OUT/scratch" 2>/dev/null; rm -rf "$OUT/shim"
  # the Linux apfs driver is only needed while the disk is built
  if grep -q '^apfs ' <<< "$(lsmod)" && ! grep -q ' apfs ' /proc/mounts; then sudo -n rmmod apfs 2>/dev/null || true; fi
}

in_use() { return 1; }  # bare-metal image: nothing on this host boots it while it is built
need_inputs
for s in $STAGES; do
  case " $RUN " in *" $s "*) ;; *) continue;; esac
  if [ "$s" != finish ] && [ "${FORCE#* "$s" }" = "$FORCE" ] && "check_$s"; then say "$s: already done, skipped"; continue; fi
  if [ "$s" != preflight ] && [ "$s" != deps ] && ! check_deps; then die "stage $s needs the tools: run the deps stage first" 1; fi
  case "$s" in image|stage|finish) check_inputs || die "stage $s needs Apple's inputs: run the inputs stage first" 1;; esac
  case "$s" in stage|finish) [ -s "$OUT/mac.img" ] || die "stage $s needs $OUT/mac.img: run the image stage first" 1;; esac
  case "$s" in image|stage|finish) ! in_use || die "$OUT/mac.img is in use" 1;; esac
  say "$s: start"; t0=$(date +%s)
  "do_$s" > >(tee "$WORK/logs/$s.log") 2>&1; rc=$?
  [ $rc = 0 ] || { err "stage $s failed (status $rc). Its output is in $WORK/logs/$s.log. Fix the cause and run the same command again."; exit $rc; }
  "check_$s" || { err "stage $s ran but its check does not pass; see $WORK/logs/$s.log"; exit 1; }
  say "$s: done in $(( $(date +%s) - t0 )) s"
done
if [[ " $RUN " == *" finish "* ]] && check_finish && check_stage; then
  say "disk ready in $OUT:"
  ls -ls "$OUT/mac.img" "$OUT/mac.conf" "$OUT/trustcache.bin"
  say "next: dd the two partitions onto the Yoga NVMe (install.md section 3 / macless-install.md),"
  say "fill X1E_ROOT_UUID/X1E_BOOT_UUID from $OUT/mac.conf, and build the trustcache from the SAME macOS build"
fi
