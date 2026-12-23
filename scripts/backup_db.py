"""Create and verify a logical PostgreSQL backup without touching production.

Safety properties
-----------------
* Reads the source URL from ``BACKUP_DATABASE_URL`` (preferred) or
  ``DATABASE_URL``. The URL is never printed.
* Refuses to restore into the same database it backed up from unless the
  caller passes ``--force-restore-same-url`` (not recommended).
* Verification with ``pg_restore --list`` proves the dump is readable; an
  optional ``--verify-restore`` writes it to a separate disposable database
  and runs a few row-count sanity checks.
* ``pg_dump``/``pg_restore`` must be installed (PostgreSQL client tools).

Usage
-----
    # Dump to a timestamped custom-format file
    python scripts/backup_db.py dump --out-dir backups

    # Prove the dump is readable
    python scripts/backup_db.py verify backups/ecotrack-20261101T120000Z.dump

    # Restore drill into a disposable database (never the source)
    RESTORE_DATABASE_URL=postgresql://... \
        python scripts/backup_db.py restore backups/ecotrack-....dump \
        --verify-restore

Environment
-----------
BACKUP_DATABASE_URL   Source database (falls back to DATABASE_URL).
RESTORE_DATABASE_URL  Disposable target for the restore drill.
PGPASSWORD            Used by libpq; not read or logged by this script.
"""
from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit


ROOT = Path(__file__).resolve().parent.parent


def _source_url() -> str:
    return (
        os.getenv("BACKUP_DATABASE_URL")
        or os.getenv("DATABASE_URL")
        or ""
    ).strip()


def _normalise(url: str) -> str:
    """Compare database identity without credentials or driver suffix."""
    if not url:
        return ""
    parts = urlsplit(url.replace("postgresql+psycopg://", "postgresql://", 1))
    # Drop the password, keep host/port/database (and user, which matters for
    # "same database" checks only as a hint).
    netloc = parts.hostname or ""
    if parts.port:
        netloc += f":{parts.port}"
    return urlunsplit((parts.scheme, netloc, parts.path.rstrip("/"), "", ""))


def _require_tool(name: str) -> str:
    path = shutil.which(name)
    if not path:
        sys.exit(
            f"{name} not found on PATH. Install the PostgreSQL client tools "
            "(they are separate from the Python driver)."
        )
    return path


def _run(cmd: list[str], *, capture: bool = False) -> subprocess.CompletedProcess:
    # Never echo the command: it can contain a connection URL.
    return subprocess.run(
        cmd,
        check=True,
        text=True,
        capture_output=capture,
    )


def _safe_label(url: str) -> str:
    db = urlsplit(url).path.lstrip("/") or "database"
    return re.sub(r"[^A-Za-z0-9_.-]", "_", db)


def cmd_dump(args) -> int:
    url = _source_url()
    if not url:
        sys.exit("Set BACKUP_DATABASE_URL (or DATABASE_URL) first.")
    if "sqlite" in url:
        sys.exit("This script backs up PostgreSQL only.")

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    target = out_dir / f"ecotrack-{_safe_label(url)}-{stamp}.dump"

    pg_dump = _require_tool("pg_dump")
    cmd = [
        pg_dump,
        "--format=custom",
        "--compress=9",
        "--no-owner",
        "--no-privileges",
        f"--file={target}",
        "--dbname",
        url,
    ]
    try:
        _run(cmd)
    except subprocess.CalledProcessError:
        target.unlink(missing_ok=True)
        sys.exit("pg_dump failed. Check connectivity and permissions (no URL shown).")

    size = target.stat().st_size
    if size == 0:
        target.unlink(missing_ok=True)
        sys.exit("pg_dump produced an empty file; refusing to keep it.")
    print(f"Backup written: {target} ({size} bytes)")
    return 0


def cmd_verify(args) -> int:
    dump = Path(args.dump)
    if not dump.is_file():
        sys.exit(f"Backup file not found: {dump}")
    pg_restore = _require_tool("pg_restore")
    try:
        result = _run(
            [pg_restore, "--list", str(dump)],
            capture=True,
        )
    except subprocess.CalledProcessError:
        sys.exit("pg_restore could not read the dump; the backup is corrupt.")

    objects = [
        line
        for line in result.stdout.splitlines()
        if line and not line.startswith(";")
    ]
    if not objects:
        sys.exit("Dump is readable but contains no objects.")
    print(f"Dump verified readable: {dump} ({len(objects)} objects)")
    return 0


def cmd_restore(args) -> int:
    dump = Path(args.dump)
    if not dump.is_file():
        sys.exit(f"Backup file not found: {dump}")

    source = _source_url()
    target = (os.getenv("RESTORE_DATABASE_URL") or "").strip()
    if not target:
        sys.exit("Set RESTORE_DATABASE_URL to a disposable database.")
    if "sqlite" in target:
        sys.exit("Restore target must be PostgreSQL.")
    if not args.force_restore_same_url and _normalise(target) == _normalise(source):
        sys.exit(
            "Refusing to restore into the source database. Point "
            "RESTORE_DATABASE_URL at a disposable database."
        )

    pg_restore = _require_tool("pg_restore")
    # --clean makes the drill repeatable on a disposable database. It is only
    # reached when the target differs from the source.
    cmd = [
        pg_restore,
        "--clean",
        "--if-exists",
        "--no-owner",
        "--no-privileges",
        "--exit-on-error",
        "--dbname",
        target,
        str(dump),
    ]
    try:
        _run(cmd)
    except subprocess.CalledProcessError:
        sys.exit("Restore failed. Inspect the disposable target (no URL shown).")

    print(f"Restore completed into the disposable target: {dump}")

    if args.verify_restore:
        psql = _require_tool("psql")
        checks = {
            "users": "select count(*) from users",
            "activities": "select count(*) from activities",
            "consents": "select count(*) from consents",
        }
        for label, sql in checks.items():
            result = _run(
                [psql, "--no-psqlrc", "--tuples-only", "--set", "ON_ERROR_STOP=1",
                 "--dbname", target, "--command", sql],
                capture=True,
            )
            print(f"  {label}: {result.stdout.strip() or '0'} rows")
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    dump = sub.add_parser("dump", help="create a custom-format backup")
    dump.add_argument("--out-dir", default=str(ROOT / "backups"))
    dump.set_defaults(func=cmd_dump)

    verify = sub.add_parser("verify", help="prove a dump is readable")
    verify.add_argument("dump")
    verify.set_defaults(func=cmd_verify)

    restore = sub.add_parser("restore", help="restore drill into a disposable DB")
    restore.add_argument("dump")
    restore.add_argument("--verify-restore", action="store_true")
    restore.add_argument(
        "--force-restore-same-url",
        action="store_true",
        help="ONLY for a disposable database that happens to share the URL",
    )
    restore.set_defaults(func=cmd_restore)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
