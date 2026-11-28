#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
idevice_root="$repo_root/Dependencies/idevice"
output_root="$repo_root/build/idevice-tvos"
deployment_target="$(awk '$1 == "TVOS_DEPLOYMENT_TARGET" { print $3 }' "$repo_root/AltStoreTV/AltStoreTV.xcconfig")"

if [[ ! -f "$idevice_root/Cargo.toml" ]]; then
    printf '%s\n' "Initialize the pinned Dependencies/idevice submodule first." >&2
    exit 1
fi

device_sdk="$(xcrun --sdk appletvos --show-sdk-path)"
simulator_sdk="$(xcrun --sdk appletvsimulator --show-sdk-path)"

mkdir -p "$output_root"
artifact_dir="$(mktemp -d "$output_root/.artifact.XXXXXX")"
trap 'rm -rf -- "$artifact_dir"' EXIT

source_dir="$artifact_dir/source"
mkdir "$source_dir"
revision="$(git -C "$repo_root" rev-parse HEAD:Dependencies/idevice)"
git -C "$idevice_root" archive "$revision" | tar -xf - -C "$source_dir"
GIT_CEILING_DIRECTORIES="$artifact_dir" git -C "$source_dir" apply --unidiff-zero \
    "$repo_root/AltStoreTV/idevice-verify-existing-pairing.patch" \
    "$repo_root/AltStoreTV/idevice-validate-app-browse.patch"

build_library() {
    local target="$1"
    local sdk="$2"

    SDKROOT="$sdk" TVOS_DEPLOYMENT_TARGET="$deployment_target" \
        cargo build --manifest-path "$source_dir/Cargo.toml" \
        --locked --release --target "$target" --target-dir "$output_root/cargo" \
        --package idevice-ffi --lib --no-default-features \
        --features afc,core_device,core_device_proxy,dvt,installation_proxy,misagent,remote_pairing,ring,rsd,tcp,tunnel_tcp_stack,usbmuxd,xpc
}

build_library aarch64-apple-tvos "$device_sdk"
build_library aarch64-apple-tvos-sim "$simulator_sdk"

mkdir "$artifact_dir/Headers"
cp "$source_dir/ffi/idevice.h" "$source_dir/swift/include/module.modulemap" "$artifact_dir/Headers/"

xcodebuild -create-xcframework \
    -library "$output_root/cargo/aarch64-apple-tvos/release/libidevice_ffi.a" -headers "$artifact_dir/Headers" \
    -library "$output_root/cargo/aarch64-apple-tvos-sim/release/libidevice_ffi.a" -headers "$artifact_dir/Headers" \
    -output "$artifact_dir/IDevice.xcframework"

rm -rf -- "$output_root/IDevice.xcframework"
mv "$artifact_dir/IDevice.xcframework" "$output_root/"
