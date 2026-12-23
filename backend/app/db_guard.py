"""Startup checks that keep production from running with dangerous DB rights.

The application role must not own the schema and must not be a superuser: an
SQL-injection or dependency compromise should not be able to ``DROP TABLE``,
disable row security, or create roles. Schema changes use Alembic with a
separate ``MIGRATION_DATABASE_URL`` role.

Checks are skipped for SQLite (tests/local) and unless ``DB_ROLE_ENFORCEMENT``
is enabled. Production defaults it to true.
"""
from __future__ import annotations

import logging

from sqlalchemy import text

log = logging.getLogger(__name__)

_QUERY = text(
    """
    SELECT current_user AS role,
           pg_get_userbyid(d.datdba) AS owner,
           r.rolsuper AS is_superuser,
           r.rolcreatedb AS can_create_db,
           r.rolcreaterole AS can_create_role
      FROM pg_database d
      JOIN pg_roles r ON r.rolname = current_user
     WHERE d.datname = current_database()
    """
)


def _is_postgres(uri):
    return str(uri or "").startswith("postgresql")


def verify_runtime_db_role(app):
    """Raise if application traffic uses an owner/superuser Postgres role."""
    if app.config.get("TESTING"):
        return

    uri = app.config.get("SQLALCHEMY_DATABASE_URI")
    if not _is_postgres(uri):
        return

    enforce = bool(app.config.get("DB_ROLE_ENFORCEMENT"))
    migration_uri = app.config.get("MIGRATION_DATABASE_URL")
    if (
        app.config.get("IS_PRODUCTION")
        and migration_uri
        and str(migration_uri) == str(uri)
    ):
        raise RuntimeError(
            "MIGRATION_DATABASE_URL and DATABASE_URL are identical. Production "
            "must use a separate migrator role so the runtime role cannot run "
            "DDL. See DEPLOY.md (database roles)."
        )

    try:
        from .extensions import db

        with db.engine.connect() as conn:
            row = conn.execute(_QUERY).mappings().first()
    except Exception as exc:
        if enforce:
            raise RuntimeError(
                "Could not verify the database role; refusing to start while "
                "DB_ROLE_ENFORCEMENT is enabled."
            ) from exc
        log.warning("Database role check skipped: %s", type(exc).__name__)
        return

    if row is None:
        if enforce:
            raise RuntimeError("Could not read the current database role.")
        return

    problems = []
    if row["owner"] == row["role"]:
        problems.append("owns the database")
    if row["is_superuser"]:
        problems.append("is a superuser")
    if row["can_create_role"]:
        problems.append("can create roles")
    if row["can_create_db"]:
        problems.append("can create databases")

    if problems:
        message = (
            f"Application database role {row['role']!r} "
            + ", ".join(problems)
            + ". Use a least-privilege runtime role and a separate migrator "
            "role. Set DB_ROLE_ENFORCEMENT=false only for a documented "
            "exception."
        )
        if enforce:
            raise RuntimeError(message)
        log.warning(message)
    else:
        log.info("Database role check passed for %r.", row["role"])
