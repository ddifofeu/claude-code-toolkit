#!/usr/bin/env python3
"""live-copy-check.py: run a check against a private copy of a live SQLite database, then remove the copy.

Unit tests pass on small fixtures while the same page or query takes minutes on the real data (a lookup that is
quadratic in a table of 90,000 rows), and a smoke test that gets a redirect to the sign-in page proves nothing. Run
the real code on the real data before a deploy, without touching the live database: this copies it with SQLite's
online backup (the source opened read only), plus any files the check needs, into a new 0700 directory, runs
COMMAND with COPY_DIR and COPY_DB set, and removes the directory however it ends: success, failure, timeout
(exit 124), Ctrl-C or a TERM signal (COMMAND's process group is stopped first).

    live-copy-check.py --db PATH [--file PATH]... [--timeout S] [--parent DIR] -- COMMAND [ARG...]

The copy goes under --parent (default $HOME: /tmp is often a small tmpfs, and shared). Exit: COMMAND's status,
124 on timeout, 128+N on signal N, 2 on bad usage. Nothing from the data is printed by this script.
"""
import argparse
import os
import pathlib
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile


def _stop(signum, frame):
    raise SystemExit(128 + signum)


def _end(proc):
    if proc is None or proc.poll() is not None:
        return
    for sig, wait in ((signal.SIGTERM, 5), (signal.SIGKILL, 5)):
        try:
            os.killpg(proc.pid, sig)
            proc.wait(timeout=wait)
            return
        except ProcessLookupError:
            return
        except subprocess.TimeoutExpired:
            continue


def main(argv):
    if "--" not in argv or argv.index("--") == len(argv) - 1:
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        print("usage: live-copy-check.py --db PATH [--file PATH]... [--timeout S] [--parent DIR] -- COMMAND...",
              file=sys.stderr)
        return 2
    cut = argv.index("--")
    ap = argparse.ArgumentParser(prog="live-copy-check.py")
    ap.add_argument("--db", required=True)
    ap.add_argument("--file", action="append", default=[])
    ap.add_argument("--timeout", type=float, default=None)
    ap.add_argument("--parent", default=os.path.expanduser("~"))
    args = ap.parse_args(argv[:cut])
    cmd = argv[cut + 1:]
    if not os.path.isfile(args.db):
        print(f"live-copy-check: no database at {args.db}", file=sys.stderr)
        return 2
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, _stop)
    tmp = tempfile.mkdtemp(prefix="live-copy-", dir=args.parent)
    os.chmod(tmp, 0o700)
    proc = None
    try:
        db = os.path.join(tmp, os.path.basename(args.db))
        source = sqlite3.connect(pathlib.Path(args.db).resolve().as_uri() + "?mode=ro", uri=True)
        target = sqlite3.connect(db)
        try:
            source.backup(target)
        finally:
            target.close()
            source.close()
        for f in args.file:
            (shutil.copytree if os.path.isdir(f) else shutil.copy2)(f, os.path.join(tmp, os.path.basename(f)))
        proc = subprocess.Popen(cmd, env=dict(os.environ, COPY_DIR=tmp, COPY_DB=db), start_new_session=True)
        try:
            code = proc.wait(timeout=args.timeout)
        except subprocess.TimeoutExpired:
            print(f"live-copy-check: no end within {args.timeout:g} s; stopped", file=sys.stderr)
            return 124
        return 128 - code if code < 0 else code
    finally:
        _end(proc)
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
