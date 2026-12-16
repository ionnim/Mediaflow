"""Run with python3 Scripts/test_haptics_paired.py. No device or server required."""
import contextlib
from io import StringIO
import json
from pathlib import Path
import random
import runpy
import tempfile
import unittest
from unittest.mock import patch


paired = runpy.run_path(str(Path(__file__).with_name("haptics-paired.py")))


def fixture(shift=None):
    remote = shift is not None
    shift = shift or 0
    rng = random.Random(17)
    rows = [dict(type="start", clip="f1-2", start=800, end=870)]
    for i in range(-60, 760):
        t = 800 + i/10
        x = t + shift
        rows.append(dict(type="signal", pts=x, end=x+.1, rms=rng.random(), bass=rng.random(),
                         treble=rng.random(), peakPts=x+.032, edgePts=x+.016))
        if i % 10 == 0:
            rows.extend([dict(type="play", pts=t, itemTime=t, uptime=t+100, track="1", language="rus", strength="medium",
                              output="Speaker", volume=.25, thermal=0, rate=1, delay=0, source="private-fingerprint",
                              mode="Transcode" if remote else "DirectPlay", route="remoteBypass" if remote else "loopback",
                              quality="mbps4" if remote else "original", status="active"),
                         dict(type="pcm", pts=t, end=t+.4, ahead=.4, channels=2 if remote else 6,
                              input="mix" if remote else "discrete"),
                         dict(type="window", pts=t, end=t+1)])
    rows.append(dict(type="event", state="scheduled", phase="accent", kind="impact", pts=869.8+shift))
    rows.append(dict(type="finish", pts=876, reason="complete"))
    return rows


class PairedTests(unittest.TestCase):
    def test_temporary_fast_playback_with_unchanged_speed_preference_is_rejected(self):
        remote = fixture(.05)
        for r in remote:
            if r.get("type") == "play":
                r["uptime"] -= min(4, max(0, r["pts"] - 810) * 0.5)
        issues = paired["compare"](fixture(), remote)[-1]
        self.assertIn("расхождение с часами устройства", issues)

    def test_interruption_between_snapshots_is_rejected(self):
        remote = fixture(.05)
        remote[-1:-1] = [dict(type="status", pts=799.2, uptime=900.3, status="inactive"),
                         dict(type="status", pts=799.6, uptime=900.7, status="active")]
        self.assertIn("приостановка эффектов", paired["compare"](fixture(), remote)[-1])

    def test_trimming_matches_the_original_end_and_excludes_separate_tails(self):
        def part(t, span, phase, state):
            return dict(type="event", kind="impact", shape="body", pts=t, span=span, phase=phase, state=state)
        rows = [part(10, .2, "accent", "recognized"), part(10.11, .09, "tail", "scheduled"),
                part(11, .2, "accent", "recognized"), part(11, .2, "accent", "dropped"),
                part(11.2, .2, "tail", "recognized"), part(11.3, .1, "tail", "scheduled")]
        self.assertEqual(paired["trimmed_accents"](rows, 10, 12), 1)
        self.assertEqual(paired["trimmed_accents"](rows, 10.1, 12), 0)
        rows.append(part(10.11, .09, "tail", "recognized"))
        self.assertEqual(paired["trimmed_accents"](rows, 10, 12), 0)

    def test_only_shared_time_of_scheduled_beds_counts(self):
        def bed(t, span, state="scheduled"):
            return dict(type="event", phase="bed", state=state, pts=t, span=span)
        direct = [bed(9, 3), bed(11, 2), bed(14, 3)]
        remote = [bed(9, 1), bed(10.5, 2), bed(13, 1, "recognized"), bed(14, 1)]
        self.assertAlmostEqual(paired["matching_bed"](direct, remote, 10, 15, -0.5), 3)
        self.assertEqual(paired["matching_bed"](direct, [], 10, 15, 0), 0)

    def test_move_window_without_modifying_input_or_double_counting_clock_delta(self):
        remote = fixture(.317)
        for r in remote:
            if r["type"] == "play":
                r.update(pts=r["pts"]-2, clockDelta=2, clockMapped="1")
        direct, before, after, match, _, issues = paired["compare"](fixture(), remote)
        self.assertFalse(issues)
        self.assertAlmostEqual(match[0], .317)
        self.assertEqual(before["phases"]["accent"]["scheduled"], 0)
        self.assertEqual(after["matching"], 1)
        self.assertEqual(after["clockDelta"]["p50"], 2000)
        self.assertEqual(remote[0]["start"], 800)
        self.assertEqual(remote[2]["pts"], 792)
        with contextlib.redirect_stdout(StringIO()) as table:
            paired["totals"]([(direct, after)] * 2)
        self.assertIn("140 с", table.getvalue())

    def test_temperature_rise_does_not_change_the_start_and_telemetry_drop_is_reported(self):
        remote = fixture(.05)
        sample = next(r for r in remote if r["type"] == "play" and r["pts"] == 850)
        sample.update(thermal=1)
        _, raw, _, _, initial, issues = paired["compare"](fixture(), remote)
        self.assertEqual(initial, (0, 0))
        self.assertEqual(raw["thermal"]["max"], 1)
        self.assertFalse(issues)
        sample.update(status="noAudio")
        self.assertIn("приостановка эффектов", paired["compare"](fixture(), remote)[-1])

    def test_earlier_audio_repetition_and_drift(self):
        self.assertAlmostEqual(paired["align"](fixture(), fixture(-2.465), 800, 870)[0], -2.465)
        bad = fixture()
        for r in bad:
            if r["type"] == "signal":
                level = int(r["pts"]*10) % 10
                r.update(rms=level, bass=level, treble=level)
        self.assertIsNone(paired["align"](bad, bad, 800, 870))
        split = fixture()
        for r in split:
            if r["type"] == "signal" and r["pts"] > 834:
                for key in ("pts", "end", "peakPts", "edgePts"):
                    r[key] += .4
        self.assertIsNone(paired["align"](fixture(), split, 800, 870))

    def test_mismatched_conditions_and_short_record_are_rejected(self):
        remote = fixture(.8)
        remote[2]["thermal"] = 1
        for r in remote:
            if r["type"] == "play" and r["pts"] == 850:
                r.update(source="another", volume=.4, track="2", quality="mbps10")
        remote = [r for r in remote if r.get("pts", 0) <= 870]
        remote.append(dict(type="finish", pts=870, reason="complete"))
        issues = paired["compare"](fixture(), remote)[-1]
        for expected in ("громкость", "дорожка", "исходный файл", "режим или качество",
                         "начальная температура", "неполное покрытие или ошибка воспроизведения"):
            self.assertIn(expected, issues)

    def test_cli_partial_and_complete(self):
        with tempfile.TemporaryDirectory() as work:
            paths = [Path(work) / name for name in ("original", "transcode")]
            for path, rows in zip(paths, (fixture(), fixture(-.52))):
                path.mkdir()
                (path / "f1-2.jsonl").write_text("\n".join(map(json.dumps, rows)), encoding="utf-8")
            for clip, code in (("f1-2", 0), ("bond-1", 1)):
                args = ["paired", "--strict", "--clip", clip, *map(str, paths)]
                with patch("sys.argv", args), contextlib.redirect_stdout(StringIO()) as text:
                    self.assertEqual(paired["main"](), code)
                self.assertNotIn("private-fingerprint", text.getvalue())
                self.assertNotIn(work, text.getvalue())


if __name__ == "__main__":
    unittest.main()
