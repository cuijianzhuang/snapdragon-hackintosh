#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Helpers for build-disk-cloud-mac.sh: profile parsing, version comparison,
the install.md section-8 Data-volume fixups, and stage-skip logic.

Kept separate from the shell script so the pure logic is unit-testable on any
host (tools/cloud-mac/test_cloud_mac.py). No Apple files are read or written
here beyond the plists inside a Data volume the caller mounted.
"""
import argparse
import json
import plistlib
import sys
from pathlib import Path

# install.md section 8 (fresh-disk checklist). Only watchdogd stays disabled:
# this machine has real Bluetooth/audio hardware, unlike the xnulinux hosted
# list that mk-macvm-disk.sh applies (bluetoothd, coreaudiod, audiomxd, ...).
DISABLE = ["com.apple.watchdogd"]
REENABLE = [
    "com.apple.bluetoothd",
    "com.apple.audio.coreaudiod",
    "com.apple.audiomxd",
    "com.apple.iomfb_bics_daemon",
    "com.apple.PerfPowerServices",
    "com.apple.PerfPowerServicesExtended",
    "com.apple.oahd",
    "com.apple.oahd-root-helper",
]
WINDOWSERVER_KEYS = {
    "CAEnableFramebufferCompression": 0,
    "CAEnableIOSurfaceCompression": 0,
    "CAEnableDeepFramebuffer": 0,
}
SOFTWAREUPDATE_KEYS = {
    "AutomaticDownload": 0,
    "AutomaticallyInstallMacOSUpdates": 0,
    "ConfigDataInstall": 0,
    "CriticalUpdateInstall": 0,
}


def version_tuple(v):
    parts = []
    for piece in str(v).strip().split("."):
        digits = ""
        for ch in piece:
            if ch.isdigit():
                digits += ch
            else:
                break
        parts.append(int(digits) if digits else 0)
    return tuple(parts)


def version_ge(have, want):
    """True when dotted version `have` is >= `want` (missing parts count as 0)."""
    a, b = version_tuple(have), version_tuple(want)
    n = max(len(a), len(b))
    return a + (0,) * (n - len(a)) >= b + (0,) * (n - len(b))


def load_profile(path):
    data = json.loads(Path(path).read_text())
    ipsw = data["ipsw"]
    for key in ("version", "buildid", "url", "filesize"):
        if key not in ipsw:
            raise ValueError(f"profile {path}: ipsw.{key} missing")
    return data


def profile_field(path, field):
    ipsw = load_profile(path)["ipsw"]
    if field not in ipsw:
        raise ValueError(f"profile {path}: no ipsw.{field}")
    return str(ipsw[field])


def stage_should_run(stage, done_stages, force_stages, requested_stages):
    """A stage runs when requested and (not done, or forced)."""
    if stage not in requested_stages:
        return False
    return stage in force_stages or stage not in done_stages


def _merge_plist(path, updates, removals=()):
    path = Path(path)
    current = {}
    if path.exists() and path.stat().st_size:
        current = plistlib.loads(path.read_bytes())
    for key in removals:
        current.pop(key, None)
    current.update(updates)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(current))
    return current


def fix_data_volume(data_root):
    """Apply the section-8 checklist to a mounted Data volume root.

    Returns a summary dict. Idempotent: safe to re-run on the same volume.
    """
    root = Path(data_root)
    if not (root / "private" / "var").is_dir() and not (root / "Library").is_dir():
        raise ValueError(f"{root} does not look like a macOS Data volume root")
    disabled = _merge_plist(
        root / "private/var/db/com.apple.xpc.launchd/disabled.plist",
        {label: True for label in DISABLE},
        removals=REENABLE,
    )
    for rel in ("Library/Preferences/com.apple.windowserver.plist",
                "Library/Preferences/.GlobalPreferences.plist"):
        _merge_plist(root / rel, WINDOWSERVER_KEYS)
    _merge_plist(root / "Library/Preferences/com.apple.SoftwareUpdate.plist",
                 SOFTWAREUPDATE_KEYS)
    return {
        "disabled": sorted(k for k, v in disabled.items() if v),
        "reenabled": REENABLE,
        "windowserver_keys": sorted(WINDOWSERVER_KEYS),
        "softwareupdate_keys": sorted(SOFTWAREUPDATE_KEYS),
    }


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("profile-field")
    p.add_argument("profile")
    p.add_argument("field")
    p = sub.add_parser("version-ge")
    p.add_argument("have")
    p.add_argument("want")
    p = sub.add_parser("fix-data")
    p.add_argument("data_root")
    args = ap.parse_args(argv)
    try:
        if args.cmd == "profile-field":
            print(profile_field(args.profile, args.field))
        elif args.cmd == "version-ge":
            return 0 if version_ge(args.have, args.want) else 1
        elif args.cmd == "fix-data":
            summary = fix_data_volume(args.data_root)
            print("fix-data: disabled=%s windowserver=%s softwareupdate=%s" % (
                ",".join(summary["disabled"]),
                ",".join(summary["windowserver_keys"]),
                ",".join(summary["softwareupdate_keys"])))
    except (ValueError, KeyError, json.JSONDecodeError) as e:
        print(f"cloud_mac.py: {e}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
