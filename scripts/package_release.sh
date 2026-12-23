#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

META_FILE="orbitreader.koplugin/_meta.lua"
if [[ ! -f "$META_FILE" ]]; then
    echo "ERROR: $META_FILE not found" >&2
    exit 1
fi

META_VERSION="$(sed -n 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$META_FILE" | head -n 1)"
if [[ -z "$META_VERSION" ]]; then
    echo "ERROR: could not parse version from $META_FILE" >&2
    exit 1
fi

if [[ -n "${GITHUB_REF_NAME:-}" ]]; then
    if [[ "${GITHUB_REF_TYPE:-}" == "tag" ]] || [[ -z "${GITHUB_REF_TYPE:-}" && "$GITHUB_REF_NAME" == v[0-9]* ]]; then
        TAG_VERSION="${GITHUB_REF_NAME#v}"
        if [[ "$META_VERSION" != "$TAG_VERSION" ]]; then
            echo "ERROR: _meta.lua version ($META_VERSION) does not match tag version ($TAG_VERSION)" >&2
            exit 1
        fi
    fi
fi

rm -rf dist
mkdir -p dist

ZIP_PATH="dist/orbitreader.koplugin.zip"
zip -r "$ZIP_PATH" orbitreader.koplugin \
    -x "*.DS_Store" \
    -x "*.swp" \
    -x "*/__pycache__/*" \
    -x "*/tests/*" \
    -x "*/_reference/*"

echo "Verifying archive layout:"
ZIP_LIST="$(unzip -l "$ZIP_PATH")"
echo "$ZIP_LIST"

if ! grep -q "orbitreader.koplugin/_meta.lua" <<<"$ZIP_LIST"; then
    echo "ERROR: missing orbitreader.koplugin/_meta.lua in $ZIP_PATH" >&2
    exit 1
fi
if ! grep -q "orbitreader.koplugin/main.lua" <<<"$ZIP_LIST"; then
    echo "ERROR: missing orbitreader.koplugin/main.lua in $ZIP_PATH" >&2
    exit 1
fi

(
    cd dist
    sha256sum orbitreader.koplugin.zip > SHA256SUMS.txt
)
echo "Wrote dist/SHA256SUMS.txt:"
cat dist/SHA256SUMS.txt
