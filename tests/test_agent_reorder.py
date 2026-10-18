"""The agent's reordering / ICMP-throttle logic and the config writer's handling of
reorder_tolerance_ms.  The signal thresholds are calibrated on the in-process
simulation (core/src/sim_test.rs `signal_table`): 10% reordering shows ~12%
duplicates at the receiver, 2-5% random loss shows <=1%.

Run:  python3 -m unittest discover -s tests -v
"""
import time
import unittest

import test_agent_apply as TA
from test_agent import BASE, NOW, P, ctx, decide_n, win


def rwin(**kw):
    """A window shaped like the simulation's 10% reordering run (tolerance off)."""
    d = dict(sent=2000, retx=240, rx_data=1800, dup_rx=220, ooo_rx=460, retx_nack=240, retx_timeout=0)
    d.update(kw)
    sent, retx = d.pop("sent"), d.pop("retx")
    return win(sent=sent, retx=retx, **d)


def rctx(**kw):
    return ctx(reorder_ok=True, **kw)


T0 = dict(BASE, reorder_tolerance_ms=0)


class Signals(unittest.TestCase):
    def test_reordering_is_told_from_random_loss(self):
        # numbers from the simulation, receiver side
        reorder = P.agent_reorder_signals({"rx_data": 879, "dup_rx": 111, "ooo_rx": 230, "sent": 768, "retx_nack": 111})
        self.assertTrue(reorder["spurious"] and reorder["tx_suspect"])
        for rx, dup, ooo, nack in ((768, 0, 162, 17), (776, 8, 156, 40), (768, 0, 89, 6)):   # 2% / 5% loss / bursts
            s = P.agent_reorder_signals({"rx_data": rx, "dup_rx": dup, "ooo_rx": ooo, "sent": 768, "retx_nack": nack})
            self.assertFalse(s["spurious"] or s["tx_suspect"], (rx, dup, ooo, nack))

    def test_absorbed_gaps_show_reordering_while_a_tolerance_hides_the_duplicates(self):
        on = P.agent_reorder_signals({"rx_data": 768, "dup_rx": 0, "ooo_rx": 596, "reorder_absorbed": 0, "absorbed": 610})
        self.assertTrue(on["absorbing"] and not on["spurious"])
        self.assertFalse(P.agent_reorder_signals({"rx_data": 770, "dup_rx": 2, "ooo_rx": 194, "absorbed": 0})["absorbing"])

    def test_too_little_data_proves_nothing(self):
        s = P.agent_reorder_signals({"rx_data": 50, "dup_rx": 30, "ooo_rx": 30, "sent": 50, "retx_nack": 30})
        self.assertFalse(s["spurious"] or s["tx_suspect"] or s["absorbing"])

    def test_timeouts_or_abandoned_packets_are_not_reordering(self):
        base = {"sent": 1000, "retx_nack": 150}
        self.assertTrue(P.agent_reorder_signals(dict(base, retx_timeout=0))["tx_suspect"])
        self.assertFalse(P.agent_reorder_signals(dict(base, retx_timeout=30))["tx_suspect"])
        self.assertFalse(P.agent_reorder_signals(dict(base, gave_up=1))["tx_suspect"])


class Decisions(unittest.TestCase):
    def test_reordering_raises_the_tolerance_after_confirmation(self):
        mem = {}
        (cond, expl, new), _ = decide_n(P.AGENT_BAD_STREAK - 1, T0, rwin(), rctx(), mem, base=T0)
        self.assertEqual(cond, "reordering")
        self.assertIsNone(new)
        self.assertIn("confirming", expl)
        (cond, expl, new), _ = decide_n(1, T0, rwin(), rctx(), mem, base=T0)
        self.assertEqual((cond, new["reorder_tolerance_ms"]), ("reordering", P.AGENT_REORDER_STEP))
        self.assertEqual({k: new[k] for k in ("rto_min_ms", "max_retries")}, BASE)   # nothing else is touched
        self.assertIn("duplicate packets", expl)

    def test_reordering_beats_the_generic_loss_logic(self):
        # 12% retransmits would otherwise raise rto_min_ms / report packet loss
        out, _ = decide_n(P.AGENT_BAD_STREAK, T0, rwin(), rctx(), base=T0)
        self.assertEqual(out[0], "reordering")
        self.assertEqual(out[2]["rto_min_ms"], T0["rto_min_ms"])

    def test_plain_loss_is_not_treated_as_reordering(self):
        w = win(sent=2000, retx=100, rx_data=1900, dup_rx=8, ooo_rx=300, retx_nack=100, retx_timeout=0)
        out, _ = decide_n(P.AGENT_BAD_STREAK, T0, w, rctx(), base=T0)
        self.assertEqual(out[0], "packet_loss")
        self.assertIsNone(out[2])

    def test_an_old_core_is_told_to_update_not_signalled(self):
        out, _ = decide_n(5, T0, rwin(), ctx(), base=T0)           # reorder_ok missing
        self.assertEqual(out[0], "reordering")
        self.assertIsNone(out[2])
        self.assertIn("update", out[1])

    def test_strategy_caps_the_tolerance(self):
        tuned = dict(T0, reorder_tolerance_ms=40)
        # dup still high with 40 ms set -> balanced may go to its cap (60), low_latency may not
        out, _ = decide_n(P.AGENT_BAD_STREAK, tuned, rwin(), rctx(), base=T0, strategy="balanced")
        self.assertEqual(out[2]["reorder_tolerance_ms"], 60)
        out, _ = decide_n(P.AGENT_BAD_STREAK, tuned, rwin(), rctx(), base=T0, strategy="low_latency")
        self.assertIsNone(out[2])
        self.assertIn("limit", out[1])
        out, _ = decide_n(P.AGENT_BAD_STREAK, T0, rwin(), rctx(), base=T0, strategy="low_latency")
        self.assertEqual(out[2]["reorder_tolerance_ms"], 40)

    def test_cooldown_and_hourly_limit_block_the_change(self):
        mem = {"cooldown_until": NOW + 500}
        out, _ = decide_n(P.AGENT_BAD_STREAK, T0, rwin(), rctx(), mem, base=T0)
        self.assertIsNone(out[2])
        self.assertIn("cooldown", out[1])
        mem = {"changes": [NOW - 10 * i for i in range(P.AGENT_MAX_CHANGES_PER_HOUR)]}
        out, _ = decide_n(P.AGENT_BAD_STREAK, T0, rwin(), rctx(), mem, base=T0)
        self.assertIsNone(out[2])
        self.assertIn("hourly", out[1])

    def test_a_failed_attempt_is_not_repeated_for_an_hour(self):
        out, _ = decide_n(P.AGENT_BAD_STREAK, T0, rwin(), rctx(), {"reorder_failed_until": NOW + 3000}, base=T0)
        self.assertIsNone(out[2])
        self.assertIn("did not help", out[1])

    def test_holds_while_the_tolerance_absorbs_reordering(self):
        tuned = dict(T0, reorder_tolerance_ms=40)
        w = win(sent=2000, retx=10, rx_data=1900, dup_rx=1, ooo_rx=900, absorbed=700, retx_nack=10, retx_timeout=0)
        mem = {"streak_calm": 5}
        out, mem = decide_n(30, tuned, w, rctx(), mem, base=T0)
        self.assertEqual((out[0], out[2]), ("reordering", None))
        self.assertIn("absorbing", out[1])
        self.assertEqual(mem["streak_calm"], 0)

    def test_relaxes_back_to_the_baseline_after_ten_calm_minutes(self):
        tuned = dict(T0, reorder_tolerance_ms=40)
        w = win(sent=2000, retx=10, rx_data=1900, dup_rx=1, ooo_rx=20, absorbed=0, retx_nack=10, retx_timeout=0)
        out, _ = decide_n(P.AGENT_GOOD_STREAK - 1, tuned, w, rctx(), base=T0)
        self.assertIsNone(out[2])
        out, _ = decide_n(P.AGENT_GOOD_STREAK, tuned, w, rctx(), base=T0)
        self.assertEqual(out[2]["reorder_tolerance_ms"], 0)
        self.assertIn("slows recovery", out[1])

    def test_an_operator_set_tolerance_is_never_relaxed_below_the_baseline(self):
        base = dict(BASE, reorder_tolerance_ms=30)
        w = win(sent=2000, retx=10, rx_data=1900, dup_rx=1, ooo_rx=20, absorbed=0, retx_nack=10, retx_timeout=0)
        out, _ = decide_n(P.AGENT_GOOD_STREAK + 5, dict(base), w, rctx(), base=base)
        self.assertIsNone(out[2])

    def test_old_state_without_the_new_knob_still_works(self):
        out, _ = decide_n(P.AGENT_BAD_STREAK, dict(BASE), rwin(), rctx(), base=dict(BASE))
        self.assertEqual(out[2]["reorder_tolerance_ms"], P.AGENT_REORDER_STEP)


class IcmpThrottle(unittest.TestCase):
    def starved(self, **kw):
        d = dict(sent=5000, retx=10, rtt_samples=3000)
        d.update(kw)
        return win(**d)

    def test_few_acks_without_loss_is_reported_but_never_tuned(self):
        out, _ = decide_n(P.AGENT_BAD_STREAK - 1, T0, self.starved(), rctx(), base=T0)
        self.assertIn("confirming", out[1])
        out, _ = decide_n(1, T0, self.starved(), rctx(), {"streak_ack": P.AGENT_BAD_STREAK - 1}, base=T0)
        self.assertEqual((out[0], out[2]), ("icmp_throttle", None))
        self.assertIn("ICMP", out[1])
        self.assertIn("No setting", out[1])

    def test_not_when_loss_reordering_or_sparse_traffic_explain_it(self):
        for w in (self.starved(retx=300),                                   # real retransmits
                  self.starved(rx_data=1900, ooo_rx=400),                   # gaps -> loss/reordering
                  self.starved(sent=300, rtt_samples=100),                  # too little bulk traffic
                  self.starved(rtt_samples=4900),                           # healthy ack ratio
                  self.starved(gave_up=2)):
            out, _ = decide_n(P.AGENT_BAD_STREAK + 2, T0, w, rctx(), base=T0)
            self.assertNotEqual(out[0], "icmp_throttle", w)


class Trial(unittest.TestCase):
    def post(self, retx_pct, n=5):
        return win(sent=1000 * n, retx=int(10 * retx_pct * n), samples=n)

    def test_keep_rollback_wait(self):
        trial = {"retx_pct": 12.0}
        self.assertEqual(P.agent_trial_verdict(trial, self.post(2.0))[0], "keep")
        self.assertEqual(P.agent_trial_verdict(trial, self.post(11.0))[0], "rollback")
        self.assertEqual(P.agent_trial_verdict(trial, self.post(2.0, n=2))[0], "wait")
        self.assertEqual(P.agent_trial_verdict(trial, None)[0], "wait")
        self.assertEqual(P.agent_trial_verdict({"retx_pct": 0}, self.post(0.0))[0], "keep")


class ConfigWriter(unittest.TestCase):
    def cfg(self, **kw):
        c = P.parse_toml(TA.CONFIG)
        c.update(kw)
        return c

    def test_only_written_when_set_and_survives_other_edits(self):
        clean, errs = P.validate("client", {}, "main", self.cfg())
        self.assertFalse(errs)
        self.assertEqual(clean["reorder_tolerance_ms"], 0)
        self.assertNotIn("reorder_tolerance_ms", P.render_config("client", clean, "x"))

        clean, errs = P.validate("client", {"reorder_tolerance_ms": 40}, "main", self.cfg())
        self.assertFalse(errs)
        text = P.render_config("client", clean, "x")
        self.assertIn("reorder_tolerance_ms = 40", text)
        cur = P.parse_toml(text)
        self.assertEqual(cur["reorder_tolerance_ms"], 40)
        # editing something unrelated keeps it (this is how the panel edits a tunnel)
        clean, errs = P.validate("client", {"mtu": 1300}, "main", cur)
        self.assertFalse(errs)
        self.assertEqual(clean["reorder_tolerance_ms"], 40)
        self.assertIn("reorder_tolerance_ms = 40", P.render_config("client", clean, "x"))
        # ... and so does the agent's own write of the other knobs
        clean, errs = P.validate("client", {"rto_min_ms": 400, "max_retries": 10}, "main", cur)
        self.assertEqual(clean["reorder_tolerance_ms"], 40)
        # explicit 0 turns it off
        clean, _ = P.validate("client", {"reorder_tolerance_ms": 0}, "main", cur)
        self.assertNotIn("reorder_tolerance_ms", P.render_config("client", clean, "x"))

    def test_range_is_checked(self):
        for bad in (-1, 1001, "abc"):
            _, errs = P.validate("client", {"reorder_tolerance_ms": bad}, "main", self.cfg())
            self.assertIn("reorder_tolerance_ms", errs, bad)


class ReorderApply(unittest.TestCase):
    """The whole loop on a stub core: write config -> SIGHUP -> verify -> keep / roll back."""
    setUp = TA.AgentApply.setUp
    tearDown = TA.AgentApply.tearDown
    _hups = TA.AgentApply._hups

    def _s(self, now, n, tol=0, retx=120, absorbed=0, dup=120):
        return [{"ts": now - 10 * i, "sent": 1000, "retx": retx, "gave_up": 0, "rtt_samples": 1000, "srtt_ms": 80.0,
                 "rttvar_ms": 10.0, "rto_min_ms": 200, "max_retries": 8, "reorder_tolerance_ms": tol,
                 "rx_data": 1000, "dup_rx": dup, "ooo_rx": 230, "reorder_absorbed": absorbed,
                 "retx_nack": retx, "retx_timeout": 0} for i in range(n)]

    def start(self):
        P.agent_reorder_capable = lambda role: True
        self.mem, self.settings, self.now = {}, dict(P.AGENT_DEFAULTS, enabled=True), time.time()
        self.ov = {"active": "active", "restarts": 0, "uptime": 3600}
        for i in range(P.AGENT_BAD_STREAK):
            P.agent_tick_one(self.inst, self.settings, self.mem, self.ov, self._s(self.now + i, 10), {"cpu": 10.0}, self.now + i)

    def tick(self, at, samples):
        P.agent_tick_one(self.inst, self.settings, self.mem, self.ov, samples, {"cpu": 10.0}, at)

    def test_applied_confirmed_and_kept_when_it_helps(self):
        self.start()
        self.assertEqual(P.find_inst("main").cfg()["reorder_tolerance_ms"], 40)
        self.assertEqual(self._hups(), 1)
        self.assertIn("pending", self.mem)
        self.assertEqual(self.mem["reorder_trial"]["from"], 0)
        t = self.now + 20
        self.tick(t, self._s(t, 1, tol=40, retx=10, absorbed=40, dup=1))
        self.assertNotIn("pending", self.mem)
        self.assertEqual(self.mem["log"][-1]["kind"], "verified")
        late = self.now + P.AGENT_TRIAL_SEC + 60
        self.tick(late, self._s(late, 8, tol=40, retx=10, absorbed=40, dup=1))
        self.assertTrue(any(e["kind"] == "kept" for e in self.mem["log"]))
        self.assertNotIn("reorder_trial", self.mem)
        self.assertEqual(P.find_inst("main").cfg()["reorder_tolerance_ms"], 40)
        self.assertEqual(self._hups(), 1)

    def test_rolled_back_and_not_retried_when_it_does_not_help(self):
        self.start()
        t = self.now + 20
        self.tick(t, self._s(t, 1, tol=40, retx=120, dup=120))
        late = self.now + P.AGENT_TRIAL_SEC + 60
        self.tick(late, self._s(late, 8, tol=40, retx=115, dup=100))
        self.assertEqual(self.mem["log"][-1]["kind"], "rollback")
        self.assertEqual(P.find_inst("main").cfg().get("reorder_tolerance_ms", 0), 0)
        self.assertEqual(self._hups(), 2)
        self.assertGreater(self.mem["reorder_failed_until"], late)
        self.assertNotIn("reorder_trial", self.mem)
        self.assertIn("pending", self.mem)

    def test_unconfirmed_change_is_rolled_back_by_the_existing_verify_step(self):
        self.start()
        late = self.now + P.AGENT_VERIFY_SEC + 5
        self.tick(late, self._s(late, 1, tol=0))     # the core still reports 0
        self.assertEqual(self.mem["log"][-1]["kind"], "rollback")
        self.assertEqual(P.find_inst("main").cfg().get("reorder_tolerance_ms", 0), 0)

    def test_a_manual_edit_of_the_knob_becomes_the_baseline(self):
        P.agent_reorder_capable = lambda role: True
        mem, settings, now = {}, dict(P.AGENT_DEFAULTS, enabled=True), time.time()
        ov = {"active": "active", "restarts": 0, "uptime": 3600}
        quiet = lambda at: [dict(s, retx=0, dup_rx=0, retx_nack=0) for s in self._s(at, 10)]
        P.agent_tick_one(self.inst, settings, mem, ov, quiet(now), {"cpu": 10.0}, now)
        with open(P.CONF_MAIN, "w") as f:
            f.write(TA.CONFIG + "reorder_tolerance_ms = 25\n")
        P.agent_tick_one(self.inst, settings, mem, ov, quiet(now + 30), {"cpu": 10.0}, now + 30)
        self.assertEqual(mem["baseline"]["reorder_tolerance_ms"], 25)
        self.assertEqual(self._hups(), 0)


if __name__ == "__main__":
    unittest.main()
