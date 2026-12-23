import math
from datetime import date, timedelta
from flask import Blueprint, request, jsonify
from flask_jwt_extended import jwt_required, get_jwt_identity
from .extensions import db
from .models import Activity, _utcnow
from .factors import FACTORS, UNITS, is_valid, calculate_co2
from .engagement import evaluate
from .challenge_engine import award_challenges, lock_progress
from .notification_service import generate_for_user
from .goals import refresh_goals
from .snapshot import load_snapshot
from .timeutil import local_now_for_user, today_for_user

activities_bp = Blueprint("activities", __name__, url_prefix="/api/activities")

MAX_QUANTITY = 1_000_000

# Offline sync can retry a create; treat an identical activity logged within
# this short window as a duplicate instead of double-counting it. Short enough
# that logging the same activity twice on purpose still works.
DEDUPE_WINDOW = timedelta(minutes=2)

# How long clients may reuse the public list of activity types.
OPTIONS_MAX_AGE = timedelta(minutes=5)


def _uid():
    return int(get_jwt_identity())


def _parse_quantity(value):
    if isinstance(value, bool):
        return None, "quantity must be a number"
    try:
        q = float(value)
    except (TypeError, ValueError):
        return None, "quantity must be a number"
    if not math.isfinite(q) or q <= 0:
        return None, "quantity must be a positive number"
    if q > MAX_QUANTITY:
        return None, "quantity is too large"
    return q, None


def _parse_date(value, today=None):
    """Parse a user-local calendar date; defaults to the user's today."""
    today = today or date.today()
    if value in (None, ""):
        return today, None
    try:
        d = date.fromisoformat(str(value))
    except ValueError:
        return None, "date must be in YYYY-MM-DD format"
    if d > today:
        return None, "date cannot be in the future"
    return d, None


def _get_owned(activity_id):
    return Activity.query.filter_by(id=activity_id, user_id=_uid()).first()


def _new_activity(uid, category, type_, quantity, when):
    return Activity(
        user_id=uid,
        category=category,
        type=type_,
        quantity=quantity,
        unit=UNITS[category],
        co2_kg=calculate_co2(category, type_, quantity),
        date=when,
    )


def _recent_activities(uid, dates):
    """Just-created activities on ``dates``, keyed by what identifies a resend."""
    rows = (
        Activity.query
        .filter(
            Activity.user_id == uid,
            Activity.date.in_(dates),
            Activity.created_at >= _utcnow() - DEDUPE_WINDOW,
        )
        .order_by(Activity.id.desc())
    )
    return {(a.category, a.type, a.quantity, a.date): a for a in rows}


def _insert_all(uid, entries):
    """Add ``(category, type, quantity, date, resend)`` entries to the session.

    When ``resend`` is set (an offline-sync retry that may already have been
    applied) an identical entry within DEDUPE_WINDOW is treated as a duplicate
    instead of being counted twice. Normal logging never sets ``resend``, so
    logging the same activity twice still works.
    Returns ``[(activity, duplicate)]``; the caller commits.
    """
    resend_dates = {entry[3] for entry in entries if entry[4]}
    recent = _recent_activities(uid, resend_dates) if resend_dates else {}
    results = []
    for *key, resend in entries:
        key = tuple(key)
        if resend and key in recent:
            results.append((recent[key], True))
            continue
        activity = _new_activity(uid, *key)
        db.session.add(activity)
        recent.setdefault(key, activity)
        results.append((activity, False))
    db.session.flush()  # assigns the ids
    return results


def _refresh_progress(uid):
    """Bring everything derived from activities up to date, then commit.

    Goals, streak, challenges, achievements and notifications share a single
    read of the activities. The pending activity change is committed together
    with the progress derived from it, so the two can never disagree.
    """
    now = local_now_for_user(uid)
    today = now.date()
    lock_progress(uid)
    snapshot = load_snapshot(uid)
    refresh_goals(uid, today, snapshot, commit=False)
    award_challenges(uid, snapshot, today)
    evaluate(uid, snapshot, today)
    generate_for_user(uid, snapshot, now)


@activities_bp.get("/options")
def options():
    """Categories, types and units, for the app's dropdowns."""
    resp = jsonify(
        categories={
            cat: {"unit": UNITS[cat], "types": sorted(types)}
            for cat, types in FACTORS.items()
        }
    )
    # Public, identical for everyone, and only changes with a deployment.
    resp.headers["Cache-Control"] = (
        f"public, max-age={int(OPTIONS_MAX_AGE.total_seconds())}"
    )
    resp.add_etag()
    return resp.make_conditional(request)


@activities_bp.post("")
@jwt_required()
def create_activity():
    data = request.get_json(silent=True) or {}
    category = (data.get("category") or "").strip().lower()
    type_ = (data.get("type") or "").strip().lower()

    if not is_valid(category, type_):
        return jsonify(error="Please choose a valid activity type and try again."), 400
    quantity, err = _parse_quantity(data.get("quantity"))
    if err:
        return jsonify(error=err), 400
    uid = _uid()
    when, err = _parse_date(data.get("date"), today_for_user(uid))
    if err:
        return jsonify(error=err), 400

    [(activity, duplicate)] = _insert_all(
        uid, [(category, type_, quantity, when, bool(data.get("resend")))]
    )
    body = activity.to_dict()
    if not duplicate:
        _refresh_progress(uid)
    return jsonify(activity=body, duplicate=duplicate), (
        200 if duplicate else 201
    )


@activities_bp.post("/batch")
@jwt_required()
def create_activities_batch():
    """Offline sync: create several activities at once, de-duplicating retries."""
    data = request.get_json(silent=True) or {}
    items = data.get("activities")
    if not isinstance(items, list) or not items:
        return jsonify(error="activities must be a non-empty list"), 400

    uid = _uid()
    today = today_for_user(uid)
    # Rejected items get their error now; accepted ones hold a None placeholder
    # until they have all been inserted together.
    results = []
    entries = []
    for item in items:
        if not isinstance(item, dict):
            results.append({"ok": False, "error": "each activity must be an object"})
            continue
        category = (item.get("category") or "").strip().lower()
        type_ = (item.get("type") or "").strip().lower()
        if not is_valid(category, type_):
            results.append({"ok": False, "error": "invalid category/type"})
            continue
        quantity, err = _parse_quantity(item.get("quantity"))
        if err:
            results.append({"ok": False, "error": err})
            continue
        when, err = _parse_date(item.get("date"), today)
        if err:
            results.append({"ok": False, "error": err})
            continue
        resend = bool(item.get("resend", data.get("resend", True)))
        entries.append((category, type_, quantity, when, resend))
        results.append(None)

    inserted = [
        {"ok": True, "duplicate": duplicate, "activity": activity.to_dict()}
        for activity, duplicate in _insert_all(uid, entries)
    ]
    remaining = iter(inserted)
    results = [next(remaining) if result is None else result for result in results]
    created = sum(1 for item in inserted if not item["duplicate"])
    if created:
        _refresh_progress(uid)
    return jsonify(created=created, results=results)


@activities_bp.get("")
@jwt_required()
def list_activities():
    q = Activity.query.filter_by(user_id=_uid())

    category = (request.args.get("category") or "").strip().lower()
    if category:
        if category not in FACTORS:
            return jsonify(error="Unknown category"), 400
        q = q.filter_by(category=category)

    for param, op in (("from", "ge"), ("to", "le")):
        raw = request.args.get(param)
        if raw:
            try:
                d = date.fromisoformat(raw)
            except ValueError:
                return jsonify(
                    error="Please enter a valid date and try again."
                ), 400
            q = q.filter(Activity.date >= d if op == "ge" else Activity.date <= d)

    try:
        limit = min(max(int(request.args.get("limit", 50)), 1), 200)
        offset = max(int(request.args.get("offset", 0)), 0)
    except ValueError:
        return jsonify(
            error="Sorry, we couldn't process that request. Please try again."
        ), 400

    rows = q.order_by(Activity.date.desc(), Activity.id.desc()).limit(limit).offset(offset).all()
    if len(rows) < limit and (rows or offset == 0):
        # A short page is the last one, so the total is already known.
        total = offset + len(rows)
    else:
        total = q.count()
    return jsonify(
        activities=[a.to_dict() for a in rows], total=total, limit=limit, offset=offset
    )


@activities_bp.get("/<int:activity_id>")
@jwt_required()
def get_activity(activity_id):
    activity = _get_owned(activity_id)
    if not activity:
        return jsonify(error="Activity not found"), 404
    return jsonify(activity=activity.to_dict())


@activities_bp.route("/<int:activity_id>", methods=["PUT", "PATCH"])
@jwt_required()
def update_activity(activity_id):
    activity = _get_owned(activity_id)
    if not activity:
        return jsonify(error="Activity not found"), 404

    data = request.get_json(silent=True) or {}
    uid = _uid()
    category = (data.get("category") or activity.category).strip().lower()
    type_ = (data.get("type") or activity.type).strip().lower()
    if not is_valid(category, type_):
        return jsonify(error="Please choose a valid activity type and try again."), 400

    quantity = activity.quantity
    if "quantity" in data:
        quantity, err = _parse_quantity(data["quantity"])
        if err:
            return jsonify(error=err), 400

    when = activity.date
    if "date" in data:
        when, err = _parse_date(data["date"], today_for_user(uid))
        if err:
            return jsonify(error=err), 400

    activity.category = category
    activity.type = type_
    activity.quantity = quantity
    activity.unit = UNITS[category]
    activity.co2_kg = calculate_co2(category, type_, quantity)
    activity.date = when
    db.session.flush()
    body = activity.to_dict()
    _refresh_progress(uid)
    return jsonify(activity=body)


@activities_bp.delete("/<int:activity_id>")
@jwt_required()
def delete_activity(activity_id):
    activity = _get_owned(activity_id)
    if not activity:
        return jsonify(error="Activity not found"), 404
    db.session.delete(activity)
    # Recompute streaks and goal progress; earned achievements are kept.
    _refresh_progress(_uid())
    return jsonify(message="Deleted"), 200
