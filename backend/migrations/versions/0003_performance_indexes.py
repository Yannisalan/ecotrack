"""performance: replace redundant indexes with ones the queries use

Revision ID: 0003_performance_indexes
Revises: 0002_hardening
Create Date: 2026-12-24

Added
* points_ledger (user_id, created_at): the ledger view had no usable index and
  scanned every user's rows.
* notifications (user_id, created_at) WHERE dismissed_at IS NULL: returns the
  inbox newest-first without reading dismissed rows.

Dropped (each one is maintained on every insert but never needed)
* ix_activities_user_id: a prefix of ix_activities_user_date.
* ix_activities_date: no query filters on date without a user.
* ix_notifications_user_id: a prefix of uq_notification_dedupe.

On PostgreSQL the work runs CONCURRENTLY, so writes are not blocked. If a
concurrent build is interrupted it can leave an INVALID index behind; drop it
and run the migration again.
"""
from alembic import op
import sqlalchemy as sa


# revision identifiers, used by Alembic.
revision = '0003_performance_indexes'
down_revision = '0002_hardening'
branch_labels = None
depends_on = None

_NOT_DISMISSED = sa.text('dismissed_at IS NULL')


def upgrade():
    with op.get_context().autocommit_block():
        op.create_index(
            'ix_points_ledger_user_created', 'points_ledger',
            ['user_id', 'created_at'],
            postgresql_concurrently=True, if_not_exists=True,
        )
        op.create_index(
            'ix_notifications_user_inbox', 'notifications',
            ['user_id', 'created_at'],
            postgresql_where=_NOT_DISMISSED, sqlite_where=_NOT_DISMISSED,
            postgresql_concurrently=True, if_not_exists=True,
        )
        for name, table in (
            ('ix_activities_user_id', 'activities'),
            ('ix_activities_date', 'activities'),
            ('ix_notifications_user_id', 'notifications'),
        ):
            op.drop_index(
                name, table_name=table,
                postgresql_concurrently=True, if_exists=True,
            )


def downgrade():
    with op.get_context().autocommit_block():
        for name, table, column in (
            ('ix_activities_user_id', 'activities', 'user_id'),
            ('ix_activities_date', 'activities', 'date'),
            ('ix_notifications_user_id', 'notifications', 'user_id'),
        ):
            op.create_index(
                name, table, [column],
                postgresql_concurrently=True, if_not_exists=True,
            )
        op.drop_index(
            'ix_notifications_user_inbox', table_name='notifications',
            postgresql_concurrently=True, if_exists=True,
        )
        op.drop_index(
            'ix_points_ledger_user_created', table_name='points_ledger',
            postgresql_concurrently=True, if_exists=True,
        )
