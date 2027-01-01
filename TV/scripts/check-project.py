#!/usr/bin/env python3
"""Offline structural checks for the projects emitted by scripts/generate_project.py."""
import json
from pathlib import Path
import plistlib
import re
import struct
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
SHARED = {
    'Sources/' + path + '.swift' for path in (
        'Core/Models', 'Core/HGCrypto', 'Core/LibraryStore', 'Core/WatchStats', 'Core/WatchTimeTracker',
        'UI/CatalogLoader', 'UI/PlayerSession', 'UI/PlaybackSound', 'UI/RecommendationPreloads', 'UI/SleepTimer',
        'Account/AccountDeviceIdentity', 'Account/AccountFollowing', 'Account/AccountRecovery',
        'Account/AccountRules', 'Account/AccountService', 'Account/FavoriteFolderCache', 'Account/FavoriteFolders',
        'Account/InternationalSMS', 'Account/ProgressUploadQueue', 'Account/WebLogin')
}


def require(ok, message):
    if not ok:
        raise SystemExit('FAIL  ' + message)


def field(obj, key):
    # The generator emits one object per line and JSON quotes around paths.
    match = re.search(r'\b' + key + r'\s*=\s*("(?:\\.|[^"\\])*"|[^;]+);', obj)
    require(match, f'Missing {key} in {obj[:70]}')
    value = match[1].strip()
    return json.loads(value) if value.startswith('"') else value


def refs(obj, key):
    return re.findall('[A-F0-9]{24}', field(obj, key))


def check_project(name, apps, schemes):
    folder = ROOT / (name + '.xcodeproj')
    text = (folder / 'project.pbxproj').read_text(encoding='utf-8')
    records = re.findall(r'^([A-F0-9]{24}) = (\{.*\});$', text, re.M)
    objects = dict(records)
    require(records and len(records) == len(objects), f'{name} has duplicate IDs or was reformatted. Regenerate the projects.')
    root = objects[field(text, 'rootObject')]
    targets = {field(objects[i], 'name'): i for i in refs(root, 'targets')}
    require(set(targets) == set().union(*schemes.values()), f'Incorrect targets in {name}: {list(targets)}')
    visible = set()
    queue = [field(root, 'mainGroup')]
    while queue:
        ref = queue.pop()
        if ref in visible:
            continue
        visible.add(ref)
        if field(objects[ref], 'isa') == 'PBXGroup':
            queue.extend(refs(objects[ref], 'children'))

    def product(target):
        prod = field(objects[targets[target]], 'productReference')
        require(prod in visible, f'Product for {target} is not in the navigator')
        expected = target + ('.xctest' if target == 'HongguoQATests' else '.app')
        require(field(objects[prod], 'path') == expected, f'Wrong product for {target}')
        return expected

    for scheme, expected in schemes.items():
        tree = ET.parse(folder / 'xcshareddata/xcschemes' / (scheme + '.xcscheme'))
        builds = list(tree.iter('BuildableReference'))
        require({item.get('BlueprintName') for item in builds} == expected, 'Unexpected target in scheme ' + scheme)
        for item in builds:
            target = item.get('BlueprintName')
            require(item.get('BlueprintIdentifier') == targets[target] and
                    item.get('BuildableName') == product(target) and
                    item.get('ReferencedContainer') == 'container:' + folder.name, 'Broken scheme ' + scheme)
        launcher = tree.find('LaunchAction/BuildableProductRunnable/BuildableReference')
        require(launcher is not None and launcher.get('BlueprintName') == ('Hongguo' if scheme == 'HongguoQA' else scheme),
                f'Incorrect launch action for {scheme}')

    if 'HongguoQATests' in targets:
        deps = refs(objects[targets['HongguoQATests']], 'dependencies')
        require([field(objects[d], 'target') for d in deps] == [targets['Hongguo']], 'Missing QA → iOS dependency')

    for target, (sources, resources) in apps.items():
        node = objects[targets[target]]
        phases = {field(objects[i], 'isa'): objects[i] for i in refs(node, 'buildPhases')}
        for kind, paths in [('Sources', sources), ('Resources', resources)]:
            ids = refs(phases['PBX' + kind + 'BuildPhase'], 'files')
            files = [field(objects[i], 'fileRef') for i in ids]
            require(set(files) <= visible, f'Invisible references in {target}/{kind}')
            listed = [field(objects[f], 'path') for f in files]
            require(len(set(listed)) == len(listed), f'Duplicate {target} {kind}')
            require(set(listed) == paths, f'{target}/{kind} mismatch: {sorted(set(listed) ^ paths)}')
            for path in paths:
                require(not any(part.startswith('.') for part in Path(path).parts), 'Hidden input ' + path)
                require((ROOT / path).exists(), 'Missing ' + path)
        mains = [p for p in sources if re.search(r'^\s*@main\b', (ROOT / p).read_text(encoding='utf-8'), re.M)]
        require(len(mains) == 1, f'{target} has {len(mains)} entry points')
        configs = refs(objects[field(node, 'buildConfigurationList')], 'buildConfigurations')
        require({field(objects[i], 'name') for i in configs} == {'Debug', 'Release'}, 'Invalid build configurations')
        for i in configs:
            config = objects[i]
            if target == 'HongguoTV':
                release = json.loads((ROOT / 'Configuration/Release.json').read_text())['tvOS']
                require(field(config, 'CURRENT_PROJECT_VERSION') == str(release['build']) and
                        field(config, 'MARKETING_VERSION') == release['version'] and
                        field(config, 'TVOS_DEPLOYMENT_TARGET') == release['minimumOSVersion'] and
                        '-lz' in field(config, 'OTHER_LDFLAGS').split(), 'TV version, platform or linker flags')
                require(field(config, 'SDKROOT') == 'appletvos' and field(config, 'TARGETED_DEVICE_FAMILY') == '3'
                        and field(config, 'ASSETCATALOG_COMPILER_APPICON_NAME') == 'Brand Assets'
                        and set(field(config, 'SUPPORTED_PLATFORMS').split()) == {'appletvos', 'appletvsimulator'},
                        'Incorrect Apple TV platforms or brand selection')
            else:
                require(field(config, 'INFOPLIST_FILE') == 'Configuration/Info.plist' and
                        set(field(config, 'SUPPORTED_PLATFORMS').split()) == {'iphoneos', 'iphonesimulator'},
                        'Incorrect iOS platforms or Info.plist')
        print(f'PASS  {name} / {target}  {len(sources)} sources, {len(resources)} resources, {mains[0]}')


def check_art():
    folder = ROOT / 'TV/Resources/TVAssets.xcassets/Brand Assets.brandassets'
    def entries(path, key):
        return json.loads((path / 'Contents.json').read_text(encoding='utf-8'))[key]

    slots = {('primary-app-icon', '1280x768'), ('primary-app-icon', '400x240'),
             ('top-shelf-image', '1920x720'), ('top-shelf-image-wide', '2320x720')}
    for slot in entries(folder, 'assets'):
        pair = slot['role'], slot['size']
        require(slot['idiom'] == 'tv' and pair in slots, f'Unexpected asset {pair}')
        slots.remove(pair)
        w, h = map(int, slot['size'].split('x'))
        path = folder / slot['filename']
        sets = [path]
        if slot['role'] == 'primary-app-icon':
            sets = [path / layer['filename'] / 'Content.imageset' for layer in entries(path, 'layers')]
            require(2 <= len(sets) <= 5, 'Invalid layer count in ' + str(path))
        for images in sets:
            scales = {'1x'} if w == 1280 else {'1x', '2x'}
            for item in entries(images, 'images'):
                require(item['idiom'] == 'tv' and item['scale'] in scales, 'Invalid scale or idiom')
                scales.remove(item['scale'])
                scale = int(item['scale'][0])
                with (images / item['filename']).open('rb') as stream:
                    header = stream.read(24)
                require(header[:8] == b'\x89PNG\r\n\x1a\n' and struct.unpack('>II', header[16:]) == (w*scale, h*scale),
                        'Incorrect PNG size for ' + item['filename'])
            require(not scales, f'Missing image slots in {images}')
    require(not slots, f'Missing brand assets: {slots}')


def paths(glob):
    return {p.relative_to(ROOT).as_posix() for p in ROOT.glob(glob)
            if not p.name.startswith('.') and (p.is_file() or p.suffix == '.xcassets')}


def main():
    ios = paths('Sources/**/*.swift'), paths('Sources/**/*.js') | paths('Resources/*')
    shared = SHARED | paths('Sources/Networking/*.swift') | paths('Sources/Media/*.swift')
    tv = (paths('TV/Sources/**/*.swift') | shared,
          paths('TV/Resources/*') | paths('Sources/**/*.js') | paths('Resources/*.txt'))
    require(ios[0] & tv[0] == shared, 'Missing shared Swift sources')
    require(len(tv[0]) == len({Path(p).name for p in tv[0]}), 'Duplicate Swift basenames')
    require(len(tv[1]) == len({Path(p).name for p in tv[1]}), 'Duplicate resources')
    check_project('Hongguo', {'Hongguo': ios, 'HongguoTV': tv},
                  {'Hongguo': {'Hongguo'}, 'HongguoTV': {'HongguoTV'}})
    check_project('Hongguo-QA', {'Hongguo': ios}, {'HongguoQA': {'Hongguo', 'HongguoQATests'}})
    check_art()
    print('PASS  Schemes, QA dependency, target isolation and TV asset dimensions')
    plistlib.loads((ROOT / 'Configuration/Info.plist').read_bytes())
    plistlib.loads((ROOT / 'TV/Resources/PrivacyInfo.xcprivacy').read_bytes())
    print('PASS  iOS property list and tvOS privacy manifest')


if __name__ == '__main__':
    main()
