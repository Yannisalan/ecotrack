"""One-query summary of a user's activities.

Streaks, achievements, challenges, goals and notifications all need counts or
sums over the same ``Activity`` rows. Rather than issuing one aggregate per
number, ``load_snapshot`` fetches a single result grouped by day and category
and every figure is derived from it in memory. A user adds at most four rows
per logged day, so the result stays small.
"""
from collections import defaultdict

from sqlalchemy import func

from .extensions import db
from .models import Activity


class ActivitySnapshot:
    """Rows are ``(date, category, entries, quantity, co2_kg)`` tuples."""

    def __init__(self, rows):
        self.rows = [
            (day, category, int(entries), float(quantity or 0), float(co2 or 0))
            for day, category, entries, quantity, co2 in rows
        ]
        self.days = {row[0] for row in self.rows}

    def _select(self, start=None, end=None, category=None):
        for row in self.rows:
            if start is not None and row[0] < start:
                continue
            if end is not None and row[0] > end:
                continue
            if category is not None and row[1] != category:
                continue
            yield row

    def entries(self, start=None, end=None, category=None):
        return sum(row[2] for row in self._select(start, end, category))

    def quantity(self, start=None, end=None, category=None):
        return sum(row[3] for row in self._select(start, end, category))

    def co2(self, start=None, end=None, category=None):
        return sum(row[4] for row in self._select(start, end, category))

    def active_days(self, start=None, end=None):
        return len({row[0] for row in self._select(start, end)})

    def categories(self, start=None, end=None):
        return {row[1] for row in self._select(start, end)}


def _grouped(*leading):
    return db.session.query(
        *leading,
        Activity.date,
        Activity.category,
        func.count(Activity.id),
        func.sum(Activity.quantity),
        func.sum(Activity.co2_kg),
    ).group_by(*leading, Activity.date, Activity.category)


def load_snapshot(uid, start=None, end=None):
    """Load one user's snapshot, optionally limited to ``[start, end]``."""
    query = _grouped().filter(Activity.user_id == uid)
    if start is not None:
        query = query.filter(Activity.date >= start)
    if end is not None:
        query = query.filter(Activity.date <= end)
    return ActivitySnapshot(query.all())


def load_snapshots(uids):
    """Full snapshots for several users in one query, keyed by user id."""
    grouped = defaultdict(list)
    for uid, *row in _grouped(Activity.user_id).filter(Activity.user_id.in_(uids)):
        grouped[uid].append(row)
    return {uid: ActivitySnapshot(grouped[uid]) for uid in uids}
