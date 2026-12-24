"""Explicit connection-state machine and escalation ladder for Shadow Split bridges."""
import random

STOPPED = "stopped"
STARTING = "starting"
CONNECTING = "connecting"
HEALTHY = "healthy"
DEGRADED = "degraded"
RECOVERING = "recovering"
DOWN = "down"
ERROR = "error"


class Health:
    """Explicit state machine: stopped -> starting -> connecting -> healthy <-> degraded -> down -> recovering -> healthy."""

    def __init__(self, fail_threshold=3, recover_threshold=2, stable_period=0.0):
        self.fail_threshold = fail_threshold
        self.recover_threshold = recover_threshold
        self.stable_period = stable_period
        self.state = STOPPED
        self.fails = 0
        self.oks = 0
        self.since = 0.0
        self.recovering_since = 0.0
        self.last_failure = ""

    def configure(self, fail_threshold, recover_threshold, stable_period):
        self.fail_threshold = fail_threshold
        self.recover_threshold = recover_threshold
        self.stable_period = stable_period

    def _set(self, st, now):
        if st != self.state:
            self.state, self.since = st, now

    def mark_starting(self, now):
        self.fails = 0
        self.oks = 0
        self.last_failure = ""
        self._set(STARTING, now)

    def mark_connecting(self, now):
        self._set(CONNECTING, now)

    def mark_stopped(self, now):
        self.fails = 0
        self.oks = 0
        self.last_failure = ""
        self._set(STOPPED, now)

    def mark_error(self, now, reason=""):
        self.oks = 0
        self.last_failure = reason or self.last_failure
        self._set(ERROR, now)

    def observe(self, ok, now, reason=""):
        if ok:
            self.fails = 0
            self.oks += 1
            if self.state in (STOPPED, STARTING, CONNECTING, DEGRADED, ERROR):
                self._set(HEALTHY, now)
            elif self.state == DOWN:
                self.recovering_since = now
                self.oks = 1
                self._set(RECOVERING, now)
            if self.state == RECOVERING and self.oks >= self.recover_threshold \
                    and (now - self.recovering_since) >= self.stable_period:
                self._set(HEALTHY, now)
        else:
            self.oks = 0
            self.fails += 1
            self.last_failure = reason or self.last_failure
            if self.state in (STARTING, CONNECTING):
                if self.fails >= self.fail_threshold:
                    self._set(DOWN, now)
            elif self.state == RECOVERING or self.fails >= self.fail_threshold:
                self._set(DOWN, now)
            elif self.state == HEALTHY:
                self._set(DEGRADED, now)
        return self.state

    def force_down(self, now, reason=""):
        self.fails = max(self.fails, self.fail_threshold)
        self.oks = 0
        self.last_failure = reason or self.last_failure
        self._set(DOWN, now)


class Ladder:
    """soft -> (wait) -> hard -> (grace) -> exponential backoff w/ jitter -> repeat."""

    SOFT_WAIT = 15.0
    HARD_GRACE = 25.0
    BACKOFF_BASE = 2.0
    BACKOFF_CAP = 300.0

    def __init__(self, rng=None):
        self.rng = rng or random.Random()
        self.reset()

    def reset(self):
        self.cycle = 0
        self.step = "idle"
        self.next_at = 0.0
        self.last_action = ""

    def backoff(self, cycle):
        d = min(self.BACKOFF_CAP, self.BACKOFF_BASE * (2 ** cycle))
        return d * (0.5 + self.rng.random() / 2)

    def due(self, now):
        if self.step == "idle":
            self.step, self.next_at, self.last_action = "soft_wait", now + self.SOFT_WAIT, "soft"
            return "soft"
        if now < self.next_at:
            return None
        if self.step == "soft_wait":
            self.step, self.next_at, self.last_action = "hard_grace", now + self.HARD_GRACE, "hard"
            return "hard"
        if self.step == "hard_grace":
            self.step = "backoff"
            self.next_at = now + self.backoff(self.cycle)
            self.cycle += 1
            return None
        if self.step == "backoff":
            self.step, self.next_at, self.last_action = "soft_wait", now + self.SOFT_WAIT, "soft"
            return "soft"
        return None

    def next_retry_in(self, now):
        return max(0.0, self.next_at - now) if self.step != "idle" else 0.0
