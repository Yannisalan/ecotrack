"""Small in-process TTL cache for shared reference data.

Only data that is identical for every user belongs here (challenge and
achievement definitions, activity options). Per-user data must never be stored:
with several workers an entry could not be invalidated everywhere, and a wrong
key would leak one account's data to another.

* Entries live on the Flask app, so two apps never share state.
* Every entry expires, so an out-of-band database edit is picked up within the
  TTL even if nothing calls ``invalidate``.
* A single loader runs at a time; other threads wait for its result instead of
  all querying the database when an entry expires.
* A loader that raises stores nothing.
"""
import threading
import time

from flask import current_app

DEFAULT_TTL_SECONDS = 300
_EXTENSION_KEY = "ecotrack_reference_cache"


class TTLCache:
    def __init__(self, clock=time.monotonic):
        self._clock = clock
        self._entries = {}
        # Re-entrant so one loader may read another cached value.
        self._lock = threading.RLock()

    def _fresh(self, key):
        entry = self._entries.get(key)
        if entry is not None and entry[0] > self._clock():
            return entry
        return None

    def get_or_load(self, key, loader, ttl=DEFAULT_TTL_SECONDS):
        entry = self._fresh(key)
        if entry is None:
            with self._lock:
                entry = self._fresh(key)
                if entry is None:
                    entry = (self._clock() + ttl, loader())
                    self._entries[key] = entry
        return entry[1]

    def invalidate(self, key=None):
        """Drop one entry, or everything when ``key`` is omitted."""
        with self._lock:
            if key is None:
                self._entries.clear()
            else:
                self._entries.pop(key, None)


def init_reference_cache(app):
    app.extensions[_EXTENSION_KEY] = TTLCache()


def reference_cache():
    return current_app.extensions[_EXTENSION_KEY]
