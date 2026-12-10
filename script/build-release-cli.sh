#!/usr/bin/env bash
cd "$(dirname "$0")/.."
source ./script/setup.sh

build_info_file='' # mandatory
codesign_identity="aerospace-codesign-certificate"
while test $# -gt 0; do
    case $1 in
        --build-info-file) build_info_file="$2"; shift 2;;
        --codesign-identity) codesign_identity="$2"; shift 2;;
        *) echo "Unknown arg $1" > /dev/stderr; exit 1;;
    esac
done

if test -z "$build_info_file"; then echo "--build-info-file is mandatory" > /dev/stderr; exit 1; fi

swift_build_cli=(build -c release --arch arm64 --arch x86_64 --product aerospace)
swift "${swift_build_cli[@]}" \
    -Xlinker -sectcreate \
    -Xlinker __TEXT \
    -Xlinker __aero_build \
    -Xlinker "$build_info_file"
cli_bin_path="$(swift "${swift_build_cli[@]}" --show-bin-path)"

cp -r "$cli_bin_path/aerospace" .release/aerospace

# Binary reproducibility: strip non-portable rpaths
# https://github.com/swiftlang/swift-package-manager/issues/10760
/usr/bin/xcrun objdump --macho --rpaths --no-leading-headers --arch all .release/aerospace |
    grep -vE '^(@|/usr/lib/swift$)' |
    sort -u |
    while IFS= read -r rpath; do
        install_name_tool -delete_rpath "$rpath" .release/aerospace
    done

# STABS (the debug map) are 2/3 of the symbol table, and they are useless without the .o files of the build machine.
# The regular symbol table (function names for crash reports and backtrace_symbols) stays intact
/usr/bin/xcrun strip -D -S .release/aerospace

codesign -s "$codesign_identity" .release/aerospace
