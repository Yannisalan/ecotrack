# EcoTrack

EcoTrack is a sustainability-tracking app (SDG 6/7/12/13) built as a BCA
project. Users log transport, electricity, water and waste activities and see
their CO2 footprint, an Eco Score, goals and personalised recommendations.

## Architecture

- **Backend:** Flask API with Flask-SQLAlchemy, Flask-JWT-Extended, Flask-Cors,
  Flask-Limiter and Flask-Migrate; PostgreSQL (Neon) via psycopg 3.
- **Frontend:** Flutter app (Provider) targeting web/Chrome first; the
  Android/iOS projects are included.
- **Data:** users, activities (owner-scoped), goals, eco scores, points,
  streaks, achievements, challenges, notifications, consent records and
  auth tokens. Emission factors and goal progress are computed server-side.
- **State:** Provider, with `ApiService` as the single HTTP client.

```text
[Flutter web/mobile] --(HTTPS JSON, Bearer JWT)--> [Flask API] --SQL--> [PostgreSQL (Neon)]
```

## Tech stack

- Python **3.12.7** (pinned in `.python-version`, CI and `render.yaml`)
- Flask 3.1.3, SQLAlchemy 2.1.6, Flask-SQLAlchemy 3.1.1,
  Flask-JWT-Extended 4.6.0, Flask-Cors 6.0.5, Flask-Limiter 4.1.1,
  Flask-Migrate 4.1.0, Alembic 1.18.5, psycopg 3.3.4, gunicorn 23.0.0
- Flutter 3.44.8 / Dart, `provider`, `http`, `shared_preferences`
- pytest 9.1.1, pip-audit 2.10.1

Runtime pins live in `backend/requirements.txt`; test/tooling pins live in
`backend/requirements-dev.txt`.

## Local setup (Windows PowerShell)

### Backend

```powershell
cd backend
py -3.12 -m venv ..\venv          # first time only
..\venv\Scripts\Activate.ps1
pip install -r requirements-dev.txt

# Create the schema with migrations. Never rely on create_all().
$env:FLASK_APP = "run.py"
flask db upgrade

python run.py                     # http://127.0.0.1:5000
```

Copy `backend/.env.example` to the **project root** as `.env` and fill in a
development `DATABASE_URL` and a **development-only** `JWT_SECRET_KEY`. Do not
use production credentials locally.

### Frontend

```powershell
cd frontend
flutter pub get
flutter run -d chrome
```

### Tests

```powershell
cd backend
python -m pytest -q                # 234 passed (in-memory SQLite)

cd ..\frontend
flutter analyze                    # No issues found!
flutter test                       # 96 passed
```

## Environment variables

Copy `backend/.env.example` to the project root as `.env`. `JWT_SECRET_KEY` is
required, must be at least 32 characters, and must differ per environment; the
app refuses to start otherwise.

| Variable | Purpose |
|---|---|
| `DATABASE_URL` | Runtime PostgreSQL URL. The role must be non-owner, non-superuser, DML only. |
| `MIGRATION_DATABASE_URL` | Schema-owner role used only by `flask db`. Defaults to `DATABASE_URL` locally. |
| `ENVIRONMENT` | `production` enables strict startup checks; anything else is development. |
| `DB_ROLE_ENFORCEMENT` | Refuse to serve as a DB owner/superuser. Defaults on in production, off elsewhere. |
| `JWT_SECRET_KEY` | **Required** signing secret (≥ 32 chars, unique per environment). |
| `JWT_COOKIE_SECURE` | `true` in production so the refresh cookie is HTTPS-only. |
| `CORS_ORIGINS` | Comma-separated exact browser origins. No public wildcards. `http://localhost:*` becomes a localhost-only regex for local Flutter web. |
| `CORS_ORIGIN_REGEX` | Optional explicit regex for development origins. |
| `FLASK_DEBUG` | `0` in production. |
| `PORT` | Port for gunicorn (Render sets it). |
| `RATELIMIT_ENABLED` / `RATELIMIT_DEFAULT` / `RATELIMIT_STORAGE_URI` | Rate limiting and its backing store (`memory://` is per process). |
| `PROXY_FIX_HOPS` | Trusted reverse proxies (`1` on Render, `0` when direct). |
| `MAX_CONTENT_LENGTH` | Maximum request body size (default 1 MB; oversize → 413). |
| `MAIL_SERVER`, `MAIL_PORT`, `MAIL_USERNAME`, `MAIL_PASSWORD`, `MAIL_USE_TLS`, `MAIL_USE_SSL`, `MAIL_FROM`, `MAIL_TIMEOUT` | SMTP delivery for password-reset email. |
| `MAIL_SUPPRESS_SEND` | Suppress delivery (tests/CI); messages go to the in-process outbox. |
| `APP_BASE_URL` | Public frontend URL used to build password-reset links. |
| `POLICY_VERSION` | Consent policy version. Bumping it forces every user to re-accept. |
| `LOG_LEVEL` | Request log level; bodies, query strings and PII are never logged. |
| `RESET_TOKEN_IN_RESPONSE` | Echo reset tokens in the API. Default `false`; demo only. |
| `ENABLE_SCHEDULER` / `REMINDER_SCHEDULER` | In-process APScheduler jobs. Enable only with a single gunicorn worker. |
| `API_BASE_URL` | Frontend build-time backend URL (`--dart-define=API_BASE_URL=...`). |

## Database and migrations

The application never creates or alters tables at runtime; schema changes go
through Alembic (`backend/migrations`). See
[docs/MIGRATIONS.md](docs/MIGRATIONS.md) for the fresh-install and
existing-database procedures, and
[docs/BACKUP_RECOVERY.md](docs/BACKUP_RECOVERY.md) for backup, restore drills
and RPO/RTO.

```powershell
cd backend
flask db upgrade        # fresh database
flask db current        # 0003_performance_indexes (head)
flask db check          # No new upgrade operations detected.
```

## Auth, privacy and security

- **Tokens:** 15-minute access tokens; 30-day refresh tokens rotated on use.
  Logout revokes both the access and refresh `jti`. Password reset/change bumps
  `users.token_version` and invalidates every outstanding token. Deleted users
  receive `401`, never a stale profile.
- **Web transport:** the refresh token is an HttpOnly, `SameSite=Lax`, Secure
  cookie when the app is served same-origin behind the Vercel rewrite; native
  clients keep it in the OS keychain. Access tokens are accepted only from the
  `Authorization` header.
- **Consent:** versioned, affirmative consent is stored in `consents`
  (`user_id`, `policy_version`, `accepted_at`, hashed IP, user agent). Consent
  is never fabricated or backfilled. Product endpoints return
  `403 {"code": "consent_required"}` until the current policy is accepted.
  Authentication endpoints stay available.
- **Password-reset email:** hashed, single-use, expiring tokens are emailed via
  SMTP. Mail failures never turn a reset request into an error and never leak
  whether an account exists.
- **Account deletion:** `DELETE /api/auth/account` requires the current
  password, so a stolen session alone cannot destroy the account.
- **Timezones:** recent timestamps are stored in UTC. `users.timezone` stores
  an IANA name and activity dates are the user's local calendar day. `NULL`
  means "use the server's local time" for legacy accounts, which can be
  corrected from the profile screen.
- **Rate limits:** register 10/min, login 20/min, forgot-password 5/min,
  reset/change-password 10/min, consent 10/min, plus a default limit on every
  other route (per user when authenticated, else per IP).
- **Passwords:** at least 8 characters, 4+ distinct characters, and not on a
  common-password denylist.
- **CORS:** exact origins only. A bare `*` is rejected. The recommended
  deployment is same-origin through the Vercel rewrite.
- **Headers:** `X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy`,
  request IDs, a body-size cap, and a strict CSP/HSTS set at the edge
  (`frontend/vercel.json`).
- **Logging:** request logs contain method, route, status, duration and request
  ID — never bodies, query strings, tokens, cookies or personal data.
- **Database roles:** production runs application traffic as a least-privilege
  role and migrations as a separate owner role. The app refuses to start in
  production if the two are the same.

> **Rotate leaked secrets.** If a real `JWT_SECRET_KEY` or database password was
> ever committed or shared, generate a new secret and change the Neon password.
> Deleting the file does not invalidate leaked values.

## API overview

| Method | Path | Purpose |
|---|---|---|
| GET | `/api/health` | Liveness (process is up). |
| GET | `/api/ready` | Readiness (database reachable). |
| POST | `/api/auth/register` | Create an account and record consent. |
| POST | `/api/auth/login` | Sign in; returns user, access token and consent state. |
| POST | `/api/auth/refresh` | Rotate the refresh token. |
| POST | `/api/auth/logout` | Revoke the access and refresh tokens. |
| GET | `/api/auth/me` | Current profile and consent state. |
| GET/POST | `/api/auth/consent` | Read or record consent for the current policy. |
| PATCH | `/api/auth/timezone` | Set the IANA timezone used for local dates. |
| DELETE | `/api/auth/account` | Delete the account; requires the current password. |
| POST | `/api/auth/forgot-password` | Start a password reset by email. |
| POST | `/api/auth/reset-password` | Set a new password with a reset token. |
| POST | `/api/auth/change-password` | Change the password while signed in. |
| GET/POST | `/api/goals` | List or create goals (server derives progress/status). |
| PATCH/DELETE | `/api/goals/<id>` | Update allowed fields or delete a goal. |
| GET | `/api/insights?period=week\|month` | Unified insights. |
| GET | `/api/challenges`, `/api/challenges/history`, `/api/challenges/points` | Challenges and points. |
| GET/POST | `/api/notifications` | In-app inbox and reminder preferences. |

Goals are server-authoritative: clients choose a metric and target, and the
server derives `current_value`, `progress`, `direction` and `status` from
logged activities. Client-supplied `status`, `current_value`, `progress` or
completion flags are rejected with `400`.

## Background jobs

The in-process scheduler is **off by default** (`ENABLE_SCHEDULER=false`). When
enabled on a single worker it purges expired blocklist/reset rows
daily and, with `REMINDER_SCHEDULER=true`, materialises reminders hourly.
`render.yaml` pins `--workers 1`; if you scale out, disable the scheduler and
move the jobs to an external cron. Notifications are also generated on
register/login and after activity or goal changes, so the inbox still works
without the scheduler.

## Deployment

See [DEPLOY.md](DEPLOY.md). CI lives in `.github/workflows/ci.yml`: it applies
the migrations to a disposable PostgreSQL service, runs the backend suite,
then runs `flutter analyze` and `flutter test`.

## Tests

- Backend: `cd backend && python -m pytest -q` — **234 passed**. Tests force
  in-memory SQLite and never touch a real database. Email is captured in an
  in-process outbox, so no provider credentials are needed.
- Frontend: `cd frontend && flutter analyze` (clean) and `flutter test` — **76
  passed**.
- Supply chain: `cd backend && pip-audit -r requirements.txt`; the pinned set
  has no known advisories at the time of writing.
