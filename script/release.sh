#!/bin/bash
# ./script/release.sh [--verify]    --verify also smoke-tests the staged app.
# Requires the Apple Development identity from the current dist release.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
dist="$root/dist"
project="${PROJECT:-$root/EasyMacTool.xcodeproj}"
derived="${DERIVED_DATA:-$root/build/ReleaseDerivedData}"
app=EasyMacTool.app
zip="${ZIP_NAME:-EasyMacTool.zip}"
sha="$zip.sha256"
files=("$app" "$zip" "$sha")
team=P6CRPNUN2U
bundle=com.easy.EasyMacTool
requirement='anchor apple generic and identifier "com.easy.EasyMacTool" and certificate leaf[subject.OU] = "P6CRPNUN2U"'
fail() { echo "ERROR: $*" >&2; exit 1; }
[[ $# == 0 || ( $# == 1 && "$1" == --verify ) ]] || fail "Usage: $0 [--verify]"
[[ "$zip" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*\.zip$ ]] || fail "Invalid ZIP_NAME"
[[ ! -L "$dist" && ! -L "$dist/backup" ]] || fail "Refusing a symlinked release directory"
mkdir -p "$dist"
lock="$dist/.release-lock"
mkdir "$lock" || fail "Another release is active. Check $lock before retrying."
stage=
backup=
publishing=0
smoke_pid=
cleanup() {
    local rc=$? name
    trap - EXIT INT TERM HUP
    set +e
    if [[ -n "$smoke_pid" ]]; then kill "$smoke_pid" 2>/dev/null; fi
    if (( publishing )); then
        echo "Publication failed. Restoring previous files." >&2
        for name in "${files[@]}"; do
            if [[ -e "$stage/previous/$name" ]]; then
                if [[ -e "$dist/$name" ]]; then mv "$dist/$name" "$stage/failed/$name" || continue; fi
                mv "$stage/previous/$name" "$dist/$name"
            elif [[ ! -e "$stage/new/$name" && -e "$dist/$name" ]]; then
                mv "$dist/$name" "$stage/failed/$name"
            fi
        done
        echo "Recovery directory: $stage   Backup: $backup" >&2
    elif [[ -n "$stage" ]]; then
        rm -rf "$stage"
    fi
    rmdir "$lock"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
stage=$(mktemp -d "$dist/.release.XXXXXXXX")
mkdir "$stage/new" "$stage/previous" "$stage/failed"
for name in "${files[@]}"; do
    [[ ! -L "$dist/$name" ]] || fail "Refusing a symlink: $name"
done

# Check the signature, actual leaf certificate and effective entitlements.
# Comparing against the existing app prevents automatic identity changes.
fingerprint() {
    codesign -d --extract-certificates="$stage/$2-" "$1" 2>/dev/null
    shasum -a 1 "$stage/$2-0" | awk '{print toupper($1)}'
}
check_app() {
    local path="$1" label="$2" info leaf
    codesign --verify --deep --strict --verbose=2 -R="$requirement" "$path"
    info=$(codesign -dv --verbose=4 "$path" 2>&1)
    grep -Fxq "TeamIdentifier=$team" <<< "$info" || fail "Wrong team: $label"
    grep -q '^Authority=Apple Development: ' <<< "$info" || fail "Apple Development required: $label"
    grep -Eq '^CodeDirectory .*flags=.*runtime' <<< "$info" || fail "Missing hardened runtime"
    [[ $(plutil -extract CFBundleIdentifier raw "$path/Contents/Info.plist") == "$bundle" ]] || fail "Wrong bundle ID"
    leaf=$(fingerprint "$path" "$label")
    [[ -n "$leaf" && ( -z "$identity" || "$leaf" == "$identity" ) ]] || fail "Signing certificate changed: $label"
    identity="$leaf"
    codesign -d --entitlements - --xml "$path" > "$stage/$label.plist"
    /usr/bin/python3 - "$stage/$label.plist" "$root/EasyMacTool/EasyMacTool.entitlements" "$stage/original.plist" <<'PY'
import pathlib, plistlib, sys
actual, expected = [plistlib.loads(pathlib.Path(p).read_bytes()) for p in sys.argv[1:3]]
original = pathlib.Path(sys.argv[3])
if original.exists() and actual != plistlib.loads(original.read_bytes()):
    sys.exit("Signed entitlements differ from the previous release")
expected["com.apple.security.files.user-selected.read-only"] = True
for key, value in expected.items():
    if actual.get(key) != value:
        sys.exit("Entitlement mismatch: " + key)
PY
}

identity=
if [[ -d "$dist/$app" ]]; then
    check_app "$dist/$app" original
    security find-identity -v -p codesigning | awk '{print $2}' | grep -Fx "$identity" >/dev/null ||
        fail "Original Apple Development identity unavailable. Check login keychain and system trust."
fi

echo "==> Building signed Release from $project"
xcodebuild -project "$project" -scheme EasyMacTool -configuration Release \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$derived" \
    CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES "CODE_SIGN_IDENTITY=${identity:-Apple Development}" build
built="$derived/Build/Products/Release/$app"
check_app "$built" built
ditto "$built" "$stage/new/$app"
check_app "$stage/new/$app" staged

# Backup is complete before packaging. Keep the originals live until verification succeeds.
for name in "${files[@]}"; do
    if [[ -e "$dist/$name" ]]; then
        if [[ -z "$backup" ]]; then
            mkdir -p "$dist/backup"
            backup=$(mktemp -d "$dist/backup/$(date +%Y%m%d-%H%M%S).XXXXXX")
            echo "==> Backup: $backup"
        fi
        ditto "$dist/$name" "$backup/$name"
        diff -qr "$dist/$name" "$backup/$name"
    fi
done

(
    cd "$stage/new"
    ditto -c -k --norsrc --noextattr --keepParent "$app" "$zip"
    unzip -tq "$zip"
    unzip -Z1 "$zip" > "$stage/members"
    if grep -Eq '(^|/)\._|^__MACOSX/' "$stage/members"; then fail "Unexpected AppleDouble entries"; fi
    shasum -a 256 "$zip" > "$sha"
    shasum -a 256 -c "$sha"
    ditto -x -k "$zip" "$stage/unpacked"
)
check_app "$stage/unpacked/$app" unpacked
diff -qr "$stage/new/$app" "$stage/unpacked/$app"
if [[ "${1:-}" == --verify ]]; then
    if pgrep -x EasyMacTool >/dev/null; then fail "Quit the running app before --verify"; fi
    "$stage/unpacked/$app/Contents/MacOS/EasyMacTool" &
    smoke_pid=$!
    sleep 2
    kill -0 "$smoke_pid" || fail "Smoke test failed"
    kill "$smoke_pid"
    wait "$smoke_pid" || true
    smoke_pid=
fi

publishing=1
for name in "${files[@]}"; do
    if [[ -e "$dist/$name" ]]; then mv "$dist/$name" "$stage/previous/$name"; fi
    mv "$stage/new/$name" "$dist/$name"
done
check_app "$dist/$app" published
(cd "$dist" && shasum -a 256 -c "$sha")
publishing=0
printf '==> Signed with %s\n' "$identity"
printf '    %s\n' "$dist/$app" "$dist/$zip" "$dist/$sha"
