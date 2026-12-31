#!/bin/sh
set -eu
cd "$(dirname "$0")"
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
export CLANG_MODULE_CACHE_PATH="$d/modules"
swiftc Shared/Engine.swift Shared/Catalog.swift Demo/main.swift -o "$d/demo"
"$d/demo"
