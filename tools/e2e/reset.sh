#!/bin/sh
# Resets the emulator plugin settings (unpaired, test api_base), empties the
# test books folder, and checks the test server answers (prints an HTTP code).
# Usage: reset.sh <test-ca.pem> [api_base]
# Env: KOREADER_EMU_DIR (default $HOME/koreader-emu).
[ $# -ge 1 ] || { echo "usage: $0 <test-ca.pem> [api_base]" >&2; exit 2; }
CA=$1; BASE=${2:-https://e2e.tokindle.test:3443}
EMU=${KOREADER_EMU_DIR:-$HOME/koreader-emu}
printf 'return {\n    ["api_base"] = "%s",\n}\n' "$BASE" > "$HOME/.config/koreader/settings/tokindle.lua"
rm -rf "$EMU/books"; mkdir -p "$EMU/books"
curl -sS --cacert "$CA" -o /dev/null -w "%{http_code}\n" "$BASE/v1/me"
