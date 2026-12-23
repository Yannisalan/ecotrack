import os

from flask import Flask, jsonify, request
from flask_jwt_extended import get_jwt_identity, verify_jwt_in_request
from werkzeug.middleware.proxy_fix import ProxyFix

from config import Config
from .extensions import db, jwt, cors, limiter, migrate


def create_app(config_class=Config):
    app = Flask(__name__)
    app.config.from_object(config_class)

    # Correlation ids and request logging (never bodies, query strings, or
    # personal data).
    from .logging_config import configure_logging

    configure_logging(app)

    # Trust only the configured number of reverse proxies.
    hops = int(app.config.get("PROXY_FIX_HOPS") or 0)

    if hops < 0:
        raise ValueError("PROXY_FIX_HOPS cannot be negative.")

    if hops:
        app.wsgi_app = ProxyFix(
            app.wsgi_app,
            x_for=hops,
            x_proto=hops,
            x_host=hops,
            x_port=hops,
        )
    else:
        app.logger.info(
            "PROXY_FIX_HOPS=0: X-Forwarded-For is not trusted, "
            "so rate limits are keyed on the direct peer address."
        )

    # Rate-limit storage diagnostics.
    storage_uri = str(
        app.config.get("RATELIMIT_STORAGE_URI") or "memory://"
    )

    if storage_uri.strip().lower().startswith("memory"):
        workers = (os.getenv("WEB_CONCURRENCY") or "1").strip()

        try:
            worker_count = int(workers)
        except ValueError:
            worker_count = 1

        message = (
            "RATELIMIT_STORAGE_URI is 'memory://': rate limits are "
            "counted per process and reset on every restart. "
            "With %d worker(s), each worker keeps its own counters. "
            "Configure a shared store before running multiple workers."
        ) % worker_count

        if worker_count > 1:
            app.logger.warning(message)
        else:
            app.logger.info(message)

    # Initialize extensions.
    db.init_app(app)
    jwt.init_app(app)
    # Alembic migrations are the only supported way to change the schema.
    # Tests build a throwaway SQLite schema explicitly (see tests/conftest.py).
    migrate.init_app(app, db)

    # Flask-Limiter is a module-level singleton.
    limiter.enabled = bool(
        app.config.get("RATELIMIT_ENABLED", True)
    )

    if limiter.enabled and app.config.get("RATELIMIT_DEFAULT"):
        limiter.limit_manager.set_default_limits([])

    limiter.init_app(app)

    # Configure CORS for API routes. Exact origins only; a development
    # localhost regex (when configured) is appended as a regex entry, which
    # Flask-CORS recognises by its regex metacharacters.
    cors_origins = list(app.config.get("CORS_ORIGINS") or [])
    cors_regex = app.config.get("CORS_ORIGIN_REGEX")
    if cors_regex:
        cors_origins.append(cors_regex)

    cors.init_app(
        app,
        resources={
            r"/api/*": {
                "origins": cors_origins,
            }
        },
        allow_headers=[
            "Content-Type",
            "Authorization",
            "X-Client-Platform",
        ],
        methods=[
            "GET",
            "POST",
            "PUT",
            "PATCH",
            "DELETE",
            "OPTIONS",
        ],
        supports_credentials=True,
    )

    from .cache import init_reference_cache

    init_reference_cache(app)

    # Register application blueprints.
    from .auth import auth_bp
    from .activities import activities_bp
    from .stats import stats_bp
    from .achievements import achievements_bp
    from .goals import goals_bp
    from .reports import reports_bp
    from .challenges import challenges_bp
    from .notifications import notifications_bp
    from .insights import insights_bp

    app.register_blueprint(auth_bp)
    app.register_blueprint(activities_bp)
    app.register_blueprint(stats_bp)
    app.register_blueprint(achievements_bp)
    app.register_blueprint(goals_bp)
    app.register_blueprint(reports_bp)
    app.register_blueprint(challenges_bp)
    app.register_blueprint(notifications_bp)
    app.register_blueprint(insights_bp)

    # Health checks. ``/api/health`` is a liveness probe (process is up);
    # ``/api/ready`` also verifies the database connection (readiness).
    @app.get("/api/health")
    def health():
        return jsonify(status="ok")

    @app.get("/api/ready")
    def ready():
        from sqlalchemy import text

        try:
            db.session.execute(text("SELECT 1"))
        except Exception:
            db.session.rollback()
            app.logger.exception("Readiness check failed: database unavailable")
            return jsonify(status="unavailable"), 503
        return jsonify(status="ready")

    # Consent gate: an authenticated user must have accepted the current
    # policy before using product endpoints. Authentication endpoints stay
    # reachable so a user can accept, log out, reset a password, or delete the
    # account without first granting fresh consent.
    consent_exempt_prefixes = (
        "/api/auth/",
        "/api/health",
        "/api/ready",
        "/api/activities/options",
    )

    @app.before_request
    def require_current_consent():
        if request.method == "OPTIONS":
            return None
        path = request.path or ""
        if not path.startswith("/api/"):
            return None
        if any(path.startswith(prefix) for prefix in consent_exempt_prefixes):
            return None

        # Public endpoints remain public: an anonymous request has no identity
        # to check. Invalid/expired tokens are rejected by the JWT handlers.
        try:
            verify_jwt_in_request(optional=True)
            identity = get_jwt_identity()
        except Exception:
            return None
        if identity is None:
            return None

        from .consent import consent_required_response, has_current_consent
        from .models import User

        try:
            user = db.session.get(User, int(identity))
        except (TypeError, ValueError):
            return None
        if user is None:
            # Deleted users are rejected by the JWT blocklist loader; do not
            # turn that into a consent response.
            return None
        if not has_current_consent(user):
            return consent_required_response()
        return None

    # Centralized JSON error handling.
    from .errors import (
        register_error_handlers,
        MSG_UNAUTHORIZED,
    )

    register_error_handlers(app)

    # Security headers.
    @app.after_request
    def security_headers(resp):
        resp.headers.setdefault(
            "X-Content-Type-Options", "nosniff"
        )
        resp.headers.setdefault("X-Frame-Options", "DENY")

        resp.headers.setdefault(
            "Content-Security-Policy",
            "default-src 'none'; frame-ancestors 'none'; base-uri 'none'",
        )

        resp.headers.setdefault(
            "Referrer-Policy", "no-referrer"
        )
        # Private by default; only public reference data opts in to caching.
        resp.headers.setdefault("Cache-Control", "no-store")

        # Apply HSTS only to HTTPS requests recognized by Flask.
        # ProxyFix must be configured correctly for this to work
        # behind a reverse proxy.
        if (
            request.is_secure
            and "Strict-Transport-Security" not in resp.headers
        ):
            resp.headers["Strict-Transport-Security"] = (
                "max-age=31536000; includeSubDomains"
            )

        return resp

    # JWT error handlers.
    @jwt.unauthorized_loader
    def missing_token(reason):
        return jsonify(error=MSG_UNAUTHORIZED), 401

    @jwt.invalid_token_loader
    def invalid_token(reason):
        return jsonify(error=MSG_UNAUTHORIZED), 401

    @jwt.expired_token_loader
    def expired_token(jwt_header, jwt_payload):
        return jsonify(error=MSG_UNAUTHORIZED), 401

    @jwt.token_in_blocklist_loader
    def is_token_revoked(jwt_header, jwt_payload):
        # The consent gate and @jwt_required both verify the same token within
        # one request. Remember the answer on the request itself (never beyond
        # it), so the second check does not repeat the database work.
        jti = jwt_payload.get("jti")
        verdicts = request.environ.setdefault("ecotrack.token_verdicts", {})

        if jti is None or jti not in verdicts:
            verdict = _check_revoked(jwt_payload)
            if jti is None:
                return verdict
            verdicts[jti] = verdict
        return verdicts[jti]

    def _check_revoked(jwt_payload):
        from .models import TokenBlocklist, User

        jti = jwt_payload.get("jti")
        blocked = (
            db.session.query(TokenBlocklist.id)
            .filter(TokenBlocklist.jti == jti)
            .exists()
        )

        # Password changes and resets invalidate older tokens.
        sub = jwt_payload.get("sub")

        if not sub:
            return bool(jti and db.session.query(blocked).scalar())

        try:
            uid = int(sub)
        except (TypeError, ValueError):
            return True

        # The user and the blocklist are read together in one round trip.
        row = db.session.query(User, blocked).filter(User.id == uid).first()

        # Reject tokens belonging to deleted users.
        if row is None:
            return True

        user, jti_revoked = row

        # The session only holds weak references. Keeping this one for the
        # rest of the request lets later User lookups reuse the loaded row.
        request.environ["ecotrack.user"] = user

        if jti_revoked:
            return True

        # Tokens issued before the tv claim existed default to version 0.
        tv = jwt_payload.get("tv", 0)

        try:
            return int(tv) != int(user.token_version or 0)
        except (TypeError, ValueError):
            return True

    @jwt.revoked_token_loader
    def revoked_token(jwt_header, jwt_payload):
        return jsonify(error=MSG_UNAUTHORIZED), 401

    # Initialize models and perform startup checks/maintenance.
    # Schema changes must be handled through database migrations.
    with app.app_context():
        from . import models  # noqa: F401

        # Refuse to serve production traffic as the schema owner/superuser.
        from .db_guard import verify_runtime_db_role

        verify_runtime_db_role(app)

        # Skip database maintenance during tests because test fixtures
        # explicitly initialize their own temporary database schemas.
        if not app.config.get("TESTING"):
            from .maintenance import prune_expired_tokens

            try:
                prune_expired_tokens()
            except Exception:
                db.session.rollback()
                app.logger.exception("Startup token prune failed")

    # Start the scheduler only when explicitly enabled.
    if (
        app.config.get("ENABLE_SCHEDULER")
        and not app.config.get("TESTING")
    ):
        from .scheduler import start_scheduler

        start_scheduler(app)

    return app
