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
unset DEVELOPMENT_TEAM
cat > "$work/bin/mock" <<'MOCK'
#!/usr/bin/env bash
set -eu
name=${0##*/}
echo "$name $*" >> "$calls"
case "$name" in
    uname) echo Darwin ;;
    xcrun)
        if [[ $1 == xcdevice ]]; then echo "$devices"; fi
        if [[ $* == *"install app"* && -n ${fail_install:-} ]]; then exit 1; fi ;;
    xcodebuild)
        if [[ $* == *"-showBuildSettings"* ]]; then
            printf '[{"target":"Keyline","buildSettings":{"DEVELOPMENT_TEAM":"%s"}}]\n' "${configured:-}"
            exit 0
        fi
        while [[ $1 != -derivedDataPath ]]; do shift; done
        app="$2/Build/Products/Debug-iphoneos/Keyline.app"
        mkdir -p "$app"; touch "$app/embedded.mobileprovision" ;;
    security)
        if [[ $1 == find-identity ]]; then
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
esac
MOCK
chmod +x "$work/bin/mock"
for cmd in uname xcrun xcodebuild security openssl plutil codesign; do ln -s mock "$work/bin/$cmd"; done

one='{"platform":"com.apple.platform.iphoneos","simulator":false,"available":true,"modelCode":"iPhone17,1","identifier":"ABC-123"}'
two=${one/ABC-123/DEF-456}
expect_failure() { if bash script/install_iphone.sh "$@" > /dev/null 2>&1; then exit 1; fi; }
export devices="[${one/false/true},${one/true/false},${one/iPhone/iPad}]"
expect_failure
export devices="[$one,$two]"
expect_failure
expect_failure --device ABC-000
expect_failure --team fake
if grep -q '^xcodebuild ' "$calls"; then exit 1; fi

fail_sign=1 expect_failure --device ABC-123
if grep -q 'install app' "$calls"; then exit 1; fi
fail_install=1 expect_failure --device ABC-123
if grep -q 'process launch' "$calls"; then exit 1; fi

: > "$calls"
export certs=1 second_team=TEAM654321
bash script/install_iphone.sh --device def-456 --team ABCDE12345
grep -q 'platform=iOS,id=DEF-456 .*DEVELOPMENT_TEAM=ABCDE12345' "$calls"
if grep -q '^security ' "$calls"; then exit 1; fi
grep -q 'install app --device DEF-456 ' "$calls"
grep -q 'process launch --device DEF-456 --terminate-existing org.example.custom' "$calls"

: > "$calls"
export devices="[$one]"
configured=TEAM999999 bash script/install_iphone.sh
DEVELOPMENT_TEAM=TEAM999998 bash script/install_iphone.sh
if grep -qE '^security |DEVELOPMENT_TEAM=' "$calls"; then exit 1; fi

: > "$calls"
expect_failure
second_team=bad expect_failure
if grep -qE 'allowProvisioningUpdates|install app' "$calls"; then exit 1; fi

: > "$calls"
unset second_team
bash script/install_iphone.sh
grep -q 'platform=iOS,id=ABC-123 .*DEVELOPMENT_TEAM=TEAM123456' "$calls"

: > "$calls"
unset certs
bash script/install_iphone.sh
grep -q 'platform=iOS,id=ABC-123 ' "$calls"
if grep -q 'DEVELOPMENT_TEAM=' "$calls"; then exit 1; fi
echo 'iPhone install script tests passed.'
