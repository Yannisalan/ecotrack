"""Versioned consent helpers shared by auth, the API gate, and tests."""
from __future__ import annotations

import hashlib

from flask import current_app, jsonify, request

from .extensions import db
from .models import Consent
from .timeutil import utcnow


def current_policy_version():
    return current_app.config.get("POLICY_VERSION", "2026-10-21")


def has_current_consent(user, version=None):
    """True when the user accepted the *current* policy version.

    Legacy accounts created before the ``consents`` table existed are accepted
    only when they explicitly recorded the same policy version in
    ``users.policy_version``. Accounts with ``terms_accepted=False`` are never
    treated as consented: consent is never fabricated.
    """
    if user is None:
        return False
    version = version or current_policy_version()
    if not user.terms_accepted:
        return False
    # ``record_consent`` always writes these columns together with the audit
    # row, and legacy accounts have only the columns, so they are decisive and
    # the ``consents`` table does not need to be read on every request.
    return user.policy_version == version


def record_consent(user, version=None, ip=None, user_agent=None):
    """Insert an idempotent consent row and update the legacy columns."""
    version = version or current_policy_version()
    now = utcnow()
    user.terms_accepted = True
    user.terms_accepted_at = now
    user.policy_version = version

    existing = Consent.query.filter_by(
        user_id=user.id, policy_version=version
    ).first()
    if existing is None:
        db.session.add(
            Consent(
                user_id=user.id,
                policy_version=version,
                accepted_at=now,
                ip_hash=_hash_ip(ip or _client_ip()),
                user_agent=(user_agent or request.headers.get("User-Agent", ""))[:255]
                or None,
            )
        )


def _client_ip():
    try:
        return request.remote_addr
    except RuntimeError:  # outside a request context
        return None


def _hash_ip(ip):
    if not ip:
        return None
    # Salt with the JWT secret so a database leak cannot be rainbow-tabled
    # back to an address. The hash is for abuse investigation, not tracking.
    salt = str(current_app.config.get("JWT_SECRET_KEY", ""))
    return hashlib.sha256(f"{salt}:{ip}".encode("utf-8")).hexdigest()


def consent_required_response():
    return (
        jsonify(
            error=(
                "Please review and accept the current Terms and Privacy Policy "
                "to continue."
            ),
            code="consent_required",
            policy_version=current_policy_version(),
        ),
        403,
    )
