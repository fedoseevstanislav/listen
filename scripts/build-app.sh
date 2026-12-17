#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
configuration=release
output="$repo_root/dist/Listen.app"
die() {
    printf 'build-app.sh: %s\n' "$1" >&2
    exit 1
}

validate_sign_identity() {
    [[ "$1" == "-" || "$1" =~ ^[0-9A-Fa-f]{40}$ ]] \
        || die "signing identity must be '-' or an exact 40-character hexadecimal SHA-1 fingerprint"
}

sign_id=""
sign_configured=false
if [[ ${LISTEN_CODESIGN_IDENTITY+set} == set ]]; then
    validate_sign_identity "$LISTEN_CODESIGN_IDENTITY"
    sign_id=$LISTEN_CODESIGN_IDENTITY
    sign_configured=true
fi

usage() {
    printf '%s\n' 'Usage: build-app.sh [--debug] [--output <path.app>] [--sign <40-hex-sha1|->]'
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
            [[ $# -ge 2 ]] || die "--sign requires a 40-char hex SHA-1 or '-'"
            validate_sign_identity "$2"
            sign_id=$2
            sign_configured=true
            shift
            ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
    shift
done

sign_sha1_lower=""
if ! "$sign_configured"; then
    sign_id=-
elif [[ "$sign_id" != "-" ]]; then
    validate_sign_identity "$sign_id"
    sign_id=$(printf '%s' "$sign_id" | tr '[:lower:]' '[:upper:]')
    sign_sha1_lower=$(printf '%s' "$sign_id" | tr '[:upper:]' '[:lower:]')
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

if "$has_frameworks"; then
    for nested in "$contents/Frameworks"/*.framework "$contents/Frameworks"/*.dylib; do
        [[ -e "$nested" ]] || continue
        codesign --force --sign "$sign_id" "$nested"
    done
fi

if [[ "$sign_id" == "-" ]]; then
    codesign --force --sign - "$app_bundle"
    codesign --verify --deep --strict --verbose=2 "$app_bundle"
else
    designated_req="designated => identifier \"org.listen.app\" and certificate leaf = H\"$sign_sha1_lower\""
    codesign --force --sign "$sign_id" --requirements "=$designated_req" "$app_bundle"
    codesign --verify --deep --strict --verbose=2 "$app_bundle"
    verify_info=$(codesign -dvvv --requirements - "$app_bundle" 2>&1)
    grep -Fqx 'Identifier=org.listen.app' <<< "$verify_info" \
        || die "staged signature verification failed: missing Identifier=org.listen.app"
    adhoc_rc=0
    grep -Fqx 'Signature=adhoc' <<< "$verify_info" || adhoc_rc=$?
    if [[ "$adhoc_rc" -eq 0 ]]; then
        die "staged signature verification failed: bundle fell back to ad-hoc signature"
    elif [[ "$adhoc_rc" -ne 1 ]]; then
        die "staged signature verification failed: unable to inspect signature mode"
    fi
    grep -Fqx "$designated_req" <<< "$verify_info" \
        || die "staged signature verification failed: designated requirement did not pin org.listen.app and expected leaf SHA-1"
fi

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
