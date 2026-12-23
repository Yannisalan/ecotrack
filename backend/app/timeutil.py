"""User-local calendar dates.

``Activity.date`` is a *calendar date in the user's timezone*, not a UTC
timestamp: a log made at 00:30 in Asia/Kolkata belongs to that local day even
though it is still the previous day in UTC. Timestamps (``created_at``,
``expires_at``, ...) stay UTC.

The user's IANA timezone is stored on ``User.timezone``. ``None`` means
"server local time", which preserves the behaviour of accounts created before
timezones were captured.
"""
from datetime import date, datetime, timezone

try:  # Python 3.9+
    from zoneinfo import ZoneInfo, ZoneInfoNotFoundError
except ImportError:  # pragma: no cover - Python < 3.9
    ZoneInfo = None
    ZoneInfoNotFoundError = Exception


DEFAULT_TIMEZONE = "UTC"


def resolve_zone(name):
    """Return a tzinfo for an IANA name, or ``None`` for server-local time."""
    if not name or ZoneInfo is None:
        return None
    try:
        return ZoneInfo(name)
    except (ZoneInfoNotFoundError, ValueError, TypeError):
        return None


def is_valid_timezone(name):
    """True for a usable IANA timezone name."""
    return bool(name) and resolve_zone(name) is not None


def local_today(tz_name=None):
    """Today's calendar date in ``tz_name`` (server-local when unset)."""
    zone = resolve_zone(tz_name)
    if zone is None:
        return date.today()
    return datetime.now(zone).date()


def local_now(tz_name=None):
    """Naive wall-clock time in ``tz_name`` (server-local when unset)."""
    zone = resolve_zone(tz_name)
    if zone is None:
        return datetime.now()
    return datetime.now(zone).replace(tzinfo=None)


def utcnow():
    """Naive UTC timestamp for storage in ``DateTime`` columns."""
    return datetime.now(timezone.utc).replace(tzinfo=None)


def today_for_user(uid):
    """Look up a user's timezone and return their local calendar date.

    Safe to call without a request context. If the lookup fails (for example
    during maintenance on a missing user) it falls back to server-local time
    rather than raising.
    """
    return local_today(_timezone_for_user(uid))


def local_now_for_user(uid):
    """Wall-clock time in the user's timezone (server-local when unset)."""
    return local_now(_timezone_for_user(uid))


def _timezone_for_user(uid):
    if uid is None:
        return None
    try:
        from .extensions import db
        from .models import User

        # ``get`` reuses the row already loaded for this request, if any.
        user = db.session.get(User, uid)
        return user.timezone if user is not None else None
    except Exception:  # pragma: no cover - defensive fallback
        return None
