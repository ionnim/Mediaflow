#!/usr/bin/env python3
"""Prepare unsigned public Debug products in an ephemeral Actions workspace only.

The local signed builds keep their original identifiers and legacy launch routes.
The package lock and the engine's build features must remain unchanged.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import stat


def prepare_app(root):
    # Limit the override to the compatibility constants in disposable sources.
    # No rewriting of user data, entitlements, project settings or binaries.
    changes = {
        'Mediaflow/App/AppBrand.swift': [
            ('"de.superuser404.Sodalite"', '"com.ionnim.mediaflow"'),
            ('"SodaliteSync"', '"MediaflowSync"'),
            ('"Sodalite_DeviceID"', '"Mediaflow_DeviceID"'),
            ('"sodalite.all"', '"mediaflow.all"'),
            ('"sodalite.openLiveStreams"', '"mediaflow.openLiveStreams"'),
            ('"sodalite"', 'urlScheme'),
            ('"sodalite-dl"', '"mediaflow-dl"'),
        ],
        'Mediaflow/Features/AppIntents/MediaflowIntents.swift': [
            ('"OpenSodaliteIntent"', '"OpenMediaflowIntent"'),
        ],
        'MediaflowTopShelf/Shared/TopShelfItem.swift': [
            ('"SodaliteSourceServerID"', '"MediaflowSourceServerID"'),
        ],
    }
    for plist in ('Info.plist', 'Info-macOS.plist'):
        changes['SupportingFiles/' + plist] = [
            ('<string>$(MEDIAFLOW_PREVIOUS_URL_SCHEME)</string>', ''),
        ]
    for name, edits in changes.items():
        path = root / name
        source = path.read_text(encoding='utf-8')
        for old, new in edits:
            if source.count(old) != 1:
                raise ValueError(f'Check public Debug identifiers in {name}')
            source = source.replace(old, new)
        path.write_text(source, encoding='utf-8')


def prepare_engine(engine):
    # Only the private, ignored HLS refresh tag and issue labels in diagnostics
    # differ from the pinned package. Keep issue numbers and upstream notices.
    touched = []
    for path in sorted((engine / 'Sources' / 'AetherEngine').rglob('*.swift')):
        source = path.read_text(encoding='utf-8')
        if 'sodalite' not in source.lower():
            continue
        def display_line(line):
            if line.lstrip().startswith(('//', '/*', '*')):
                return line
            code, delimiter, comment = line.partition('//')
            code = re.sub(r'Sodalite#(?=\d+)', 'upstream #', code)
            code = code.replace('#EXT-X-SODALITE-REFRESH:', '#EXT-X-MEDIAFLOW-REFRESH:')
            return code + delimiter + comment
        public = ''.join(display_line(line) for line in source.splitlines(keepends=True))
        if public != source:
            # SwiftPM protects checked-out sources. Restore their mode after writing.
            if path.is_symlink() or engine not in path.resolve().parents:
                raise ValueError(f'Unexpected package source: {path.name}')
            mode = stat.S_IMODE(path.stat().st_mode)
            try:
                path.chmod(mode | stat.S_IWUSR)
                path.write_text(public, encoding='utf-8')
            finally:
                path.chmod(mode)
            touched.append(path)
    print(f'Adjusted diagnostic labels and HLS refresh tags in {len(touched)} Swift files.')


def main():
    if os.getenv('GITHUB_ACTIONS') != 'true' or os.getenv('GITHUB_REPOSITORY') != 'ionnim/Mediaflow':
        raise SystemExit('Run only in the Mediaflow Actions build job.')
    root = Path(os.environ['GITHUB_WORKSPACE']).resolve(strict=True)
    job = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    engine = (job / 'MediaflowPackages/checkouts/AetherEngine').resolve(strict=True)
    if root != Path.cwd().resolve() or job not in engine.parents or not (engine / '.git').exists():
        raise SystemExit('Use the job-specific source and package checkouts.')
    lock = root / 'Mediaflow.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved'
    pin = next(p for p in json.loads(lock.read_bytes())['pins'] if p['identity'] == 'aetherengine')
    revision = subprocess.check_output(['git', '-C', engine, 'rev-parse', 'HEAD'], text=True).strip()
    if revision != pin['state']['revision'] or revision not in (root / 'project.yml').read_text():
        raise SystemExit('AetherEngine revision mismatch.')
    print('AetherEngine base revision', revision)
    prepare_app(root)
    prepare_engine(engine)


if __name__ == '__main__':
    main()
