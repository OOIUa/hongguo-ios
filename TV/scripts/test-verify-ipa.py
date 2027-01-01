#!/usr/bin/env python3
"""Exercise package checks with in-memory format fixtures. Requires no Apple SDK."""
import hashlib
import json
import plistlib
import runpy
import struct
import tempfile
import unittest
import zipfile
from pathlib import Path

code = runpy.run_path(str(Path(__file__).with_name('verify-ipa.py')))
verify, prefix = code['verify'], code['APP']
release = json.loads((Path(__file__).resolve().parents[2] / 'Configuration/Release.json').read_text())['tvOS']


class PackageChecks(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / 'test.ipa'

    def build(self, *, platform=3, cpu=0x0100000C, target=17, signed=False,
              omit='', extra='', mode=0o755, **overrides):
        info = dict(CFBundlePackageType='APPL', CFBundleIdentifier='org.example.AppleTV',
                    CFBundleVersion=str(release['build']), CFBundleShortVersionString=release['version'], MinimumOSVersion='17.0',
                    CFBundleExecutable='HongguoTV', CFBundleSupportedPlatforms=['AppleTVOS'], UIDeviceFamily=[3])
        info.update(overrides)
        command = struct.pack('<6I', 0x32, 24, platform, target << 16, 26 << 16, 0)
        if signed:
            command += struct.pack('<4I', 0x1D, 16, 0, 0)
        header = struct.pack('<8I', 0xFEEDFACF, cpu, 0, 2, 1 + signed, len(command), 0, 0)
        with zipfile.ZipFile(self.path, 'w') as archive:
            archive.writestr(prefix + 'Info.plist', plistlib.dumps(info))
            binary = zipfile.ZipInfo(prefix + 'HongguoTV')
            binary.external_attr = mode << 16
            archive.writestr(binary, header + command)
            for name in code['REQUIRED']:
                if name != omit:
                    archive.writestr(prefix + name, b'fixture')
            if extra:
                archive.writestr(prefix + extra, b'extra')
        return verify(self.path, release)

    def test_matching_metadata(self):
        report = self.build()
        self.assertEqual(report['sha256'], hashlib.sha256(self.path.read_bytes()).hexdigest())
        self.assertEqual(report['architecture'], 'arm64')
        self.assertTrue(report['unsigned'])

    def test_reject_simulator_or_other_target(self):
        for values in (dict(platform=8), dict(platform=2), dict(cpu=0x01000007),
                       dict(target=18), dict(UIDeviceFamily=[1, 2]),
                       dict(CFBundleSupportedPlatforms=['AppleTVSimulator']), dict(CFBundleVersion='2')):
            with self.subTest(values=values), self.assertRaises(ValueError):
                self.build(**values)

    def test_reject_signing_material(self):
        for values in (dict(signed=True), dict(extra='embedded.mobileprovision'),
                       dict(extra='_CodeSignature/CodeResources')):
            with self.subTest(values=values), self.assertRaises(ValueError):
                self.build(**values)

    def test_reject_broken_archive(self):
        for values in (dict(mode=0o644), dict(omit='DemoTall.mp4'), dict(omit='BenchTall1080.mp4'), dict(omit='Assets.car'),
                       dict(extra='../outside'), dict(omit='PrivacyInfo.xcprivacy'), dict(omit='UpstreamVideoTab.js')):
            with self.subTest(values=values), self.assertRaises(ValueError):
                self.build(**values)


if __name__ == '__main__':
    unittest.main()
