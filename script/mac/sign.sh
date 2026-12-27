#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077

fail() { echo "Keyline: $*" >&2; exit 1; }

# A fresh Mac needs no developer account or Xcode. Only encrypted, temporary
# key material is staged. The Keychain import disallows subsequent key export.
create_identity() (
    set -e
    set +x
    local keychain="$1" password
    [[ "$keychain" != *[\\\"$'\n'$'\r']* ]] || fail "Unsupported keychain path."
    private="$(mktemp -d "${TMPDIR:-/tmp}/Keyline-key.XXXXXXXX")"
    trap 'rm -rf "$private"' EXIT
    cd "$private"
    cat > certificate.conf <<'CONFIG'
[req]
prompt = no
distinguished_name = name
x509_extensions = signing
[name]
CN = Keyline Local Signing
[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
CONFIG
    password="$(openssl rand -hex 32)"
    openssl req -new -newkey rsa:3072 -x509 -sha256 -days 3650 -config certificate.conf \
        -keyout signing.pem -out signing.crt -passout stdin <<<"$password" 2>/dev/null \
        || fail "Couldn't generate the local certificate."
    openssl pkcs12 -export -name "Keyline Local Signing" -inkey signing.pem -in signing.crt \
        -passin fd:3 -passout fd:4 3<<<"$password" 4<<<"$password" -out signing.p12
    # Feed the temporary import password over stdin, never through process arguments.
    echo "Saving the Keyline signing key in Keychain." >&2
    printf 'import signing.p12 -f pkcs12 -k "%s" -P %s -x -T /usr/bin/codesign\n' \
        "$keychain" "$password" | security -qi >/dev/null || fail "The Keychain import failed."
    openssl x509 -in signing.crt -noout -sha1 -fingerprint | cut -d= -f2 | tr -d ':'
)

# This resource runs only in the separate installer / updater. Nothing inside a
# downloaded ZIP runs before the installed copy finishes validation.
helper='Contents/Helpers/Keyline Updater.app'
identifier=org.pinney.keyline

version() { plutil -extract CFBundleShortVersionString raw -o - "$1/Contents/Info.plist"; }
requirement() { codesign -dr - "$1" 2>&1 | sed -n 's/^.*designated => //p'; }
adhoc() { codesign -dv "$1" 2>&1 | grep -Fx 'Signature=adhoc' >/dev/null; }
verify() {
    local app="$1" id="$2" exe="$3"
    [[ -d "$app" && ! -L "$app" && -x "$app/Contents/MacOS/$exe" &&
       "$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")" == "$id" &&
       "$(plutil -extract CFBundleExecutable raw -o - "$app/Contents/Info.plist")" == "$exe" ]] \
        || fail "Unexpected application identity."
    codesign --verify --deep --strict --all-architectures -R="identifier \"$id\"" "$app"
}
check_identity() {
    local app="$1" requirement
    codesign --verify --strict -R="identifier \"$identifier\" and certificate leaf = H\"$identity\"" "$app"
    codesign --verify --strict -R="identifier \"$identifier.updater\" and certificate leaf = H\"$identity\"" "$app/$helper"
    for part in "$app" "$app/$helper"; do
        requirement="$(requirement "$part")"
        [[ "$requirement" == *"$identifier"* && ( "$requirement" == *certificate* || "$requirement" == *anchor* ) && "$requirement" != *cdhash* ]] \
            || fail "The signing identity is not stable."
        printf '%s\n' "$requirement"
    done
}

stage_release() {
    local mode="$1" stage="$2" expected="$3" next="$4" current="$5" keychain="$6" state="$7"
    local target="$8" app="$stage/new/Keyline.app" pin="$state/identity" archive="$stage/update.zip"
    local identity='' identities oldVersion
    [[ "$EUID" != 0 && -d "$stage" && -O "$stage" && ! -L "$stage" &&
       -d "$state" && -O "$state" && ! -L "$state" && ! -L "$pin" && ! -L "$target" ]] || fail "Unsafe installation location."
    [[ "$mode" == install || "$mode" == update ]] || fail "Unknown operation."
    [[ -f "$keychain" ]] || fail "Unlock your login keychain and try again."
    [[ "$expected" =~ ^[0-9a-f]{64}$ && -f "$archive" && ! -L "$archive" &&
       "$(shasum -a 256 "$archive" | cut -d' ' -f1)" == "$expected" ]] || fail "The downloaded ZIP failed verification."
    # Reject unsafe paths and special entries before extraction. Recheck the
    # resulting files, including any macOS archive metadata, before signing.
    unzip -Z1 "$archive" | awk '/^(Keyline\.app|__MACOSX)\// && !/(^|\/)\.\.?(\/|$)|\\|:|\/\// {next} {exit 1}' \
        || fail "Unexpected archive paths."
    unzip -Z -l "$archive" | awk '/^[lbcpDs][rwx-]{9} / {exit 1}' || fail "Unsafe archive entries."
    ditto -x -k "$archive" "$stage/new"
    [[ -z "$(find "$stage/new" ! -type f ! -type d -print)" ]] || fail "Unexpected link in release."
    verify "$app" "$identifier" Keyline
    verify "$app/$helper" "$identifier.updater" KeylineUpdater
    adhoc "$app" && adhoc "$app/$helper" || fail "Unexpected release signer."
    [[ "$next" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$(version "$app")" == "$next" &&
       "$(version "$app/$helper")" == "$next" ]] || fail "Mismatched release version."
    if [[ -f "$pin" ]]; then
        [[ -O "$pin" ]] || fail "The signing settings belong to another user."
        IFS= read -r identity < "$pin"
        [[ "$identity" =~ ^[[:xdigit:]]{40}$ ]] || fail "Invalid signing settings."
    fi
    if [[ -e "$target" ]]; then
        [[ -O "$target" ]] || fail "The app in Applications belongs to another user."
        verify "$target" "$identifier" Keyline
        oldVersion="$(version "$target")"
        [[ "$oldVersion" == "$current" ]] || fail "The installed app changed. Try again."
        if [[ "$mode" == update ]] || ! adhoc "$target"; then
            [[ -n "$identity" ]] || fail "Unknown installed signature. Keeping the existing app."
            check_identity "$target" > "$stage/existing"
            tail -n +2 "$pin" | cmp - "$stage/existing" || fail "The installed signature changed."
        fi
        [[ "$oldVersion" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Unknown version."
        if [[ "$oldVersion" != "$next" ]]; then
            [[ "$(printf '%s\n%s\n' "$oldVersion" "$next" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)" == "$next" ]] || fail "Refusing a downgrade."
        else
            [[ "$mode" == install ]] || fail "Already installed."
        fi
        ditto -c -k --keepParent "$target" "$stage/previous.zip"
        unzip -tq "$stage/previous.zip" >/dev/null
    else
        [[ "$mode" == install && -z "$current" ]] || fail "The installed app has moved."
    fi

    identities="$(security find-identity -p codesigning "$keychain" |
        sed -En 's/^[[:space:]]*[0-9]+\) ([[:xdigit:]]{40}) "Keyline Local Signing".*$/\1/p' | sort -u)"
    if [[ -z "$identity" ]]; then
        [[ "$mode" == install ]] || fail "Install Keyline first."
        if [[ -z "$identities" ]]; then
            identity="$(create_identity "$keychain")"
        else
            identity="$identities"
        fi
    else
        grep -Fx "$identity" <<<"$identities" >/dev/null || fail "The original Keyline signing key is missing."
    fi
    [[ "$identity" =~ ^[[:xdigit:]]{40}$ ]] || fail "Could not select a unique Keyline certificate."
    local args=(--force --sign "$identity" --keychain "$keychain" --timestamp=none)
    # Pin the sandbox policy to our installed helper's copy. Never grant new
    # entitlements to the downloaded binary or discard the app sandbox.
    plutil -insert KeylineLocalUpdates -bool YES "$app/Contents/Info.plist"
    codesign "${args[@]}" "$app/$helper"
    codesign "${args[@]}" --entitlements "$(dirname "$0")/Keyline.entitlements" "$app"
    verify "$app" "$identifier" Keyline
    codesign -d --entitlements - --xml "$app" > "$stage/entitlements.plist" 2>/dev/null
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$stage/entitlements.plist")" == true ]] || fail "App sandbox verification failed."
    printf '%s\n' "$identity" > "$stage/signature"
    check_identity "$app" >> "$stage/signature"
    if [[ -e "$pin" ]]; then
        cmp "$pin" "$stage/signature" || fail "The new app has a different signing requirement."
    else
        mv -n "$stage/signature" "$pin"
        [[ ! -e "$stage/signature" ]] || fail "Another installer is running."
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    stage_release "$@"
fi
