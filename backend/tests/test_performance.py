"""Query budgets, reference cache, dashboard bundle and batch behaviour."""
import threading
import time
from contextlib import contextmanager
from datetime import date, timedelta

import pytest
from sqlalchemy import event, inspect

from app import email_service
from app.cache import TTLCache, reference_cache
from app.challenge_engine import DEFINITIONS_CACHE_KEY
from app.extensions import db
from app.models import Activity, Challenge, Notification, User
from app.notification_service import materialize_all
from conftest import add_activity, register


@contextmanager
def count_queries(client):
    with client.application.app_context():
        engine = db.engine
    statements = []

    def record(conn, cursor, statement, *args):
        statements.append(statement)

    event.listen(engine, "before_cursor_execute", record)
    try:
        yield statements
    finally:
        event.remove(engine, "before_cursor_execute", record)


def queries_for(client, method, path, headers, **kwargs):
    with count_queries(client) as statements:
        response = client.open(path, method=method, headers=headers, **kwargs)
    assert response.status_code < 300, response.get_json()
    return len(statements)


def add_goal(client, headers, index):
    r = client.post(
        "/api/goals",
        json={
            "title": f"Goal {index}",
            "metric": ["co2", "water", "activities"][index % 3],
            "target_value": 100,
        },
        headers=headers,
    )
    assert r.status_code == 201


# --- N+1 regressions ---------------------------------------------------------

READ_BUDGETS = {
    "/api/auth/me": 1,
    "/api/stats/summary": 2,
    "/api/stats/score": 2,
    "/api/stats/recommendations": 2,
    "/api/stats/compare": 2,
    "/api/stats/dashboard": 2,
    "/api/stats/streak": 2,
    "/api/stats/calendar": 2,
    "/api/stats/grove": 2,
    "/api/insights": 3,
    "/api/achievements": 4,
    "/api/challenges": 12,
    "/api/challenges/points": 3,
    "/api/goals": 3,
    "/api/notifications": 2,
    "/api/activities": 2,
}


@pytest.mark.parametrize("path", READ_BUDGETS)
def test_read_endpoints_stay_within_their_query_budget(client, auth, path):
    for i in range(3):
        add_activity(client, auth, quantity=i + 1)
        add_goal(client, auth, i)
    client.get(path, headers=auth)  # warm the shared definitions
    assert queries_for(client, "GET", path, auth) <= READ_BUDGETS[path]


@pytest.mark.parametrize(
    "path", ["/api/goals", "/api/notifications", "/api/activities", "/api/challenges"]
)
def test_list_queries_do_not_grow_with_the_number_of_rows(client, auth, path):
    add_goal(client, auth, 0)
    add_activity(client, auth)
    client.get(path, headers=auth)
    few = queries_for(client, "GET", path, auth)

    for i in range(12):
        add_goal(client, auth, i)
        add_activity(client, auth, quantity=i + 1, date=date.today() - timedelta(days=i))
    client.get(path, headers=auth)
    assert queries_for(client, "GET", path, auth) == few


def test_logging_an_activity_does_not_query_per_goal(client, auth):
    for i in range(12):
        add_goal(client, auth, i)
    add_activity(client, auth)
    body = {"category": "water", "type": "tap", "quantity": 5}
    with count_queries(client) as statements:
        r = client.post("/api/activities", json=body, headers=auth)
    assert r.status_code == 201

    selects = [s for s in statements if s.startswith("SELECT")]
    assert len([s for s in selects if "FROM activities" in s]) == 1
    # The goal rows, plus the created/completed counters.
    assert len([s for s in selects if "FROM goals" in s]) == 2
    assert len(statements) <= 25


def test_batch_sync_cost_does_not_grow_per_item(client, auth):
    def batch(size):
        items = [
            {"category": "waste", "type": "compost", "quantity": n + 1}
            for n in range(size)
        ]
        return {"activities": items, "resend": False}

    client.post("/api/activities/batch", json=batch(5), headers=auth)
    small = queries_for(client, "POST", "/api/activities/batch", auth, json=batch(2))
    large = queries_for(client, "POST", "/api/activities/batch", auth, json=batch(40))
    # Drivers without bulk RETURNING may insert row by row; nothing else may
    # depend on the batch size.
    assert large - small <= 38


def test_scheduler_reads_activities_once_per_chunk(client):
    for i in range(6):
        assert register(client, email=f"s{i}@b.com").status_code == 201
    with count_queries(client) as statements, client.application.app_context():
        assert materialize_all() == 6
    reads = [s for s in statements if s.startswith("SELECT") and "FROM activities" in s]
    assert len(reads) == 1


# --- Dashboard bundle --------------------------------------------------------


@pytest.mark.parametrize("period", ["week", "month"])
def test_dashboard_matches_the_individual_endpoints(client, auth, period):
    today = date.today()
    for days_ago in (0, 1, 5, 9, 33, 45):
        add_activity(client, auth, quantity=days_ago + 3, date=today - timedelta(days=days_ago))
        add_activity(client, auth, "water", "tap", 40, today - timedelta(days=days_ago))

    bundle = client.get(f"/api/stats/dashboard?period={period}", headers=auth).get_json()
    assert set(bundle) == {"summary", "score", "recommendations", "compare"}
    for section, body in bundle.items():
        single = client.get(f"/api/stats/{section}?period={period}", headers=auth)
        assert body == single.get_json(), section


def test_dashboard_requires_login_and_validates_period(client, auth):
    assert client.get("/api/stats/dashboard").status_code == 401
    r = client.get("/api/stats/dashboard?period=year", headers=auth)
    assert r.status_code == 400


def test_dashboard_reflects_a_change_immediately_and_per_user(client, auth, other_auth):
    def total(headers):
        r = client.get("/api/stats/dashboard", headers=headers)
        assert r.headers["Cache-Control"] == "no-store"
        return r.get_json()["summary"]["total_co2_kg"]

    assert total(auth) == total(other_auth) == 0
    activity = add_activity(client, auth, quantity=10)
    assert total(auth) == pytest.approx(1.92)
    assert total(other_auth) == 0
    client.delete(f"/api/activities/{activity['id']}", headers=auth)
    assert total(auth) == 0


# --- Reference cache ---------------------------------------------------------


def test_cache_expires_and_can_be_invalidated():
    now = [0.0]
    cache = TTLCache(clock=lambda: now[0])
    calls = []

    def load():
        calls.append(1)
        return len(calls)

    assert [cache.get_or_load("k", load, ttl=10) for _ in range(3)] == [1, 1, 1]
    now[0] = 10.1
    assert cache.get_or_load("k", load, ttl=10) == 2
    cache.invalidate("k")
    assert cache.get_or_load("k", load, ttl=10) == 3


def test_cache_does_not_store_failures():
    cache = TTLCache()
    with pytest.raises(RuntimeError):
        cache.get_or_load("k", lambda: (_ for _ in ()).throw(RuntimeError()))
    assert cache.get_or_load("k", lambda: "ok") == "ok"


def test_cache_loads_once_under_concurrent_misses():
    cache = TTLCache()
    calls = []

    def slow():
        calls.append(1)
        time.sleep(0.05)
        return "value"

    threads = [
        threading.Thread(target=cache.get_or_load, args=("k", slow)) for _ in range(8)
    ]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert len(calls) == 1


def test_definition_edits_appear_after_invalidation(client, auth):
    client.get("/api/challenges", headers=auth)
    with client.application.app_context():
        db.session.query(Challenge).filter_by(code="daily_log").update({"title": "Edited"})
        db.session.commit()

    def title():
        items = client.get("/api/challenges", headers=auth).get_json()["challenges"]
        return next(c["title"] for c in items if c["code"] == "daily_log")

    assert title() == "Log an activity"
    with client.application.app_context():
        reference_cache().invalidate(DEFINITIONS_CACHE_KEY)
    # The code is the source of truth, so reloading also repairs the edit.
    assert title() == "Log an activity"
    with client.application.app_context():
        assert Challenge.query.filter_by(code="daily_log").one().title == "Log an activity"


def test_only_reference_data_is_cached(client, auth, other_auth):
    add_activity(client, auth)
    for headers in (auth, other_auth):
        for path in READ_BUDGETS:
            client.get(path, headers=headers)
    with client.application.app_context():
        keys = set(reference_cache()._entries)
    assert keys == {"achievement_definitions", "challenge_definitions"}


def test_options_are_publicly_cacheable_and_revalidate(client):
    first = client.get("/api/activities/options")
    assert first.headers["Cache-Control"] == "public, max-age=300"
    again = client.get(
        "/api/activities/options", headers={"If-None-Match": first.headers["ETag"]}
    )
    assert again.status_code == 304
    assert again.data == b""


# --- Per-request auth memo ---------------------------------------------------


def test_revocation_is_never_remembered_between_requests(client, auth):
    assert client.get("/api/goals", headers=auth).status_code == 200
    client.post("/api/auth/logout", headers=auth)
    assert client.get("/api/goals", headers=auth).status_code == 401


def test_token_version_change_takes_effect_on_the_next_request(client, auth):
    assert client.get("/api/goals", headers=auth).status_code == 200
    with client.application.app_context():
        User.query.first().token_version = 7
        db.session.commit()
    assert client.get("/api/goals", headers=auth).status_code == 401


def test_withdrawn_consent_blocks_the_next_request(client, auth):
    assert client.get("/api/goals", headers=auth).status_code == 200
    with client.application.app_context():
        User.query.first().policy_version = "old"
        db.session.commit()
    r = client.get("/api/goals", headers=auth)
    assert (r.status_code, r.get_json()["code"]) == (403, "consent_required")


# --- Batch sync --------------------------------------------------------------


def test_batch_keeps_result_order_and_skips_duplicates(client, auth):
    good = {"category": "water", "type": "tap", "quantity": 5}
    items = [good, {"category": "nope"}, good, {**good, "quantity": 6}, "text"]
    first = client.post(
        "/api/activities/batch", json={"activities": items}, headers=auth
    ).get_json()
    assert first["created"] == 2
    assert [r["ok"] for r in first["results"]] == [True, False, True, True, False]
    assert [r.get("duplicate") for r in first["results"]] == [False, None, True, False, None]
    assert first["results"][0]["activity"] == first["results"][2]["activity"]

    retry = client.post(
        "/api/activities/batch", json={"activities": items}, headers=auth
    ).get_json()
    assert retry["created"] == 0
    assert client.get("/api/activities", headers=auth).get_json()["total"] == 2


def test_failed_progress_update_does_not_leave_a_half_saved_activity(
    client, auth, monkeypatch
):
    def boom(*args):
        raise RuntimeError("progress failed")

    monkeypatch.setattr("app.activities.evaluate", boom)
    body = {"category": "water", "type": "tap", "quantity": 5}
    client.application.config["PROPAGATE_EXCEPTIONS"] = False
    assert client.post("/api/activities", json=body, headers=auth).status_code == 500
    with client.application.app_context():
        assert Activity.query.count() == 0


# --- Pagination, indexes, email ----------------------------------------------


@pytest.mark.parametrize("limit,offset", [(2, 0), (2, 4), (5, 0), (10, 0), (2, 50)])
def test_activity_total_is_exact_on_every_page(client, auth, limit, offset):
    for i in range(5):
        add_activity(client, auth, quantity=i + 1)
    r = client.get(f"/api/activities?limit={limit}&offset={offset}", headers=auth)
    assert r.get_json()["total"] == 5


def test_expected_indexes_exist(client):
    with client.application.app_context():
        inspector = inspect(db.engine)
        names = {
            table: {
                index["name"]
                for index in inspector.get_indexes(table)
                # PostgreSQL also lists the index behind a unique constraint.
                if not index.get("duplicates_constraint")
            }
            for table in ("activities", "notifications", "points_ledger")
        }
    assert names == {
        "activities": {"ix_activities_user_date", "ix_activities_user_category"},
        "notifications": {"ix_notifications_user_inbox"},
        "points_ledger": {"ix_points_ledger_user_created"},
    }


def test_notifications_are_not_duplicated_by_repeated_generation(client, auth):
    add_activity(client, auth)
    with client.application.app_context():
        materialize_all()
        before = Notification.query.count()
        materialize_all()
        assert Notification.query.count() == before


def test_slow_smtp_does_not_delay_the_response(client, monkeypatch):
    release = threading.Event()
    delivered = threading.Event()

    class SlowSMTP:
        def __init__(self, *args, **kwargs):
            release.wait(5)

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def starttls(self, **kwargs):
            pass

        def send_message(self, msg):
            delivered.set()

    monkeypatch.setattr(email_service.smtplib, "SMTP", SlowSMTP)
    client.application.config.update(MAIL_SERVER="smtp.invalid", MAIL_SUPPRESS_SEND=False)
    assert register(client).status_code == 201
    r = client.post("/api/auth/forgot-password", json={"email": "a@b.com"})
    assert r.status_code == 200
    assert not delivered.is_set()
    release.set()
    assert delivered.wait(5)
