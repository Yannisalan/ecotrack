# Deployment notes

EcoTrack runs as a Flask API (Render) plus a Flutter web client (Vercel), with
PostgreSQL on Neon.

- API: `https://ecotrack-6ps8.onrender.com`
- Frontend rewrites `/api/*` to the API origin so the refresh cookie stays
  first-party and CORS is not exercised in production.
- The Render service is configured in its dashboard. `render.yaml` documents the
  intended final settings and is applied only if a Blueprint is linked.

## Local development

- Backend: copy `backend/.env.example` to the project root as `.env`, run
  `flask db upgrade` once, then `python run.py` from `backend/`.
- Frontend: `flutter run -d chrome`.
- Use a development database and a development `JWT_SECRET_KEY`. Never point
  local development at production.

## Pre-deploy checklist

- [ ] `python -m pytest -q` passes (234 expected).
- [ ] `flutter analyze` is clean and `flutter test` passes (96 expected).
- [ ] `flask db check` reports only the known unused objects listed in
      [`docs/MIGRATIONS.md`](docs/MIGRATIONS.md#verifying-the-migration).
- [ ] A verified backup/restore point exists before applying migrations.
- [ ] `pip-audit -r requirements.txt` shows no unaddressed advisory.
- [ ] Secrets were rotated if they were ever committed, shared, or exposed.
- [ ] No `.env`, dump, token or key is staged in Git.

## Production configuration

Final values. Follow [Rollout order](#rollout-order) when changing a live service.
Only `DATABASE_URL` and `JWT_SECRET_KEY` are required for the app to start.

| Variable | Value / action |
|---|---|
| `PYTHON_VERSION` | `3.12.7` (keep in step with `.python-version` and CI) |
| `ENVIRONMENT` | `production`, only once `DATABASE_URL` uses the runtime role |
| `DATABASE_URL` | Runtime role: non-owner, non-superuser, DML only |
| `MIGRATION_DATABASE_URL` | **Leave unset on Render.** Schema-owner URL, set only in the shell that runs migrations |
| `DB_ROLE_ENFORCEMENT` | `true` |
| `JWT_SECRET_KEY` | Unique, ≥ 32 characters. Keep the current value: changing it signs everyone out. Rotate only on exposure |
| `JWT_COOKIE_SECURE` | `true` |
| `FLASK_DEBUG` | `0` |
| `CORS_ORIGINS` | Exact frontend origin, or empty for the same-origin rewrite |
| `PROXY_FIX_HOPS` | `1` on Render |
| `RATELIMIT_ENABLED` | `true`; set `RATELIMIT_STORAGE_URI` to a shared store if you ever run more than one worker |
| `MAX_CONTENT_LENGTH` | `1048576` |
| `MAIL_*`, `APP_BASE_URL` | SMTP credentials and the public frontend URL (for password-reset links) |
| `POLICY_VERSION` | Current published Terms/Privacy version |
| `RESET_TOKEN_IN_RESPONSE` | `false` — production delivery is email only |
| `WEB_CONCURRENCY` | `1`, unless the start command sets `--workers 1` |
| `ENABLE_SCHEDULER` / `REMINDER_SCHEDULER` | `true` only with `--workers 1` |
| `LOG_LEVEL` | `INFO` |

The app refuses to start when `JWT_SECRET_KEY` is missing/too short, and in
production it also refuses to start when the runtime role owns the database, is a
superuser, or can create roles or databases, or when `MIGRATION_DATABASE_URL` is
set to the same value as `DATABASE_URL`. An unset `MIGRATION_DATABASE_URL` is
fine.

### Database roles

Production uses two existing roles:

| Role | Rights | Used for |
|---|---|---|
| `neondb_owner` | Owns the database and schema | Migrations only, from a trusted machine |
| `ecotrack_runtime` | `SELECT`, `INSERT`, `UPDATE`, `DELETE`; no DDL | The web service, through the `-pooler` host |

To create the runtime role in a new environment, run this as the owner:

```sql
CREATE ROLE ecotrack_runtime LOGIN PASSWORD '<generated>'
  NOSUPERUSER NOCREATEDB NOCREATEROLE;
GRANT CONNECT ON DATABASE neondb TO ecotrack_runtime;
GRANT USAGE ON SCHEMA public TO ecotrack_runtime;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO ecotrack_runtime;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO ecotrack_runtime;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO ecotrack_runtime;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO ecotrack_runtime;
```

### Migrations

The build command, the start command and the application never run migrations.
Run them from a trusted machine. Every `flask` command also starts the
application, so both URLs are needed: `DATABASE_URL` with the runtime role and
`MIGRATION_DATABASE_URL` with the owner role on the **direct** host.

```bash
cd backend
export ENVIRONMENT=production FLASK_APP=run.py
export DATABASE_URL='postgresql://ecotrack_runtime:...@HOST-pooler/neondb?sslmode=require'
export MIGRATION_DATABASE_URL='postgresql://neondb_owner:...@HOST/neondb?sslmode=require'
export JWT_SECRET_KEY='placeholder-for-migration-commands-only'
flask db current
flask db upgrade
```

With `ENVIRONMENT=production`, migration commands stop if
`MIGRATION_DATABASE_URL` is missing or identical to `DATABASE_URL`. Starting the
application also deletes expired tokens; add `TESTING=1` to skip that. See
[`docs/MIGRATIONS.md`](docs/MIGRATIONS.md).

Production is already at `0003_performance_indexes`, so the next deployment
needs no migration.

### Rollout order

The backend at commit `7ecf6ea` and earlier alters the `users` table at startup
and therefore cannot start with `ecotrack_runtime`. Change one thing at a time:

1. **Code first.** Deploy the new commit with the current owner `DATABASE_URL`.
   Do not set `ENVIRONMENT=production` or `DB_ROLE_ENFORCEMENT=true` yet: the
   app would refuse the owner role. It logs a warning instead.
2. **Role second**, once the new code is stable. In one change, set
   `DATABASE_URL` to `ecotrack_runtime` on the `-pooler` host,
   `ENVIRONMENT=production` and `DB_ROLE_ENFORCEMENT=true`. The log must show
   `Database role check passed`.

### Rollback

Leave the database at `0003_performance_indexes`; the older backend runs on it.
Do not downgrade or restore a snapshot to undo a code problem.

1. Restore the owner `DATABASE_URL` and remove `ENVIRONMENT` and
   `DB_ROLE_ENFORCEMENT`.
2. Use Render's rollback if the older deploy is offered. On the free plan a build
   expires after 7 days unless it is live; otherwise deploy the older commit
   manually. A Render rollback turns auto-deploy off.
3. Roll the Vercel deployment back too: the older web client has no consent
   screen, and the newer one offers features the older API lacks.
4. Revert the merge on `main` before turning auto-deploy on again.

## Transactional email

Password reset uses SMTP. Configure `MAIL_SERVER`,
`MAIL_PORT`, `MAIL_USERNAME`, `MAIL_PASSWORD`, `MAIL_USE_TLS`/`MAIL_USE_SSL`,
`MAIL_FROM`, and `APP_BASE_URL` (the public frontend URL, used to build the
`/reset-password?token=...` links).

Render's free plan blocks outbound ports 25, 465 and 587, so use a provider that
accepts STARTTLS on port 2525 or a paid plan.

Without SMTP, mail is suppressed and tokens are never returned by the API, so
password reset is unavailable (the rest of the app still works).
`MAIL_SUPPRESS_SEND=true` is for CI only.

## Frontend deployment (Vercel)

`frontend/vercel.json` already:

- rewrites `/api/:path*` to the Render API origin,
- rewrites other paths to `index.html`,
- sends an enforcing CSP, HSTS, `X-Content-Type-Options`, `X-Frame-Options`,
  `Referrer-Policy` and `Permissions-Policy`.

`frontend/vercel-build.sh` must keep `--no-web-resources-cdn`. Without it Flutter
loads CanvasKit from `www.gstatic.com`, the CSP blocks it and the page is blank.
Check that the Vercel project runs this script as its build command.

If the API origin changes, update the rewrite **and** the `connect-src` entry in
the CSP.

The refresh cookie is first-party only when the browser sees the API on the
same origin as the page. Keep the rewrite. A cross-origin web deployment has
no first-party cookie, so that mode keeps the refresh token in memory only and
the user signs in again after a reload; it never writes the token to
`localStorage`.

## Consent rollout

1. `0002_hardening` adds `consents` and `users.timezone` (already applied to
   production).
2. Deploy the frontend no later than the backend. Until a user accepts the current
   `POLICY_VERSION`, product endpoints return
   `403 {"code": "consent_required"}` and the UI shows the consent screen.
   Authentication endpoints stay reachable.
3. Consent rows are never fabricated for existing accounts.
4. Bump `POLICY_VERSION` only together with a published Terms/Privacy change —
   it forces every user to re-consent.

See [`EcoTrack_Terms_and_Privacy.md`](EcoTrack_Terms_and_Privacy.md).

## Background jobs

`create_app()` runs once per gunicorn worker, so the in-process scheduler must
run on a single worker:

```bash
cd backend && gunicorn "app:create_app()" --bind 0.0.0.0:$PORT --workers 1 --threads 4
```

`render.yaml` uses that command and sets `ENABLE_SCHEDULER=true`. The live
dashboard command has no `--workers` or `--threads`, so each worker handles one
request at a time. The scheduler is off unless the variable is set. If you scale
to multiple workers, set both scheduler variables to `false` and move the jobs
to an external cron. Notifications are also generated on register/login and
after activity or goal changes, so reminders still work without the scheduler.

## Authentication and persistent login

Access tokens last 15 minutes; refresh tokens last 30 days and **rotate on
every use** (the old one is blocklisted). Logout revokes both tokens. Password
reset/change bumps the user's token version and invalidates every session.

| Client | Refresh token storage | Transport |
|---|---|---|
| Native (Android/iOS/desktop) | OS keychain/keystore | `refresh_token` in the JSON body |
| Web — same-origin | HttpOnly cookie | browser cookie |
| Web — cross-origin | Memory only (sign in again after reload) | `refresh_token` in the JSON body |

**Same-origin is the secure mode.** Release web builds call the API on the
page's own origin automatically; no `API_BASE_URL` is needed. No web build
writes a token to `localStorage`/`shared_preferences`.

## Health checks

- `GET /api/health` — liveness; returns `200` while the process is up.
- `GET /api/ready` — readiness; checks the database and returns `503` if it is
  unreachable. Use it as Render's health check path.

## Backup and recovery

See [`docs/BACKUP_RECOVERY.md`](docs/BACKUP_RECOVERY.md). Summary:

- Neon continuous backup / point-in-time recovery is the primary layer.
- `scripts/backup_db.py` creates and verifies a logical `pg_dump` and can run a
  restore drill into a disposable database.
- Restore drills never target production and must be recorded with their
  result.

## Troubleshooting

- **`flask db upgrade` logs a token-prune error on a brand-new database:** the
  startup job runs before `0001_baseline` creates `token_blocklist`. Harmless;
  it disappears after the upgrade.
- **App refuses to start with "database role owns the database":** the runtime
  role is the owner. Point `DATABASE_URL` at the least-privilege role.
- **App refuses to start with "MIGRATION_DATABASE_URL and DATABASE_URL are
  identical":** remove `MIGRATION_DATABASE_URL` from the web service.
- **`flask db` stops with "MIGRATION_DATABASE_URL is not set":** production
  migrations never fall back to `DATABASE_URL`. Set the owner URL in that shell.
- **The site is a blank page and the console shows CSP errors for
  `www.gstatic.com`:** the build lost `--no-web-resources-cdn`.
- **Password-reset email never arrives:** SMTP is unset or failing; check the
  Render logs for "Transactional email delivery failed" (no addresses or tokens
  are logged) and verify `APP_BASE_URL`.
- **CORS failures locally:** set
  `CORS_ORIGINS=http://localhost:*,http://127.0.0.1:*`; it is converted to a
  localhost-only regex, never a public wildcard.
