#!/usr/bin/env python3
"""Verify the reviewed dependency graph and target membership; no SDK required."""
import argparse
import json
import pathlib
import plistlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
URL = 'https://github.com/usespeakeasy/VoiceActivityDetector.git'
REVISION = 'af2a72a72542a18d88668e74063c08bfffad53cf'
WHISPER_URL = 'https://github.com/argmaxinc/argmax-oss-swift.git'
WHISPER_REVISION = 'a2e6e622cb6d26dda8df9f3182bd72575432e655'
WHISPER_VERSION = '1.2.0'
ARGUMENT_PARSER_URL = 'https://github.com/apple/swift-argument-parser.git'
ARGUMENT_PARSER_REVISION = '6a52f3251125d74daf04fcbd5e6f08a75d074382'
ARGUMENT_PARSER_VERSION = '1.8.2'
LOCK = 'LinguaBridge.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved'
PROJECT = 'LinguaBridge.xcodeproj/project.pbxproj'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def parse_project(text):
    """Strict subset of OpenStep plist used by Xcode projects. Reject ambiguity.

    Supports dictionaries, arrays, quoted strings, comments and unquoted atoms.
    No evaluation, no reliance on formatting or object IDs.
    """
    token = re.compile(r'\s+|/\*[\s\S]*?\*/|//[^\n]*|"(?:\\.|[^"\\])*"|[{}()=;,]|[^\s{}()=;,"/]+(?:/(?![/*])[^\s{}()=;,"/]*)*')
    tokens = []
    pos = 0
    while pos < len(text):
        match = token.match(text, pos)
        require(match is not None, f'Invalid project token at {pos}')
        value = match.group(); pos = match.end()
        if not (value.isspace() or value.startswith(('//', '/*'))):
            tokens.append(value)
    i = 0
    def take():
        nonlocal i
        require(i < len(tokens), 'Unexpected end of project')
        value = tokens[i]; i += 1
        return value
    def expect(value):
        require(take() == value, f'Expected project token {value}')
    def atom(value):
        require(value not in '{}()=;,', f'Expected project atom: {value}')
        if value.startswith('"'):
            # Xcode's common escaped strings; reject unsupported escapes.
            try: return json.loads(value)
            except ValueError as error: raise ValueError('Unsupported project string escape') from error
        return value
    def parse(depth=0):
        require(depth < 100, 'Project nesting exceeds limit')
        value = take()
        if value == '{':
            result = {}
            while i < len(tokens) and tokens[i] != '}':
                key = atom(take()); expect('=')
                require(key not in result, f'Duplicate project key: {key}')
                result[key] = parse(depth+1); expect(';')
            expect('}'); return result
        if value == '(':
            result = []
            while i < len(tokens) and tokens[i] != ')':
                result.append(parse(depth+1))
                if i < len(tokens) and tokens[i] == ')': break
                expect(',')
            expect(')'); return result
        return atom(value)
    result = parse()
    require(i == len(tokens) and isinstance(result, dict), 'Trailing or invalid project data')
    return result


def check(root=ROOT, checkout=None):
    lock = json.loads((root / LOCK).read_text())
    require(lock.get('version') in (2, 3), 'Unexpected package lock schema')
    require(lock.get('pins') == [{'identity': 'argmax-oss-swift', 'kind': 'remoteSourceControl', 'location': 'https://github.com/argmaxinc/argmax-oss-swift.git', 'state': {'revision': 'a2e6e622cb6d26dda8df9f3182bd72575432e655', 'version': '1.2.0'}}, {'identity': 'eventsource', 'kind': 'remoteSourceControl', 'location': 'https://github.com/mattt/EventSource.git', 'state': {'revision': 'c3c9534a38895f13a6fd929ea18619c97f889631', 'version': '1.6.1'}}, {'identity': 'mlx-swift', 'kind': 'remoteSourceControl', 'location': 'https://github.com/ml-explore/mlx-swift', 'state': {'revision': '4838dd67987ffb10bfa75005cdf5f8766171d3e8', 'version': '0.33.1'}}, {'identity': 'mlx-swift-lm', 'kind': 'remoteSourceControl', 'location': 'https://github.com/ml-explore/mlx-swift-lm.git', 'state': {'revision': 'ca661dc6885f8603e911746838b60d312439a368', 'version': '3.33.0'}}, {'identity': 'swift-argument-parser', 'kind': 'remoteSourceControl', 'location': 'https://github.com/apple/swift-argument-parser.git', 'state': {'revision': '6a52f3251125d74daf04fcbd5e6f08a75d074382', 'version': '1.8.2'}}, {'identity': 'swift-asn1', 'kind': 'remoteSourceControl', 'location': 'https://github.com/apple/swift-asn1.git', 'state': {'revision': '298eca20ac3bff311aea140d21ee221f1cc04460', 'version': '1.8.1'}}, {'identity': 'swift-collections', 'kind': 'remoteSourceControl', 'location': 'https://github.com/apple/swift-collections.git', 'state': {'revision': 'c423e344e9d88520855da70b8e51c38624895e8b', 'version': '1.7.8'}}, {'identity': 'swift-crypto', 'kind': 'remoteSourceControl', 'location': 'https://github.com/apple/swift-crypto.git', 'state': {'revision': 'da9d28d69ebe3894b18376c8f2395c2f37b8448f', 'version': '4.5.2'}}, {'identity': 'swift-huggingface', 'kind': 'remoteSourceControl', 'location': 'https://github.com/huggingface/swift-huggingface.git', 'state': {'revision': '4937896c2202083ddeb7af4396ab6be909c5b572', 'version': '1.0.2'}}, {'identity': 'swift-jinja', 'kind': 'remoteSourceControl', 'location': 'https://github.com/huggingface/swift-jinja.git', 'state': {'revision': '6221a38fbf4719ef1b5cfe406eedf38d035edfde', 'version': '3.4.0'}}, {'identity': 'swift-numerics', 'kind': 'remoteSourceControl', 'location': 'https://github.com/apple/swift-numerics', 'state': {'revision': '0c0290ff6b24942dadb83a929ffaaa1481df04a2', 'version': '1.1.1'}}, {'identity': 'swift-syntax', 'kind': 'remoteSourceControl', 'location': 'https://github.com/swiftlang/swift-syntax.git', 'state': {'revision': '79e4b74a295b6eb74a8b585e3a39d29e70c1dbd1', 'version': '603.0.2'}}, {'identity': 'swift-transformers', 'kind': 'remoteSourceControl', 'location': 'https://github.com/huggingface/swift-transformers.git', 'state': {'revision': '402a8a1105f52038b0949d9596981fc9e32bed17', 'version': '1.4.0'}}, {'identity': 'voiceactivitydetector', 'kind': 'remoteSourceControl', 'location': 'https://github.com/usespeakeasy/VoiceActivityDetector.git', 'state': {'revision': 'af2a72a72542a18d88668e74063c08bfffad53cf'}}, {'identity': 'yyjson', 'kind': 'remoteSourceControl', 'location': 'https://github.com/ibireme/yyjson.git', 'state': {'revision': '6447536015f3d600f3d65323b10976103b337ca7', 'version': '0.13.0'}}], 'Dependency graph differs from reviewed pin')
    expected_entitlements = {
        'LinguaBridge/RegionCapture.entitlements': {
            'com.apple.security.application-groups': ['$(REGION_CAPTURE_GROUP)'],
            'keychain-access-groups': ['$(AppIdentifierPrefix)com.linguabridge.ai.interpreter',
                                       '$(AppIdentifierPrefix)com.linguabridge.ai.interpreter.shared']},
        'BroadcastOCR/RegionCapture.entitlements': {
            'com.apple.security.application-groups': ['$(REGION_CAPTURE_GROUP)']},
        'KeyboardExtension/KeyboardExtension.entitlements': {
            'com.apple.security.application-groups': ['$(REGION_CAPTURE_GROUP)'],
            'keychain-access-groups': ['$(AppIdentifierPrefix)com.linguabridge.ai.interpreter.shared']},
    }
    for relative, expected in expected_entitlements.items():
        path = root / relative
        require(path.is_file() and not path.is_symlink() and
                plistlib.loads(path.read_bytes()) == expected,
                f'{relative}: entitlements differ from reviewed minimum')
    project = parse_project((root / PROJECT).read_text())
    objects = project['objects']
    def obj(key, isa):
        value = objects.get(key, {})
        require(value.get('isa') == isa, f'Missing {isa}: {key}')
        return value
    def phase(target, isa):
        phases = [objects[key] for key in target['buildPhases'] if objects[key]['isa'] == isa]
        require(len(phases) == 1, f'Missing or duplicate {isa}')
        return phases[0]
    def source_names(target):
        names = [obj(obj(key, 'PBXBuildFile')['fileRef'], 'PBXFileReference')['path']
                 for key in phase(target, 'PBXSourcesBuildPhase')['files']]
        require(len(names) == len(set(names)), 'Duplicate compile source')
        return set(names)
    project_object = obj(project['rootObject'], 'PBXProject')
    targets = {key: obj(key, 'PBXNativeTarget') for key in project_object['targets']}
    by_name = {value['name']: (key, value) for key, value in targets.items()}
    require(len(targets) == len(by_name) == 5 and set(by_name) == {'LinguaBridge', 'BroadcastOCR', 'KeyboardExtension', 'SafariExtension', 'LinguaBridgeNativeTests'}, 'Unexpected target graph')
    app_id, app = by_name['LinguaBridge']; ext_id, ext = by_name['BroadcastOCR']; kb_id, kb = by_name['KeyboardExtension']; safari_id, safari = by_name['SafariExtension']; native_id, native = by_name['LinguaBridgeNativeTests']
    attrs = project_object['attributes']['TargetAttributes']
    capability = 'com.apple.ApplicationGroups.iOS'
    enabled = {key for key, value in attrs.items() if capability in value.get('SystemCapabilities', {})}
    require(enabled == {app_id, ext_id, kb_id, safari_id}, 'App Groups capability assigned to wrong targets')
    for key in enabled:
        require(attrs[key]['SystemCapabilities'][capability].get('enabled') == '1', 'App Groups capability disabled')
    remotes = [key for key, value in objects.items() if value.get('isa') == 'XCRemoteSwiftPackageReference']
    locals_ = [key for key, value in objects.items() if value.get('isa') == 'XCLocalSwiftPackageReference']
    require(len(remotes) == 5 and len(locals_) == 1, 'Unexpected package graph')
    references = project_object.get('packageReferences', [])
    require(len(references) == 6 and set(references) == set(remotes + locals_), 'Unexpected package references')
    remote_by_url = {}
    for key in remotes:
        package = obj(key, 'XCRemoteSwiftPackageReference')
        require(package['repositoryURL'] not in remote_by_url, 'Duplicate remote package')
        remote_by_url[package['repositoryURL']] = (key, package)
    require(set(remote_by_url) == {URL, WHISPER_URL, 'https://github.com/ml-explore/mlx-swift-lm.git', 'https://github.com/huggingface/swift-huggingface.git', 'https://github.com/huggingface/swift-transformers.git'}, 'Wrong remote package set')
    require(remote_by_url[URL][1]['requirement'] == {'kind':'revision','revision':REVISION}, 'Project pin mismatch')
    require(remote_by_url[WHISPER_URL][1]['requirement'] == {'kind':'exactVersion','version':WHISPER_VERSION}, 'WhisperKit pin mismatch')
    local_package = obj(locals_[0], 'XCLocalSwiftPackageReference')
    require(local_package.get('relativePath') == 'Vendor/COpus', 'Local package path mismatch')
    require((root / 'Vendor/COpus/Package.swift').is_file(), 'Vendored COpus package missing')
    products = app['packageProductDependencies']; require(len(products) == 8, 'Main app package product mismatch')
    require(not ext.get('packageProductDependencies') and not kb.get('packageProductDependencies') and len(safari.get('packageProductDependencies', [])) == 5 and not native.get('packageProductDependencies'), 'Unexpected non-app package dependency')
    by_product = {}
    for key in products:
        product = obj(key, 'XCSwiftPackageProductDependency')
        require(product['productName'] not in by_product, 'Duplicate package product')
        by_product[product['productName']] = (key, product)
    require(set(by_product) == {'VoiceActivityDetector', 'COpus', 'WhisperKit', 'MLXLLM', 'MLXLMCommon', 'MLXHuggingFace', 'HuggingFace', 'Tokenizers'}, 'Wrong product set')
    require(by_product['VoiceActivityDetector'][1]['package'] == remote_by_url[URL][0], 'Wrong VoiceActivityDetector package')
    require(by_product['WhisperKit'][1]['package'] == remote_by_url[WHISPER_URL][0], 'Wrong WhisperKit package')
    require(by_product['COpus'][1]['package'] == locals_[0], 'Wrong COpus package')
    files = phase(app, 'PBXFrameworksBuildPhase')['files']
    require(len(files) == 8 and {obj(key, 'PBXBuildFile').get('productRef') for key in files} == set(products), 'Wrong main app framework linkage')
    require(phase(ext, 'PBXFrameworksBuildPhase')['files'] == [], 'Unexpected extension framework linkage')
    require(phase(kb, 'PBXFrameworksBuildPhase')['files'] == [], 'Unexpected keyboard framework linkage')
    require(source_names(app) == {p.name for p in (root/'LinguaBridge').glob('*.swift')}, 'App source membership mismatch')
    require(source_names(ext) == {'RegionCaptureChannel.swift', 'SampleHandler.swift'}, 'Extension source membership mismatch')
    require(source_names(kb) == {p.name for p in (root/'KeyboardExtension').glob('*.swift')}, 'Keyboard source membership mismatch')
    require(kb['productType'] == 'com.apple.product-type.app-extension', 'Keyboard target type changed')
    embed = phase(app, 'PBXCopyFilesBuildPhase')
    require({obj(key, 'PBXBuildFile')['fileRef'] for key in embed['files']} == {ext['productReference'], kb['productReference'], safari['productReference']}, 'Embedded app extensions mismatch')
    require({obj(key, 'PBXTargetDependency')['target'] for key in app['dependencies']} == {ext_id, kb_id, safari_id}, 'App extension dependencies mismatch')
    all_configs = {key for key,value in objects.items() if value.get('isa') == 'XCBuildConfiguration'}
    used_configs = set()
    def configurations(target):
        keys = obj(target['buildConfigurationList'], 'XCConfigurationList')['buildConfigurations']
        require(len(keys) == 2 and not used_configs.intersection(keys), 'Unexpected build configurations')
        used_configs.update(keys)
        result = {obj(key, 'XCBuildConfiguration')['name']:obj(key, 'XCBuildConfiguration')['buildSettings'] for key in keys}
        require(set(result) == {'Debug','Release'}, 'Missing Debug/Release configuration')
        for key in keys:
            require(not objects[key].get('baseConfigurationReference'), 'Unreviewed base configuration')
        for config in result.values():
            for key in config:
                base = key.split('[', 1)[0]
                require(base not in ('CODE_SIGN_IDENTITY', 'CODE_SIGN_LOCAL_EXECUTION_IDENTITY', 'PROVISIONING_PROFILE', 'PROVISIONING_PROFILE_SPECIFIER', 'CODE_SIGNING_ALLOWED', 'CODE_SIGNING_REQUIRED'), f'Unreviewed signing override: {key}')
                require('[' not in key or base not in ('CODE_SIGN_ENTITLEMENTS','CODE_SIGN_STYLE','DEVELOPMENT_TEAM','REGION_CAPTURE_GROUP','PRODUCT_BUNDLE_IDENTIFIER'), f'Conditional signing override: {key}')
            require(config.get('SWIFT_VERSION') == '5.0', 'Swift mode changed')
            require(config.get('SWIFT_STRICT_CONCURRENCY') == 'complete', 'Strict concurrency checking missing')
            require(config.get('SWIFT_TREAT_WARNINGS_AS_ERRORS') != 'YES', 'Native warning gate must be staged, not globally enabled')
        return result
    for config in configurations(project_object).values():
        require(not any(k in config for k in ('CODE_SIGN_ENTITLEMENTS','DEVELOPMENT_TEAM','REGION_CAPTURE_GROUP','PRODUCT_BUNDLE_IDENTIFIER','CODE_SIGN_STYLE')), 'Unexpected project-wide signing override')
    for target in (app, ext, kb, safari, native):
        configs = configurations(target)
        for config in configs.values():
            require(config.get('CODE_SIGN_STYLE') == 'Automatic', 'Signing style changed')
            require(config.get('DEVELOPMENT_TEAM') == '', 'Unsigned re-signing route changed')
            if target is app or target is ext or target is kb or target is safari:
                expected_entitlements = {id(app): 'LinguaBridge/RegionCapture.entitlements', id(ext): 'BroadcastOCR/RegionCapture.entitlements', id(kb): 'KeyboardExtension/KeyboardExtension.entitlements', id(safari): 'SafariExtension/SafariExtension.entitlements'}[id(target)]
                expected_bundle = {id(app): 'com.linguabridge.ai.interpreter', id(ext): 'com.linguabridge.ai.interpreter.BroadcastOCR', id(kb): 'com.linguabridge.ai.interpreter.KeyboardExtension', id(safari): 'com.linguabridge.ai.interpreter.SafariExtension'}[id(target)]
                require(config.get('CODE_SIGN_ENTITLEMENTS') == expected_entitlements, 'App Group entitlements wiring changed')
                require(config.get('REGION_CAPTURE_GROUP') == 'group.com.linguabridge.ai.interpreter', 'App Group identifier changed')
                require(config.get('PRODUCT_BUNDLE_IDENTIFIER') == expected_bundle, 'App/extension bundle identifier changed')
            else:
                require(not config.get('CODE_SIGN_ENTITLEMENTS') and not config.get('REGION_CAPTURE_GROUP'), 'Unexpected native test App Group signing')
            require(config.get('IPHONEOS_DEPLOYMENT_TARGET') == '18.0', 'Deployment target changed')
            flags = config.get('SWIFT_ACTIVE_COMPILATION_CONDITIONS', '')
            if isinstance(flags, list): flags = ' '.join(flags)
            if target is ext or target is kb or target is safari:
                require(config.get('APPLICATION_EXTENSION_API_ONLY') == 'YES' and 'LINGUABRIDGE_REQUIRE_VAD' not in flags, 'Unsafe extension configuration')
                require(config.get('INFOPLIST_FILE') == ('BroadcastOCR/Info.plist' if target is ext else 'KeyboardExtension/Info.plist' if target is kb else 'SafariExtension/Info.plist'), 'Extension Info.plist wiring changed')
            elif target is app:
                require('LINGUABRIDGE_REQUIRE_VAD' in flags.split(), 'App VAD requirement missing')
            else:
                require(config.get('TEST_HOST') == '$(BUILT_PRODUCTS_DIR)/LinguaBridge.app/LinguaBridge' and config.get('BUNDLE_LOADER') == '$(TEST_HOST)', 'Native test host settings changed')
        if target is app: require(configs['Debug'].get('ENABLE_TESTABILITY') == 'YES', 'App Debug testability missing')
    require(len(all_configs) == 12 and used_configs == all_configs, 'Unexpected build configuration count')
    require(native['productType'] == 'com.apple.product-type.bundle.unit-test', 'Native XCTest target type changed')
    require(len(native['dependencies']) == 1 and obj(native['dependencies'][0], 'PBXTargetDependency')['target'] == app_id, 'Native test host dependency missing')
    require(source_names(native) == {p.name for p in (root/'NativeTests').glob('*.swift')} == {'ProductionModuleTests.swift'}, 'Native test source membership mismatch')
    if checkout is not None:
        checkouts = pathlib.Path(checkout)/'checkouts'
        entries = {entry.name.lower(): entry for entry in checkouts.iterdir()}
        # The lock above is pinned exactly; every remote pin must have a
        # checkout at its reviewed revision (15 packages incl. MLX graph).
        expected_checkouts = {pin['identity'].lower(): pin['state']['revision']
                              for pin in lock['pins']}
        require(set(entries) == set(expected_checkouts), 'Unexpected checkout graph')
        for name, revision in expected_checkouts.items():
            git = lambda *args, entry=entries[name]: subprocess.check_output(
                ['git', '-C', str(entry), *args], text=True, stderr=subprocess.STDOUT).strip()
            require(git('rev-parse', 'HEAD') == revision, f'Checked-out commit differs from reviewed pin: {name}')
            require(not git('status', '--porcelain', '--untracked-files=all'), f'Package checkout contains local modifications: {name}')
    print('Dependency pin, target membership and build settings verified' + ('; checkout verified' if checkout is not None else ' (static only)'))

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check-checkout', type=pathlib.Path)
    args = parser.parse_args()
    try:
        check(checkout=args.check_checkout)
    except (ValueError, KeyError, TypeError, OSError, plistlib.InvalidFileException, subprocess.CalledProcessError) as e:
        print(f'Dependency preflight failed: {e}', file=sys.stderr)
        sys.exit(1)
