#!/bin/sh
# Starts the KOReader emulator window (small screen) on the home folder.
# Env: KOREADER_EMU_DIR (default $HOME/koreader-emu).
export EMULATE_READER_W=618 EMULATE_READER_H=824
exec "${KOREADER_EMU_DIR:-$HOME/koreader-emu}/app/bin/koreader" "$HOME"
