#!/usr/bin/env python3
"""Replay the four diagnostic scenes on a connected iPhone with a signed Debug build.

python3 Scripts/haptics-run.py --device DEVICE --out build/haptic-run
python3 Scripts/haptics-run.py --device DEVICE --clip f1-2 --switch-to-4mbps --out build/haptic-switch
python3 Scripts/haptics-report.py --detail build/haptic-run
One fresh app process per clip. Requires an existing Mediaflow profile with access
to both movies. Only the dedicated per-clip status and telemetry files are read.
"""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import uuid

BUNDLE = "com.ionnim.mediaflow"
CLIPS = {"f1-1": 180, "f1-2": 70, "bond-1": 215, "bond-2": 205}


def device_call(device, *command):
    result = subprocess.run(["xcrun", "devicectl", "device", *command, "--device", device, "--timeout", "20"],
                            capture_output=True, timeout=30)
    if result.returncode:
        # Never forward the phone console, identifiers or a private server URL.
        for marker in (b"locked", b"unavailable", b"not connected", b"not found", b"denied", b"timed out"):
            if marker in (result.stdout + result.stderr).lower():
                raise RuntimeError(marker.decode())
        raise RuntimeError("devicectl failed")


def pull(device, clip, extension, folder):
    name = clip + "." + extension
    with tempfile.TemporaryDirectory(dir=folder) as temp:
        target = Path(temp) / name
        device_call(device, "copy", "from", "--domain-type", "appDataContainer",
                    "--domain-identifier", BUNDLE, "--source", "Library/Caches/HapticScenes/" + name,
                    "--destination", str(target))
        return target.read_bytes()


def verify_switch(rows):
    markers = [row for row in rows if row.get("type") == "qualitySwitch"]
    if ([row.get("stage") for row in markers] != ["requested", "resumed"]
            or markers[0].get("mode") not in ("DirectPlay", "DirectStream")
            or markers[1].get("mode") != "Transcode" or markers[1].get("quality") != "mbps4"):
        raise RuntimeError("expected an original stream followed by a 4 Mbps transcode")
    resumed = rows[rows.index(markers[1]) + 1:]
    playback = [r for r in resumed if r.get("type") == "play"]
    if not playback or any(r.get("mode") != "Transcode" for r in playback):
        raise RuntimeError("transcode not confirmed during playback")
    # A successful quality switch can still leave the haptic reader silent.
    # In particular the PCM from the original pre-roll must not count.
    pcm = [r for r in resumed if r.get("type") == "pcm" and int(r.get("channels", 0)) > 0]
    if not pcm or not any(r.get("status") == "active" for r in playback):
        raise RuntimeError("transcode played but haptic analysis did not receive usable audio")
    if markers[1].get("route") == "remoteBypass":
        # A tap can be attached before the load task returns. Only count PCM
        # from the resumed session, and only from the last installed source.
        source = "item"
        active = False
        for row in rows[rows.index(markers[0]) + 1:]:
            if row is markers[1]:
                active = True
            elif row.get("type") == "nativeRead" and row.get("stage") == "mixAttached":
                source = "mix"
            elif row.get("type") == "nativeInput":
                source = "item"
            elif active and row.get("type") == "pcm" and row.get("input") != source:
                raise RuntimeError("unexpected PCM source for remote HLS")
    if rows[-1].get("reason") == "complete":
        start, end = float(rows[0]["start"]), float(rows[0]["end"])
        times = [float(r["pts"]) for r in pcm if start <= float(r["pts"]) <= end]
        if not times or any(b - a > 2 or b < a for a, b in zip([start] + times, times + [end])):
            raise RuntimeError("PCM does not continuously cover the selected scene")


def run(device, clip, folder, profile=None, probe=None, mono=False, switch_to_4mbps=False, quality=None):
    run_id = str(uuid.uuid4()).upper()
    env = {"MEDIAFLOW_HAPTIC_CLIP": clip, "MEDIAFLOW_HAPTIC_RUN": run_id}
    if profile:
        env["MEDIAFLOW_HAPTIC_PROFILE"] = profile
    if probe:
        env["MEDIAFLOW_HAPTIC_INPUT_PROBE"] = probe
    if mono:
        env["MEDIAFLOW_HAPTIC_MONO"] = "1"
    if switch_to_4mbps:
        env["MEDIAFLOW_HAPTIC_SWITCH_4MBPS"] = "1"
    if quality:
        env["MEDIAFLOW_HAPTIC_PAIR"] = quality
    print(clip, quality or "", "launch", flush=True)
    # Options precede the bundle identifier so devicectl doesn't forward them as app arguments.
    proc = subprocess.run(["xcrun", "devicectl", "device", "process", "launch", "--device", device,
                           "--terminate-existing", "--timeout", "30", "--environment-variables",
                           json.dumps(env), BUNDLE], capture_output=True, timeout=40)
    if proc.returncode:
        reason = "locked" if b"locked" in (proc.stdout + proc.stderr).lower() else "check pairing, app and screen"
        raise RuntimeError("launch failed: " + reason)
    deadline = time.monotonic() + CLIPS[clip] + 190
    last = ""
    updated = time.monotonic()
    errors = 0
    if switch_to_4mbps or quality:
        # Live container reads during HLS playback coincided with long gaps in
        # both app clocks and telemetry. Read the completed trace in one pass.
        time.sleep(18 + (2 if probe else CLIPS[clip]) + 16)
    while time.monotonic() < deadline:
        time.sleep(5 if not last.startswith("play ") else 12)
        try:
            status = pull(device, clip, "state", folder).decode().split(" ", 1)
        except (RuntimeError, subprocess.TimeoutExpired) as exc:
            errors += 1
            if errors > 9:
                raise RuntimeError("missing state: " + str(exc)) from exc
            continue
        if status[0] != run_id or len(status) < 2:
            errors += 1
            if errors > 9:
                raise RuntimeError("stale state")
            continue
        errors = 0
        if last != status[1]:
            last = status[1]
            updated = time.monotonic()
            print(clip, last, flush=True)
        if last == "complete" or last.startswith("failed "):
            break
        if last.startswith("play ") and time.monotonic() - updated > 60:
            print(clip, "no playback progress for 60 seconds", flush=True)
            break
    data = pull(device, clip, "jsonl", folder)
    rows = [json.loads(line) for line in data.splitlines()]
    if not rows or rows[0].get("id") != run_id or rows[0].get("clip") != clip:
        raise RuntimeError("mismatched trace")
    with (folder / (clip + ".jsonl")).open("xb") as output:
        output.write(data)
    if rows[-1].get("type") != "finish" or rows[-1].get("reason") != ("inputProbe" if probe else "complete"):
        raise RuntimeError("incomplete clip: " + last)
    if switch_to_4mbps:
        verify_switch(rows)
    if quality:
        expected = "DirectPlay" if quality == "original" else "Transcode"
        plays = [r for r in rows if r.get("type") == "play" and
                 float(rows[0]["start"]) <= float(r["pts"]) < float(rows[0]["end"])]
        if not plays or any((r.get("quality"), r.get("mode")) != (quality, expected) for r in plays):
            raise RuntimeError("paired playback did not use the requested quality")
        if not any(r.get("status") == "active" for r in plays):
            raise RuntimeError("no active haptic input in the measured interval")
    print(clip, "rows", len(rows), flush=True)
    # Give the ordinary player's shutdown and transcode teardown a chance to finish.
    time.sleep(2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, help="Paired iPhone identifier")
    parser.add_argument("--out", type=Path, required=True, help="Fresh local folder")
    parser.add_argument("--clip", action="append", choices=CLIPS)
    parser.add_argument("--profile", help="Select only this already checked, remembered profile at launch")
    quality = parser.add_mutually_exclusive_group()
    quality.add_argument("--switch-to-4mbps", action="store_true",
                         help="Start at original quality and select 4 Mbps after four seconds of pre-roll")
    quality.add_argument("--quality", choices=["original", "mbps4"],
                         help="Pin session quality from launch and include 6 seconds of post-roll for matched comparisons")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--mono", action="store_true", help="Use the normal unpatched input path for comparison")
    mode.add_argument("--input-probe", choices=["native", "stereo"],
                        help="Stop after checking PCM delivery during pre-roll and two seconds of the scene")
    args = parser.parse_args()
    if args.quality and (args.input_probe or args.mono):
        parser.error("Matched comparisons require the normal analysis path and the complete clip")
    clips = args.clip or list(CLIPS)
    args.out.mkdir(parents=True, exist_ok=True)
    if len(clips) != len(set(clips)) or any((args.out / (clip + ".jsonl")).exists() for clip in clips):
        parser.error("Use a new folder for each run")
    for clip in clips:
        try:
            run(args.device, clip, args.out, args.profile, args.input_probe, args.mono, args.switch_to_4mbps, args.quality)
        except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as exc:
            print(clip, str(exc) if isinstance(exc, RuntimeError) else type(exc).__name__, file=sys.stderr)
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
