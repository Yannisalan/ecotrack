"""Production startup and migration-credential rules."""
import os
import sqlite3
import subprocess
import sys
from pathlib import Path

import pytest
from flask import Flask

import config
from app import db_guard

BACKEND = Path(config.__file__).resolve().parent
RUNTIME = "postgresql://runtime:x@db.invalid/app"
OWNER = "postgresql://owner:x@db.invalid/app"


def _urls(monkeypatch, environment, migration=None):
    monkeypatch.setenv("ENVIRONMENT", environment)
    monkeypatch.setenv("DATABASE_URL", RUNTIME)
    monkeypatch.setenv("MIGRATION_DATABASE_URL", migration or "")
    return config._migration_database_uri()


def test_production_has_no_migration_url_fallback(monkeypatch):
    assert _urls(monkeypatch, "production") is None
    assert _urls(monkeypatch, " Prod ") is None
    assert "owner" in _urls(monkeypatch, "production", OWNER)


def test_development_still_falls_back_to_database_url(monkeypatch):
    assert "runtime" in _urls(monkeypatch, "development")


class _FakeEngine:
    """Answers the role query without a database."""

    def __init__(self, row):
        self.row = row

    def connect(self):
        return self

    __enter__ = connect

    def __exit__(self, *exc):
        return False

    def execute(self, _query):
        return self

    mappings = connect

    def first(self):
        return self.row


def _guard(monkeypatch, role, owner="owner", migration=None, **flags):
    from app.extensions import db

    row = {
        "role": role, "owner": owner, "is_superuser": False,
        "can_create_db": False, "can_create_role": False, **flags,
    }
    monkeypatch.setattr(type(db), "engine", _FakeEngine(row))
    app = Flask("guard")
    app.config.update(
        IS_PRODUCTION=True, DB_ROLE_ENFORCEMENT=True, TESTING=False,
        SQLALCHEMY_DATABASE_URI=RUNTIME, MIGRATION_DATABASE_URL=migration,
    )
    db_guard.verify_runtime_db_role(app)


def test_guard_accepts_runtime_role_without_migration_url(monkeypatch):
    _guard(monkeypatch, "runtime")


def test_guard_still_refuses_unsafe_setups(monkeypatch):
    with pytest.raises(RuntimeError, match="owns the database"):
        _guard(monkeypatch, "owner")
    with pytest.raises(RuntimeError, match="superuser"):
        _guard(monkeypatch, "runtime", is_superuser=True)
    with pytest.raises(RuntimeError, match="identical"):
        _guard(monkeypatch, "runtime", migration=RUNTIME)


def _run(args, tmp_path, migration="", testing="0"):
    env = {
        **os.environ,
        "ENVIRONMENT": "production",
        "DATABASE_URL": f"sqlite:///{(tmp_path / 'app.db').as_posix()}",
        "MIGRATION_DATABASE_URL": migration,
        "TESTING": testing,
        "FLASK_APP": "run.py",
        "ENABLE_SCHEDULER": "false",
    }
    return subprocess.run(
        [sys.executable, *args], cwd=BACKEND, env=env,
        capture_output=True, text=True, timeout=120,
    )


def _tables(path):
    if not path.exists():
        return set()
    with sqlite3.connect(path) as conn:
        return {r[0] for r in conn.execute("SELECT name FROM sqlite_master")}


def test_startup_never_migrates(tmp_path):
    result = _run(["-c", "from app import create_app; create_app()"], tmp_path)
    assert result.returncode == 0, result.stderr
    assert _tables(tmp_path / "app.db") == set()


@pytest.mark.parametrize("testing", ["0", "1"])
def test_production_migration_refuses_missing_url(tmp_path, testing):
    result = _run(["-m", "flask", "db", "upgrade"], tmp_path, testing=testing)
    assert result.returncode != 0
    assert "MIGRATION_DATABASE_URL is not set" in result.stderr
    assert _tables(tmp_path / "app.db") == set()


@pytest.mark.parametrize("testing", ["0", "1"])
def test_production_migration_refuses_identical_urls(tmp_path, testing):
    same = f"sqlite:///{(tmp_path / 'app.db').as_posix()}"
    result = _run(["-m", "flask", "db", "upgrade"], tmp_path, same, testing)
    assert result.returncode != 0
    assert "identical" in result.stderr
    assert _tables(tmp_path / "app.db") == set()


def test_production_migration_uses_only_the_migration_url(tmp_path):
    target = f"sqlite:///{(tmp_path / 'owner.db').as_posix()}"
    result = _run(["-m", "flask", "db", "upgrade"], tmp_path, target)
    assert result.returncode == 0, result.stderr
    assert "consents" in _tables(tmp_path / "owner.db")
    assert _tables(tmp_path / "app.db") == set()
