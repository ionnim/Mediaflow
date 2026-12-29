#!/usr/bin/env python3
"""Read the actual distribution ZIP, including nested extensions and Siri dictionaries."""
import ctypes
import gzip
from pathlib import Path
import plistlib
import re
import sys
import zipfile


MARKERS = tuple('sodalite'.encode(enc) for enc in (
    'utf-8', 'utf-16-le', 'utf-16-be', 'utf-32-le', 'utf-32-be'))
OVERLAP = max(map(len, MARKERS)) - 1


def contains_label(data):
    data = data.lower()
    return any(marker in data for marker in MARKERS)


def unpack_siri(data):
    # Apple Compression framework, COMPRESSION_LZFSE
    decode = ctypes.CDLL('/usr/lib/libcompression.dylib').compression_decode_buffer
    decode.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p,
                       ctypes.c_size_t, ctypes.c_void_p, ctypes.c_int]
    decode.restype = ctypes.c_size_t
    size = 65536
    while size <= 32 * 1024 * 1024:
        output = ctypes.create_string_buffer(size)
        used = decode(output, size, data, len(data), None, 0x801)
        if 0 < used < size:
            return output.raw[:used]
        if not used:
            break
        size *= 2
    raise ValueError('Unable to verify compressed Siri metadata')


def project_version():
    spec = (Path(__file__).resolve().parents[2] / 'project.yml').read_text(encoding='utf-8')
    # Both settings are shared by all targets in settings.base.
    def setting(key, pattern):
        values = re.findall(rf'^    {key}:\s*"?({pattern})"?\s*$', spec, re.MULTILINE)
        if len(values) != 1:
            raise SystemExit(f'Expected a single {key} in project.yml')
        return values[0]
    return setting('MARKETING_VERSION', r'[0-9]+\.[0-9]+\.[0-9]+'), setting('CURRENT_PROJECT_VERSION', r'[0-9]+')


def bundle_version(info):
    return info.get('CFBundleShortVersionString'), info.get('CFBundleVersion')


def check(zipped, platform):
    expected = project_version()
    prefix = 'Mediaflow.app/'
    info_path = prefix + ('Contents/' if platform == 'macOS' else '') + 'Info.plist'
    extensions = {
        'iOS': ('MediaflowDownloadActivity', 'DownloadActivity'),
        'tvOS': ('MediaflowTopShelf', 'TopShelf'),
        'macOS': ('MediaflowWidgets', 'Widgets'),
    }
    extension, suffix = extensions[platform]
    problems = []
    count = siri = 0
    with zipfile.ZipFile(zipped) as archive:
        info = plistlib.loads(archive.read(info_path))
        if (info.get('CFBundleDisplayName') != 'Mediaflow' or info.get('CFBundleExecutable') != 'Mediaflow'
                or info.get('CFBundleIdentifier') != 'com.ionnim.mediaflow'):
            problems.append('application identity')
        if bundle_version(info) != expected:
            problems.append('application version or build number')
        schemes = [scheme for group in info.get('CFBundleURLTypes', [])
                   for scheme in group.get('CFBundleURLSchemes', [])]
        if schemes != ['mediaflow']:
            problems.append('URL registrations')
        executable = prefix + ('Contents/MacOS/' if platform == 'macOS' else '') + 'Mediaflow'
        if archive.getinfo(executable).file_size == 0:
            problems.append('empty executable')
        contents = 'Contents/' if platform == 'macOS' else ''
        extension_root = f'{prefix}{contents}PlugIns/{extension}.appex/{contents}'
        extension_info = extension_root + 'Info.plist'
        found = {name for name in archive.namelist()
                 if name.endswith(('.appex/Info.plist', '.appex/Contents/Info.plist'))}
        if found != {extension_info}:
            problems.append(f'expected only the {extension} extension')
        if extension_info in found:
            ext_info = plistlib.loads(archive.read(extension_info))
            if (ext_info.get('CFBundleExecutable') != extension
                    or ext_info.get('CFBundleIdentifier') != f'com.ionnim.mediaflow.{suffix}'):
                problems.append(f'{extension} identity')
            if bundle_version(ext_info) != expected:
                problems.append(f'{extension} version or build number')
            binary = extension_root + ('MacOS/' if platform == 'macOS' else '') + extension
            if binary not in archive.namelist() or not archive.getinfo(binary).file_size:
                problems.append(f'{extension} executable')
        if contains_label(archive.comment):
            problems.append('archive comment')
        seen = set()
        for item in archive.infolist():
            name = item.filename
            if (not name.startswith(prefix) or '..' in Path(name).parts or name in seen
                    or contains_label(name.encode()) or contains_label(item.extra + item.comment)):
                problems.append('archive entry ' + name)
            seen.add(name)
            if item.is_dir():
                continue
            count += 1
            with archive.open(item) as stream:
                tail = b''
                hit = False
                while chunk := stream.read(1024 * 1024):
                    if contains_label(tail + chunk):
                        hit = True
                    tail = chunk[-OVERLAP:]
            if name.endswith('.tsv.gz'):
                # The bundled Wikidata name directory is itself gzip-compressed.
                with archive.open(item) as compressed, gzip.GzipFile(fileobj=compressed) as stream:
                    tail = b''
                    while chunk := stream.read(1024 * 1024):
                        hit |= contains_label(tail + chunk)
                        tail = chunk[-OVERLAP:]
            if name.endswith('.lzfse'):
                siri += 1
                hit |= contains_label(unpack_siri(archive.read(item)))
            if name.endswith(('.plist', '.strings', '.stringsdict')):
                raw = archive.read(item)
                if raw.startswith((b'bplist', b'<?xml', b'<plist')):
                    hit |= contains_label(str(plistlib.loads(raw)).encode())
            if hit:
                problems.append(name)
    if problems:
        raise SystemExit('Public brand check failed in ' + ', '.join(problems[:15]))
    print(f'Mediaflow version verified for {platform}: {expected[0]} ({expected[1]})')
    print(f'Mediaflow brand verified for {platform}: {count} files, {siri} compressed dictionaries, 0 legacy matches.')


if __name__ == '__main__':
    if sys.argv[1:] == ['--version']:
        print('-'.join(project_version()))
    else:
        check(sys.argv[1], sys.argv[2])
