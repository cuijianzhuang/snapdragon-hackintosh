#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Offline tests for the macless disk layout/profile/trustcache parsing. No root, no network, no image build.

    python3 tools/macless/test_macless_layout.py
"""
import importlib.util
import json
import pathlib
import sys
import unittest

HERE = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('disk_linux', HERE / 'disk_linux.py')
disk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(disk)
MIB = 1 << 20


class LayoutTest(unittest.TestCase):
    def test_apfs_first_then_isc(self):
        lay = disk.layout(100)
        self.assertEqual(lay['apfs_offset'], MIB)
        self.assertEqual(lay['apfs_size'], 100 << 30)
        # iSC partition immediately after the APFS container, 501 MiB total
        self.assertEqual(lay['isc_offset'], MIB + (100 << 30))
        self.assertEqual(lay['isc_partition_size'], 501 * MIB)
        self.assertEqual(lay['isc_container_size'], 500 * MIB)
        # last 1 MiB of the iSC partition is the blank kernel log ring
        self.assertEqual(lay['log_ring_offset'], lay['isc_offset'] + 500 * MIB)
        self.assertEqual(lay['log_ring_size'], MIB)
        self.assertEqual(lay['image_size'], lay['isc_offset'] + 501 * MIB + MIB)

    def test_partition_alignment(self):
        for size in (32, 100, 200, 480):
            lay = disk.layout(size)
            for key in ('apfs_offset', 'isc_offset', 'log_ring_offset'):
                self.assertEqual(lay[key] % 512, 0, (size, key))

    def test_size_range(self):
        for bad in (0, 31, 481):
            with self.assertRaises(ValueError):
                disk.layout(bad)

    def test_isc_volumes(self):
        disk.check_isc_volumes(['iSCPreboot', 'xART', 'Hardware'])
        with self.assertRaises(ValueError):
            disk.check_isc_volumes(['iSCPreboot', 'Hardware'])          # missing xART: boot would stop
        with self.assertRaises(ValueError):
            disk.check_isc_volumes(['iSCPreboot', 'xART', 'Hardware', 'Recovery'])


class ProfileTest(unittest.TestCase):
    def test_default_profile_is_26c62(self):
        profile = json.loads((HERE / 'macos-27.3-26C62.json').read_text())
        self.assertEqual(profile['ipsw']['version'], '27.3')
        self.assertEqual(profile['ipsw']['buildid'], '26C62')
        self.assertTrue(profile['ipsw']['url'].endswith('UniversalMac_27.3_26C62_Restore.ipsw'))
        lock = (HERE / 'build-disk-linux.lock').read_text()
        self.assertIn('MACOS_PROFILE=27.3-26C62', lock)

    def test_26c60_profile_bundled(self):
        # URL/filesize from Apple CDN HEAD; manifest_sha256 computed from BuildManifest.plist
        # range-fetched from that URL (same method reproduces the 26C62 profile value).
        profile = json.loads((HERE / 'macos-27.3-26C60.json').read_text())
        ipsw = profile['ipsw']
        self.assertEqual(ipsw['version'], '27.3')
        self.assertEqual(ipsw['buildid'], '26C60')
        self.assertEqual(ipsw['identifier'], 'VirtualMac2,1')
        self.assertTrue(ipsw['url'].startswith('https://updates.cdn-apple.com/'))
        self.assertTrue(ipsw['url'].endswith('UniversalMac_27.3_26C60_Restore.ipsw'))
        self.assertEqual(ipsw['filesize'], 25970289534)
        self.assertRegex(ipsw['manifest_sha256'], r'^[0-9a-f]{64}$')


class TrustcacheTest(unittest.TestCase):
    def test_payload_extraction(self):
        payload = b'\x01\x02\x03\x04' * 10

        def tlv(tag, body):
            if len(body) < 128:
                return bytes([tag, len(body)]) + body
            return bytes([tag, 0x81, len(body)]) + body

        inner = tlv(0x16, b'IM4P') + tlv(0x16, b'trst') + tlv(0x16, b'1') + tlv(0x04, payload)
        im4p = tlv(0x30, inner)
        self.assertEqual(disk.trustcache_payload(im4p), payload)


class StageSetTest(unittest.TestCase):
    def test_watchdog_only_disabled(self):
        # this machine has Bluetooth/audio hardware: those daemons must NOT be in the disable list
        self.assertEqual(disk.DISABLE, ['com.apple.watchdogd'])

    def test_section8_keys(self):
        self.assertEqual(set(disk.WINDOWSERVER_KEYS.values()), {0})
        self.assertEqual(len(disk.WINDOWSERVER_KEYS), 3)
        self.assertEqual(set(disk.SOFTWAREUPDATE_KEYS.values()), {0})
        self.assertEqual(len(disk.SOFTWAREUPDATE_KEYS), 4)


if __name__ == '__main__':
    sys.exit(unittest.main(verbosity=2))
