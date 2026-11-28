#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
altsign="$repo_root/Dependencies/AltSign"
ldid="$altsign/Dependencies/ldid"
plist="$ldid/libplist"
openssl="$altsign/Dependencies/OpenSSL/Frameworks/OpenSSL.xcframework"
output="$repo_root/build/signing-tvos"
deployment_target="$(awk '$1 == "TVOS_DEPLOYMENT_TARGET" { print $3 }' "$repo_root/AltStoreTV/AltStoreTV.xcconfig")"

if [[ ! -f "$plist/include/plist/plist.h" || ! -f "$openssl/Info.plist" ]]; then
    printf '%s\n' "Initialize the pinned AltSign submodules recursively first." >&2
    exit 1
fi

mkdir -p "$output"
staging="$(mktemp -d "$output/.artifact.XXXXXX")"
trap 'rm -rf -- "$staging"' EXIT

headers="$staging/Headers"
mkdir "$headers"
for name in ALTAccount ALTApplication ALTCapabilities ALTCertificate ALTDevice ALTProvisioningProfile ALTSigner ALTTeam; do
    cp -L "$altsign/AltSign/include/AltSign/$name.h" "$headers/"
    printf '#import "%s.h"\n' "$name" >> "$headers/AltStoreTVSigning.h"
done

sources=(
    "$altsign/AltSign/Capabilities/ALTCapabilities.m"
    "$altsign/AltSign/Categories/NSError+ALTErrors.m"
    "$altsign/AltSign/Categories/NSFileManager+Zip.m"
    "$altsign/AltSign/Model/ALTApplication.mm"
    "$altsign/AltSign/Model/Apple API/ALTAccount.m"
    "$altsign/AltSign/Model/Apple API/ALTCertificate.m"
    "$altsign/AltSign/Model/Apple API/ALTDevice.m"
    "$altsign/AltSign/Model/Apple API/ALTProvisioningProfile.m"
    "$altsign/AltSign/Model/Apple API/ALTTeam.m"
    "$altsign/AltSign/Signing/ALTSigner.mm"
    "$altsign/AltSign/ldid/alt_ldid.cpp"
    "$altsign/Dependencies/minizip/"{ioapi,unzip,zip}.c
    "$ldid/lookup2.c"
    "$plist/src/"*.c
    "$plist/libcnary/"*.c
)

build_library() {
    local sdk="$1" triple="$2" openssl_slice="$3" platform="$4"
    local directory="$staging/$sdk"
    local framework="$directory/AltStoreTVSigning.framework"
    local sdk_path source object
    local -a objects=() language_flags=()
    sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
    mkdir -p "$directory/include" "$framework/Headers" "$framework/Modules"
    ln -s "$openssl/$openssl_slice/OpenSSL.framework/Headers" "$directory/include/openssl"
    for source in "${sources[@]}"; do
        case "$source" in
            *.mm) language_flags=(-std=gnu++14 -fobjc-arc) ;;
            *.cpp) language_flags=(-std=gnu++14 -fvisibility=hidden) ;;
            *.m) language_flags=(-std=gnu11 -fobjc-arc) ;;
            *.c) language_flags=(-std=gnu11 -fvisibility=hidden) ;;
        esac
        object="$directory/$(basename "${source%.*}").o"
        xcrun --sdk "$sdk" clang -target "$triple" -isysroot "$sdk_path" -O2 -Dunix=1 \
            -I "$directory/include" -I "$altsign/AltSign/include/AltSign" -I "$altsign/AltSign/ldid" \
            -I "$altsign/Dependencies/minizip" -I "$ldid" -I "$plist/include" \
            -I "$plist/src" -I "$plist/libcnary/include" "${language_flags[@]}" -c "$source" -o "$object"
        objects+=("$object")
    done
    # Keep libplist inside this dylib. The IDevice archive exports its own plist ABI.
    xcrun --sdk "$sdk" clang++ -target "$triple" -isysroot "$sdk_path" -dynamiclib \
        -install_name @rpath/AltStoreTVSigning.framework/AltStoreTVSigning \
        -F "$openssl/$openssl_slice" -framework OpenSSL -framework Foundation -framework UIKit -lz \
        "${objects[@]}" -o "$framework/AltStoreTVSigning"

    cp "$headers/"*.h "$framework/Headers/"
    cat > "$framework/Modules/module.modulemap" <<'EOF'
framework module AltStoreTVSigning {
    umbrella header "AltStoreTVSigning.h"
    export *
}
EOF
    cat > "$framework/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>AltStoreTVSigning</string>
    <key>CFBundleIdentifier</key><string>io.altstore.tvos.signing</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>AltStoreTVSigning</string>
    <key>CFBundlePackageType</key><string>FMWK</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleSupportedPlatforms</key><array><string>$platform</string></array>
    <key>CFBundleVersion</key><string>1</string>
    <key>MinimumOSVersion</key><string>$deployment_target</string>
</dict>
</plist>
EOF
}

build_library appletvos "arm64-apple-tvos$deployment_target" tvos-arm64 AppleTVOS
build_library appletvsimulator "arm64-apple-tvos$deployment_target-simulator" tvos-arm64_x86_64-simulator AppleTVSimulator

xcodebuild -create-xcframework \
    -framework "$staging/appletvos/AltStoreTVSigning.framework" \
    -framework "$staging/appletvsimulator/AltStoreTVSigning.framework" \
    -output "$staging/AltStoreTVSigning.xcframework"

rm -rf -- "$output/AltStoreTVSigning.xcframework"
mv "$staging/AltStoreTVSigning.xcframework" "$output/"
