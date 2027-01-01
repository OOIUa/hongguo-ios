#!/usr/bin/env python3
"""Generate the dependency-free Xcode project from checked-in source files."""
import hashlib
import json
import xml.etree.ElementTree as ET
from pathlib import Path

root = Path(__file__).resolve().parent.parent
release = json.loads((root / 'Configuration/Release.json').read_text())
project = root / 'Hongguo.xcodeproj'
project.mkdir(exist_ok=True)

def uid(value):
    return hashlib.sha1(value.encode()).hexdigest()[:24].upper()

def quote(value):
    return json.dumps(str(value), ensure_ascii=False)

objects = {}
sources = sorted((root / 'Sources').rglob('*.swift'))
resources = sorted((root / 'Sources').rglob('*.js'))
resources += sorted(p for p in (root / 'Resources').glob('*') if p.is_file() or p.suffix == '.xcassets')
source_builds, resource_builds, file_refs = [], [], []
for paths, phase, builds in [(sources, 'source', source_builds), (resources, 'resource', resource_builds)]:
    for path in paths:
        rel = path.relative_to(root).as_posix()
        file_id, build_id = uid('file:' + rel), uid('build:' + rel)
        filetype = 'sourcecode.swift' if phase == 'source' else ('folder.assetcatalog' if path.suffix == '.xcassets' else 'text')
        objects[file_id] = f'{{isa = PBXFileReference; lastKnownFileType = {filetype}; path = {quote(rel)}; sourceTree = "<group>"; }}'
        objects[build_id] = f'{{isa = PBXBuildFile; fileRef = {file_id}; }}'
        file_refs.append(file_id)
        builds.append(build_id)

product, products, group, source_phase, resource_phase, framework_phase, target, proj = [uid(x) for x in
    ('product', 'products', 'group', 'sources', 'resources', 'frameworks', 'target', 'project')]
objects[product] = '{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = Hongguo.app; sourceTree = BUILT_PRODUCTS_DIR; }'
objects[products] = f'{{isa = PBXGroup; children = ({product},); name = Products; sourceTree = "<group>"; }}'
objects[group] = f'{{isa = PBXGroup; children = ({",".join(file_refs + [products])},); sourceTree = "<group>"; }}'
objects[source_phase] = f'{{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(source_builds)},); runOnlyForDeploymentPostprocessing = 0; }}'
objects[resource_phase] = f'{{isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(resource_builds)},); runOnlyForDeploymentPostprocessing = 0; }}'
objects[framework_phase] = '{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }'

project_configs, target_configs = [], []
for config in ('Debug', 'Release'):
    pc, tc = uid('project:' + config), uid('target:' + config)
    project_configs.append(pc); target_configs.append(tc)
    objects[pc] = '{isa = XCBuildConfiguration; buildSettings = {CLANG_ENABLE_MODULES = YES; SWIFT_VERSION = 5.0; IPHONEOS_DEPLOYMENT_TARGET = ' + release['minimumOSVersion'] + '; SDKROOT = iphoneos; }; name = ' + config + '; }'
    settings = {
        'PRODUCT_NAME': 'Hongguo', 'PRODUCT_BUNDLE_IDENTIFIER': 'com.ooiua.hongguo.ios',
        'INFOPLIST_FILE': 'Configuration/Info.plist', 'GENERATE_INFOPLIST_FILE': 'NO',
        'CURRENT_PROJECT_VERSION': str(release['build']), 'MARKETING_VERSION': release['version'],
        'CODE_SIGNING_ALLOWED': 'NO', 'CODE_SIGNING_REQUIRED': 'NO', 'CODE_SIGN_IDENTITY': '',
        'TARGETED_DEVICE_FAMILY': '1,2', 'SUPPORTED_PLATFORMS': 'iphoneos iphonesimulator',
        'SUPPORTS_MACCATALYST': 'NO', 'SWIFT_VERSION': '5.0',
        'SWIFT_STRICT_CONCURRENCY': 'targeted', 'ENABLE_USER_SCRIPT_SANDBOXING': 'YES',
        'ASSETCATALOG_COMPILER_APPICON_NAME': 'AppIcon', 'OTHER_LDFLAGS': '-lz',
        'LD_RUNPATH_SEARCH_PATHS': '$(inherited) @executable_path/Frameworks',
        'SWIFT_OPTIMIZATION_LEVEL': '-Onone' if config == 'Debug' else '-O',
        'DEBUG_INFORMATION_FORMAT': 'dwarf' if config == 'Debug' else 'dwarf-with-dsym',
        'SWIFT_ACTIVE_COMPILATION_CONDITIONS': 'DEBUG' if config == 'Debug' else '',
        'ENABLE_TESTABILITY': 'YES' if config == 'Debug' else 'NO',
    }
    objects[tc] = '{isa = XCBuildConfiguration; buildSettings = {' + ''.join(f'{k} = {quote(v)};' for k,v in settings.items()) + '}; name = ' + config + '; }'

pc_list, tc_list = uid('projectConfigs'), uid('targetConfigs')
objects[pc_list] = f'{{isa = XCConfigurationList; buildConfigurations = ({",".join(project_configs)},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }}'
objects[tc_list] = f'{{isa = XCConfigurationList; buildConfigurations = ({",".join(target_configs)},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }}'
objects[target] = f'{{isa = PBXNativeTarget; buildConfigurationList = {tc_list}; buildPhases = ({source_phase},{framework_phase},{resource_phase},); buildRules = (); dependencies = (); name = Hongguo; productName = Hongguo; productReference = {product}; productType = "com.apple.product-type.application"; }}'
objects[proj] = f'{{isa = PBXProject; attributes = {{BuildIndependentTargetsInParallel = YES; LastUpgradeCheck = 2700; }}; buildConfigurationList = {pc_list}; compatibilityVersion = "Xcode 14.0"; developmentRegion = zh-Hans; hasScannedForEncodings = 0; knownRegions = ("zh-Hans",en,Base,); mainGroup = {group}; productRefGroup = {products}; projectDirPath = ""; projectRoot = ""; targets = ({target},); }}'

# Only the main project gets the tvOS app. The original iOS graph below is
# still the source of truth for Hongguo-QA, including every iOS build setting.
main_objects = dict(objects)
tv_target, tv_product, tv_group, tv_config_list = [
    uid('tv:' + name) for name in ('target', 'product', 'group', 'configs')]
# Reuse the same services and player. Keep the touch interface, WebKit,
# local notifications, downloads and iPhone updater out of the TV executable.
tv_shared = [
    'Sources/Core/' + name + '.swift' for name in
    ('Models', 'HGCrypto', 'LibraryStore', 'WatchStats', 'WatchTimeTracker')
] + [
    'Sources/UI/' + name + '.swift' for name in
    ('CatalogLoader', 'PlayerSession', 'PlaybackSound', 'RecommendationPreloads', 'SleepTimer')
] + [
    'Sources/Account/' + name + '.swift' for name in
    ('AccountDeviceIdentity', 'AccountFollowing', 'AccountRecovery', 'AccountRules', 'AccountService',
     'FavoriteFolderCache', 'FavoriteFolders', 'InternationalSMS', 'ProgressUploadQueue', 'WebLogin')
] + [p.relative_to(root).as_posix() for p in sources if p.parent.name in ('Networking', 'Media')]
tv_shared_resources = [p.relative_to(root).as_posix() for p in resources if p.suffix in ('.txt', '.js')]
tv_sources = sorted((root / 'TV/Sources').rglob('*.swift'))
tv_resources = sorted(p for p in (root / 'TV/Resources').iterdir()
                      if not p.name.startswith('.') and (p.is_file() or p.suffix == '.xcassets'))
if not tv_sources or not any(p.suffix == '.xcassets' for p in tv_resources):
    raise SystemExit('The tvOS sources or brand asset catalog are missing from TV/.')

tv_files = []
tv_types = {'.swift': 'sourcecode.swift', '.xcassets': 'folder.assetcatalog', '.xcprivacy': 'text.plist.xml',
            '.mp4': 'video.mp4', '.png': 'image.png', '.txt': 'text', '.json': 'text.json'}

def tv_build(rel):
    # A shared source has one navigator entry and separate target memberships.
    file_id, build_id = uid('file:' + rel), uid('tv:build:' + rel)
    if rel.startswith('TV/'):
        filetype = tv_types.get(Path(rel).suffix, 'file')
        main_objects[file_id] = f'{{isa = PBXFileReference; lastKnownFileType = {filetype}; path = {quote(rel)}; sourceTree = "<group>"; }}'
        tv_files.append(file_id)
    elif file_id not in objects:
        raise SystemExit(f'Missing shared file: {rel}')
    main_objects[build_id] = f'{{isa = PBXBuildFile; fileRef = {file_id}; }}'
    return build_id

tv_phases = []
for kind, members in (
        ('Sources', tv_shared + [p.relative_to(root).as_posix() for p in tv_sources]),
        ('Frameworks', []),
        ('Resources', tv_shared_resources + [p.relative_to(root).as_posix() for p in tv_resources])):
    phase = uid('tv:phase:' + kind)
    tv_phases.append(phase)
    files = ''.join(tv_build(member) + ',' for member in members)
    main_objects[phase] = f'{{isa = PBX{kind}BuildPhase; buildActionMask = 2147483647; files = ({files}); runOnlyForDeploymentPostprocessing = 0; }}'

tv_release = release['tvOS']
tv_configs = []
for config in ('Debug', 'Release'):
    config_id = uid('tv:config:' + config)
    tv_configs.append(config_id)
    settings = {
        'PRODUCT_NAME': 'HongguoTV', 'PRODUCT_BUNDLE_IDENTIFIER': 'com.example.HongguoTV',
        'MARKETING_VERSION': tv_release['version'], 'CURRENT_PROJECT_VERSION': str(tv_release['build']),
        'SDKROOT': 'appletvos', 'SUPPORTED_PLATFORMS': 'appletvos appletvsimulator',
        'TVOS_DEPLOYMENT_TARGET': tv_release['minimumOSVersion'], 'TARGETED_DEVICE_FAMILY': '3',
        'CODE_SIGN_STYLE': 'Automatic', 'GENERATE_INFOPLIST_FILE': 'YES',
        'INFOPLIST_KEY_CFBundleDisplayName': '有个果',
        'INFOPLIST_KEY_UIApplicationSceneManifest_Generation': 'YES',
        'ASSETCATALOG_COMPILER_APPICON_NAME': 'Brand Assets',
        'SWIFT_VERSION': '5.0', 'CLANG_ENABLE_OBJC_ARC': 'YES', 'OTHER_LDFLAGS': '-lz',
        'SWIFT_STRICT_CONCURRENCY': 'targeted', 'ENABLE_USER_SCRIPT_SANDBOXING': 'YES',
        'LD_RUNPATH_SEARCH_PATHS': '$(inherited) @executable_path/Frameworks',
        'DEBUG_INFORMATION_FORMAT': 'dwarf' if config == 'Debug' else 'dwarf-with-dsym',
        'SWIFT_OPTIMIZATION_LEVEL': '-Onone' if config == 'Debug' else '-O',
        'SWIFT_ACTIVE_COMPILATION_CONDITIONS': 'DEBUG $(inherited)' if config == 'Debug' else '$(inherited)',
    }
    main_objects[config_id] = '{isa = XCBuildConfiguration; buildSettings = {' + ''.join(f'{k} = {quote(v)};' for k, v in settings.items()) + '}; name = ' + config + '; }'

main_objects[tv_config_list] = f'{{isa = XCConfigurationList; buildConfigurations = ({",".join(tv_configs)},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }}'
main_objects[tv_product] = '{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = HongguoTV.app; sourceTree = BUILT_PRODUCTS_DIR; }'
main_objects[tv_group] = f'{{isa = PBXGroup; children = ({",".join(tv_files)},); name = tvOS; sourceTree = "<group>"; }}'
main_objects[tv_target] = f'{{isa = PBXNativeTarget; buildConfigurationList = {tv_config_list}; buildPhases = ({",".join(tv_phases)},); buildRules = (); dependencies = (); name = HongguoTV; productName = HongguoTV; productReference = {tv_product}; productType = "com.apple.product-type.application"; }}'
main_objects[products] = objects[products].replace(f'({product},)', f'({product},{tv_product},)')
main_objects[group] = objects[group].replace(f'{products},)', f'{tv_group},{products},)')
main_objects[proj] = objects[proj].replace(f'targets = ({target},)', f'targets = ({target},{tv_target},)')
body = '\n'.join(f'{key} = {value};' for key,value in sorted(main_objects.items()))
(project / 'project.pbxproj').write_text('// !$*UTF8*$!\n{archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n' + body + '\n}; rootObject = ' + proj + '; }\n')
schemes = project / 'xcshareddata' / 'xcschemes'
schemes.mkdir(parents=True, exist_ok=True)
(schemes / 'Hongguo.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2700" version="1.3">
 <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="Hongguo.app" BlueprintName="Hongguo" ReferencedContainer="container:Hongguo.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction>
 <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="Hongguo.app" BlueprintName="Hongguo" ReferencedContainer="container:Hongguo.xcodeproj"/></BuildableProductRunnable></LaunchAction>
 <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"/>
 <AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>''')
tv_scheme = ET.parse(schemes / 'Hongguo.xcscheme')
for reference in tv_scheme.iter('BuildableReference'):
    reference.set('BlueprintIdentifier', tv_target)
    reference.set('BuildableName', 'HongguoTV.app')
    reference.set('BlueprintName', 'HongguoTV')
tv_launch = tv_scheme.find('LaunchAction')
tv_launch.set('allowLocationSimulation', 'NO')
ET.SubElement(ET.SubElement(tv_launch, 'CommandLineArguments'), 'CommandLineArgument', argument='-Demo', isEnabled='NO')
tv_profile = tv_scheme.find('ProfileAction')
tv_run = ET.SubElement(tv_profile, 'BuildableProductRunnable', runnableDebuggingMode='0')
ET.SubElement(tv_run, 'BuildableReference', tv_launch.find('BuildableProductRunnable/BuildableReference').attrib)
ET.indent(tv_scheme, space='  ')
tv_scheme.write(schemes / 'HongguoTV.xcscheme', encoding='utf-8', xml_declaration=True)
print(f'Generated Hongguo.xcodeproj: iOS {len(sources)} Swift sources, {len(resources)} resources; '
      f'tvOS {len(tv_sources)} dedicated + {len(tv_shared)} shared Swift sources, {len(tv_resources) + len(tv_shared_resources)} resources')

# QA uses exactly the same app objects, source list and Release.json settings.
# Generate it here so new production files cannot silently disappear from UI test builds.
qa_project = root / 'Hongguo-QA.xcodeproj'
qa_project.mkdir(exist_ok=True)
qa = dict(objects)
qa_target, qa_product, qa_file, qa_build, qa_sources, qa_frameworks, qa_resources, qa_configs, dependency, proxy = [
    uid('qa:' + name) for name in ('target', 'product', 'file', 'build', 'sources', 'frameworks', 'resources', 'configs', 'dependency', 'proxy')]
qa[qa_product] = '{isa = PBXFileReference; explicitFileType = wrapper.cfbundle; path = HongguoQATests.xctest; sourceTree = BUILT_PRODUCTS_DIR; }'
qa[qa_file] = '{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = Tests/UIQATests.swift; sourceTree = "<group>"; }'
qa[qa_build] = f'{{isa = PBXBuildFile; fileRef = {qa_file}; }}'
qa[qa_sources] = f'{{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({qa_build},); runOnlyForDeploymentPostprocessing = 0; }}'
for phase, kind in [(qa_frameworks, 'PBXFrameworksBuildPhase'), (qa_resources, 'PBXResourcesBuildPhase')]:
    qa[phase] = f'{{isa = {kind}; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }}'
qa[products] = qa[products].replace(f'({product},)', f'({product},{qa_product},)')
qa[group] = qa[group].replace(f'{products},)', f'{qa_file},{products},)')
qa[proxy] = f'{{isa = PBXContainerItemProxy; containerPortal = {proj}; proxyType = 1; remoteGlobalIDString = {target}; remoteInfo = Hongguo; }}'
qa[dependency] = f'{{isa = PBXTargetDependency; target = {target}; targetProxy = {proxy}; }}'
qa_config_ids = []
for config in ('Debug', 'Release'):
    config_id = uid('qa:config:' + config)
    qa_config_ids.append(config_id)
    test_settings = {
        'PRODUCT_NAME': 'HongguoQATests', 'PRODUCT_BUNDLE_IDENTIFIER': 'com.ooiua.hongguo.qa',
        'GENERATE_INFOPLIST_FILE': 'YES', 'TEST_TARGET_NAME': 'Hongguo',
        'CODE_SIGNING_ALLOWED': 'NO', 'CODE_SIGNING_REQUIRED': 'NO', 'CODE_SIGN_IDENTITY': '',
        'SWIFT_VERSION': '5.0', 'IPHONEOS_DEPLOYMENT_TARGET': release['minimumOSVersion'],
        'TARGETED_DEVICE_FAMILY': '1,2', 'SUPPORTED_PLATFORMS': 'iphoneos iphonesimulator',
        'LD_RUNPATH_SEARCH_PATHS': '$(inherited) @executable_path/Frameworks @loader_path/Frameworks',
    }
    qa[config_id] = '{isa = XCBuildConfiguration; buildSettings = {' + ''.join(f'{k} = {quote(v)};' for k, v in test_settings.items()) + '}; name = ' + config + '; }'
qa[qa_configs] = f'{{isa = XCConfigurationList; buildConfigurations = ({",".join(qa_config_ids)},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }}'
qa[qa_target] = f'{{isa = PBXNativeTarget; buildConfigurationList = {qa_configs}; buildPhases = ({qa_sources},{qa_frameworks},{qa_resources},); buildRules = (); dependencies = ({dependency},); name = HongguoQATests; productName = HongguoQATests; productReference = {qa_product}; productType = "com.apple.product-type.bundle.ui-testing"; }}'
qa[proj] = qa[proj].replace(f'targets = ({target},)', f'targets = ({target},{qa_target},)')
qa_body = '\n'.join(f'{key} = {value};' for key, value in sorted(qa.items()))
(qa_project / 'project.pbxproj').write_text('// !$*UTF8*$!\n{archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n' + qa_body + '\n}; rootObject = ' + proj + '; }\n')
qa_scheme = ET.parse(schemes / 'Hongguo.xcscheme')
for reference in qa_scheme.iter('BuildableReference'):
    reference.set('ReferencedContainer', 'container:Hongguo-QA.xcodeproj')
def test_reference(parent):
    ET.SubElement(parent, 'BuildableReference', BuildableIdentifier='primary', BlueprintIdentifier=qa_target,
                  BuildableName='HongguoQATests.xctest', BlueprintName='HongguoQATests', ReferencedContainer='container:Hongguo-QA.xcodeproj')
build_entry = ET.SubElement(qa_scheme.find('BuildAction/BuildActionEntries'), 'BuildActionEntry',
                           buildForTesting='YES', buildForRunning='NO', buildForProfiling='NO', buildForArchiving='NO', buildForAnalyzing='YES')
test_reference(build_entry)
test_action = ET.Element('TestAction', buildConfiguration='Debug', selectedDebuggerIdentifier='Xcode.DebuggerFoundation.Debugger.LLDB',
                        selectedLauncherIdentifier='Xcode.IDEFoundation.Launcher.LLDB', shouldUseLaunchSchemeArgsEnv='YES')
test_reference(ET.SubElement(ET.SubElement(test_action, 'Testables'), 'TestableReference', skipped='NO'))
qa_scheme.getroot().insert(1, test_action)
qa_scheme_dir = qa_project / 'xcshareddata' / 'xcschemes'
qa_scheme_dir.mkdir(parents=True, exist_ok=True)
qa_scheme.write(qa_scheme_dir / 'HongguoQA.xcscheme', encoding='utf-8', xml_declaration=True)
print('Generated Hongguo-QA.xcodeproj with the same app sources and version')
