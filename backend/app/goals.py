"""Sustainability goals with server-authoritative progress.

Clients choose *what* to track (a metric and a target) and the goal window;
the server derives ``current_value``, ``progress``, and ``status`` from the
user's logged activities. A client can never award itself a completed goal by
sending ``status``, ``current_value``, or a completion flag: those fields are
rejected rather than silently ignored, so a broken client is visible.

Metric semantics
----------------
``co2``          total CO2 (kg) in the window        -> stay at/below target
``electricity``  grid electricity use (kWh)          -> stay at/below target
``water``        water use (litres)                  -> stay at/below target
``waste``        waste produced (kg)                 -> stay at/below target
``transport``    distance travelled (km)             -> reach at least target
``activities``   number of logged entries            -> reach at least target

Date handling uses the user's local calendar (``User.timezone``); ``NULL``
falls back to server-local time for legacy accounts.
"""
from datetime import date

from flask import Blueprint, jsonify, request
from flask_jwt_extended import get_jwt_identity, jwt_required

from .challenge_engine import lock_progress
from .engagement import evaluate
from .extensions import db
from .models import Goal
from .notification_service import generate_for_user
from .snapshot import load_snapshot
from .timeutil import local_now_for_user, today_for_user

goals_bp = Blueprint("goals", __name__, url_prefix="/api/goals")

# metric -> how to aggregate activities, its unit, and the success direction.
GOAL_METRICS = {
    "co2": {"unit": "kg", "direction": "at_most", "category": None, "column": "co2_kg"},
    "electricity": {
        "unit": "kWh",
        "direction": "at_most",
        "category": "electricity",
        "column": "quantity",
    },
    "water": {
        "unit": "litres",
        "direction": "at_most",
        "category": "water",
        "column": "quantity",
    },
    "waste": {
        "unit": "kg",
        "direction": "at_most",
        "category": "waste",
        "column": "quantity",
    },
    "transport": {
        "unit": "km",
        "direction": "at_least",
        "category": "transport",
        "column": "quantity",
    },
    "activities": {
        "unit": "entries",
        "direction": "at_least",
        "category": None,
        "column": None,
    },
}

DEFAULT_METRIC = "co2"
MAX_TITLE_LENGTH = 128
MAX_TARGET = 1_000_000_000

# Fields the server owns. Rejecting them is deliberate: silently dropping a
# client-supplied ``status=completed`` would hide the bug and make the API
# easy to misuse from a compromised client.
SERVER_OWNED_FIELDS = (
    "status",
    "current_value",
    "progress",
    "completed",
    "is_completed",
    "completion",
    "completed_at",
)


def _uid():
    return int(get_jwt_identity())


def _owned(goal_id, uid):
    return Goal.query.filter_by(id=goal_id, user_id=uid).first()


def _reject_server_owned(data):
    supplied = [field for field in SERVER_OWNED_FIELDS if field in data]
    if supplied:
        return (
            f"{', '.join(sorted(supplied))} cannot be set by the client; "
            "progress and status are derived from logged activities"
        )
    return None


def _parse_date(raw, field):
    """Parse a strict ``YYYY-MM-DD`` value. Returns (date_or_None, error)."""
    if raw in (None, ""):
        return None, None
    if not isinstance(raw, str):
        return None, f"{field} must be in YYYY-MM-DD format"
    try:
        return date.fromisoformat(raw), None
    except ValueError:
        return None, f"{field} must be in YYYY-MM-DD format"


def _parse_target(raw):
    if isinstance(raw, bool):
        return None, "target_value must be a number"
    try:
        target = float(raw)
    except (TypeError, ValueError):
        return None, "target_value must be a number"
    if target != target or target in (float("inf"), float("-inf")):
        return None, "target_value must be a number"
    if target <= 0:
        return None, "target_value must be greater than 0"
    if target > MAX_TARGET:
        return None, "target_value is too large"
    return target, None


def _aggregate(snapshot, metric, start, end):
    """Compute a goal's measured value from activities in [start, end]."""
    spec = GOAL_METRICS[metric]
    if spec["column"] == "co2_kg":
        value = snapshot.co2(start, end, spec["category"])
    elif spec["column"] == "quantity":
        value = snapshot.quantity(start, end, spec["category"])
    else:  # activities: every row counts as one
        value = snapshot.entries(start, end, spec["category"])
    return round(float(value), 3)


def _derive_status(goal, current, today):
    """Status is derived, never client-supplied."""
    direction = GOAL_METRICS[goal.metric]["direction"]
    ended = goal.end_date is not None and today > goal.end_date

    if direction == "at_least":
        if current >= goal.target_value:
            return "completed"
    else:
        # An "at most" budget is only won once the window has closed: until
        # then the user can still exceed it.
        if ended and current <= goal.target_value:
            return "completed"

    if ended:
        return "expired"
    return "active"


def _apply_progress(goal, today, snapshot):
    goal.current_value = _aggregate(
        snapshot, goal.metric, goal.start_date, goal.end_date
    )
    goal.status = _derive_status(goal, goal.current_value, today)
    return goal


def _to_dict(goal):
    metric = GOAL_METRICS.get(goal.metric, GOAL_METRICS[DEFAULT_METRIC])
    current = float(goal.current_value or 0)
    target = float(goal.target_value or 0)
    progress = min(current / target, 1.0) if target > 0 else 0.0
    return {
        "id": goal.id,
        "title": goal.title,
        "metric": goal.metric,
        "target_value": goal.target_value,
        "current_value": current,
        "unit": goal.unit or metric["unit"],
        "direction": metric["direction"],
        "progress": round(progress, 4),
        "start_date": str(goal.start_date) if goal.start_date else None,
        "end_date": str(goal.end_date) if goal.end_date else None,
        "status": goal.status,
    }


def refresh_goals(uid, today=None, snapshot=None, commit=True):
    """Recompute every goal's measured progress/status for one user.

    Called after any activity mutation and before listing goals, so progress
    can never drift from the activities it summarises. However many goals
    there are, the activities are read at most once.
    """
    goals = Goal.query.filter_by(user_id=uid).order_by(Goal.id).all()
    if not goals:
        return goals

    today = today or today_for_user(uid)
    if snapshot is None:
        # Only read as far back as the oldest goal window needs.
        starts = [goal.start_date for goal in goals]
        snapshot = load_snapshot(uid, None if None in starts else min(starts))

    for goal in goals:
        _apply_progress(goal, today, snapshot)
    if commit and any(db.session.is_modified(goal) for goal in goals):
        db.session.commit()
        # The commit expired every row; reload them together instead of
        # letting each one refresh itself with its own query.
        goals = Goal.query.filter_by(user_id=uid).order_by(Goal.id).all()
    return goals


def _save(goal, today):
    """Persist one created/edited goal and refresh what depends on it."""
    uid = goal.user_id
    now = local_now_for_user(uid)
    lock_progress(uid)
    snapshot = load_snapshot(uid)
    _apply_progress(goal, today, snapshot)
    db.session.add(goal)
    db.session.flush()
    body = _to_dict(goal)
    evaluate(uid, snapshot, today)  # commits the goal as well
    generate_for_user(uid, snapshot, now)
    return body


def _validate_metric(raw):
    metric = (raw or DEFAULT_METRIC)
    if not isinstance(metric, str):
        return None, "metric is not supported"
    metric = metric.strip().lower()
    if metric not in GOAL_METRICS:
        return None, (
            "metric must be one of: " + ", ".join(sorted(GOAL_METRICS))
        )
    return metric, None


@goals_bp.route("", methods=["GET", "POST"])
@jwt_required()
def list_create():
    uid = _uid()
    if request.method == "GET":
        goals = refresh_goals(uid)
        return jsonify([_to_dict(goal) for goal in goals])

    data = request.get_json(silent=True) or {}
    error = _reject_server_owned(data)
    if error:
        return jsonify(error=error), 400

    title = (data.get("title") or "").strip()
    if not title:
        return jsonify(error="title is required"), 400
    if len(title) > MAX_TITLE_LENGTH:
        return jsonify(error="title is too long"), 400

    metric, err = _validate_metric(data.get("metric"))
    if err:
        return jsonify(error=err), 400

    target, err = _parse_target(data.get("target_value"))
    if err:
        return jsonify(error=err), 400

    today = today_for_user(uid)
    start, err = _parse_date(data.get("start_date"), "start_date")
    if err:
        return jsonify(error=err), 400
    end, err = _parse_date(data.get("end_date"), "end_date")
    if err:
        return jsonify(error=err), 400
    start = start or today
    if end is not None and end < start:
        return jsonify(error="end_date cannot be before start_date"), 400

    goal = Goal(
        user_id=uid,
        title=title,
        metric=metric,
        target_value=target,
        current_value=0.0,
        unit=GOAL_METRICS[metric]["unit"],
        start_date=start,
        end_date=end,
        status="active",
    )
    return jsonify(_save(goal, today)), 201


@goals_bp.route("/<int:goal_id>", methods=["PATCH", "DELETE"])
@jwt_required()
def update_delete(goal_id):
    uid = _uid()
    goal = _owned(goal_id, uid)
    if not goal:
        return jsonify(error="Goal not found"), 404

    if request.method == "DELETE":
        db.session.delete(goal)
        db.session.commit()
        return jsonify({"ok": True})

    data = request.get_json(silent=True) or {}
    error = _reject_server_owned(data)
    if error:
        return jsonify(error=error), 400

    if "title" in data:
        title = (data.get("title") or "").strip()
        if not title:
            return jsonify(error="title cannot be empty"), 400
        if len(title) > MAX_TITLE_LENGTH:
            return jsonify(error="title is too long"), 400
        goal.title = title

    if "metric" in data:
        metric, err = _validate_metric(data.get("metric"))
        if err:
            return jsonify(error=err), 400
        goal.metric = metric
        goal.unit = GOAL_METRICS[metric]["unit"]

    if "target_value" in data:
        target, err = _parse_target(data.get("target_value"))
        if err:
            return jsonify(error=err), 400
        goal.target_value = target

    if "start_date" in data:
        start, err = _parse_date(data.get("start_date"), "start_date")
        if err:
            return jsonify(error=err), 400
        goal.start_date = start

    if "end_date" in data:
        end, err = _parse_date(data.get("end_date"), "end_date")
        if err:
            return jsonify(error=err), 400
        goal.end_date = end

    if goal.start_date is not None and goal.end_date is not None:
        if goal.end_date < goal.start_date:
            return jsonify(error="end_date cannot be before start_date"), 400

    return jsonify(_save(goal, today_for_user(uid))), 200
