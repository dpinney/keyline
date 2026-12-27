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
ditto -x -k "$archive" "$root/base"
base="$root/base/Keyline.app"
resources="$base/$helper/Contents/Resources"
next="$(version "$base")"
old=0.7.99
# Compile a fixture with the production signing, process boundary, exchange
# and readiness handshake. Replace only GitHub, dialogs and Keychain location.
sed -e 's/Keychains\/login.keychain-db/Keychains\/KeylineTest.keychain-db/' \
    -e '/let messages = String/a\
            print(messages)
' script/mac/Installation.swift > "$root/Installation.swift"
python3 - "$root" "$archive" "$(digest "$archive")" "$next" <<'PY'
import json, sys, pathlib
root, archive, sha, version = sys.argv[1:]
raw = pathlib.Path('script/mac/Updater.swift').read_text()
raw = raw[:raw.index('    private func update()')] + r'''
    private func update() async throws {
        print("Received check from sandboxed Keyline", mode)
        let transaction = try Installation()
        try await transaction.prepare(version: VERSION, digest: DIGEST, installing: false) { file in
            try FileManager.default.copyItem(at: URL(fileURLWithPath: ARCHIVE), to: file)
        }
        print("Staged candidate")
        try await transaction.apply(version: VERSION, installing: false, background: true) { self.response("quit") }
        print("Verified update and relaunch")
    }
}
'''.replace('VERSION', json.dumps(version)).replace('DIGEST', json.dumps(sha)).replace('ARCHIVE',json.dumps(archive))
raw = raw.replace('let app = NSApplication.shared',
    'freopen(' + json.dumps(root + '/trace') + ', "a", stdout); setbuf(stdout, nil); dup2(1, 2)\n        let app = NSApplication.shared')
raw = raw.replace('if !automatic { alert("Keyline couldn’t finish", error.localizedDescription) }', 'print("Failure:", error.localizedDescription)')
pathlib.Path(root,'Updater.swift').write_text(raw)
PY
swiftc -parse-as-library "$root/Updater.swift" "$root/Installation.swift" script/mac/GitHubRelease.swift -o "$root/fixture"
cp "$root/fixture" "$base/$helper/Contents/MacOS/KeylineUpdater"
for part in "$base/$helper" "$base"; do
    plutil -replace CFBundleShortVersionString -string "$old" "$part/Contents/Info.plist"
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
open -gj "$target" --args --keyline-background --keyline-ready "$(uuidgen)"
for ((i=0;i<220;i++)); do
    if [[ -f "$root/trace" ]] && grep -q 'Verified update and relaunch' "$root/trace"; then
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
