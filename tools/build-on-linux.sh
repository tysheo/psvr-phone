#!/usr/bin/env bash
# Build PSVRPhone.ipa on Linux, no Mac and no Xcode.
#
#   tools/build-on-linux.sh [out.ipa]      default: build/PSVRPhone.ipa
#
# Uses Docker image swift:5.8-jammy (Swift 5.8.1, the same compiler version
# as the SDK below), the iPhoneOS 16.5 SDK published by theos/sdks, and the
# toolchain's ld64.lld. The .ipa is unsigned; SideStore signs it on install.
# The GitHub Actions workflow (Xcode on macOS) is the other way to build it.
#
# Everything downloaded goes under build/linux/ (about 240 MB) and is checked
# against the SHA-256 sums below.
set -euo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:-$HERE/build/PSVRPhone.ipa}
WORK=$HERE/build/linux
IMAGE=swift:5.8-jammy

SDK_NAME=iPhoneOS16.5.sdk
SDK_URL=https://github.com/theos/sdks/releases/download/master-146e41f/$SDK_NAME.tar.xz
SDK_SHA=5e0fd3f01266cce4ce012d4a99b38eb56578fca40d09edc81cd83dee958202fb
# API notes the Xcode toolchain ships for Dispatch and os (not part of the SDK).
NOTES_URL=https://raw.githubusercontent.com/swiftlang/swift/swift-5.8.1-RELEASE/apinotes
DISPATCH_SHA=b354c48b4da0c515870e9e1c5280b0cb62e7cdb1302b91957048c17ff657481a
OS_SHA=297defcedbf6f0077f29b0552871ce6d7c879b9323b20a64c861f49b48242f9f

BUNDLE_ID=com.tysheo.psvrphone
EXE=PSVRPhone
VERSION=$(sed -n 's/^ *MARKETING_VERSION: *"\{0,1\}\([^"]*\)"\{0,1\}/\1/p' "$HERE/project.yml" | head -1)
BUILD=$(sed -n 's/^ *CURRENT_PROJECT_VERSION: *"\{0,1\}\([^"]*\)"\{0,1\}/\1/p' "$HERE/project.yml" | head -1)
MIN_IOS=16.0

need() { command -v "$1" >/dev/null || { echo "missing: $1"; exit 1; }; }
need docker
need python3
need curl

fetch() { # url sha256 dest
	if [ -f "$3" ] && echo "$2  $3" | sha256sum -c --status; then return 0; fi
	echo "downloading $1"
	curl -fsSL -o "$3.part" "$1"
	echo "$2  $3.part" | sha256sum -c --status || { echo "checksum mismatch for $1"; rm -f "$3.part"; exit 1; }
	mv "$3.part" "$3"
}

mkdir -p "$WORK/notes" "$WORK/fix" "$WORK/cache" "$WORK/out"
fetch "$SDK_URL" "$SDK_SHA" "$WORK/$SDK_NAME.tar.xz"
if [ ! -d "$WORK/$SDK_NAME" ]; then
	echo "unpacking $SDK_NAME"
	tar -xJf "$WORK/$SDK_NAME.tar.xz" -C "$WORK"
fi
fetch "$NOTES_URL/Dispatch.apinotes" "$DISPATCH_SHA" "$WORK/notes/Dispatch.apinotes"
fetch "$NOTES_URL/os.apinotes" "$OS_SHA" "$WORK/notes/os.apinotes"

# This SDK's SceneKit.apinotes has two top-level "Protocols:" keys, which
# clang rejects (ARKit imports SceneKit). Merge them into one.
SK_REL=System/Library/Frameworks/SceneKit.framework/Headers/SceneKit.apinotes
python3 -I - "$WORK/$SDK_NAME/$SK_REL" "$WORK/fix/SceneKit.apinotes" <<'EOF'
import sys
lines = open(sys.argv[1]).read().split('\n')
tops = [i for i, l in enumerate(lines)
        if l and not l[0].isspace() and l[0] not in '-#' and l.endswith(':')]
prot = [i for i in tops if lines[i] == 'Protocols:']
if len(prot) == 2:
    a, b = prot
    end = lambda s: next((i for i in tops if i > s), len(lines))
    ea, eb = end(a), end(b)
    lines = lines[:ea] + lines[b + 1:eb] + lines[ea:b] + lines[eb:]
open(sys.argv[2], 'w').write('\n'.join(lines))
EOF

cat >"$WORK/compile.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
SDK=/sdk/iPhoneOS16.5.sdk
mkdir -p /tmp/res/apinotes
cp -r /usr/lib/swift/shims /tmp/res/
cp /notes/*.apinotes /tmp/res/apinotes/
ln -sfn "$(readlink -f /usr/lib/swift/clang)" /tmp/res/clang
cd /tmp
echo "compiling"
swiftc -c -O -wmo -target arm64-apple-ios16.0 -sdk $SDK -resource-dir /tmp/res \
	-module-cache-path /cache -swift-version 5 -Xfrontend -enable-objc-interop \
	-module-name PSVRPhone -parse-as-library /src/PSVRPhone/*.swift -o /out/PSVRPhone.o
echo "linking"
ld64.lld -arch arm64 -platform_version ios 16.0 16.5 -syslibroot $SDK \
	-o /out/PSVRPhone /out/PSVRPhone.o \
	-L $SDK/usr/lib/swift -L $SDK/usr/lib -lobjc -lSystem \
	-framework Foundation -framework UIKit -framework SwiftUI -framework ARKit \
	-framework Network -framework AVFoundation -framework CoreVideo -framework Combine \
	-rpath /usr/lib/swift -adhoc_codesign
EOF
chmod +x "$WORK/compile.sh"
rm -f "$WORK/out/PSVRPhone" "$WORK/out/PSVRPhone.o"

docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp \
	-v "$HERE:/src:ro" \
	-v "$WORK/$SDK_NAME:/sdk/$SDK_NAME:ro" \
	-v "$WORK/fix/SceneKit.apinotes:/sdk/$SDK_NAME/$SK_REL:ro" \
	-v "$WORK/notes:/notes:ro" \
	-v "$WORK/cache:/cache" \
	-v "$WORK/out:/out" \
	-v "$WORK/compile.sh:/compile.sh:ro" \
	"$IMAGE" /compile.sh

echo "packaging"
python3 -I - "$HERE/Support/Info.plist" "$WORK/out/$EXE" "$OUT" "$BUNDLE_ID" "$EXE" "$VERSION" "$BUILD" "$MIN_IOS" <<'EOF'
import os, plistlib, stat, sys, zipfile
src, exe_path, out, bundle_id, exe, version, build, min_ios = sys.argv[1:]
subst = {
    '$(EXECUTABLE_NAME)': exe, '$(PRODUCT_BUNDLE_IDENTIFIER)': bundle_id,
    '$(PRODUCT_NAME)': exe, '$(MARKETING_VERSION)': version,
    '$(CURRENT_PROJECT_VERSION)': build, '$(DEVELOPMENT_LANGUAGE)': 'en',
}
p = plistlib.load(open(src, 'rb'))
p = {k: subst.get(v, v) if isinstance(v, str) else v for k, v in p.items()}
p.update({
    'MinimumOSVersion': min_ios,
    'UIDeviceFamily': [1],
    'CFBundleSupportedPlatforms': ['iPhoneOS'],
    'DTPlatformName': 'iphoneos',
    'DTPlatformVersion': '16.5',
    'DTSDKName': 'iphoneos16.5',
})
for k, v in p.items():
    if isinstance(v, str) and '$(' in v:
        sys.exit(f'unsubstituted build setting in Info.plist: {k} = {v}')
os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
app = f'Payload/{exe}.app/'
with zipfile.ZipFile(out + '.part', 'w', zipfile.ZIP_DEFLATED) as z:
    def add(name, data, mode):
        zi = zipfile.ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0))
        zi.external_attr = (mode << 16)
        zi.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(zi, data)
    for d in ('Payload/', app):
        zi = zipfile.ZipInfo(d, date_time=(2026, 1, 1, 0, 0, 0))
        zi.external_attr = ((stat.S_IFDIR | 0o755) << 16) | 0x10
        z.writestr(zi, b'')
    add(app + exe, open(exe_path, 'rb').read(), stat.S_IFREG | 0o755)
    add(app + 'Info.plist', plistlib.dumps(p, fmt=plistlib.FMT_BINARY), stat.S_IFREG | 0o644)
    add(app + 'PkgInfo', b'APPL????', stat.S_IFREG | 0o644)
os.replace(out + '.part', out)
print(f'{out}: {bundle_id} {version} ({build}), iOS {min_ios}+')
EOF
ls -l "$OUT"
