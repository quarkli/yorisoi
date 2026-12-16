#!/usr/bin/env python3
"""Turn a published APK into a rescue APK with a higher versionCode.

Android never installs an older versionCode over a newer one, so a companion
whose update fails cannot go back to the version that worked. The release
therefore carries the previous release's APK again, unchanged apart from its
versionCode (the new release's code + 1). The output still has to be zipaligned
and signed with the project key; its old signature is dropped here.

usage: rescue_apk.py INPUT.apk OUTPUT.apk VERSION_CODE
"""
import struct
import sys
import zipfile

VERSION_CODE_ATTR = 0x0101021B
RES_XML_RESOURCE_MAP_TYPE = 0x0180
RES_XML_START_ELEMENT_TYPE = 0x0102
TYPE_INT_DEC = 0x10
TYPE_INT_HEX = 0x11


def patch_version_code(manifest: bytes, code: int) -> tuple[bytes, int]:
    data = bytearray(manifest)
    kind, header, size = struct.unpack_from('<HHI', data, 0)
    if kind != 0x0003 or size != len(data):
        raise ValueError('AndroidManifest.xml is not compiled binary XML')
    resource_ids: list[int] = []
    offset = header
    while offset < len(data):
        kind, header, size = struct.unpack_from('<HHI', data, offset)
        if size < 8 or offset + size > len(data):
            raise ValueError('Malformed binary XML chunk')
        if kind == RES_XML_RESOURCE_MAP_TYPE:
            count = (size - header) // 4
            resource_ids = list(struct.unpack_from(f'<{count}I', data, offset + header))
        elif kind == RES_XML_START_ELEMENT_TYPE:
            # The first element is <manifest>; versionCode is one of its attributes.
            ext = offset + header
            attr_start, attr_size, attr_count = struct.unpack_from('<HHH', data, ext + 8)
            for i in range(attr_count):
                attr = ext + attr_start + i * attr_size
                name = struct.unpack_from('<I', data, attr + 4)[0]
                if name < len(resource_ids) and resource_ids[name] == VERSION_CODE_ATTR:
                    data_type = data[attr + 15]
                    if data_type not in (TYPE_INT_DEC, TYPE_INT_HEX):
                        raise ValueError('versionCode is not an integer')
                    old = struct.unpack_from('<I', data, attr + 16)[0]
                    struct.pack_into('<I', data, attr + 16, code)
                    return bytes(data), old
            raise ValueError('The manifest element has no versionCode')
        offset += size
    raise ValueError('No manifest element found')


def main(source: str, target: str, code_text: str) -> None:
    code = int(code_text)
    if not 0 < code < 2**31:
        raise ValueError('versionCode out of range')
    with zipfile.ZipFile(source) as apk, zipfile.ZipFile(target, 'w') as out:
        old = None
        for info in apk.infolist():
            name = info.filename
            upper = name.upper()
            # Drop any v1 signature; apksigner writes a fresh one.
            if upper.startswith('META-INF/') and (
                    upper.endswith(('.SF', '.RSA', '.DSA', '.EC')) or upper == 'META-INF/MANIFEST.MF'):
                continue
            body = apk.read(info)
            if name == 'AndroidManifest.xml':
                body, old = patch_version_code(body, code)
            copy = zipfile.ZipInfo(name, info.date_time)
            copy.compress_type = info.compress_type
            copy.external_attr = info.external_attr
            out.writestr(copy, body)
        if old is None:
            raise ValueError('APK has no AndroidManifest.xml')
        if code <= old:
            raise ValueError(f'Rescue versionCode {code} must exceed the original {old}')
    print(f'{source}: versionCode {old} -> {code}')


if __name__ == '__main__':
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    main(*sys.argv[1:])
