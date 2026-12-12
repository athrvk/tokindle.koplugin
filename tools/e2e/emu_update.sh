#!/bin/sh
# Runs emu_update.lua in the emulator's own luajit (headless, no GUI):
# a real update from GitHub (pretending 0.0.9) into <work>/plugins.
# Usage: emu_update.sh <work-dir>
# Env: KOREADER_EMU_DIR (default $HOME/koreader-emu).
set -e
WORK="${1:?usage: emu_update.sh <work-dir>}"
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
cd "${KOREADER_EMU_DIR:-$HOME/koreader-emu}/app/lib/koreader"
./luajit "$REPO/tools/e2e/emu_update.lua" "$REPO" "$WORK"
