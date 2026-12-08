#!/usr/bin/env python3
"""Byte-exact inbox records and their private SQLite index.

Internal interface, called under fm-task-inbox-lib.sh's sequence lock:
  write INBOX MODE IDEMPOTENT   (logical body on stdin; prints record path)
  body RECORD                  (prints the exact logical body)

The first write imports existing records once. Subsequent writes use indexed
SHA-256 lookups and a sequence high-water mark, never an archive scan. A hash
match is only a candidate: the record's actual body and delivery mode must match.

The index is a cache over the records, never an authority over them: a record
is enqueued exactly as before, by writing it into the next free sequence slot,
which the index reserves before the record is published so a failed write
leaves no record rather than an unindexed one. A high-water mark that lags the
records on disk - an older writer's slots, a reserved slot whose write failed -
advances past them instead of refusing the write, and a record the import or a
lookup cannot read is a missed dedup candidate rather than a failure, indexed
by nothing but the sequence it keeps reserved. Acknowledgements remain ordinary
moves to handled/ and do not require index updates. Python 3 with its
standard-library sqlite3 module is required; no server runs.
"""

import datetime
import hashlib
import os
from pathlib import Path
import sys
import tempfile

try:
    import sqlite3
except ImportError:
    sys.exit("inbox record error: this python3 has no standard-library sqlite3"
             " module, which the steering inbox requires")

def decode_record(raw):
    offset = 0
    synthetic = False
    mode = ""
    for line in raw.splitlines(keepends=True):
        offset += len(line)
        if line == b"body-terminator=1\n":
            synthetic = True
        if line == b"delivery=fire-and-forget\n":
            mode = "fire-and-forget"
        if line == b"--\n":
            body = raw[offset:]
            if synthetic:
                if not body.endswith(b"\n"):
                    raise ValueError("unterminated inbox record")
                body = body[:-1]
            return body, mode
    raise ValueError("inbox record has no header terminator")


def record_path(inbox, name):
    handled = inbox / "handled" / name
    return handled if handled.exists() else inbox / name


def read_record(inbox, name):
    # Acknowledgement can race either the existence check or the open, so try
    # handled/ again after the root. A record this process cannot read is
    # simply not a candidate.
    for path in (record_path(inbox, name), inbox / "handled" / name):
        try:
            return path.read_bytes()
        except OSError:
            continue
    return None


def open_index(inbox):
    db = sqlite3.connect(inbox / ".index-v1.sqlite3")
    db.execute("PRAGMA synchronous=FULL")
    with db:
        db.execute("CREATE TABLE IF NOT EXISTS metadata (highwater INTEGER NOT NULL)")
        db.execute("""CREATE TABLE IF NOT EXISTS records (
            sequence INTEGER PRIMARY KEY, name TEXT NOT NULL, digest TEXT, mode TEXT)""")
        db.execute("CREATE INDEX IF NOT EXISTS lookup ON records(digest, mode, sequence)")
        if db.execute("SELECT highwater FROM metadata").fetchone() is None:
            # Import is a single transaction. A killed migration is retried in
            # full, never mistaken for a complete but partially indexed archive.
            names = set()
            for directory in (inbox, inbox / "handled"):
                for path in directory.iterdir():
                    if path.suffix == ".msg" and path.stem.isascii() and path.stem.isdigit():
                        names.add(path.name)
            highwater = 0
            for name in sorted(names, key=lambda value: int(value[:-4])):
                sequence = int(name[:-4])
                highwater = max(highwater, sequence)
                raw = read_record(inbox, name)
                if raw is None:
                    continue
                try:
                    body, mode = decode_record(raw)
                except ValueError:
                    continue
                db.execute("INSERT INTO records VALUES (?, ?, ?, ?)",
                           (sequence, name, hashlib.sha256(body).hexdigest(), mode))
            db.execute("INSERT INTO metadata VALUES (?)", (highwater,))
    return db


def write(inbox, mode, idempotent, body):
    os.umask(0o077)
    mode = "fire-and-forget" if mode == "fire-and-forget" else ""
    with open_index(inbox) as db:
        digest = hashlib.sha256(body).hexdigest()
        if idempotent:
            for (name,) in db.execute(
                    "SELECT name FROM records WHERE digest=? AND mode=? ORDER BY sequence", (digest, mode)):
                raw = read_record(inbox, name)
                try:
                    candidate = decode_record(raw) if raw is not None else None
                except ValueError:
                    candidate = None
                if candidate == (body, mode):
                    return record_path(inbox, name)
        sequence = db.execute("SELECT highwater FROM metadata").fetchone()[0] + 1
        while record_path(inbox, f"{sequence:03}.msg").exists():
            sequence += 1
        name = f"{sequence:03}.msg"
        timestamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        raw = f"schema=fm-task-inbox.v1\nat={timestamp}\n".encode()
        synthetic = not body.endswith(b"\n")
        if synthetic:
            raw += b"body-terminator=1\n"
        if mode == "fire-and-forget":
            raw += b"delivery=fire-and-forget\n"
        raw += b"--\n" + body + (b"\n" if synthetic else b"")
        with db:
            db.execute("INSERT INTO records VALUES (?, ?, ?, ?)", (sequence, name, digest, mode))
            db.execute("UPDATE metadata SET highwater=?", (sequence,))
        fd, temporary = tempfile.mkstemp(prefix=".record-", dir=inbox)
        try:
            with os.fdopen(fd, "wb") as stream:
                stream.write(raw)
                stream.flush()
                os.fsync(stream.fileno())
            # link is atomic and refuses to replace an unexpected record.
            os.link(temporary, inbox / name)
        finally:
            os.unlink(temporary)
        return inbox / name


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "body":
        sys.stdout.buffer.write(decode_record(Path(sys.argv[2]).read_bytes())[0])
    elif len(sys.argv) == 5 and sys.argv[1] == "write":
        print(write(Path(sys.argv[2]), sys.argv[3], sys.argv[4] == "1", sys.stdin.buffer.read()), end="")
    else:
        raise ValueError("expected body RECORD or write INBOX MODE IDEMPOTENT")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, sqlite3.Error) as error:
        print(f"inbox record error: {error}", file=sys.stderr)
        sys.exit(1)
