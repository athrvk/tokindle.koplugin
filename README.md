# toKindle Inbox for KOReader

Send books from Calibre to KOReader, wirelessly and over the internet. This
KOReader plugin receives books sent with **toKindle** (for example from
Calibre's "Send to" menu) on a Kindle, Kobo, PocketBook or Android e-reader.
Pair the device once at tokindle.in; new books then arrive in the background,
the next time the device is awake and online. No cable and no shared Wi-Fi
needed. Product page: https://tokindle.in/koreader

Not affiliated with Amazon or the KOReader project.

## What you need

This plugin only receives books. It works together with:

- **The toKindle Calibre plugin**, which sends them:
  [toKindle (Send to KOReader)](https://github.com/athrvk/tokindle-calibre-plugin),
  installed in Calibre on your computer.
- **A free toKindle account** at https://tokindle.in, which pairs the two.

Install both, pair this e-reader and connect Calibre to the same account.

## About this plugin

- Plugin folder: `tokindle.koplugin`
- Menu: **Tools > toKindle**
- Source: https://github.com/athrvk/tokindle.koplugin
- License: AGPL-3.0-or-later (full text in `LICENSE`; copyright and the third-party note for `cacert.pem` in `NOTICE`)

## Install

### From the KOReader App Store

1. If you don't have the [App Store plugin](https://github.com/omer-faruq/appstore.koplugin)
   yet: download it from its
   [releases page](https://github.com/omer-faruq/appstore.koplugin/releases),
   copy the folder `appstore.koplugin` into KOReader's `plugins` folder (paths
   under "From source" below) and restart KOReader.
2. With Wi-Fi on, open **Tools > App Store**. The first time, tap **Refresh**.
3. Tap the **Filters** row, type `tokindle` in *Search text* and tap **Apply**.
4. Tap **tokindle.koplugin** (by athrvk), then **Install plugin**.
5. Choose the file `tokindle.koplugin-<version>.zip`, not "Direct download
   from repo".
6. Restart KOReader, then open **Tools > toKindle > Pair this device**.

### From the release zip

Download `tokindle.koplugin-<version>.zip` from the repository's Releases page,
unzip it, and copy the folder `tokindle.koplugin` as in "From source" below.

### From source

1. Copy the folder `tokindle.koplugin` into KOReader's `plugins` folder:
   - Kindle: `/mnt/us/koreader/plugins/`
   - Kobo: `/mnt/onboard/.adds/koreader/plugins/`
   - PocketBook: `/mnt/ext1/applications/koreader/plugins/`
   - Android: `koreader/plugins/` on the device storage
2. Restart KOReader.
3. Open **Tools > toKindle > Pair this device**.

To uninstall, delete the folder and the settings file
`koreader/settings/tokindle.lua` (plus `tokindle_parts.json`, `tokindle_journal.json`,
`tokindle_downloading` and `tokindle_heartbeat` if present).

## Use

- **Pair this device**: shows a 6-digit code and an address
  (`tokindle.in/connect`). Open it on a phone or computer, sign in, check that
  the code matches, and approve. "Show QR code" opens the same address as a QR
  code. The code is valid for 10 minutes, and the device going to sleep
  stops it (start again after wake-up). On a device that is already paired,
  "Pair it again" first retires the current token on the server, so the new
  pairing can take its seat on the plan; if that call fails, the old pairing
  stays until the new one succeeds.
- **Check now**: checks at once. This is the only action that may ask to turn
  Wi-Fi on.
- **Shortcuts**: a gesture or profile can run "toKindle: check inbox". With
  SimpleUI installed, an
  "Sync" button with the toKindle icon is added once to its quick actions, and
  to the swipe-down panel if that has a free place (it holds six; if full, swap
  it in from the panel's settings).
- **Status**: last check, last success, books still waiting on the server,
  delivery folder, last error.
- **Settings**:
  - *Delivery folder*: by default KOReader's Calibre wireless inbox folder if
    it is set; otherwise `/mnt/onboard/Inbox` on Kobo and the KOReader home
    folder elsewhere.
  - *Check automatically* and *Check interval*: **Fast** (every 90 seconds,
    uses more battery), **Normal** (every 15 minutes, the default) or
    **Battery saver** (every hour).
  - *Share what I read with toKindle*: off until you say yes. See
    "What you read" below.
  - *Keep unread articles handy*: on by default, works while sharing is on.
    See "What you read" below.
- **Unpair**: forgets the token on this device, resets the server address to
  the default, and (if Wi-Fi is on) tells the server to retire the token.
  Books still waiting on the server for this device are removed with it.
  If the server cannot be reached, a message says to remove the device at
  tokindle.in instead.

### Updates

Once a day at most, right after a successful check for books, the plugin
asks GitHub whether a newer release exists. If one does, it asks "Update
now?". Tap **Update** to download, check and install it, then restart
KOReader; tap **Not now** and it asks again about that version after 7 days.
If a book is open, you only see a small notification for a few seconds; the
question waits until you close the book.
While an update is waiting, the menu also shows **Update to X.Y.Z**. Nothing
installs without your tap, and if anything goes wrong the current version
keeps working. You can check by hand in **Settings > Check for updates**, or
turn off **Check for updates automatically** there. The check sends no
device name and no token.

### When it checks

- after the device wakes (about 10 s later; if Wi-Fi is not back yet, again
  at about 25 s and 45 s), when KOReader reports a network connection, and on
  a timer while awake (every 15 minutes by default);
- with **Fast** chosen, a device that can use standby (some Kobo models)
  waits 15 minutes while Wi-Fi is off or not connected, and returns to 90
  seconds when it connects. A Kindle stays at 90 seconds;
- at most once a minute and at most 56 times an hour (the server allows 60
  inbox checks an hour; the rest is kept for Check now), with a growing pause
  after errors in a row (up to 1 hour); a check that still saved a book or
  part of one counts as progress, and the pause starts over at 1 minute;
- the server hands out 20 books at a time; with more waiting, one check
  fetches up to 3 batches if the hourly allowance has room, the rest at the
  next check; books this device cannot take (held, too big, unreadable) are
  stepped over, so they never hide newer ones;
- a book that fails its file check, cannot be saved, or is gone from the
  server is held back for 1 h,
  then 6 h, then 24 h instead of being downloaded again at every check;
  Status shows it;
- never while asleep, never by turning Wi-Fi on, and not on a battery below
  15 % unless it is charging.

### Battery and responsiveness

All network work (pairing included) runs in a background process. KOReader's
screen and page turns are never blocked, and a tap never cancels a download.
A watchdog stops a background check that makes no progress for 5 minutes.
Downloads resume where they stopped, so going to sleep mid-download only
costs the remaining part.

While a book is downloading, the plugin keeps the device from falling asleep
by itself, with KOReader's own tools. On a Kindle it tells KOReader's
auto-suspend, about once a minute, that you are still active (the call a
touch makes), and asks powerd to restart its idle timer every 4 minutes (as
auto-suspend does while you read). On a Kobo and other devices it pauses
KOReader's auto-suspend timer (the switch the Keep alive plugin uses there)
and blocks Kobo standby. The plugin's hold lasts until the check ends, and
at most 20 minutes; then the normal sleep timers take over (so the device
may stay up for up to one more auto-suspend period). It only happens when the
device is charging or the battery is at 30 % or more. The power button, the
sleep cover and "Sleep" always work as usual: going to sleep stops the
download, and the next wake-up continues it.

Limit on a Kindle that is charging (USB or a Qi stand) and not yet full: the
plugin does not hold it. KOReader skips the idle-timer restart while
charging, and so does the plugin, so the Kindle's own screensaver comes
about 10 minutes after the last touch and stops the download; the next
wake-up continues it. The only known way around this is the Keep alive
plugin's powerd setting (`preventScreenSaver`), which stays set even if
KOReader crashes, so the plugin does not use it. Turn Keep alive on by hand
for a long download on the charger, and off again afterwards.

A book keeps 100 MB of free space for KOReader and the system. Large books
are heavy for any e-reader: after a big delivery, the cover browser may need
a while to make covers, and the first opening of a 95 MB book is slow.

### Calibre "on device"

When the delivery folder is KOReader's Calibre inbox folder (or inside it),
each delivered book that carries a Calibre UUID is added to that folder's
`metadata.calibre` file, so Calibre's wireless device view lists it. The file
is updated by the background check (never in the reader), with a temp file and a rename; a file over 4 MB is left alone. Folders owned by a Calibre USB
driver are left alone. If a Calibre wireless session overwrites the file, the
plugin adds its entries back after the next check.

### What you read

Right after pairing, the plugin asks once whether to share what happened to
each book it delivered. Nothing is sent until you say yes, and you can turn it
off any time under Settings.

With it on, the device works out one word per book from KOReader's own
records (book status, percent read and, if the Reading statistics plugin is
on, pages and time read): **read**, **skimmed**, **stopped** (not opened for
a week, or marked abandoned), **not opened** (a week after it arrived, three
weeks for Calibre books) or **removed unread**. At most once a day, after a
successful check, it sends that word and the day for books delivered in the
last 30 days. Pages, highlights, notes and reading times never leave the
device. A Calibre book is sent once and not again. The word shows beside the
book at tokindle.in and is removed with the title about 30 days after the
book leaves the inbox.

An article you haven't opened a week after it arrived goes in a KOReader
collection called **toKindle: Unread**, and you get one reminder about it
(never a second one). Once you finish it, or leave it half read for a week, it
comes out of the collection after that day's send.
This is the article's second try: toKindle never sends it again, because the
server deletes each file a day after delivery. Calibre books stay where
Calibre put them. Turn it off with *Keep unread articles handy*.

## Security

- HTTPS only, with certificate and host-name checks against the CA bundle in
  the plugin folder (`cacert.pem`). There is no fallback to an unchecked
  connection. A device with a wrong date fails here; Status then says to check
  the date and time.
- No redirects are followed and an HTTP proxy is refused, so the device token
  is only ever sent to the verified server.
- The token is kept in `koreader/settings/tokindle.lua` and is never logged.
- The token replaces itself about once a month, so a copy of an old settings
  file stops working. You do not have to do anything: the server says when it
  is time, the plugin gets a new token after a check, and the old one stays
  until the new one has worked once. A lost connection or a restart in
  between does not unpair the device.
- If you restore an old backup of the settings file, or copy it to a second
  device, the server may see an old token again. It then stops the
  connection and sends you an email; pair the device again. A device that has
  not been used for a year also has to be paired again.
  An outage or a proxy error page never unpairs the device; only the server's
  `token_revoked` answer does.
- File names are built on the device from the title and authors; a path or
  file name from the server is never used.

### Server address (developers)

The address defaults to the toKindle server. To test against another
server, close KOReader, edit
`koreader/settings/tokindle.lua` and set `["api_base"] = "https://..."`, then
start KOReader and pair. Only `https://` addresses work. Unpair resets the
address to the default, so set it again after unpairing.

## Development

Pure-Lua modules live in `tokindle.koplugin/tokindle/` and have no KOReader
dependencies; `main.lua` and `tokindle/bg.lua` are the KOReader glue.

| Module | Does |
|---|---|
| `filename.lua` | `Author - Title.ext`, the shared rules in `spec/filename_cases.json` |
| `api.lua` | API calls and the answer classifier |
| `tls.lua`, `transport.lua` | verified HTTPS on LuaSocket/LuaSec |
| `download.lua` | free space, `.part` and Range resume, sha256, final name |
| `pull.lua` | one check: list, download, ack |
| `itemfail.lua` | holds a book back after a failed file check |
| `journal.lua` | saved books survive a stopped check |
| `outcome.lua` | applies a check's result to the settings |
| `reading.lua` | the one-word reading outcome per book, and when to send |
| `rotate.lua` | swaps the token for a new one without losing the pairing |
| `schedule.lua` | debounce and backoff |
| `apibase.lua` | server-address rules |
| `calibremeta.lua` | the `metadata.calibre` entry |
| `settings.lua`, `fsio.lua` | settings file, small file helpers |
| `bg.lua` | one background job at a time, with a watchdog |
| `awake.lua` | keeps the device awake while a book downloads (bounded) |

Tests use plain LuaJIT and a tiny harness (no busted):

```sh
luajit spec/run.lua                    # all specs
luajit spec/run.lua spec/api_spec.lua  # one file
for f in $(find . -name '*.lua'); do luajit -bl "$f" >/dev/null || echo "$f"; done
```

On Windows: `wsl -d Ubuntu -- bash -lc 'cd /mnt/c/.../tokindle-koreader && luajit spec/run.lua'`.

`spec/filename_cases.json` is shared with the toKindle server and the Calibre
plugin; all three must pass every case.

### Release zip

```sh
python3 tools/make_release.py   # -> dist/tokindle.koplugin-<version>.zip
```

The zip holds the `tokindle.koplugin/` folder with `LICENSE` and `NOTICE`
copied inside it, so the licence ships with every copy. Only `.lua` files and
`cacert.pem` ship; any other file in the plugin folder stops the build. The
build is reproducible (sorted entries, fixed timestamps) and prints the sha256.

### Releasing

Tag `vX.Y.Z`, where `X.Y.Z` equals `version` in `tokindle.koplugin/_meta.lua`
(the App Store compares the two), and attach the zip built by
`tools/make_release.py`. `_meta.lua` is the single source: `main.lua` keeps a
copy for the user agent, and both the build and `spec/version_spec.lua` fail
if the two differ.


## Manual test plan

Run these first in the KOReader emulator against a test server, then on devices.

1. Install, restart KOReader, open the menu: Tools > toKindle shows four
   entries: status, Check now, Pair this device, Settings.
2. Pair: code and address shown; QR code opens; approve on the web; "This
   device is paired".
3. Send one EPUB from Calibre; Check now: a line from a famous book in
   which a book arrives, then the title; the file is in the
   delivery folder as `Author - Title.epub`, Status shows the check.
4. Pull on resume: send a book, put the device to sleep, wake it: the book
   arrives within about 10 s plus download time.
5. Pull on timer: leave the device awake on a page for 15 minutes.
6. Page turns during a download: send a large PDF, turn pages while it
   downloads; nothing is blocked or cancelled.
7. Interrupted download: turn Wi-Fi off mid-download, then on; the next check
   resumes (the `.part` grows from where it stopped).
8. Wrong clock: set the date to 2010; Check now shows the date message; no
   download happens.
9. Full storage: fill the storage to under the book size + 10 MB; the book is
   skipped with "Not enough free space".
10. Revoke at tokindle.in: the next check shows "This device was unpaired".
11. Server outage (stop staging): checks fail quietly, Status shows the error,
    the device stays paired.
12. Calibre wireless view: with the delivery folder set to KOReader's Calibre
    inbox folder, connect Calibre wirelessly; the book shows as on device.
13. Same book sent twice (same Calibre UUID): the file is replaced, not
    duplicated. A different book with the same title arrives as `name (2).ext`.
14. A Russian title: the file name and Status are correct.
15. Low battery (below 15 %, not charging): automatic checks pause; Check now
    still works.
16. Keep-awake: send several large books (a few hundred MB in total) and put
    the device down untouched. Before this test on a Kindle, check that
    `lipc-get-prop com.lab126.powerd preventScreenSaver` reads 0 (a Keep
    alive left on hides the effect), and afterwards that it is unchanged (the
    plugin never sets it). Run it three times:
    a. On battery above 30 %: it stays awake while books download (the
       plugin holds it at most 20 minutes), the menus answer at once when
       touched mid-download (no freeze), then it sleeps on its normal timers.
    b. On a USB charger, battery not full: expected on a Kindle, the
       screensaver comes about 10 minutes after the last touch and the
       download stops; it continues after wake-up.
    c. On the Qi stand, battery not full: expected the same as b.
17. During a download, press the power button (and close the cover, if
    there is one): the device sleeps at once; after wake-up the download
    continues from the `.part`.
18. Time one 95 MB book: the log line `tokindle: saved ... bytes ... in N s`
    gives the time per book.
19. Sharing: pair a fresh device; right after "This device is paired" the
    plugin asks "Share what you read with toKindle?". Say "Don't share":
    nothing is sent and the question does not come back; the Settings
    checkbox is off.
20. Turn sharing on in Settings, read one delivered article to the end and
    leave another unopened. On the next day's first check (or after clearing
    `outcomes_day` in the settings file), the log shows
    `tokindle: outcomes sent`, and tokindle.in/app/inbox shows "Read" on the
    first article.
21. Unread articles: with sharing on, leave a delivered article unopened for
    a week (or set its `delivered_at` back 8 days in the settings file and
    clear `outcomes_day`). After the next check, one box says it is still
    unread and in the "toKindle: Unread" collection, and the collection holds
    it. Open and finish it: after the next day's send it is out of the
    collection, and no second reminder comes.
