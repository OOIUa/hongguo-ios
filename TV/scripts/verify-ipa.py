#!/usr/bin/env python3
"""Check an unsigned Apple TV device archive without extracting or installing it."""
import argparse
import hashlib
import json
import plistlib
import stat
import struct
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = 'Payload/HongguoTV.app/'
REQUIRED = ('Assets.car', 'PrivacyInfo.xcprivacy', 'DemoWide.mp4', 'DemoTall.mp4',
            'Brand.png', 'TV-Notice.txt', 'GPL-3.0.txt', 'ThirdPartyNotices.txt', 'hongguo-web-MIT.txt',
            'BufferRuntime.js', 'PlayerSignV5.js', 'PureSign.js', 'UpstreamVideoTab.js')
REQUIRED += tuple(f'Bench{side}{height}.mp4' for side in ('Tall', 'Wide') for height in (540, 720, 1080))


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def verify_executable(data, minimum):
    # Both simulator and device builds can be arm64. Confirm LC_BUILD_VERSION
    # against mach-o/loader.h (PLATFORM_TVOS = 3, PLATFORM_TVOSSIMULATOR = 8).
    require(len(data) >= 32, 'Truncated executable')
    magic, cpu, _, kind, count, size, _, _ = struct.unpack_from('<8I', data)
    require((magic, cpu, kind) == (0xFEEDFACF, 0x0100000C, 2), 'Expected an arm64 Mach-O executable')
    pos, end = 32, 32 + size
    require(end <= len(data), 'Truncated command table')
    builds = []
    for _ in range(count):
        require(pos + 8 <= end, 'Missing load command')
        cmd, length = struct.unpack_from('<II', data, pos)
        require(length >= 8 and pos + length <= end, 'Invalid command length')
        require(cmd != 0x1D, 'Executable contains a code signature')
        if cmd == 0x32:
            require(length >= 24, 'Truncated LC_BUILD_VERSION')
            platform, target, sdk = struct.unpack_from('<III', data, pos + 8)
            require(platform == 3, 'Expected a tvOS device executable')
            require(sdk >= target, 'Invalid tvOS SDK version')
            builds.append((target >> 16, (target >> 8) & 255, target & 255))
        pos += length
    version = tuple(map(int, minimum.split('.')))
    require(pos == end and builds == [version + (0,) * (3 - len(version))],
            'Missing or incorrect deployment target in the executable')


def verify(path, release):
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        require(len(set(names)) == len(names), 'Duplicate archive entries')
        for member in archive.infolist():
            name = member.filename
            require(name == 'Payload/' or name.startswith(APP), f'Unexpected path: {name}')
            require(not set(name.rstrip('/').split('/')) & {'..', '.', ''} and '\\' not in name
                    and not stat.S_ISLNK(member.external_attr >> 16), f'Invalid path: {name}')
            require('_CodeSignature' not in name and not name.endswith('.mobileprovision'),
                    'Archive contains a signature or provisioning profile')
        require(archive.testzip() is None, 'IPA integrity check failed')
        info = plistlib.loads(archive.read(APP + 'Info.plist'))
        expected = {
            'CFBundlePackageType': 'APPL', 'CFBundleExecutable': 'HongguoTV',
            'CFBundleSupportedPlatforms': ['AppleTVOS'], 'UIDeviceFamily': [3],
            'CFBundleVersion': str(release['build']), 'CFBundleShortVersionString': release['version'],
            'MinimumOSVersion': release['minimumOSVersion'],
        }
        for key, value in expected.items():
            require(info.get(key) == value, f'{key} must be {value!r}, found {info.get(key)!r}')
        require(info.get('CFBundleIdentifier'), 'No bundle identifier')
        for name in REQUIRED:
            require(APP + name in names and archive.getinfo(APP + name).file_size > 0, f'Missing resource: {name}')
        executable = archive.getinfo(APP + 'HongguoTV')
        require((executable.external_attr >> 16) & 0o111, 'Missing executable permission')
        verify_executable(archive.read(executable), release['minimumOSVersion'])

    return {
        'ipa': path.name, 'sha256': hashlib.sha256(path.read_bytes()).hexdigest(),
        'bytes': path.stat().st_size, 'bundle_identifier': info['CFBundleIdentifier'],
        'version': release['version'], 'build': info['CFBundleVersion'],
        'minimum_tvOS': release['minimumOSVersion'], 'sdk': info.get('DTSDKName'),
        'platform': 'AppleTVOS', 'architecture': 'arm64', 'unsigned': True,
    }


if __name__ == '__main__':
    config = json.loads((ROOT / 'Configuration/Release.json').read_text())['tvOS']
    default = ROOT / 'dist' / f'HongguoTV-{config["version"]}-unsigned.ipa'
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ipa', nargs='?', type=Path, default=default)
    try:
        print(json.dumps(verify(parser.parse_args().ipa, config), indent=2))
    except (ValueError, KeyError, OSError, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        raise SystemExit(f'IPA verification failed: {error}')
