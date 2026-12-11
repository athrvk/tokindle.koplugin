#!/bin/sh
# Runs emu_drive.lua in the emulator's own luajit (headless, no GUI).
# Usage: emu.sh <mode> <work-dir> [folder] [stop_after_bytes]
#   mode: pair | pull   (see emu_drive.lua)
# Env: KOREADER_EMU_DIR (default $HOME/koreader-emu), TOKINDLE_E2E_BASE.
HERE=$(cd "$(dirname "$0")" && pwd)
EMU=${KOREADER_EMU_DIR:-$HOME/koreader-emu}
cd "$EMU/app/lib/koreader" && exec ./luajit "$HERE/emu_drive.lua" "$@"
