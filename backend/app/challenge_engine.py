"""Daily / weekly challenge engine.

Design notes
------------
* **Definitions live in code** (``CHALLENGES``) — explicit, unit-testable, and
  seeded idempotently into the ``challenges`` table for referential integrity.
* **Windows use server-local calendar dates** (same policy as streaks). Daily
  challenges reset at local midnight; weekly challenges use ISO weeks
  (Monday..Sunday). Progress is always derived from ``Activity`` rows inside the
  window, so it can never drift from the underlying data.
* **Idempotent completion:** ``ChallengePeriod`` (a dedicated table keyed by
  user + challenge + period key) records completion and unlocks the points
  exactly once, even if a request is retried.
"""
from collections import namedtuple
from datetime import date, timedelta

from .cache import reference_cache
from . import engagement
from .extensions import db
from .models import (
    Challenge,
    ChallengePeriod,
    PointsLedger,
    User,
    UserPoints,
    _utcnow,
)
from .snapshot import load_snapshot
from .timeutil import today_for_user

CHALLENGES = [
    {
        "code": "daily_log",
        "title": "Log an activity",
        "description": "Record at least one activity today.",
        "period": "daily",
        "metric": "logs",
        "target": 1,
        "reward_points": 10,
    },
    {
        "code": "daily_three",
        "title": "Triple impact",
        "description": "Record three activities today.",
        "period": "daily",
        "metric": "logs",
        "target": 3,
        "reward_points": 20,
    },
    {
        "code": "daily_energy",
        "title": "Energy check",
        "description": "Log an electricity activity today.",
        "period": "daily",
        "metric": "logs",
        "target": 1,
        "category": "electricity",
        "reward_points": 10,
    },
    {
        "code": "daily_energy_three",
        "title": "Energy saver",
        "description": "Log three electricity activities today.",
        "period": "daily",
        "metric": "logs",
        "target": 3,
        "category": "electricity",
        "reward_points": 20,
    },
    {
        "code": "weekly_days",
        "title": "Consistent week",
        "description": "Log activities on five days this week.",
        "period": "weekly",
        "metric": "days",
        "target": 5,
        "reward_points": 40,
    },
    {
        "code": "weekly_categories",
        "title": "All-rounder",
        "description": "Log activities in all four categories this week.",
        "period": "weekly",
        "metric": "categories",
        "target": 4,
        "reward_points": 50,
    },
    {
        "code": "weekly_transport",
        "title": "Green commuter",
        "description": "Log three transport activities this week.",
        "period": "weekly",
        "metric": "logs",
        "target": 3,
        "category": "transport",
        "reward_points": 30,
    },
]

_SPEC_BY_CODE = {spec["code"]: spec for spec in CHALLENGES}

DEFINITIONS_CACHE_KEY = "challenge_definitions"
# Plain values, not ORM rows: cached entries outlive the session.
Definition = namedtuple("Definition", "id code title description reward_points")


def period_window(period, today=None):
    """Return ``(start, end, period_key)`` for the current window of ``period``."""
    today = today or date.today()
    if period == "daily":
        return today, today, today.isoformat()
    start = today - timedelta(days=today.weekday())  # Monday
    end = start + timedelta(days=6)  # Sunday
    iso = today.isocalendar()
    return start, end, f"{iso[0]}-W{iso[1]:02d}"


def progress_for_all(uid, today=None, snapshot=None):
    """Progress for every code-defined challenge, as ``{code: progress}``.

    Everything comes from one activity snapshot. Without one, only the current
    week is loaded (it always contains today).
    """
    today = today or today_for_user(uid)
    if snapshot is None:
        week_start, week_end, _ = period_window("weekly", today)
        snapshot = load_snapshot(uid, week_start, week_end)

    progress = {}
    for spec in CHALLENGES:
        start, end, _ = period_window(spec["period"], today)
        if spec["metric"] == "logs":
            value = snapshot.entries(start, end, spec.get("category"))
        elif spec["metric"] == "days":
            value = snapshot.active_days(start, end)
        else:  # categories
            value = len(snapshot.categories(start, end))
        progress[spec["code"]] = value
    return progress


def ensure_definitions():
    """Insert/refresh code-defined challenges in the table (idempotent)."""
    existing = {c.code: c for c in Challenge.query.all()}
    changed = False
    for spec in CHALLENGES:
        row = existing.get(spec["code"])
        if row is None:
            db.session.add(Challenge(
                code=spec["code"],
                title=spec["title"],
                description=spec["description"],
                reward_points=spec["reward_points"],
            ))
            changed = True
        elif (row.title, row.description, row.reward_points) != (
            spec["title"],
            spec["description"],
            spec["reward_points"],
        ):
            row.title = spec["title"]
            row.description = spec["description"]
            row.reward_points = spec["reward_points"]
            changed = True
    if changed:
        db.session.commit()
        reference_cache().invalidate(DEFINITIONS_CACHE_KEY)


def definitions():
    """Challenge definitions keyed by code (cached, shared by all users)."""
    return reference_cache().get_or_load(DEFINITIONS_CACHE_KEY, _load_definitions)


def _load_definitions():
    ensure_definitions()
    return {
        c.code: Definition(c.id, c.code, c.title, c.description, c.reward_points)
        for c in Challenge.query
    }


def _current_periods(uid, specs, today):
    """This user's rows for the current windows, keyed by challenge id."""
    keys = {
        specs[spec["code"]].id: period_window(spec["period"], today)[2]
        for spec in CHALLENGES
        if spec["code"] in specs
    }
    if not keys:
        return {}
    rows = ChallengePeriod.query.filter(
        ChallengePeriod.user_id == uid,
        ChallengePeriod.challenge_id.in_(list(keys)),
        ChallengePeriod.period_key.in_(set(keys.values())),
    )
    return {
        row.challenge_id: row
        for row in rows
        if row.period_key == keys[row.challenge_id]
    }


def _credit(uid, points, code, period_key):
    account = engagement.get_or_create(UserPoints, uid)
    account.total_points = (account.total_points or 0) + points
    db.session.add(PointsLedger(
        user_id=uid, points=points, reason=f"challenge:{code}:{period_key}"
    ))


def lock_progress(uid):
    """Serialise progress updates for one user until the transaction ends.

    Streaks, points, awards and notifications are read, compared and written
    back. Simultaneous requests from the same user would otherwise insert the
    same rows twice or overwrite each other's totals. ``FOR NO KEY UPDATE``
    does not conflict with the lock a new activity takes on its owner, and
    other users are never blocked. (SQLite ignores it; it has one writer.)
    """
    # Seeding the definitions the first time commits, which would release the
    # lock, so make sure they are loaded beforehand.
    definitions()
    engagement.definitions()
    db.session.query(User.id).filter(User.id == uid).with_for_update(
        key_share=True
    ).first()


def award_challenges(uid, snapshot, today):
    """Credit every challenge whose target is met. The caller holds
    ``lock_progress`` and commits.

    Idempotent: each (user, challenge, period) is credited exactly once.
    Returns the list of challenge codes credited by this call.
    """
    specs = definitions()
    progress = progress_for_all(uid, today, snapshot)
    due = [
        spec
        for spec in CHALLENGES
        if spec["code"] in specs and progress[spec["code"]] >= spec["target"]
    ]
    if not due:
        return []

    periods = _current_periods(uid, specs, today)
    awarded = []
    for spec in due:
        row = specs[spec["code"]]
        period = periods.get(row.id)
        if period is not None and period.completed:
            continue
        _, _, key = period_window(spec["period"], today)
        if period is None:
            period = ChallengePeriod(
                user_id=uid, challenge_id=row.id, period_key=key
            )
            db.session.add(period)
        period.completed = True
        period.completed_at = _utcnow()
        _credit(uid, row.reward_points, row.code, key)
        awarded.append(row.code)
    return awarded


def summary(uid, today=None, snapshot=None):
    """Per-challenge view for the current period, with live progress."""
    specs = definitions()
    today = today or today_for_user(uid)
    progress = progress_for_all(uid, today, snapshot)
    # One lookup covers the completion state of every challenge.
    periods = _current_periods(uid, specs, today)
    completed = {cid for cid, row in periods.items() if row.completed}

    out = []
    for spec in CHALLENGES:
        row = specs.get(spec["code"])
        if row is None:
            continue
        start, end, key = period_window(spec["period"], today)
        reached = progress.get(row.code, 0)
        out.append({
            "code": row.code,
            "title": row.title,
            "description": row.description,
            "period": spec["period"],
            "metric": spec["metric"],
            "target": spec["target"],
            "reward_points": row.reward_points,
            "progress": min(reached, spec["target"]),
            "completed": row.id in completed,
            "period_key": key,
            "window_start": start.isoformat(),
            "window_end": end.isoformat(),
        })
    return out


def total_points(uid):
    account = UserPoints.query.filter_by(user_id=uid).first()
    return account.total_points if account else 0


def completed_count(uid):
    return ChallengePeriod.query.filter_by(user_id=uid, completed=True).count()


def history(uid, limit=20):
    """Most recently completed challenge periods for the user."""
    rows = (
        db.session.query(ChallengePeriod, Challenge)
        .join(Challenge, Challenge.id == ChallengePeriod.challenge_id)
        .filter(
            ChallengePeriod.user_id == uid,
            ChallengePeriod.completed.is_(True),
        )
        .order_by(ChallengePeriod.completed_at.desc(), ChallengePeriod.id.desc())
        .limit(limit)
        .all()
    )
    return [
        {
            "code": challenge.code,
            "title": challenge.title,
            "period_key": period.period_key,
            "reward_points": challenge.reward_points,
            "completed_at": period.completed_at.isoformat()
            if period.completed_at
            else None,
        }
        for period, challenge in rows
    ]


def points_ledger(uid, limit=50):
    rows = (
        PointsLedger.query.filter_by(user_id=uid)
        .order_by(PointsLedger.created_at.desc(), PointsLedger.id.desc())
        .limit(limit)
        .all()
    )
    return [
        {
            "points": row.points,
            "reason": row.reason,
            "created_at": row.created_at.isoformat() if row.created_at else None,
        }
        for row in rows
    ]
