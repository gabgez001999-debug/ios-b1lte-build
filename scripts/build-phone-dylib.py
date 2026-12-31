#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause
"""Build b2l-phone-v4.dylib (arm64e) and its kernel seed header."""
from pathlib import Path
import argparse, hashlib, subprocess, tempfile, struct

r = Path(__file__).resolve().parents[1]
p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
sdk = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
with tempfile.TemporaryDirectory(prefix='b2l-phone-') as td:
    lib = Path(td) / 'b2l-phone-v4.dylib'
    subprocess.run(['xcrun', '--sdk', 'iphoneos', 'clang', '-target', 'arm64e-apple-ios26.0', '-isysroot', sdk,
                    '-Os', '-fobjc-arc', '-Wall', '-Wextra', '-Werror', '-Wno-deprecated-declarations',
                    '-dynamiclib', '-install_name', '/usr/local/lib/b2l-phone-v4.dylib',
                    '-framework', 'Foundation', '-framework', 'UIKit', '-framework', 'AVFAudio', '-framework', 'AudioToolbox',
                    str(r / 'userspace/b2l-phone.m'), '-o', str(lib)], check=True)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--identifier', 'dev.b2l.phone', str(lib)], check=True)
    subprocess.run(['/usr/bin/codesign', '--verify', str(lib)], check=True)
    data = lib.read_bytes()
cputype, subtype, ftype = struct.unpack_from('<III', data, 4)
if cputype != 0x100000c or subtype & 0xffffff != 2 or ftype != 6:
    raise SystemExit('not an arm64e dylib')
if len(data) > 2 * 1024 * 1024:
    raise SystemExit('dylib too large')
a.output.write_text('/* Generated: b2l-phone-v4.dylib (userspace/b2l-phone.m). */\nstatic const unsigned char b2l_phone_dylib[] = {\n'
                    + ''.join(' ' + ','.join('0x%02x' % x for x in data[i:i + 20]) + ',\n' for i in range(0, len(data), 20))
                    + '};\n')
print('Built b2l-phone-v4.dylib:', len(data), 'bytes; sha256', hashlib.sha256(data).hexdigest())
