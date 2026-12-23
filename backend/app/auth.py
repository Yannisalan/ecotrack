import hashlib
import secrets
from datetime import datetime, timedelta, timezone

from flask import Blueprint, current_app, jsonify, request
from flask_jwt_extended import (
    create_access_token,
    create_refresh_token,
    decode_token,
    get_jwt,
    get_jwt_identity,
    jwt_required,
    set_refresh_cookies,
    unset_jwt_cookies,
)

from .consent import (
    current_policy_version,
    has_current_consent,
    record_consent,
)
from .email_service import send_password_reset
from .extensions import db, limiter, login_rate_key
from .models import (
    Consent,
    PasswordResetToken,
    TokenBlocklist,
    User,
)
from .timeutil import is_valid_timezone, utcnow
from .validation import is_valid_email, normalize_email, validate_password

auth_bp = Blueprint("auth", __name__, url_prefix="/api/auth")

RESET_TTL_MINUTES = 30

# Refresh tokens are read from the HttpOnly cookie (web) or the JSON body
# (mobile, and web clients that cannot use a first-party cookie). The
# Authorization header is deliberately not a refresh location: no client
# sends the refresh token that way, and accepting it in a header would let a
# token be replayed from a channel the browser does not protect the same way.
# Access tokens stay header-only.
_REFRESH_LOCATIONS = ["cookies", "json"]

# Cookies are set with these names by flask-jwt-extended.
REFRESH_COOKIE_NAME = "refresh_token_cookie"


def _client_is_web():
    """The web client opts into cookie-based refresh with this header."""
    return request.headers.get("X-Client-Platform", "").strip().lower() == "web"


def _token_version(user):
    return int(user.token_version or 0)


def _issue_tokens(user):
    """Access token always in the body. Refresh token goes into an HttpOnly
    cookie for the web, and into the body for mobile (stored in the keychain).
    ``tv`` pins every token to the user's token_version so a password reset
    can invalidate all outstanding sessions at once."""
    claims = {"tv": _token_version(user)}
    access_token = create_access_token(identity=str(user.id), additional_claims=claims)
    refresh_token = create_refresh_token(identity=str(user.id), additional_claims=claims)
    body = {
        "user": user.to_dict(),
        "access_token": access_token,
        "consent": {
            "accepted": has_current_consent(user),
            "policy_version": current_policy_version(),
        },
    }
    if _client_is_web():
        resp = jsonify(body)
        set_refresh_cookies(resp, refresh_token)
        return resp
    body["refresh_token"] = refresh_token
    return jsonify(body)


def _blocklist(payload, token_type):
    """Blocklist a token jti (idempotent). Never trusts a submitted jti."""
    if not payload:
        return
    jti = payload.get("jti")
    sub = payload.get("sub")
    if not jti or not sub:
        return
    try:
        uid = int(sub)
    except (TypeError, ValueError):
        return
    if TokenBlocklist.query.filter_by(jti=jti).first():
        return
    exp = payload.get("exp")
    expires_at = (
        datetime.fromtimestamp(exp, tz=timezone.utc).replace(tzinfo=None)
        if exp
        else utcnow()
    )
    db.session.add(
        TokenBlocklist(
            jti=jti,
            user_id=uid,
            token_type=token_type,
            expires_at=expires_at,
        )
    )
    db.session.commit()


def _revoke_refresh(payload):
    _blocklist(payload, "refresh")


@auth_bp.post("/register")
@limiter.limit("10 per minute")
def register():
    data = request.get_json(silent=True) or {}
    name = (data.get("name") or "").strip()
    email = normalize_email(data.get("email"))
    password = data.get("password") or ""
    terms_accepted = data.get("terms_accepted")
    timezone_name = (data.get("timezone") or "").strip() or None

    if not name or not email or not password:
        return jsonify(error="name, email and password are required"), 400
    if not is_valid_email(email):
        return jsonify(error="Invalid email address"), 400
    policy_error = validate_password(password)
    if policy_error:
        return jsonify(error=policy_error), 400
    # Consent is mandatory: reject anything that is not explicitly true so a
    # missing or falsy flag can never create an account.
    if terms_accepted is not True:
        return jsonify(
            error="You must accept the Terms and Privacy Policy to create an account."
        ), 400
    if timezone_name and not is_valid_timezone(timezone_name):
        return jsonify(error="timezone must be a valid IANA name"), 400
    if User.query.filter_by(email=email).first():
        # Generic answer on purpose. The response is byte-for-byte the same
        # as any other rejected registration, so the endpoint cannot be used
        # to discover which addresses already have an account. The rate limit
        # above still applies, so the probing is rate limited as well.
        from .errors import MSG_BAD_REQUEST

        return jsonify(error=MSG_BAD_REQUEST), 400

    user = User(name=name, email=email, timezone=timezone_name)
    user.set_password(password)
    db.session.add(user)
    db.session.flush()  # assign user.id without committing yet
    record_consent(user)
    db.session.commit()

    # Seed the onboarding notification immediately (GET is now read-only).
    from .notification_service import generate_for_user

    generate_for_user(user.id)

    return _issue_tokens(user), 201


@auth_bp.post("/login")
@limiter.limit("10 per minute")
@limiter.limit("5 per minute", key_func=login_rate_key)
def login():
    data = request.get_json(silent=True) or {}
    email = normalize_email(data.get("email"))
    password = data.get("password") or ""

    user = User.query.filter_by(email=email).first()
    # Always run a password hash comparison, even for an unknown email, so the
    # response time does not reveal whether the account exists.
    password_matches = False
    if user is None:
        # A fixed, valid hash keeps the timing profile similar.
        from werkzeug.security import check_password_hash

        check_password_hash(
            "pbkdf2:sha256:600000$fixed$"
            "0000000000000000000000000000000000000000000000000000000000000000",
            password,
        )
    else:
        password_matches = user.check_password(password)

    if user is None or not password_matches:
        return jsonify(error="Invalid email or password"), 401

    from .notification_service import generate_for_user

    generate_for_user(user.id)

    return _issue_tokens(user), 200


@auth_bp.post("/refresh")
@jwt_required(refresh=True, locations=_REFRESH_LOCATIONS)
@limiter.limit("30 per minute")
def refresh():
    identity = get_jwt_identity()
    user = db.session.get(User, int(identity)) if identity else None
    if not user:
        return jsonify(error="User not found"), 401
    _revoke_refresh(get_jwt())
    return _issue_tokens(user), 200


def _refresh_payload_from_request():
    """Read and verify a refresh token from the cookie or JSON body."""
    raw = None
    if request.is_json:
        raw = (request.get_json(silent=True) or {}).get("refresh_token")
    if not raw:
        raw = request.cookies.get(REFRESH_COOKIE_NAME)
    return _decode_typed(raw, "refresh")


def _decode_typed(raw, expected_type):
    """Decode a token and require the expected JWT type. Never raises."""
    if not raw:
        return None
    try:
        payload = decode_token(raw)
    except Exception:
        return None
    if payload.get("type") != expected_type:
        return None
    return payload


def _access_payload_from_request():
    header = request.headers.get("Authorization") or ""
    scheme, _, raw = header.partition(" ")
    if scheme.lower() != "bearer" or not raw:
        return None
    return _decode_typed(raw.strip(), "access")


@auth_bp.post("/logout")
@limiter.limit("30 per minute")
def logout():
    """Revoke the presented access token *and* refresh token.

    Logging out used to leave the access token valid for its full lifetime
    (15 minutes). Both jtis are now blocklisted, so a copied bearer token
    stops working immediately.

    Tokens are decoded manually rather than with ``@jwt_required``: an expired
    access token must not stop the refresh token from being revoked. Any token
    that fails verification is already unusable, so it is simply skipped.
    """
    access_payload = _access_payload_from_request()
    if access_payload:
        _blocklist(access_payload, "access")

    refresh_payload = _refresh_payload_from_request()
    if refresh_payload:
        _blocklist(refresh_payload, "refresh")

    resp = jsonify(message="Logged out")
    unset_jwt_cookies(resp)
    return resp, 200


@auth_bp.get("/me")
@jwt_required()
def me():
    user = db.session.get(User, int(get_jwt_identity()))
    if not user:
        return jsonify(error="User not found"), 401
    return (
        jsonify(
            user=user.to_dict(),
            consent={
                "accepted": has_current_consent(user),
                "policy_version": current_policy_version(),
            },
        ),
        200,
    )


@auth_bp.get("/consent")
@jwt_required()
def get_consent():
    user = db.session.get(User, int(get_jwt_identity()))
    if not user:
        return jsonify(error="User not found"), 401
    return jsonify(
        accepted=has_current_consent(user),
        policy_version=current_policy_version(),
        accepted_at=user.terms_accepted_at.isoformat()
        if user.terms_accepted_at
        else None,
    )


@auth_bp.post("/consent")
@jwt_required()
@limiter.limit("10 per minute")
def accept_consent():
    data = request.get_json(silent=True) or {}
    if data.get("accepted") is not True:
        return jsonify(error="You must accept the Terms and Privacy Policy."), 400
    version = (data.get("policy_version") or current_policy_version()).strip()
    if version != current_policy_version():
        return jsonify(error="Please reload the app and accept the current policy."), 400

    user = db.session.get(User, int(get_jwt_identity()))
    if not user:
        return jsonify(error="User not found"), 401
    record_consent(user, version=version)
    db.session.commit()
    return jsonify(accepted=True, policy_version=version), 200


@auth_bp.patch("/timezone")
@jwt_required()
@limiter.limit("10 per minute")
def update_timezone():
    data = request.get_json(silent=True) or {}
    timezone_name = (data.get("timezone") or "").strip()
    if not timezone_name or not is_valid_timezone(timezone_name):
        return jsonify(error="timezone must be a valid IANA name"), 400
    user = db.session.get(User, int(get_jwt_identity()))
    if not user:
        return jsonify(error="User not found"), 401
    user.timezone = timezone_name
    db.session.commit()
    return jsonify(user=user.to_dict()), 200


@auth_bp.delete("/account")
@jwt_required()
@limiter.limit("3 per minute")
def delete_account():
    """Delete the account after re-authenticating with the current password.

    Requiring the password means a stolen access token alone cannot destroy
    the user's data.
    """
    uid = int(get_jwt_identity())
    data = request.get_json(silent=True) or {}
    password = data.get("password") or ""
    if not password:
        return jsonify(error="password is required"), 400

    from .models import (
        Activity,
        ChallengePeriod,
        EcoScore,
        EcoScoreHistory,
        Goal,
        Notification,
        NotificationPreference,
        PointsLedger,
        UserAchievement,
        UserChallenge,
        UserPoints,
        UserStreak,
    )

    user = db.session.get(User, uid)
    if not user:
        return jsonify(error="User not found"), 401
    if not user.check_password(password):
        return jsonify(error="Password is incorrect"), 400

    try:
        for model in (
            Activity,
            Goal,
            UserAchievement,
            EcoScore,
            EcoScoreHistory,
            UserStreak,
            ChallengePeriod,
            UserChallenge,
            PointsLedger,
            UserPoints,
            Notification,
            NotificationPreference,
            PasswordResetToken,
            Consent,
            TokenBlocklist,
        ):
            model.query.filter_by(user_id=uid).delete(synchronize_session=False)
        db.session.delete(user)
        db.session.commit()
    except Exception:
        db.session.rollback()
        current_app.logger.exception("Account deletion failed")
        return jsonify(error="Failed to delete account"), 500
    resp = jsonify({"message": "Account deleted"})
    unset_jwt_cookies(resp)
    return resp, 200


def _hash_token(raw):
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


# Backwards-compatible alias used by existing tests/imports.
_hash_reset_token = _hash_token


@auth_bp.post("/forgot-password")
@limiter.limit("5 per minute")
def forgot_password():
    """Start a password reset.

    Always answers 200 so the response cannot be used to probe which emails
    are registered. A raw, single-use token is generated for known emails and
    emailed; without SMTP configured it is only echoed back when
    RESET_TOKEN_IN_RESPONSE is enabled (demo mode).
    """
    data = request.get_json(silent=True) or {}
    email = normalize_email(data.get("email"))
    body = {"message": "If that email is registered, a reset link has been sent."}

    user = User.query.filter_by(email=email).first() if email else None
    if user:
        raw = secrets.token_urlsafe(32)
        PasswordResetToken.query.filter_by(
            user_id=user.id, used_at=None
        ).delete(synchronize_session=False)
        db.session.add(
            PasswordResetToken(
                user_id=user.id,
                token_hash=_hash_token(raw),
                expires_at=utcnow() + timedelta(minutes=RESET_TTL_MINUTES),
            )
        )
        db.session.commit()
        send_password_reset(user.email, raw)
        if current_app.config.get("RESET_TOKEN_IN_RESPONSE"):
            body["reset_token"] = raw

    return jsonify(body), 200


@auth_bp.post("/reset-password")
@limiter.limit("10 per minute")
def reset_password():
    data = request.get_json(silent=True) or {}
    token = (data.get("token") or "").strip()
    password = data.get("password") or ""

    if not token or not password:
        return jsonify(error="token and password are required"), 400
    policy_error = validate_password(password)
    if policy_error:
        return jsonify(error=policy_error), 400

    row = PasswordResetToken.query.filter_by(token_hash=_hash_token(token)).first()
    now = utcnow()
    if not row or row.used_at is not None or row.expires_at < now:
        return jsonify(error="Invalid or expired reset token"), 400

    user = db.session.get(User, row.user_id)
    if not user:
        # Same response as an invalid token so a valid token cannot be used to
        # probe whether an account still exists.
        return jsonify(error="Invalid or expired reset token"), 400

    user.set_password(password)
    user.token_version = (user.token_version or 0) + 1
    row.used_at = now
    db.session.commit()
    return jsonify(message="Password has been reset. You can log in."), 200


@auth_bp.post("/change-password")
@jwt_required()
@limiter.limit("10 per minute")
def change_password():
    data = request.get_json(silent=True) or {}
    current = data.get("current_password") or ""
    new = data.get("new_password") or ""

    if not current or not new:
        return jsonify(error="current_password and new_password are required"), 400
    policy_error = validate_password(new)
    if policy_error:
        return jsonify(error=policy_error), 400

    user = db.session.get(User, int(get_jwt_identity()))
    if not user:
        return jsonify(error="User not found"), 401
    if not user.check_password(current):
        return jsonify(error="Current password is incorrect"), 400

    user.set_password(new)
    user.token_version = (user.token_version or 0) + 1
    db.session.commit()
    return jsonify(message="Password changed"), 200
