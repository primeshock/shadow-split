#!/usr/bin/env python3
"""Apply the Shadow Split names to the tree. Idempotent: re-run after every `git merge upstream/master`.

THE one constants block: edit NAMES / PANEL_PORT / VERSION here, nowhere else.
"""
import pathlib, re, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
NAMES = [  # order matters (longer / more specific first)
    ("shadow-spoof", "shadow-split"),   # binaries, systemd units, /etc /var/lib /run dirs, system user
    ("shadow_spoof", "shadow_split"),   # Rust crate name (underscore form)
    ("shadowspoof", "shadowsplit"),     # setup-link scheme, config export format
    ("Shadow Spoof", "Shadow Split"),   # branding
    ("' Spoof'", "' Split'"),         # logo / brand text split over two nodes in the panel UI
    ("SHADOW SPOOF DIAGNOSTICS", "SHADOW SPLIT DIAGNOSTICS"),
    ("shadowtun", "shadowsplit"),       # CLI command
    ("shadowctl", "shadowsplitctl"),    # legacy CLI alias
    ("primeshock/shadow-tunnel", "primeshock/shadow-split"),  # self-update / raw install URL
]
PANEL_PORT = ("7777", "7788")  # install.sh only; differs from the original panel
VERSION = ("2.15.0", "1.0.16")  # SHADOW_RELEASE / PANEL_VERSION (the fork's own scheme)
SKIP_DIRS = {".git", "target", "scripts"}
SKIP_FILES = {"test_coexist.py", "test_backup.py"}   # names the other product on purpose
EXTS = {".sh", ".py", ".md", ".rs", ".toml", ".lock", ".json"}


def files():
    for p in ROOT.rglob("*"):
        if p.is_file() and p.name not in SKIP_FILES and not (set(p.relative_to(ROOT).parts) & SKIP_DIRS) and (p.suffix in EXTS or p.name == "install.sh"):
            yield p


KEEP = "upstream-compat"


def self_rename(line):
    for a, b in NAMES:
        line = line.replace(a, b)
    return line


def main():
    changed = 0
    for p in files():
        old = p.read_text(encoding="utf-8")
        s = "\n".join(l if KEEP in l else self_rename(l) for l in old.split("\n"))   # lines marked upstream-compat deliberately name the other product
        if p.name == "install.sh":
            s = s.replace(PANEL_PORT[0], PANEL_PORT[1])
            s = re.sub(r"(SHADOW_RELEASE=|PANEL_VERSION = \")%s" % re.escape(VERSION[0]), r"\g<1>" + VERSION[1], s)
        if s != old:
            p.write_text(s, encoding="utf-8"); changed += 1
    print("files changed:", changed)


if __name__ == "__main__":
    sys.exit(main())
