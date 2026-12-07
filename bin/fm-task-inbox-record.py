#!/usr/bin/env python3
"""Byte-exact inbox records and their private SQLite index.

Internal interface, called under fm-task-inbox-lib.sh's sequence lock:
  write INBOX MODE IDEMPOTENT   (logical body on stdin; prints record path)
  body RECORD                  (prints the exact logical body)

The first write imports existing records once. Subsequent writes use indexed
SHA-256 lookups and a sequence high-water mark, never an archive scan. A hash
match is only a candidate: the record's actual body and delivery mode must match.
All writers must use this interface after migration. An older writer occupying
the next slot causes a refusal, never an overwrite or a guessed index repair.

A committed pending row precedes record publication. Recovery publishes that
same row before accepting another write, so a killed sender cannot lose an
instruction or cause an exact retry to execute twice. A publication that fails
while this process is alive is rolled back instead, so exit 1 stays a final
report of non-delivery; exit 75 is reserved for a pending row that is still
committed when this process gives up, which a later writer publishes.
Acknowledgements remain ordinary moves to handled/ and do not require index
updates. SQLite's rollback journal handles interruption during index
transactions; the sequence lock's existing dead-owner recovery serializes both
migration and publication. Python 3 with its standard-library sqlite3 module is
required; no server runs.
"""

import datetime
import hashlib
import os
from pathlib import Path
import sqlite3
import sys
import tempfile


class UnpublishedRecord(Exception):
    """A pending row stayed committed, so its publication is unconfirmed."""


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
    # handled/ again after the root. A record in neither place is simply gone.
    for path in (record_path(inbox, name), inbox / "handled" / name):
        try:
            return path.read_bytes()
        except FileNotFoundError:
            continue
    return None


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def open_index(inbox):
    database = inbox / ".index-v1.sqlite3"
    db = sqlite3.connect(database)
    db.execute("PRAGMA synchronous=FULL")
    with db:
        db.execute("CREATE TABLE IF NOT EXISTS metadata (highwater INTEGER NOT NULL)")
        db.execute("""CREATE TABLE IF NOT EXISTS records (
            sequence INTEGER PRIMARY KEY, name TEXT NOT NULL,
            digest TEXT, mode TEXT, pending BLOB)""")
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
                # Preserve the old sequence reservation for a malformed or
                # vanished record, which was never an eligible dedup candidate.
                digest, mode = None, None
                raw = read_record(inbox, name)
                if raw is not None:
                    try:
                        body, mode = decode_record(raw)
                        digest = hashlib.sha256(body).hexdigest()
                    except ValueError:
                        digest, mode = None, None
                db.execute("INSERT INTO records VALUES (?, ?, ?, ?, NULL)",
                           (sequence, name, digest, mode))
            db.execute("INSERT INTO metadata VALUES (?)", (highwater,))
    return db


# At most one row is ever pending: the single insert below publishes before it
# accepts another write, and the sequence lock serializes all writers.
def publish_pending(db, inbox):
    row = db.execute(
        "SELECT sequence, name, pending FROM records WHERE pending IS NOT NULL").fetchone()
    if row is None:
        return
    sequence, name, raw = row
    existing = read_record(inbox, name)
    if existing is None:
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
    elif existing != raw:
        raise ValueError("inbox publication slot already contains a different record")
    sync_directory(inbox)
    sync_directory(inbox / "handled")
    with db:
        db.execute("UPDATE records SET pending=NULL WHERE sequence=?", (sequence,))


def write(inbox, mode, idempotent, body):
    os.umask(0o077)
    mode = "fire-and-forget" if mode == "fire-and-forget" else ""
    with open_index(inbox) as db:
        try:
            publish_pending(db, inbox)
        except (OSError, ValueError, sqlite3.Error) as error:
            raise UnpublishedRecord(error) from error
        digest = hashlib.sha256(body).hexdigest()
        if idempotent:
            for (name,) in db.execute(
                    "SELECT name FROM records WHERE digest=? AND mode=? ORDER BY sequence", (digest, mode)):
                raw = read_record(inbox, name)
                if raw is not None and decode_record(raw) == (body, mode):
                    return record_path(inbox, name)
        sequence = db.execute("SELECT highwater FROM metadata").fetchone()[0] + 1
        name = f"{sequence:03}.msg"
        if record_path(inbox, name).exists():
            raise ValueError("inbox index is out of sync: next sequence is occupied; refusing to overwrite")
        timestamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        raw = f"schema=fm-task-inbox.v1\nat={timestamp}\n".encode()
        synthetic = not body.endswith(b"\n")
        if synthetic:
            raw += b"body-terminator=1\n"
        if mode == "fire-and-forget":
            raw += b"delivery=fire-and-forget\n"
        raw += b"--\n" + body + (b"\n" if synthetic else b"")
        with db:
            db.execute("INSERT INTO records VALUES (?, ?, ?, ?, ?)",
                       (sequence, name, digest, mode, raw))
            db.execute("UPDATE metadata SET highwater=?", (sequence,))
        try:
            publish_pending(db, inbox)
        except (OSError, ValueError, sqlite3.Error) as error:
            # Withdraw the instruction this process is about to report as
            # unwritten; the burnt sequence keeps any linked record out of the
            # next writer's slot.
            try:
                with db:
                    db.execute("DELETE FROM records WHERE sequence=?", (sequence,))
            except sqlite3.Error as rollback_error:
                raise UnpublishedRecord(error) from rollback_error
            raise
        return record_path(inbox, name)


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
    except UnpublishedRecord as error:
        print(f"inbox record error: publication is unconfirmed: {error}", file=sys.stderr)
        sys.exit(75)
    except (OSError, ValueError, sqlite3.Error) as error:
        print(f"inbox record error: {error}", file=sys.stderr)
        sys.exit(1)
