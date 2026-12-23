"""Structured request logging without personal data.

Every request gets a short correlation id. We log method, route path, status
and duration only: never the query string (reset tokens travel there in some
clients), headers, cookies, JSON bodies, or email addresses.
"""
from __future__ import annotations

import logging
import time
import uuid

from flask import g, request


def configure_logging(app):
    level = getattr(logging, app.config.get("LOG_LEVEL", "INFO"), logging.INFO)
    app.logger.setLevel(level)
    # Keep gunicorn's handlers, but make Werkzeug's noise depend on the level.
    logging.getLogger("werkzeug").setLevel(
        logging.DEBUG if app.config.get("FLASK_DEBUG") else logging.WARNING
    )

    @app.before_request
    def _start_timer():
        g.request_id = uuid.uuid4().hex[:12]
        g.request_started = time.perf_counter()

    @app.after_request
    def _log_request(response):
        started = getattr(g, "request_started", None)
        duration_ms = (
            round((time.perf_counter() - started) * 1000, 1)
            if started is not None
            else None
        )
        request_id = getattr(g, "request_id", None)
        if request_id:
            response.headers.setdefault("X-Request-ID", request_id)
        if request.path.startswith("/api/"):
            app.logger.info(
                "request id=%s method=%s path=%s status=%s duration_ms=%s",
                request_id,
                request.method,
                request.path,
                response.status_code,
                duration_ms,
            )
        return response
