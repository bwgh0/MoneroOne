#!/bin/bash
# Rebuilds TorKit/TorPrivate.xcframework from the pinned Tor.framework release.
#
# Why a prelink: Monero.xcframework (wallet2) links OpenSSL 1.1.1 statically,
# and the upstream tor.xcframework links OpenSSL 3.6 statically. Both define
# the same OpenSSL symbols, so a plain static link would mix the two
# libraries. `ld -r` with an exported-symbols list joins tor, libevent,
# OpenSSL and liblzma into one object in which only the six tor_api.h
# functions stay global. Every other symbol becomes local, so the app link
# cannot bind tor's OpenSSL calls to wallet2's OpenSSL, or the reverse.
#
# Only the iOS device (arm64) and simulator (arm64) slices are kept, as in
# Monero.xcframework. The output is deterministic for a given Xcode: run
# this script and compare `shasum -a 256` with the values in SHA256SUMS.
#
# Usage: TorKit/scripts/make-tor-xcframework.sh
set -euo pipefail

VERSION="v409.14.1"   # tor 0.4.9.14, libevent 2.1.13, OpenSSL 3.6.5, liblzma 5.8.4
URL="https://github.com/iCepa/Tor.framework/releases/download/${VERSION}/tor.xcframework.zip"
# The same value as `prepare_command` in Tor.podspec at tag v409.14.1.
ZIP_SHA256="823d98fcafd8eba089f31b32989ad70e15a0e8a1b5709bc0d5941fb09ef1b625"
MIN_IOS="15.0"
SDK="27.0"

HERE="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${HERE}/TorPrivate.xcframework"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

curl -fsSL -o "${WORK}/tor.xcframework.zip" "$URL"
echo "${ZIP_SHA256}  ${WORK}/tor.xcframework.zip" | shasum -a 256 -c -
mkdir "${WORK}/zip"
unzip -q "${WORK}/tor.xcframework.zip" -d "${WORK}/zip"
SRC="${WORK}/zip/tor.xcframework"

EXPORTS="${WORK}/exports.txt"
printf '%s\n' \
    _tor_main_configuration_new \
    _tor_main_configuration_set_command_line \
    _tor_main_configuration_setup_control_socket \
    _tor_main_configuration_free \
    _tor_api_get_provider_version \
    _tor_run_main > "$EXPORTS"
SEEDS=()
while read -r symbol; do SEEDS+=(-u "$symbol"); done < "$EXPORTS"

# prelink <slice> <ld platform>
prelink() {
    local slice="$1" platform="$2"
    mkdir -p "${WORK}/${slice}"
    # -u pulls in only the archive members that tor_run_main needs. -S drops
    # debug info.
    xcrun ld -r -arch arm64 -platform_version "$platform" "$MIN_IOS" "$SDK" \
        "${SEEDS[@]}" -S \
        "${SRC}/${slice}/tor.framework/Versions/A/tor" \
        -exported_symbols_list "$EXPORTS" \
        -o "${WORK}/${slice}/tor.o"
    # Fail when anything but tor_api.h stays global.
    local extra
    extra="$(xcrun nm -g -U "${WORK}/${slice}/tor.o" | awk '$2 == "T" {print $3}' | grep -vxF -f "$EXPORTS" || true)"
    if [ -n "$extra" ]; then
        echo "unexpected global symbols in ${slice}: ${extra}" >&2
        exit 1
    fi
    ZERO_AR_DATE=1 xcrun libtool -static -D -o "${WORK}/${slice}/libtor.a" "${WORK}/${slice}/tor.o"
}

prelink ios-arm64 ios
prelink ios-arm64_x86_64-simulator ios-simulator

rm -rf "$OUT"
xcodebuild -create-xcframework \
    -library "${WORK}/ios-arm64/libtor.a" \
    -library "${WORK}/ios-arm64_x86_64-simulator/libtor.a" \
    -output "$OUT" > /dev/null

(cd "$HERE" && find TorPrivate.xcframework -type f -name '*.a' | sort | xargs shasum -a 256)
