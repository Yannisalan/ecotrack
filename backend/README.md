# EcoTrack backend

Flask + SQLAlchemy + PostgreSQL API for EcoTrack.

## Requirements

- Python **3.12.7** (see `../.python-version`)
- PostgreSQL 16+ (Neon or local) for anything beyond the test suite
- PostgreSQL client tools only for `scripts/backup_db.py`

## Setup

```bash
python -m venv venv
source venv/bin/activate          # Windows: venv\Scripts\activate
pip install -r requirements-dev.txt

# Configuration lives in the PROJECT ROOT .env (one level up), or in the
# process environment. Copy the example and edit it; never use production
# credentials for local development.
cp .env.example ../.env
```

`JWT_SECRET_KEY` is required and must be at least 32 characters. Generate one
per environment:

```bash
python -c "import secrets; print(secrets.token_hex(32))"
```

## Database

The app never creates or alters tables at runtime. Apply the schema with
Alembic:

```bash
export FLASK_APP=run.py
flask db upgrade        # fresh database
flask db current        # 0003_performance_indexes (head)
```

For an existing (pre-migration) database, stamp the baseline first:

```bash
flask db stamp 0001_baseline
flask db upgrade
```

See [`../docs/MIGRATIONS.md`](../docs/MIGRATIONS.md) for role separation,
rollback guidance and the production checklist.

## Run

```bash
python run.py                       # http://127.0.0.1:5000
# production-style:
gunicorn run:app --bind 0.0.0.0:$PORT --workers 1 --threads 4
```

Use `--workers 1` while `ENABLE_SCHEDULER=true`; otherwise every worker
starts its own scheduler.

## Tests

```bash
python -m pytest -q
```

Expected: **234 passed**. `tests/conftest.py` forces an in-memory SQLite
database, disables rate limiting and the scheduler, and captures email in an
in-process outbox, so the suite never touches a real database or mail provider.

## Smoke test

| Method | Path | Notes |
|---|---|---|
| GET | `/api/health` | Liveness |
| GET | `/api/ready` | Readiness (checks the database) |
| POST | `/api/auth/register` | `{"name","email","password","terms_accepted":true}` |
| POST | `/api/auth/login` | `{"email","password"}` |
| GET | `/api/auth/me` | `Authorization: Bearer <access_token>` |
| GET/POST | `/api/auth/consent` | Read or accept the current policy |
| PATCH | `/api/auth/timezone` | `{"timezone":"Europe/Paris"}` |
| DELETE | `/api/auth/account` | `{"password":"..."}` |

## Configuration

All variables are documented in [`.env.example`](.env.example) and the root
[README](../README.md). The important ones:

- `DATABASE_URL` — runtime role (non-owner, non-superuser, DML only).
- `MIGRATION_DATABASE_URL` — schema owner used only by `flask db`.
- `ENVIRONMENT=production` — enables strict startup checks.
- `DB_ROLE_ENFORCEMENT` — refuse to serve as the schema owner (on by default in
  production).
- SMTP variables — password-reset email. Without them, mail
  is suppressed and tokens are never returned by the API.
- `POLICY_VERSION` — bump together with a published Terms/Privacy change.
