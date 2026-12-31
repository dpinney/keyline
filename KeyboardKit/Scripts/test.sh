#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
export CLANG_MODULE_CACHE_PATH="$d/modules"
swiftc --version
swiftc -O Shared/Engine.swift Shared/Catalog.swift Shared/PasteQueue.swift Shared/Panel.swift Tests/main.swift -o "$d/check"
"$d/check"
swiftc -parse Shared/*.swift App/*.swift
swiftc -parse Shared/*.swift Keyboard/*.swift
printf '%s\n' /left qr '#1' /reset /right fs '#1' /reset /date /reset fs '#1' /reset /save\ Amber amber '#1' /clear amber /quit | sh ./demo.sh > "$d/session"
grep -Fq 'Draft [Thanks — I’ll check and follow up.|AB]' "$d/session"
grep -Fq 'Draft [ABhttps://example.invalid/drive/feeder.pdf|]' "$d/session"
grep -Eq 'Draft \[A[0-9]{4}-[0-9]{2}-[0-9]{2}\|B\]' "$d/session"
grep -Fq 'Draft [Ahttps://example.invalid/drive/feeder.pdf|B]' "$d/session"
grep -Fq 'Draft [AAmber|B]' "$d/session"
test "$(tail -n 1 "$d/session")" = 'Draft [AAmber|B]'
echo 'PASS terminal cursor, date, insertion and clip session'
