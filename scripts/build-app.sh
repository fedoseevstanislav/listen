#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
configuration=release
output="$repo_root/dist/Listen.app"
sign_id="${LISTEN_CODESIGN_IDENTITY:-}"
sign_explicit=false

usage() {
    printf '%s\n' 'Usage: build-app.sh [--debug] [--output <path.app>] [--sign <identity>]'
}

die() {
    printf 'build-app.sh: %s\n' "$1" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug) configuration=debug ;;
        --output)
            [[ $# -ge 2 && -n "$2" ]] || die "--output requires a path"
            output=$2
            shift
            ;;
        --sign)
            [[ $# -ge 2 && -n "$2" && ( "$2" == "-" || "$2" != -* ) ]] || die "--sign requires an identity"
            sign_id=$2
            sign_explicit=true
            shift
            ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
    shift
done

if [[ -z "$sign_id" ]] && ! "$sign_explicit"; then
    default_local_identity="Listen Local Dev"
    identities=$(security find-identity -v -p codesigning 2>/dev/null || true)
    if [[ "$identities" == *"\"$default_local_identity\""* ]]; then
        sign_id="$default_local_identity"
    else
        sign_id=-
    fi
fi

output=${output%/}
[[ "$output" == *.app ]] || die "--output must end in .app"
[[ "$output" == /* ]] || output="$PWD/$output"

swift_build=(swift build --package-path "$repo_root" --configuration "$configuration")
"${swift_build[@]}" --product ListenApp -Xlinker -headerpad_max_install_names
bin_dir=$("${swift_build[@]}" --show-bin-path)
[[ -f "$bin_dir/ListenApp" && -x "$bin_dir/ListenApp" ]] || die "ListenApp was not found in $bin_dir"

parent=$(dirname -- "$output")
mkdir -p -- "$parent"
staging=$(mktemp -d "$parent/.listen-build.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT
app_bundle="$staging/${output##*/}"
contents="$app_bundle/Contents"
executable="$contents/MacOS/Listen"

mkdir -p "$contents/MacOS" "$contents/Resources" "$contents/Frameworks"
cp "$bin_dir/ListenApp" "$executable"
cp "$repo_root/Sources/ListenApp/Info.plist" "$contents/Info.plist"
plutil -lint "$contents/Info.plist"

iconset="$staging/AppIcon.iconset"
app_icon="$contents/Resources/AppIcon.icns"
swift "$repo_root/scripts/generate-icon.swift" "$iconset"
iconutil -c icns "$iconset" -o "$app_icon"
[[ -s "$app_icon" ]] || die "AppIcon.icns was missing or empty"

for resource in "$bin_dir"/*.bundle; do
    [[ -d "$resource" ]] || continue
    cp -RH "$resource" "$contents/Resources/"
done

has_frameworks=false
for artifact in "$bin_dir"/*.framework "$bin_dir"/*.dylib; do
    [[ -e "$artifact" ]] || continue
    cp -RH "$artifact" "$contents/Frameworks/"
    has_frameworks=true
done
if "$has_frameworks"; then
    rpath='@executable_path/../Frameworks'
    load_commands=$(otool -l "$executable")
    if ! awk -v rpath="$rpath" '
        $1 == "cmd" { checking = ($2 == "LC_RPATH") }
        checking && $1 == "path" && $2 == rpath { found = 1 }
        END { exit !found }
    ' <<< "$load_commands"; then
        install_name_tool -add_rpath "$rpath" "$executable"
    fi
fi

codesign --force --deep --sign "$sign_id" "$app_bundle"
codesign --verify --deep --strict "$app_bundle"

if [[ -e "$output" || -L "$output" ]]; then
    [[ ! -L "$output" ]] || die "refusing to replace a symbolic link at $output"
    bundle_id=$(plutil -extract CFBundleIdentifier raw -o - "$output/Contents/Info.plist" 2>/dev/null) || bundle_id=
    [[ "$bundle_id" == org.listen.app ]] || die "refusing to replace a different bundle at $output"
    mv -- "$output" "$staging/previous"
    if ! mv -- "$app_bundle" "$output"; then
        if ! mv -- "$staging/previous" "$output"; then
            trap - EXIT
            die "the previous bundle is at $staging/previous"
        fi
        exit 1
    fi
else
    mv -- "$app_bundle" "$output"
fi
printf 'Built %s\n' "$output"
