#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Builds the release zip: dist/tokindle.koplugin-<version>.zip.

The zip holds one folder, tokindle.koplugin/, ready to copy into KOReader's
plugins folder. LICENSE and NOTICE from the repository root are added inside
that folder, so the licence travels with every copy of the plugin.

Usage (from the repository root): python3 tools/make_release.py
The zip is reproducible: sorted entries and a fixed timestamp.
"""
import hashlib
import os
import re
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PLUGIN = "tokindle.koplugin"
FIXED_TIME = (2026, 1, 1, 0, 0, 0)
# Only these ship; anything else in the plugin folder stops the build, so a
# stray file (a test book, a log, an editor backup) never ends up in a release.
ALLOWED_ROOT = {"cacert.pem"}
# the plugin's own images, by name (the SimpleUI button uses it)
ALLOWED_IMAGES = {PLUGIN + "/icons/tokindle.png"}


def version():
    """_meta.lua is the single source (the App Store compares it with the
    release tag). main.lua keeps a copy for the user agent; they must agree."""
    with open(os.path.join(ROOT, PLUGIN, "_meta.lua"), encoding="utf-8") as f:
        m = re.search(r'^\s*version = "([0-9][0-9A-Za-z.\-]*)"', f.read(), re.M)
    if not m:
        sys.exit("version not found in _meta.lua")
    with open(os.path.join(ROOT, PLUGIN, "main.lua"), encoding="utf-8") as f:
        m2 = re.search(r'^local VERSION = "([0-9][0-9A-Za-z.\-]*)"', f.read(), re.M)
    if not m2 or m2.group(1) != m.group(1):
        sys.exit("version in main.lua does not match _meta.lua")
    return m.group(1)


def plugin_files():
    out = []
    base = os.path.join(ROOT, PLUGIN)
    stray = []
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames.sort()
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, ROOT).replace(os.sep, "/")
            at_root = os.path.dirname(full) == base
            if name.endswith(".lua") and not name.startswith("."):
                out.append((full, rel))
            elif (at_root and name in ALLOWED_ROOT) or rel in ALLOWED_IMAGES:
                out.append((full, rel))
            else:
                stray.append(rel)
    if stray:
        sys.exit("not a release file (remove it first): " + ", ".join(stray))
    return out


def check_licence():
    with open(os.path.join(ROOT, "LICENSE"), encoding="utf-8") as f:
        head = f.read(200)
    if "GNU AFFERO GENERAL PUBLIC LICENSE" not in head:
        sys.exit("LICENSE is not the AGPL text")
    if not os.path.isfile(os.path.join(ROOT, "NOTICE")):
        sys.exit("NOTICE is missing")


def main():
    check_licence()
    ver = version()
    files = plugin_files()
    names = {rel for _, rel in files}
    for need in (PLUGIN + "/_meta.lua", PLUGIN + "/main.lua", PLUGIN + "/cacert.pem"):
        if need not in names:
            sys.exit("missing " + need)
    files += [
        (os.path.join(ROOT, "LICENSE"), PLUGIN + "/LICENSE"),
        (os.path.join(ROOT, "NOTICE"), PLUGIN + "/NOTICE"),
    ]
    files.sort(key=lambda x: x[1])
    os.makedirs(os.path.join(ROOT, "dist"), exist_ok=True)
    out = os.path.join(ROOT, "dist", "%s-%s.zip" % (PLUGIN, ver))
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for full, rel in files:
            info = zipfile.ZipInfo(rel, FIXED_TIME)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            with open(full, "rb") as f:
                z.writestr(info, f.read())
    h = hashlib.sha256()
    with open(out, "rb") as f:
        h.update(f.read())
    print("%s  %d files  sha256 %s" % (os.path.relpath(out, ROOT), len(files), h.hexdigest()))


if __name__ == "__main__":
    main()
