# Backup and recovery

EcoTrack's production data lives in a managed Neon PostgreSQL database. Neon
provides continuous storage and point-in-time recovery; this document adds a
second, independent layer (logical dumps) and a repeatable restore drill.

Nothing in this document may be run against production without explicit
authorization. The restore drill always targets a **disposable** database.

## Recovery objectives

| Objective | Target | Mechanism |
|---|---|---|
| RPO (max data loss) | ≤ 1 hour | Neon continuous backup / PITR; add a scheduled logical dump for a second copy |
| RTO (time to restore) | ≤ 4 hours | Neon branch/restore + `flask db upgrade` + smoke test |
| Backup verification | Monthly | `scripts/backup_db.py verify` + restore drill into a disposable database |

The actual RPO depends on the history window of the Neon plan. Confirm the
retention window in the Neon console and record it here for the deployment.
A logical dump on a schedule is the fallback if PITR is unavailable.

## What must be backed up

* All PostgreSQL data: users, activities, goals, eco scores, points, streaks,
  achievements, challenges, notifications, consent records,
  password reset tokens, token blocklist.
* Configuration, stored **outside** the repository: Render environment
  variables (`JWT_SECRET_KEY`, database URLs, SMTP credentials), Vercel
  settings, and the Neon project/branch identifiers. Losing these makes a data
  restore useless even when the rows are intact.
* The repository itself is in Git. Migrations (`backend/migrations`) and the
  current commit are part of the recovery point.

Never store database dumps, `.env` files, tokens, or credentials in the
repository. `backups/` is local and must not be committed.

## Layer 1 — Neon point-in-time recovery

1. In the Neon console, open the production project and confirm the branch
   (`production`) and its history window.
2. To recover, create a **new branch** from the production branch at the
   chosen timestamp. Do not overwrite production in place.
3. Point a disposable application instance at the new branch, run
   `flask db upgrade` (the branch already contains the schema and the
   `alembic_version` row), then smoke-test.
4. Only after validation, switch `DATABASE_URL` / `MIGRATION_DATABASE_URL` to
   the recovered branch and redeploy.

Neon also supports restoring a branch to an earlier point. That is destructive
to the branch; create a safety branch first.

## Layer 2 — Logical dump and restore drill

`scripts/backup_db.py` creates a custom-format `pg_dump`, proves it is
readable, and can restore it into a disposable database. It never prints the
connection URL.

Requirements: PostgreSQL client tools (`pg_dump`, `pg_restore`, `psql`) on the
machine running the script — they are separate from the Python `psycopg`
driver.

```bash
# 1. Dump. Reads BACKUP_DATABASE_URL, falling back to DATABASE_URL.
BACKUP_DATABASE_URL='postgresql://...' \
  python scripts/backup_db.py dump --out-dir backups

# 2. Prove the dump is readable (pg_restore --list).
python scripts/backup_db.py verify backups/ecotrack-<db>-<timestamp>.dump

# 3. Restore drill into a DISPOSABLE database and sanity-check row counts.
RESTORE_DATABASE_URL='postgresql://...' \
  python scripts/backup_db.py restore backups/ecotrack-<db>-<timestamp>.dump \
  --verify-restore
```

Safety behaviour of the script:

* Refuses to restore into the same host/database it dumped from unless
  `--force-restore-same-url` is passed (never use that against production).
* Refuses SQLite URLs; this tool is PostgreSQL-only.
* Deletes an empty or failed dump instead of keeping a useless file.
* Uses `--no-owner --no-privileges`, so the dump can be restored by a different
  role.
* Never echoes a URL, password, or token.

`--verify-restore` checks `users`, `activities`, and `consents` row counts. A
successful restore with zero rows in `consents` is still valid for a database
where no user has accepted the current policy — read the counts, do not assume.

### Drill checklist (run monthly, record the date and result)

- [ ] Dump taken from the intended source and labelled with a UTC timestamp.
- [ ] `verify` reports a non-zero object count.
- [ ] Restore into an isolated disposable database succeeds.
- [ ] `flask db current` on the restored database reports `0003_performance_indexes (head)`.
- [ ] Application smoke test against the restored copy: register, log in, log
      an activity, read goals, accept consent.
- [ ] Row counts compared with the source (same order of magnitude, expected
      differences for rows written after the dump).
- [ ] Dump and disposable database deleted afterwards.

## Restore procedure (production incident)

1. **Freeze writes if possible.** Put the API in maintenance (scale down or
   point it at no database) so the recovered copy does not immediately diverge.
2. Choose the recovery point and create a Neon branch from it.
3. Restore the logical dump only if PITR is unavailable or you need the extra
   copy.
4. Run `flask db upgrade` with `MIGRATION_DATABASE_URL` to confirm the schema
   head; the application never creates tables itself.
5. Point the service at the recovered database, restart, then check
   `GET /api/ready` (database readiness) and `GET /api/health` (liveness).
6. Smoke-test: login, activity create/read, goals, consent state, email flows
   with mail suppressed.
7. Rotate the database password and `JWT_SECRET_KEY` if the incident involved
   credential exposure. A restored database does not undo a leaked secret.
8. Communicate the RPO (what may have been lost) to users if data was lost.

## What is not covered

* No automated off-site copy is configured yet. The logical dump must be run
  and stored somewhere durable (outside the repository) by an operator or a
  scheduled job.
* SMTP credentials and Render configuration are not backed up by the database.
* Neon backup and restore have been verified only through provider console
  access, which is not available to this development environment; the
  documented procedure is the runbook, not a completed production drill.
