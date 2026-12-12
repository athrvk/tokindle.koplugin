# Local end-to-end tools (KOReader emulator)

Local-only helpers used on 2026-12-11 to drive this plugin against a local
toKindle server, in the KOReader Linux emulator inside WSL. They are not part
of the plugin and never ship (the release zip holds only `.lua` files and
`cacert.pem` from `tokindle.koplugin/`).

They need things that are NOT in this repo and are not durable:
- the server harness (in-memory Mongo plus the real server over https on
  127.0.0.1:3443; it was a scratchpad `harness.mjs` and is being kept in the
  server monorepo under `backend/scripts/e2e/`);
- a throwaway test CA (private key stays outside this repo; only its public
  cert is passed to these scripts);
- the emulator: `koreader-linux-x86_64-v2026.07.1.tar.xz` unpacked in WSL at
  `~/koreader-emu` (override with `KOREADER_EMU_DIR`);
- a hosts entry `e2e.tokindle.test` pointing at 127.0.0.1 and WSL mirrored
  networking, so WSL reaches the Windows server. Back up `.wslconfig` first
  and restore it afterwards.

No script here touches a real KOReader install or Kindle. The emulator keeps
its settings in WSL `~/.config/koreader`.

| File | What it does |
|---|---|
| `install.sh <plugin-dir> <test-ca.pem> [api_base]` | Copies the plugin into the emulator, appends the test CA to the emulator's copy of `cacert.pem` only, writes `~/.config/koreader/settings/tokindle.lua` with the test `api_base`. |
| `reset.sh <test-ca.pem> [api_base]` | Resets the plugin settings (unpaired), empties `$KOREADER_EMU_DIR/books`, and curls `/v1/me` (an HTTP code shows the server is up). |
| `launch.sh` | Opens the emulator window (618x824) for the manual GUI test. |
| `emu.sh <mode> <work> [folder] [stop_after]` | Runs `emu_drive.lua` in the emulator's own luajit (real LuaSec, rapidjson, ffi/sha2). |
| `emu_drive.lua` | Headless: `pair <work>` pairs and writes `<work>/emu_token`; `pull <work> <folder> [stop_after_bytes]` runs one real pull with the plugin's api, transport, tls, pull and download modules. `stop_after_bytes` stops mid-download to test `.part` resume. Server address: env `TOKINDLE_E2E_BASE`. |
| `emu_update.sh <work>` | Runs `emu_update.lua` in the emulator's luajit: a real self-update from this repo's latest GitHub release, pretending the running version is 0.0.9, into `<work>/plugins` (never a real install). Checks a wrong digest is refused, then the full install through GitHub's redirect. Needs only the emulator and internet. |

Typical headless run (WSL, from this repo's root):

```sh
tools/e2e/install.sh tokindle.koplugin /path/to/test-ca.pem
tools/e2e/emu.sh pair /tmp/work        # approve the pairing on the local site
tools/e2e/emu.sh pull /tmp/work /tmp/books
```
