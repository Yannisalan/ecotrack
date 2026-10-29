import os

from flask import Flask, jsonify, request
from sqlalchemy import text
from werkzeug.middleware.proxy_fix import ProxyFix

from config import Config
from .extensions import db, jwt, cors, limiter


def create_app(config_class=Config):
    app = Flask(__name__)
    app.config.from_object(config_class)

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

    # Flask-Limiter is a module-level singleton.
    limiter.enabled = bool(
        app.config.get("RATELIMIT_ENABLED", True)
    )

    if limiter.enabled and app.config.get("RATELIMIT_DEFAULT"):
        limiter.limit_manager.set_default_limits([])

    limiter.init_app(app)

    # Configure CORS for API routes.
    cors.init_app(
        app,
        resources={
            r"/api/*": {
                "origins": app.config["CORS_ORIGINS"],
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

    # Health check.
    @app.get("/api/health")
    def health():
        return jsonify(status="ok")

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
        from .models import TokenBlocklist, User

        jti = jwt_payload.get("jti")
        jti_revoked = False

        if jti:
            jti_revoked = (
                db.session.query(TokenBlocklist.id)
                .filter_by(jti=jti)
                .first()
                is not None
            )

        if jti_revoked:
            return True

        # Password changes and resets invalidate older tokens
        # by incrementing users.token_version.
        sub = jwt_payload.get("sub")

        if not sub:
            return False

        try:
            user = db.session.get(User, int(sub))
        except (TypeError, ValueError):
            return True

        if user is None:
            return False

        # Tokens issued before the tv claim existed default to version 0.
        tv = jwt_payload.get("tv", 0)

        try:
            return int(tv) != int(user.token_version or 0)
        except (TypeError, ValueError):
            return True

    @jwt.revoked_token_loader
    def revoked_token(jwt_header, jwt_payload):
        return jsonify(error=MSG_UNAUTHORIZED), 401

    # Initialize database tables and perform startup maintenance.
    with app.app_context():
        from . import models  # noqa: F401

        db.create_all()

        # TEMPORARY DATABASE DIAGNOSTICS.
        # Remove this block after confirming the production database.
        if db.engine.dialect.name == "postgresql":
            result = db.session.execute(
                text(
                    """
                    SELECT
                        current_database() AS database_name,
                        current_schema() AS schema_name,
                        current_user AS database_user,
                        inet_server_addr() AS server_address
                    """
                )
            ).mappings().one()

            app.logger.warning(
                "DATABASE DIAGNOSTIC: database=%s, schema=%s, "
                "user=%s, server=%s",
                result["database_name"],
                result["schema_name"],
                result["database_user"],
                result["server_address"],
            )

            user_count = db.session.execute(
                text("SELECT COUNT(*) FROM public.users")
            ).scalar_one()

            app.logger.warning(
                "DATABASE DIAGNOSTIC: public.users row count=%s",
                user_count,
            )

        # Add missing columns to existing PostgreSQL tables.
        # CREATE TABLE IF NOT EXISTS does not add missing columns.
        if db.engine.dialect.name == "postgresql":
            db.session.execute(
                text(
                    "ALTER TABLE users "
                    "ADD COLUMN IF NOT EXISTS token_version "
                    "INTEGER NOT NULL DEFAULT 0"
                )
            )

            # Terms and Privacy consent fields.
            db.session.execute(
                text(
                    "ALTER TABLE users "
                    "ADD COLUMN IF NOT EXISTS terms_accepted "
                    "BOOLEAN NOT NULL DEFAULT FALSE"
                )
            )

            db.session.execute(
                text(
                    "ALTER TABLE users "
                    "ADD COLUMN IF NOT EXISTS terms_accepted_at TIMESTAMP"
                )
            )

            db.session.execute(
                text(
                    "ALTER TABLE users "
                    "ADD COLUMN IF NOT EXISTS policy_version VARCHAR(20)"
                )
            )

            db.session.commit()

        # Remove expired token blocklist and password-reset records.
        from .maintenance import prune_expired_tokens

        try:
            prune_expired_tokens()
        except Exception:
            db.session.rollback()
            app.logger.exception(
                "Startup token prune failed"
            )

    # Start the scheduler only when explicitly enabled.
    if (
        app.config.get("ENABLE_SCHEDULER")
        and not app.config.get("TESTING")
    ):
        from .scheduler import start_scheduler

        start_scheduler(app)

    return app
