"""Transactional email delivery (SMTP), with a safe no-op fallback.

Design rules
------------
* Email is best-effort: a mail outage must never turn a successful password
  reset request into a 500 (that would also leak account existence).
* Tokens and addresses are never logged. When SMTP is not configured we log
  only that an email was suppressed; tests capture the outbox instead.
* ``MAIL_SUPPRESS_SEND`` (or ``TESTING`` without SMTP) records messages in
  ``outbox`` for assertions and never opens a network connection.
"""
from __future__ import annotations

import logging
import smtplib
import ssl
from concurrent.futures import ThreadPoolExecutor
from email.message import EmailMessage
from email.utils import formataddr

from flask import current_app

log = logging.getLogger(__name__)

# Test/debug outbox. Only populated when sending is suppressed.
outbox: list[dict] = []

# SMTP can take up to MAIL_TIMEOUT seconds. Sending in the background keeps it
# out of the response time. Threads start on first use, and queued mail is
# still sent on a normal shutdown.
_executor = ThreadPoolExecutor(max_workers=2, thread_name_prefix="mail")


def _record(to, subject, text):
    outbox.append({"to": to, "subject": subject, "text": text})


def clear_outbox():
    outbox.clear()


def _from_header(raw):
    """Allow ``Name <addr>`` or a bare address in MAIL_FROM."""
    raw = (raw or "").strip()
    if "<" in raw and raw.endswith(">"):
        name, addr = raw.rsplit("<", 1)
        return formataddr((name.strip().strip('"'), addr[:-1].strip()))
    return raw


def send_email(to, subject, text):
    """Queue a plain-text email. Returns True when handed to a transport.

    Never raises: callers are authentication flows where a mail failure must
    not change the response.
    """
    app = current_app
    suppress = bool(app.config.get("MAIL_SUPPRESS_SEND"))
    server = (app.config.get("MAIL_SERVER") or "").strip()

    if suppress or (app.config.get("TESTING") and not server):
        _record(to, subject, text)
        return True

    if not server:
        # Do not include the recipient, subject body, or token in the log.
        log.info("Transactional email suppressed: SMTP is not configured.")
        return False

    msg = EmailMessage()
    msg["From"] = _from_header(app.config.get("MAIL_FROM"))
    msg["To"] = to
    msg["Subject"] = subject
    msg.set_content(text)

    port = int(app.config.get("MAIL_PORT") or 587)
    timeout = int(app.config.get("MAIL_TIMEOUT") or 10)
    use_ssl = bool(app.config.get("MAIL_USE_SSL"))
    use_tls = bool(app.config.get("MAIL_USE_TLS")) and not use_ssl
    username = app.config.get("MAIL_USERNAME") or ""
    password = app.config.get("MAIL_PASSWORD") or ""

    _executor.submit(
        _deliver, msg, server, port, timeout, use_ssl, use_tls, username, password
    )
    return True


def _deliver(msg, server, port, timeout, use_ssl, use_tls, username, password):
    """Runs on a worker thread, so it must not touch the app context."""
    try:
        if use_ssl:
            context = ssl.create_default_context()
            with smtplib.SMTP_SSL(
                server, port, timeout=timeout, context=context
            ) as smtp:
                _authenticate_and_send(smtp, msg, username, password)
        else:
            with smtplib.SMTP(server, port, timeout=timeout) as smtp:
                if use_tls:
                    smtp.starttls(context=ssl.create_default_context())
                _authenticate_and_send(smtp, msg, username, password)
    except Exception:
        # Log the failure class only: no address, subject, or token.
        log.exception("Transactional email delivery failed")


def _authenticate_and_send(smtp, msg, username, password):
    if username:
        smtp.login(username, password)
    smtp.send_message(msg)


def send_password_reset(to, raw_token):
    link = f"{current_app.config['APP_BASE_URL']}/reset-password?token={raw_token}"
    return send_email(
        to,
        "Reset your EcoTrack password",
        (
            "We received a request to reset your EcoTrack password.\n\n"
            f"Open this link within 30 minutes: {link}\n\n"
            f"If the link does not open, enter this code in the app: {raw_token}\n\n"
            "If you did not request a reset, you can ignore this email."
        ),
    )
