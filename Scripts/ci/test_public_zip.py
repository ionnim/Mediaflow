#!/usr/bin/env python3
"""Exercise the distribution gate without installing or signing an application."""
import contextlib
import gzip
import io
import plistlib
import unittest
import zipfile

from check_public_zip import check, project_version


def fixture(platform, extra=None, schemes=('mediaflow',), app_override=None, extension_override=None):
    data = io.BytesIO()
    root = 'Mediaflow.app/'
    mac = platform == 'macOS'
    version, build = project_version()
    numbers = {'CFBundleShortVersionString': version, 'CFBundleVersion': build}
    info = {
        **numbers,
        'CFBundleIdentifier': 'com.ionnim.mediaflow',
        'CFBundleExecutable': 'Mediaflow',
        'CFBundleDisplayName': 'Mediaflow',
        'CFBundleURLTypes': [{'CFBundleURLSchemes': list(schemes)}],
    }
    info.update(app_override or {})
    with zipfile.ZipFile(data, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
        archive.writestr(root + ('Contents/Info.plist' if mac else 'Info.plist'),
                         plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
        archive.writestr(root + ('Contents/MacOS/' if mac else '') + 'Mediaflow', b'Mediaflow')
        name, suffix = {
            'iOS': ('MediaflowDownloadActivity', 'DownloadActivity'),
            'tvOS': ('MediaflowTopShelf', 'TopShelf'),
            'macOS': ('MediaflowWidgets', 'Widgets'),
        }[platform]
        contents = 'Contents/' if mac else ''
        path = root + contents + 'PlugIns/' + name + '.appex/' + contents
        ext = {**numbers, 'CFBundleExecutable': name, 'CFBundleIdentifier': 'com.ionnim.mediaflow.' + suffix}
        ext.update(extension_override or {})
        archive.writestr(path + 'Info.plist', plistlib.dumps(ext))
        archive.writestr(path + ('MacOS/' if mac else '') + name, b'extension')
        for name, payload in (extra or {}).items():
            archive.writestr(root + name, payload)
    data.seek(0)
    return data


class PublicArchiveTests(unittest.TestCase):
    def test_mediaflow_products(self):
        for platform in ['macOS', 'iOS', 'tvOS']:
            with self.subTest(platform=platform), contextlib.redirect_stdout(io.StringIO()):
                check(fixture(platform), platform)

    def test_version_must_match_project(self):
        for key in ['CFBundleShortVersionString', 'CFBundleVersion']:
            for platform in ['macOS', 'iOS', 'tvOS']:
                with self.subTest(key=key, platform=platform, product='app'):
                    with self.assertRaisesRegex(SystemExit, 'application version'):
                        check(fixture(platform, app_override={key: 'stale'}), platform)
                with self.subTest(key=key, platform=platform, product='extension'):
                    with self.assertRaisesRegex(SystemExit, 'Mediaflow.* version'):
                        check(fixture(platform, extension_override={key: 'stale'}), platform)

    def test_extra_url_scheme(self):
        with self.assertRaisesRegex(SystemExit, 'URL registrations'):
            check(fixture('iOS', schemes=('mediaflow', 'old-app')), 'iOS')

    def test_files_and_binary_text(self):
        for path, data in [
            ('cover-sOdALiTe.png', b'cover'),
            ('PlugIns/MediaflowTopShelf.appex/ru.lproj/InfoPlist.strings', 'SODALITE'.encode('utf-16')),
            ('Metadata.appintents/extract.actionsdata', b'OpenSodaliteIntent'),
            ('Frameworks/Test', b'\0' * (1024 * 1024 - 2) + b'sOdAlItE'),
            ('Wikidata.ru.tsv.gz', gzip.compress(b'123\t456\t\tSodalite\n')),
            ('ar.lproj/Localizable.strings', 'Sodalite'.encode('utf-32-be')),
        ]:
            with self.subTest(path=path), self.assertRaisesRegex(SystemExit, 'brand check failed'):
                check(fixture('tvOS', {path: data}), 'tvOS')


if __name__ == '__main__':
    unittest.main()
