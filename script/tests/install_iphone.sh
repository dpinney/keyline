#!/usr/bin/env bash
# Exercise device selection, signing guards and handoff without Apple hardware.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Keyline test/script" "$work/bin"
cd "$(dirname "${BASH_SOURCE[0]}")"
cp ../install_iphone.sh "$work/Keyline test/script/"
cd "$work/Keyline test"
export PATH="$work/bin:$PATH" calls="$work/calls"
export TZ=UTC
unset DEVELOPMENT_TEAM DEVELOPER_DIR KEYLINE_INSTALLER_GUI KEYLINE_DERIVED_DATA
cat > "$work/bin/mock" <<'MOCK'
#!/usr/bin/env bash
set -eu
name=${0##*/}
echo "$name $*" >> "$calls"
case "$name" in
    uname) echo Darwin ;;
    xcrun)
        if [[ $1 == --find && -n ${need_xcode:-} && ${DEVELOPER_DIR:-} != /Applications/Xcode.app/Contents/Developer ]]; then exit 1; fi
        if [[ $1 == xcdevice ]]; then printf '%s\n' "$devices"; fi
        if [[ $* == *"install app"* && -n ${fail_install:-} ]]; then exit 1; fi
        if [[ $* == *"process launch"* && -n ${fail_launch:-} ]]; then exit 1; fi ;;
    xcodebuild)
        [[ " $* " != *" -onlyUsePackageVersionsFromResolvedFile "* ]] || exit 1
        if [[ -n ${need_xcode:-} && ${DEVELOPER_DIR:-} != /Applications/Xcode.app/Contents/Developer ]]; then exit 1; fi
        if [[ $* == *"-showBuildSettings"* ]]; then
            printf '[{"target":"Keyline","buildSettings":{"DEVELOPMENT_TEAM":"%s"}}]\n' "${configured:-}"
            exit 0
        fi
        while [[ $1 != -derivedDataPath ]]; do shift; done
        app="$2/Build/Products/Debug-iphoneos/Keyline.app"
        mkdir -p "$app"; touch "$app/embedded.mobileprovision" ;;
    security)
        if [[ $1 == cms ]]; then
            [[ $2 == -D && $3 == -i && -f $4 ]] || exit 1
            if [[ -n ${fail_cms:-} ]]; then exit 1; fi
            cat <<PROFILE
<plist version="1.0"><dict>
<key>ExpirationDate</key><date>2026-12-24T10:45:00Z</date>
<key>TeamIdentifier</key><array><string>${profile_team:-TEAM123456}</string></array>
</dict></plist>
PROFILE
        elif [[ $1 == find-identity ]]; then
            echo '  1) B802F384302CB24FBAB0A44997E820BF2E8507BB "Apple Distribution: Example (OTHER12345)"'
            if [[ -n ${certs:-} ]]; then
                echo '  2) FE05BCDCDC4928012781A5F1A2A77CBB5398E106 "Apple Development: Demo (PERSON1234)"'
                echo '  3) AD782ECDAC770FC6EB9A62E44F90873FB97FB26B "Apple Development: Demo (PERSON2345)"'
            fi
        else
            # SHA-1 hashes above correspond to the synthetic bytes one, two, three.
            for der in b25l dHdv dGhyZWU=; do
                printf '%s\n' '-----BEGIN CERTIFICATE-----' "$der" '-----END CERTIFICATE-----'
            done
        fi ;;
    openssl)
        case "$(cat)" in
            *b25l*) echo '    OU=TEAM123456' ;;
            *dHdv*) echo "    OU=${second_team:-TEAM123456}" ;;
            *) exit 1 ;;
        esac ;;
    plutil) echo org.example.custom ;;
    codesign) [[ -z ${fail_sign:-} ]] ;;
    osascript)
        [[ $# == 4 && $1 == - ]] || exit 1
        cat > "$calls.applescript"
        if grep -q 'Device .*example' "$calls.applescript"; then exit 1; fi
        if [[ -n ${cancel_menu:-} && $2 == *"$cancel_menu"* ]]; then exit 0; fi
        if [[ -n ${bad_choice:-} ]]; then echo invalid; exit 0; fi
        printf '%s\n' "$4" ;;
esac
MOCK
chmod +x "$work/bin/mock"
for cmd in uname xcrun xcodebuild security openssl plutil codesign osascript; do ln -s mock "$work/bin/$cmd"; done

one='{"platform":"com.apple.platform.iphoneos","simulator":false,"available":true,"modelCode":"iPhone17,1","identifier":"ABC-123"}'
two=${one/ABC-123/DEF-456}
expect_failure() {
    if bash script/install_iphone.sh "$@" > "$work/failure" 2>&1; then
        cat "$work/failure" >&2
        echo "Expected installer to fail." >&2
        exit 1
    fi
}
export devices="[${one/false/true},${one/true/false},${one/iPhone/iPad}]"
expect_failure
export devices="[$one,$two]"
expect_failure
expect_failure --device ABC-000
expect_failure --team fake
DEVELOPMENT_TEAM=bad expect_failure --device ABC-123
if grep -q '^xcodebuild ' "$calls"; then exit 1; fi

fail_sign=1 expect_failure --device ABC-123
if grep -q 'install app' "$calls"; then exit 1; fi
fail_install=1 expect_failure --device ABC-123
if grep -q 'process launch' "$calls"; then exit 1; fi

: > "$calls"
export certs=1 second_team=TEAM654321
DEVELOPMENT_TEAM=TEAM654321 bash script/install_iphone.sh --device def-456 --team ABCDE12345 > "$work/log"
grep -q 'platform=iOS,id=DEF-456 .*DEVELOPMENT_TEAM=ABCDE12345' "$calls"
if grep -qE '^security find-|^osascript ' "$calls"; then exit 1; fi
if grep -q '^Keyline signing:' "$work/log"; then exit 1; fi
grep -q '^Keyline profile expires: Dec 24, 2026 at 10:45 AM UTC$' "$work/log"
grep -q 'install app --device DEF-456 ' "$calls"
grep -q 'process launch --device DEF-456 --terminate-existing org.example.custom' "$calls"

: > "$calls"
export devices="[$one]"
configured=TEAM999999 bash script/install_iphone.sh
if grep -qE '^security find-|DEVELOPMENT_TEAM=' "$calls"; then exit 1; fi
DEVELOPMENT_TEAM=TEAM999998 bash script/install_iphone.sh
if grep -q '^security find-' "$calls"; then exit 1; fi
grep -q 'DEVELOPMENT_TEAM=TEAM999998' "$calls"

: > "$calls"
expect_failure
second_team=bad expect_failure
if grep -qE 'allowProvisioningUpdates|install app|^osascript ' "$calls"; then exit 1; fi

: > "$calls"
unset second_team
bash script/install_iphone.sh
grep -q 'platform=iOS,id=ABC-123 .*DEVELOPMENT_TEAM=TEAM123456' "$calls"

: > "$calls"
unset certs
bash script/install_iphone.sh
grep -q 'platform=iOS,id=ABC-123 ' "$calls"
if grep -q 'DEVELOPMENT_TEAM=' "$calls"; then exit 1; fi

fail_launch=1 expect_failure
grep -q 'Installed but could not launch' "$work/failure"
need_xcode=1 DEVELOPER_DIR=/other/xcode expect_failure
grep -q 'Command Line Tools' "$work/failure"
need_xcode=1 bash script/install_iphone.sh

# The graphical installer guides first-time signing. It can use a project
# with a team selected even before a certificate has been created.
export KEYLINE_INSTALLER_GUI=1
: > "$calls"
expect_failure
grep -q '^Keyline: Open Keyline.xcodeproj .*Signing & Capabilities' "$work/failure"
if grep -q 'allowProvisioningUpdates' "$calls"; then exit 1; fi
configured=TEAM999999 fail_cms=1 bash script/install_iphone.sh > "$work/log"
if grep -qE '^Keyline (signing|profile expires):' "$work/log"; then exit 1; fi
profile_team=invalid configured=TEAM999999 bash script/install_iphone.sh > "$work/log"
if grep -q '^Keyline signing:' "$work/log"; then exit 1; fi

# A device name with quotes and line breaks travels only as a data argument.
named='{"name":"Device \"& example\nKeyline signing: BAD","platform":"com.apple.platform.iphoneos","simulator":false,"available":true,"modelName":"iPhone","identifier":"DEF-456"}'
export certs=1 second_team=TEAM654321 devices="[$one,$named]"
: > "$calls"
cancel_menu=iPhone expect_failure
grep -q '^Keyline: Installation cancelled.$' "$work/failure"
cancel_menu=team expect_failure
grep -q '^Keyline: Installation cancelled.$' "$work/failure"
bad_choice=1 expect_failure
expect_failure --device ABC-000
second_team=bad expect_failure --device ABC-123
if grep -qE 'allowProvisioningUpdates|install app' "$calls"; then exit 1; fi

: > "$calls"
export KEYLINE_DERIVED_DATA="$work/Keyline Cache"
profile_team=TEAM654321 bash script/install_iphone.sh > "$work/log" 2>&1
grep -q 'Device .*example' "$calls"
if grep -q 'Device .*example' "$calls.applescript"; then exit 1; fi
grep -q 'choose from list' "$calls.applescript"
if [[ -x /usr/bin/osacompile ]]; then
    # Check the real picker syntax on the Mac runner without showing a dialog.
    /usr/bin/osacompile -o "$work/picker.scpt" "$calls.applescript"
fi
grep -q 'platform=iOS,id=DEF-456 .*DEVELOPMENT_TEAM=TEAM654321' "$calls"
grep -Fq "install app --device DEF-456 $KEYLINE_DERIVED_DATA/Build/Products/Debug-iphoneos/Keyline.app" "$calls"
[[ $(grep -c '^Keyline signing:' "$work/log") == 1 ]]
grep -q '^Keyline signing: TEAM654321 org.example.custom$' "$work/log"
grep -q '^Keyline profile expires: Dec 24, 2026 at 10:45 AM UTC$' "$work/log"
cat > "$work/expected-steps" <<'STEPS'
Keyline step: Finding your iPhone
Keyline step: Checking signing
Keyline step: Building Keyline
Keyline step: Installing on iPhone
Keyline step: Opening Keyline
STEPS
grep '^Keyline step: ' "$work/log" | diff -u "$work/expected-steps" -

: > "$calls"
fail_install=1 expect_failure --device ABC-123 --team TEAM123456
if grep -qE '^security cms|process launch' "$calls"; then exit 1; fi
fail_launch=1 bash script/install_iphone.sh --device ABC-123 --team TEAM123456 > "$work/log"
grep -q '^Keyline installed: Open Keyline on your iPhone.$' "$work/log"
if grep -qE '^osascript |^security find-' "$calls"; then exit 1; fi
echo 'iPhone install script tests passed.'
