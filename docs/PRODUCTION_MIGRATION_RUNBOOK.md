# Production migration runbook: 0002 and 0003

Status: **applied to production on 2026-12-24** with the owner's approval.
Production is at `0003_performance_indexes`; do not repeat steps 1 to 5. The
recovery section still applies.

No application deployment or Render change is part of this procedure. The
backend at commit `7ecf6ea` was tested against the migrated schema.

## Rules

* Use the **direct** Neon host. A host containing `-pooler` is refused below.
* Use the owner role in this shell only. Close the shell when finished.
* Keep `TESTING=1`. Every `flask` command starts the application, and a normal
  start deletes expired tokens. `TESTING=1` skips that write. It also skips the
  production guard that refuses the owner role.
* Run one command at a time. Stop at the first error or unexpected value.

## Before starting

1. Confirm in Render which commit is live and that its `DATABASE_URL` uses the
   owner role. Commits up to `7ecf6ea` cannot start with the restricted role.
2. Confirm the Neon snapshot exists and that production has not changed since
   it was taken. If it has changed, take a new snapshot first.
3. Choose a quiet period. Do not deploy or restart the backend during the run.

## Step 1: connect and check the target (read-only)

Run in Git Bash. Set `EXPECTED_ENDPOINT` to the production endpoint ID shown
in the Neon console (`ep-...`, without `-pooler`).

```bash
cd backend
export MIGRATION_DATABASE_URL="$(sed -n 's/^DATABASE_URL=//p' ../.env | tr -d "\r\"'" | sed 's/-pooler//')"
export DATABASE_URL="$MIGRATION_DATABASE_URL"
export TESTING=1 FLASK_APP=run.py JWT_SECRET_KEY=placeholder-for-migration-commands-only
python - <<'P'
import os, psycopg
from config import Config
url = Config.MIGRATION_DATABASE_URL.replace("+psycopg", "")
with psycopg.connect(url) as c:
    c.read_only = True
    q = lambda s: c.execute(s).fetchone()[0]
    assert c.info.host.startswith(os.environ["EXPECTED_ENDPOINT"] + "."), "wrong host or pooled endpoint"
    assert q("select pg_get_userbyid(datdba) = current_user from pg_database where datname = current_database()"), "not the owner role"
    has = q("select to_regclass('public.alembic_version') is not null")
    print("target ok; branch", q("select current_setting('neon.branch_id')"))
    print("revision", q("select version_num from alembic_version") if has else "none")
    print("other sessions", q("select count(*) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid()"))
P
```

Continue only if the branch is production and the revision is `none`.

## Step 2: record the baseline

```bash
flask db stamp 0001_baseline
flask db current
```

Expected: `0001_baseline`. This creates only the `alembic_version` table.

## Step 3: apply 0002

```bash
PGOPTIONS="-c lock_timeout=5s" flask db upgrade 0002_hardening
flask db current
```

Expected: `0002_hardening`. The revision runs in one transaction, so a failure
leaves the schema at 0001. The lock timeout makes it fail instead of blocking
users behind a busy table; retry it later.

## Step 4: apply 0003

```bash
flask db upgrade 0003_performance_indexes
flask db current
```

Expected: `0003_performance_indexes (head)`. Indexes are built concurrently, so
reads and writes continue.

## Step 5: verify and close

```bash
python - <<'P'
import psycopg
from config import Config
with psycopg.connect(Config.MIGRATION_DATABASE_URL.replace("+psycopg", "")) as c:
    c.read_only = True
    print("invalid indexes", c.execute("select count(*) from pg_index where not indisvalid").fetchone()[0])
    print("users", c.execute("select count(*) from users").fetchone()[0])
P
unset DATABASE_URL MIGRATION_DATABASE_URL
```

Expected: 0 invalid indexes and the same number of users as before.

`flask db check` reports two removed columns, `user_challenges.completed` and
`user_challenges.completed_at`. This is known, harmless drift. Any other
difference is a problem.

## Recovery

Choose the first case that applies.

| Situation | Action |
|---|---|
| 0002 failed | Nothing to undo. Confirm the revision is still `0001_baseline`, fix the cause, retry. |
| 0003 failed or was interrupted | See below. The application keeps working meanwhile. |
| Migrated, but the application misbehaves | Leave the schema in place; the previous backend runs on it. Roll back application code only. |
| The schema itself must be undone, and the new backend has never been live | `flask db downgrade 0001_baseline`. Rehearsed: it restores the original schema with no loss of existing data. |
| Same, after the new backend has been live | Do not downgrade: it deletes consent records and timezones. Fix forward or restore. |
| Data is damaged | Restore from the snapshot, or from point-in-time history within its 6-hour window. |

### Interrupted 0003

An interrupted concurrent build leaves an invalid index, and a retry then fails
because the name exists. List invalid indexes:

```sql
SELECT indexrelid::regclass FROM pg_index WHERE NOT indisvalid;
```

If the list contains only `ix_points_ledger_user_created` or
`ix_notifications_user_inbox`, drop it with `DROP INDEX CONCURRENTLY <name>;`.
If a **valid** index with one of those names exists while the revision is still
`0002_hardening`, drop that one too. Then repeat step 4.

### Restoring the snapshot

1. Stop the backend from writing (suspend the Render service).
2. In Neon, restore the snapshot to a **new branch** and check the data there.
   This part was rehearsed and matched production exactly.
3. Either finalize the restore over production, or point the backend at the new
   branch. **This last part was not rehearsed.**
4. Start the backend and check sign-in and recent activities.

Everything written after the snapshot is lost, so use this only for damaged
data.
