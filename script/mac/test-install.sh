#!/bin/bash
# Only GitHub-hosted disposable Macs. Use a throwaway key and a fresh app
# container. Never point the signing test at an existing user installation.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]]
source script/mac/sign.sh
root="$(mktemp -d "$RUNNER_TEMP/KeylineUpdate.XXXXXXXX")"
target="/Applications/Keyline.app"
state="$HOME/Library/Application Support/Keyline/Updates"
test_keychain="$HOME/Library/Keychains/KeylineTest.keychain-db"
[[ ! -e "$target" && ! -L "$target" && ! -e "$state" && ! -e "$test_keychain" ]]
mkdir -p "$state" "$root/stage"
test_password="$(openssl rand -hex 32)"
original=()
while IFS= read -r file; do original+=("$file"); done < <(security list-keychains -d user | sed -En 's/^[[:space:]]*"(.*)"$/\1/p')
[[ ${#original[@]} -gt 0 ]]
cleanup() {
    if [[ -f "$root/trace" ]]; then cat "$root/trace"; fi
    security list-keychains -d user -s "${original[@]}"
    security delete-keychain "$test_keychain" >/dev/null 2>&1 || true
}
trap cleanup EXIT
security create-keychain -p "$test_password" "$test_keychain"
security list-keychains -d user -s "$test_keychain" "${original[@]}"
security unlock-keychain -p "$test_password" "$test_keychain"
fingerprint="$(create_identity "$test_keychain")"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$test_password" "$test_keychain" >/dev/null
echo "Created the disposable signing key."

archive="$1"
digest() { shasum -a 256 "$1" | cut -d' ' -f1; }
ditto -x -k "$archive" "$root/candidate"
next="$(version "$root/candidate/Keyline.app")"
baseline=0.12.0
old="$baseline"
# Until the next version is chosen, only the disposable base's version
# fields change. Exercise the published launcher and updater either way.
if [[ "$next" == "$baseline" ]]; then old=0.11.0; fi
previous="$RUNNER_TEMP/Keyline-$baseline.zip"
scripts=script/mac
if [[ -f "$previous" ]]; then
    [[ "$(digest "$previous")" == db8eb40356c57ebcf9259679cf0d7ff4b03c4fccdf9700b846a342d8d635949f ]] || fail "Wrong baseline."
    ditto -x -k "$previous" "$root/base"
    verify "$root/base/Keyline.app" org.pinney.keyline Keyline
    [[ "$(version "$root/base/Keyline.app")" == "$baseline" ]]
    scripts="$root/previous-sources"
    mkdir "$scripts"
    for name in Installation.swift Updater.swift GitHubRelease.swift; do
        git show "fde3e486078b4315b7a75820e5a271b8d33c16cc:script/mac/$name" > "$scripts/$name"
    done
    echo "Rehearsing $old → $next with published $baseline launcher and updater code."
else
    # Forks without private release access and builds after publication still
    # exercise the current helper, with a simulated earlier version.
    mv "$root/candidate" "$root/base"
    echo "Rehearsing $old → $next with the candidate helper."
fi
base="$root/base/Keyline.app"
resources="$base/$helper/Contents/Resources"
# Keep the production release checks, signing, exchange and relaunch. Only the
# unpublished GitHub responses and the throwaway Keychain location are fixtures.
sed -e 's/Keychains\/login.keychain-db/Keychains\/KeylineTest.keychain-db/' \
    -e '/let messages = String/a\
            print(messages)
' "$scripts/Installation.swift" > "$root/Installation.swift"
python3 - "$root" "$archive" "$(digest "$archive")" "$next" "$scripts/Updater.swift" <<'PY'
import json, sys, pathlib
root, archive, sha, version, source = sys.argv[1:]
raw = pathlib.Path(source).read_text()
def replace_once(before, after):
    global raw
    if raw.count(before) != 1:
        raise ValueError("Unexpected update helper source: " + before)
    raw = raw.replace(before, after)
parameter = 'token: UpdateAccess.load(silent: automatic)'
fixture = ('fetch: TestGitHubRelease.rehearsal(version: ' + json.dumps(version) + ', digest: ' + json.dumps(sha)
           + ', archive: try Data(contentsOf: URL(fileURLWithPath: ' + json.dumps(archive) + ')))')
if parameter in raw:
    replace_once(parameter, fixture)
else:
    call = 'GitHubRelease.check(current: Installation.version'
    replace_once(call + ')', call + ', ' + fixture + ')')
replace_once('let app = NSApplication.shared',
    'freopen(' + json.dumps(root + '/trace') + ', "a", stdout); setbuf(stdout, nil); dup2(1, 2)\n        let app = NSApplication.shared')
replace_once('else if await requestedByLauncher() { try await update() }\n            } catch {',
    '''else if await requestedByLauncher() { try await update() }
            } catch {
                print("Failure:", error.localizedDescription)''')
end = 'self.response("quit")\n        }'
replace_once(end, end + '\n        print("Verified update and relaunch")')
pathlib.Path(root,'Updater.swift').write_text(raw)
PY
swiftc -parse-as-library -D REHEARSE_UPDATE "$root/Updater.swift" "$root/Installation.swift" \
    "$scripts/GitHubRelease.swift" script/mac/TestGitHubRelease.swift -o "$root/fixture"
cp "$root/fixture" "$base/$helper/Contents/MacOS/KeylineUpdater"
for part in "$base/$helper" "$base"; do
    if [[ "$(version "$part")" != "$old" ]]; then
        plutil -replace CFBundleShortVersionString -string "$old" "$part/Contents/Info.plist"
    fi
    codesign --force --sign - "$part"
done
ditto -c -k --keepParent "$base" "$root/stage/update.zip"
staged="$root/stage/new/Keyline.app"
bash "$resources/sign.sh" install "$root/stage" "$(digest "$root/stage/update.zip")" "$old" '' "$test_keychain" "$state" "$target"
mv "$staged" "$target"
cp "$state/identity" "$root/identity"
[[ "$(head -1 "$root/identity")" == "$fingerprint" ]]
mkdir "$root/bad"
cp "$archive" "$root/bad/update.zip"
if bash "$resources/sign.sh" update "$root/bad" "$(printf '%064d' 0)" "$next" "$old" "$test_keychain" "$state" "$target"; then fail "Accepted wrong hash."; fi
if bash "$resources/sign.sh" update "$root/bad" "$(digest "$archive")" "$next" "$old" "$test_keychain" "$state" "$target" 2>"$root/unexpected"; then
    # Exercise a second signing pass, including preservation of the sandbox.
    cmp "$root/bad/entitlements.plist" "$root/stage/entitlements.plist"
else cat "$root/unexpected"; exit 1; fi
echo "Signed both versions with the same designated requirement and sandbox. Invalid hash rejected."
# A failed check on an older Mac must leave a working route through the actual
# installer. Stage that upgrade against the signed app without replacing it.
ditto -x -k "$2" "$root/installer"
installer="$root/installer/Install Keyline.app"
verify "$installer" org.pinney.keyline.installer KeylineUpdater
[[ "$(version "$installer")" == "$next" ]]
payload="$installer/Contents/Resources/Keyline.zip"
cmp "$archive" "$payload"
mkdir "$root/manual"
cp "$payload" "$root/manual/update.zip"
bash "$installer/Contents/Resources/sign.sh" install "$root/manual" \
    "$(plutil -extract KeylineSHA256 raw -o - "$installer/Contents/Info.plist")" \
    "$next" "$old" "$test_keychain" "$state" "$target"
# A 0.12 updater pins its installed policy for one more upgrade. A new
# installer and all subsequent updates must have the reduced sandbox.
python3 - "$root/stage/entitlements.plist" "$root/manual/entitlements.plist" "$resources/Keyline.entitlements" <<'POLICY'
import plistlib, sys
from pathlib import Path
old, new, pinned = [plistlib.loads(Path(arg).read_bytes()) for arg in sys.argv[1:]]
config = plistlib.loads(Path("Configuration/Keyline.macOS-Local.entitlements").read_bytes())
if old != pinned or new != config:
    sys.exit("The installer did not apply its pinned sandbox.")
if any(old.get(key) != value for key, value in new.items()):
    sys.exit("A new permission was requested during installation.")
removed = set(old) - set(new)
expected = {"com.apple.security.files.bookmarks.app-scope", "com.apple.security.files.user-selected.read-write",
            "com.apple.security.temporary-exception.files.home-relative-path.read-only"}
if removed and removed != expected:
    sys.exit("Unexpected sandbox change.")
print("Verified installer removes the old file and library entitlements.")
POLICY
cmp "$root/manual/signature" "$root/identity"
cmp "$state/identity" "$root/identity"
[[ "$(version "$root/manual/new/Keyline.app")" == "$next" && "$(version "$target")" == "$old" ]]
echo "The Mac installer prepared the same upgrade using the original signing key."

open -gj "$target" --args --keyline-background --keyline-ready "$(uuidgen)"
for ((i=0;i<220;i++)); do
    if [[ -f "$root/trace" ]] && grep -q 'Verified update and relaunch' "$root/trace"; then
        grep -q 'Simulating an interrupted ZIP transfer' "$root/trace"
        cmp "$state/identity" "$root/identity"
        verify "$target" org.pinney.keyline Keyline
        [[ "$(version "$target")" == "$next" ]]
        ditto -x -k "$state/Previous-Update.zip" "$root/restore"
        [[ "$(version "$root/restore/Keyline.app")" == "$old" ]]
        echo "Verified backup, signing continuity and running update."
        exit 0
    fi
    if [[ -f "$root/trace" ]] && grep -q 'Failure:' "$root/trace"; then exit 1; fi
    if ((i % 30 == 12)); then pgrep -fl '/Applications/Keyline.app/Contents/MacOS/Keyline' || true; fi
    sleep 1
done
fail "The automatic update did not complete."
