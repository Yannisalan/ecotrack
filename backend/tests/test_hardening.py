"""Regression tests for the production-hardening pass.

These cover the behaviour that used to be missing or client-trusted:
consent gating, per-user timezones, password-reset email, logout revocation,
goal progress, and malformed offline-sync input.
"""
from datetime import date, datetime, timedelta
from zoneinfo import ZoneInfo

from conftest import add_activity, register


def _login(client, email="a@b.com", password="secret123"):
    r = client.post("/api/auth/login", json={"email": email, "password": password})
    assert r.status_code == 200, r.get_json()
    return {"Authorization": f"Bearer {r.get_json()['access_token']}"}


# --------------------------------------------------------------- consent

def test_consent_gate_blocks_legacy_account_until_accepted(client):
    from app.extensions import db
    from app.models import User

    # A pre-existing account that never recorded affirmative consent.
    with client.application.app_context():
        user = User(name="Legacy", email="legacy@b.com")
        user.set_password("secret123")
        db.session.add(user)
        db.session.commit()

    headers = _login(client, "legacy@b.com")
    blocked = client.get("/api/stats/streak", headers=headers)
    assert blocked.status_code == 403
    body = blocked.get_json()
    assert body["code"] == "consent_required"
    assert body["policy_version"]

    # Consent cannot be fabricated by sending a falsy value.
    assert client.post(
        "/api/auth/consent", json={"accepted": False}, headers=headers
    ).status_code == 400

    accepted = client.post(
        "/api/auth/consent",
        json={"accepted": True, "policy_version": body["policy_version"]},
        headers=headers,
    )
    assert accepted.status_code == 200
    assert client.get("/api/stats/streak", headers=headers).status_code == 200


def test_consent_response_and_audit_row(client):
    from app.models import Consent
    from app.consent import current_policy_version

    r = register(client, email="audit@b.com")
    assert r.get_json()["consent"] == {
        "accepted": True,
        "policy_version": current_policy_version(),
    }
    with client.application.app_context():
        assert Consent.query.count() == 1
        row = Consent.query.first()
        assert row.policy_version == current_policy_version()
        assert row.accepted_at is not None
        assert len(row.ip_hash or "") == 64


# ---------------------------------------------------------------- timezone

def test_registration_accepts_and_validates_timezone(client):
    r = client.post(
        "/api/auth/register",
        json={
            "name": "TZ",
            "email": "tz@b.com",
            "password": "secret123",
            "terms_accepted": True,
            "timezone": "Asia/Kolkata",
        },
    )
    assert r.status_code == 201
    assert r.get_json()["user"]["timezone"] == "Asia/Kolkata"

    bad = client.post(
        "/api/auth/register",
        json={
            "name": "TZ",
            "email": "tz2@b.com",
            "password": "secret123",
            "terms_accepted": True,
            "timezone": "Mars/Olympus_Mons",
        },
    )
    assert bad.status_code == 400


def test_timezone_update_is_validated(client, auth):
    assert client.patch(
        "/api/auth/timezone", json={"timezone": "Nope/Nope"}, headers=auth
    ).status_code == 400
    ok = client.patch(
        "/api/auth/timezone", json={"timezone": "Asia/Kolkata"}, headers=auth
    )
    assert ok.status_code == 200
    assert ok.get_json()["user"]["timezone"] == "Asia/Kolkata"


def test_activity_default_date_uses_the_users_timezone(client):
    """A log without a date belongs to the user's local calendar day."""
    r = client.post(
        "/api/auth/register",
        json={
            "name": "TZ",
            "email": "kiritimati@b.com",
            "password": "secret123",
            "terms_accepted": True,
            "timezone": "Pacific/Kiritimati",
        },
    )
    assert r.status_code == 201
    headers = {"Authorization": f"Bearer {r.get_json()['access_token']}"}

    expected = datetime.now(ZoneInfo("Pacific/Kiritimati")).date()
    activity = add_activity(client, headers)
    assert activity["date"] == expected.isoformat()


# ---------------------------------------------------- password-reset email

def test_password_reset_email_is_delivered_to_the_outbox(client):
    from app.email_service import clear_outbox

    clear_outbox()
    register(client, email="reset@b.com")
    clear_outbox()
    r = client.post("/api/auth/forgot-password", json={"email": "reset@b.com"})
    assert r.status_code == 200
    # The suite enables RESET_TOKEN_IN_RESPONSE for other tests; email is
    # still the delivery channel used by production.
    from app.email_service import outbox

    assert any(
        m["to"] == "reset@b.com" and "Reset" in m["subject"] for m in outbox
    )


# ------------------------------------------------------------------ logout

def test_logout_revokes_the_access_token(client, auth):
    assert client.get("/api/auth/me", headers=auth).status_code == 200
    assert client.post("/api/auth/logout", headers=auth).status_code == 200
    assert client.get("/api/auth/me", headers=auth).status_code == 401


def test_logout_with_expired_access_still_revokes_refresh(client):
    """A stale access token must not stop the refresh token from being revoked."""
    from datetime import timedelta

    from flask_jwt_extended import create_access_token

    r = register(client, email="expired@b.com")
    body = r.get_json()
    refresh = body["refresh_token"]

    with client.application.app_context():
        expired = create_access_token(
            identity=str(body["user"]["id"]),
            expires_delta=timedelta(seconds=-1),
        )

    logged_out = client.post(
        "/api/auth/logout",
        json={"refresh_token": refresh},
        headers={"Authorization": f"Bearer {expired}"},
    )
    assert logged_out.status_code == 200

    # The refresh token is blocklisted even though the access token was stale.
    assert client.post(
        "/api/auth/refresh", json={"refresh_token": refresh}
    ).status_code == 401


# ------------------------------------------------------------- goals/input

def test_goal_rejects_client_awarded_completion(client, auth):
    r = client.post("/api/goals", json={
        "title": "Cut CO2",
        "metric": "co2",
        "target_value": 100,
        "current_value": 999,
    }, headers=auth)
    assert r.status_code == 400
    r = client.post("/api/goals", json={
        "title": "Cut CO2",
        "metric": "co2",
        "target_value": 100,
        "status": "completed",
    }, headers=auth)
    assert r.status_code == 400


def test_at_most_goal_completes_only_after_its_window(client, auth):
    yesterday = date.today() - timedelta(days=1)
    r = client.post("/api/goals", json={
        "title": "Low CO2",
        "metric": "co2",
        "target_value": 1000,
        "start_date": (yesterday - timedelta(days=6)).isoformat(),
        "end_date": yesterday.isoformat(),
    }, headers=auth)
    assert r.status_code == 201
    assert r.get_json()["status"] == "completed"
    assert r.get_json()["direction"] == "at_most"


def test_batch_item_that_is_not_an_object_is_reported_not_500(client, auth):
    r = client.post("/api/activities/batch", json={
        "activities": ["not-an-object", {"category": "transport", "type": "bus",
                                         "quantity": 5}],
    }, headers=auth)
    assert r.status_code == 200
    body = r.get_json()
    assert body["created"] == 1
    assert body["results"][0]["ok"] is False
    assert body["results"][1]["ok"] is True


def test_ready_endpoint_checks_the_database(client):
    r = client.get("/api/ready")
    assert r.status_code == 200
    assert r.get_json() == {"status": "ready"}
    # Liveness stays cheap and independent of the database.
    assert client.get("/api/health").get_json() == {"status": "ok"}


def test_requests_carry_a_correlation_id(client):
    r = client.get("/api/health")
    assert len(r.headers.get("X-Request-ID", "")) == 12
