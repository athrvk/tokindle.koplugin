#!/bin/sh
# Copies the plugin into the emulator and points it at a local test server.
# Usage: install.sh <plugin-dir> <test-ca.pem> [api_base]
#   <plugin-dir>   the tokindle.koplugin folder of this repo
#   <test-ca.pem>  the PUBLIC cert of your test CA; it is appended to the
#                  emulator's COPY of cacert.pem only (never the repo's)
#   [api_base]     default https://e2e.tokindle.test:3443
# Env: KOREADER_EMU_DIR (default $HOME/koreader-emu).
set -e
[ $# -ge 2 ] || { echo "usage: $0 <plugin-dir> <test-ca.pem> [api_base]" >&2; exit 2; }
SRC=$1; CA=$2; BASE=${3:-https://e2e.tokindle.test:3443}
P=${KOREADER_EMU_DIR:-$HOME/koreader-emu}/app/lib/koreader/plugins
rm -rf "$P/tokindle.koplugin"
cp -r "$SRC" "$P/"
cat "$CA" >> "$P/tokindle.koplugin/cacert.pem"
mkdir -p "$HOME/.config/koreader/settings"
printf 'return {\n    ["api_base"] = "%s",\n}\n' "$BASE" > "$HOME/.config/koreader/settings/tokindle.lua"
cat "$HOME/.config/koreader/settings/tokindle.lua"
ls "$P" | tr '\n' ' '
