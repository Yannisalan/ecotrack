# Database migrations

EcoTrack uses [Alembic](https://alembic.sqlalchemy.org/) through
Flask-Migrate. The application **never** calls `db.create_all()` and never
issues runtime DDL: schema changes happen only through the migration command.

Two database URLs are involved, and production must keep them separate:

| Variable | Role | Used by |
|---|---|---|
| `DATABASE_URL` | Application role: DML only (`SELECT`/`INSERT`/`UPDATE`/`DELETE`), **not** a table owner, **not** a superuser, no `CREATEDB`/`CREATEROLE` | the running API |
| `MIGRATION_DATABASE_URL` | Schema owner / migrator: DDL rights | `flask db ...` only |

If `MIGRATION_DATABASE_URL` is unset it falls back to `DATABASE_URL` in
development only. With `ENVIRONMENT=production` there is no fallback: the app
starts without it, and `flask db` commands refuse to run until it is set to a
different URL. The app also refuses to start if the two URLs are set and
identical while `DB_ROLE_ENFORCEMENT=true` (the default in production), and it
also refuses to serve traffic as a database owner/superuser.

## Revision history

| Revision | Contents |
|---|---|
| `0001_baseline` | Schema that already existed before migrations were introduced: `users`, `activities`, `goals`, `eco_scores`, `eco_score_history`, `points_ledger`, `user_points`, `user_streaks`, `achievements`, `user_achievements`, `challenges`, `challenge_periods`, `user_challenges`, `notifications`, `notification_preferences`, `password_reset_tokens`, `token_blocklist`. |
| `0002_hardening` | `consents` and `email_verification_tokens`; `users.email_verified`, `users.email_verified_at`, `users.timezone`; composite indexes `ix_activities_user_category`, `ix_activities_user_date`, `ix_goals_user_status`. |
| `0003_performance_indexes` | Adds `ix_points_ledger_user_created` and the partial index `ix_notifications_user_inbox`; drops the redundant `ix_activities_user_id`, `ix_activities_date` and `ix_notifications_user_id`. Indexes only, built `CONCURRENTLY`; once `0002_hardening` is applied, the application works with or without it. |

Check the current head at any time:

```bash
cd backend
flask db current
flask db history
```

`flask db current` should print `0003_performance_indexes (head)`.

## Fresh database (new environment or CI)

The database and roles must exist first; migrations create the schema, not the
database.

```bash
cd backend
export DATABASE_URL='postgresql://...'
export MIGRATION_DATABASE_URL='postgresql://...'   # owner role
flask db upgrade
flask db current
```

`flask db upgrade` runs `0001_baseline`, `0002_hardening` and `0003_performance_indexes`.

> On a brand-new empty database the app logs a one-time
> `Startup token prune failed` message before `0001_baseline` has created
> `token_blocklist`. It is harmless: the migration still succeeds. After the
> upgrade the message disappears.

## Existing database (adopting migrations)

The deployed database already contains the baseline schema, so do **not** run
the baseline `upgrade` against it. Adopt the current schema by stamping the
baseline revision, then apply the hardening revision.

**Take a verified backup first** (see [BACKUP_RECOVERY.md](BACKUP_RECOVERY.md)).
Never run this against production without explicit authorization.

Follow [PRODUCTION_MIGRATION_RUNBOOK.md](PRODUCTION_MIGRATION_RUNBOOK.md) for the
exact commands, target checks and recovery steps. Do not set
`ENVIRONMENT=production` for migration commands: the application's role guard
then refuses to start as the owner role.

If `flask db current` already shows a revision, do not stamp. Run
`flask db upgrade` directly, and stop to investigate if it reports an
unexpected head.

### What `0002_hardening` does to existing rows

* The `email_verification_tokens` table and the `users.email_verified` and
  `users.email_verified_at` columns are **reserved and unused**. No code reads or
  writes them. They stay in the revision because production has already run it.
* `users.timezone` is `NULL`. The application treats `NULL` as "use the
  server's local time" so legacy accounts keep working; users can set an IANA
  timezone from the profile screen.
* `consents` starts empty. Consent is **never backfilled**: `users.terms_accepted`
  and `users.policy_version` are still honoured, so accounts that already
  accepted the current policy version are not asked again. For other accounts, authenticated product endpoints return
  `403 {"code": "consent_required"}` until the policy is accepted.
  Authentication endpoints stay reachable so a user can accept, log out, reset
  a password, or delete the account.

## Verifying the migration

```bash
cd backend
flask db check     # may report only the known unused objects below
flask db current   # must print: 0003_performance_indexes (head)
```

`flask db check` compares the models with the migrated schema and exits
non-zero if they differ. These differences are expected:

* everywhere: the reserved `email_verification_tokens` table with its indexes,
  and `users.email_verified` and `users.email_verified_at`;
* production only: `user_challenges.completed` and `completed_at`.

Because of them, `flask db migrate` proposes dropping these objects. Remove
those lines from a generated migration unless the removal is intended. The CI
workflow (`.github/workflows/ci.yml`) applies
every revision to a disposable PostgreSQL 16 service before running the tests.

## Rollback

Downgrades are possible (`flask db downgrade 0001_baseline`) but they are
**destructive**: they drop `consents` and `email_verification_tokens` and the
three `users` columns, including the consent audit trail. In production,
restore from a verified backup or Neon point-in-time recovery instead of
downgrading. See [BACKUP_RECOVERY.md](BACKUP_RECOVERY.md).

If a release must be rolled back in an emergency:

1. Roll back the application code first, while leaving the additive schema in
   place. `0002_hardening` is additive, so the previous application version can
   keep running against it.
2. Only consider a schema downgrade after a fresh, verified backup and an
   explicit decision that losing consent rows is acceptable.

## Creating a new migration

```bash
cd backend
flask db migrate -m "describe the change"
# review the generated file in migrations/versions/; autogenerate can miss or
# over-include things (server defaults, partial indexes, data backfills)
flask db upgrade
flask db check
```

Rules:

* Every migration must work on both PostgreSQL (production) and SQLite (the
  test suite). Use `op.batch_alter_table` for SQLite compatibility.
* Add data backfills explicitly, in the migration, and never fabricate user
  consent.
* Commit the migration together with the model change and any tests.

## Legacy SQL

The pre-Alembic consent helper, `docs/migrations/2026-10-21_add_terms_consent.sql`,
is kept for historical reference only. It is **not** the supported path; use
the Alembic revisions above.
