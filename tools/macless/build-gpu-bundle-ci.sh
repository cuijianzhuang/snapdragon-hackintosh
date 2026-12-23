#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# build-gpu-bundle-ci.sh: build NativeAdrenoMetalV2.bundle locally on a Mac (GitHub xcode-27 runner),
# reusing the official prepare-sources-on-mac.sh / build-bundle-on-mac.sh logic: those scripts ssh to
# $MAC_HOST and run a REMOTE_EOF heredoc there; here we extract that same heredoc and run it locally,
# so the build steps cannot drift from the official ones. Output: ~/x1e-native-metal/build-bundle/
# NativeAdrenoMetalV2.bundle (ad-hoc signed by the official script). No trustcache/machine.env/image
# is involved; the bundle is the only artifact.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$HOME/x1e-native-metal"
mkdir -p "$WORK/patches"
cp "$ROOT/tools/stage4-native-metal/patches/"{NativeMetal-x1e-v59.patch,NativeMetal-x1e-compat.patch,mesa-85fda3b-x1e-ir3.patch} "$WORK/patches/"
cp "$ROOT/tools/stage4-native-metal/"{rust-pac-rewrite.py,prepare-air-sources.py,prepare-pm4-sources.py,prepare-frontend.py,X1EAirDigest.hpp,X1EMetalPackCache.hpp,X1EAirCompilerPool.hpp,X1ENpuOffload.hpp,X1EMpsGraphNpuCompiler.hpp,X1EMpsGraphNpuProfile.hpp,X1ESurfaceFence.hpp,X1EThreadgroup.hpp,LICENSE.NativeMetal} "$WORK/"

extract_remote() { # $1 = official script, $2 = output file
  awk "/<<'REMOTE_EOF'/{f=1;next} /^REMOTE_EOF\$/{f=0} f" "$1" > "$2"
  [ -s "$2" ] || { echo "could not extract REMOTE_EOF from $1" >&2; exit 1; }
}
extract_remote "$ROOT/tools/stage4-native-metal/prepare-sources-on-mac.sh" "$WORK/prepare-local.sh"
extract_remote "$ROOT/tools/stage4-native-metal/build-bundle-on-mac.sh" "$WORK/build-local.sh"
bash -n "$WORK/prepare-local.sh" "$WORK/build-local.sh"

FORCE='' WORK_DIR=x1e-native-metal bash "$WORK/prepare-local.sh"
X1E_PHOTOS_XR=0 X1E_PHOTOS_XR_TRACE=0 SKIP_RUST=0 RUST_OPT_LEVEL=3 bash "$WORK/build-local.sh"
echo "BUNDLE_OK: $WORK/build-bundle/NativeAdrenoMetalV2.bundle"
