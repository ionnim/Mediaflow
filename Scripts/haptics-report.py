#!/usr/bin/env python3
"""Summarize local Mediaflow JSONL traces. Each file covers a single clip at 1×.

    python3 Scripts/haptics-report.py --detail run/*.jsonl > report.md
    python3 Scripts/haptics-report.py --baseline before/ --json after/ > comparison.json

The input can contain pre-roll and overlapping 1 s windows. Only the requested
movie-time range contributes to the report. No audio, source identifiers, file
paths or raw log lines are included in the output. --strict requires the active
player, PCM through the last 2 s and at least 95% signal and analysis coverage.
"""

import argparse
import collections
import json
import math
from pathlib import Path
import re


def number(row, field):
    try:
        value = float(row[field])
        return value if math.isfinite(value) else None
    except (KeyError, ValueError, TypeError, OverflowError):
        return None


def values(rows, field):
    return [v for row in rows if (v := number(row, field)) is not None]


def name(row, field):
    value = str(row.get(field, ""))
    if field in ("rate", "delay") and number(row, field) is not None:
        return str(number(row, field))
    return value if re.fullmatch(r"[a-zA-Z0-9_-]{1,48}", value) else "?"


def counts(rows, field):
    return dict(collections.Counter(name(r, field) for r in rows if field in r).most_common())


def stats(samples, digits=2):
    if not samples:
        return {}
    samples.sort()

    def quantile(p):
        at = (len(samples) - 1) * p
        lo, hi = math.floor(at), math.ceil(at)
        return round(samples[lo] + (samples[hi] - samples[lo]) * (at - lo), digits)

    return dict(n=len(samples), p05=quantile(.05), p50=quantile(.5),
                p95=quantile(.95), max=quantile(1))


def union(intervals, start, end):
    """Clip and merge adjacent or overlapping source intervals."""
    merged = []
    for a, b in sorted(intervals):
        a, b = max(a, start), min(b, end)
        if b <= a:
            continue
        if merged and a <= merged[-1][1] + .00001:
            merged[-1] = (merged[-1][0], max(merged[-1][1], b))
        else:
            merged.append((a, b))
    return merged


def uncovered(target, coverage):
    """Both lists are ordered and disjoint within each list."""
    gaps = []
    j = 0
    for a, b in target:
        while j < len(coverage) and coverage[j][0] < b:
            left, right = coverage[j]
            if left > a:
                gaps.append((a, left))
            a = max(a, right)
            if right >= b:
                break
            j += 1
        if a < b:
            gaps.append((a, b))
    return gaps


def seconds(intervals):
    return round(sum(b - a for a, b in intervals), 3)


def largest(intervals):
    return [[round(a, 3), round(b, 3)] for a, b in
            sorted(intervals, key=lambda span: span[0] - span[1])[:5] if b - a >= .1]


def bed_coverage(rows, start, end, phase="bed"):
    """Partition movie time by the furthest observed stage, including retries.

    The timeline doesn't log admission. Only a command or a downstream rejection
    proves a span passed the intake checks. A late bed may also have been trimmed.
    """
    downstream = {"replaced", "evicted", "clear", "lateInQueue", "clock", "noMotor",
                  "playingConflict", "layerLimit", "playError"}
    edges = []
    for row in rows:
        if row.get("type") != "event" or row.get("phase") != phase:
            continue
        state = row.get("state")
        if state not in ("recognized", "queued", "scheduled", "dropped"):
            continue
        pts = number(row, "pts")
        span = number(row, "span") or number(row, "duration")
        if pts is None or not span or span <= 0 or pts >= end or pts + span <= start:
            continue
        reason = name(row, "reason") if state == "dropped" else ""
        edges.append((max(start, pts), 1, state, reason))
        edges.append((min(end, pts + span), -1, state, reason))

    stages = {"recognized": [], "queued": [], "scheduled": []}
    losses = collections.defaultdict(list)
    active = collections.Counter()
    cursor = start
    for t, delta, state, reason in sorted(edges):
        if cursor < t:
            interval = (cursor, t)
            drops = {r for s, r in active if s == "dropped"}
            in_queue = drops & downstream
            scheduled = ("scheduled", "") in active
            if scheduled:
                stages["scheduled"].append(interval)
            if scheduled or in_queue or ("queued", "") in active:
                stages["queued"].append(interval)
            if ("recognized", "") in active:
                stages["recognized"].append(interval)
                if not scheduled:
                    reasons = in_queue or drops
                    cause = "mixed" if len(reasons) > 1 else next(iter(reasons), "unattributed")
                    losses[cause].append(interval)
        cursor = t
        active[state, reason] += delta
        if not active[state, reason]:
            del active[state, reason]
    return {k: union(v, start, end) for k, v in stages.items()}, losses


def bed_metrics(stages, losses, start, end):
    def duration(spans):
        return seconds(union(spans, start, end))

    causes = {reason: value for reason, spans in losses.items() if (value := duration(spans))}
    return dict(recognizedBedSec=duration(stages["recognized"]), queuedBedSec=duration(stages["queued"]),
                bedSec=duration(stages["scheduled"]), bedLossByReasonSec=causes,
                lostBedSec=duration([span for spans in losses.values() for span in spans]))


def phase_stats(events, phase):
    group = [r for r in events if r.get("phase") == phase]
    recognized = [r for r in group if r.get("state") == "recognized"]
    scheduled = [r for r in group if r.get("state") == "scheduled"]
    dropped = [r for r in group if r.get("state") == "dropped"]
    interrupted = [r for r in group if r.get("state") == "interrupted"]
    leads = values(recognized, "leadMs")
    offsets = values(scheduled, "offsetMs")
    taps = collections.Counter()
    for event in scheduled:
        if number(event, "taps"):
            taps[name(event, "shape")] += int(number(event, "taps"))
    return dict(recognized=len(recognized), scheduled=len(scheduled), dropped=len(dropped),
                droppedReasons=counts(dropped, "reason"), kinds=counts(scheduled, "kind"),
                droppedByShape={shape: counts([r for r in dropped if name(r, "shape") == shape], "reason")
                                for shape in counts(dropped, "shape")},
                shapes=counts(scheduled, "shape"), taps=dict(taps), interrupted=len(interrupted),
                intensity=stats(values(scheduled, "intensity")), level=stats(values(scheduled, "level")),
                headroomMs=stats(values(scheduled, "headroomMs")),
                leadMs=stats(leads), lateRecognition=sum(v < 0 for v in leads),
                offsetMs=stats(offsets), absOffsetMs=stats([abs(v) for v in offsets]))


def timed_hits(rows, prefix, start, end):
    """Keep 5 ms hits in the right bucket, even across a 100 ms slice boundary."""
    times = set()
    extra = 0
    available = False
    for r in rows:
        count = number(r, prefix + "Hits")
        if count is None:
            continue
        available = True
        if r.get(prefix + "Pts"):
            for value in str(r[prefix + "Pts"]).split(","):
                pts = number({"t": value}, "t")
                if pts is not None and start <= pts < end:
                    times.add(pts)
        elif start <= float(r["pts"]) < end:
            extra += int(count)
    return len(times) + extra if available else None


def quality(start, end, finish, plays, pcm, signal, analysis):
    """Conservative comparison gates. A finished movie clip can have no usable PCM."""
    issues = []
    if finish.get("reason") != "complete":
        issues.append(name(finish, "reason") if finish else "missingFinish")
    elif (number(finish, "pts") or 0) < end - .1:
        issues.append("earlyEnd")
    if not plays or not any(row.get("status") == "active" for row in plays):
        issues.append("inactive")
    if not pcm or not any(n > 0 for n in values(pcm, "channels")):
        issues.append("missingPCM")
    elif max(values(pcm, "end"), default=0) < end - 2:
        issues.append("stalePCM")
    for label, intervals in (("signal", signal), ("analysis", analysis)):
        if not intervals or seconds(intervals) < .95 * (end - start):
            issues.append(label + "Coverage")
    return issues


def replay_bed_queue(rows, start, end, limits):
    """Approximate the 1x bed queue using measured arrival times and the 80 ms lookahead.

    All events are read in arrival order, including pre-roll so the initial fill
    is preserved. Validate the first limit against actual capacity drop timestamps.
    No predictions for accents, the actuator, or future changes to the detector.
    """
    observed = collections.Counter()
    predicted = [collections.Counter(), collections.Counter()]
    queues = [[], []]
    peak = 0
    for r in rows:
        if r.get("type") == "reset":
            queues = [[], []]
        if r.get("type") != "event" or r.get("phase") != "bed":
            continue
        pts = number(r, "pts")
        if pts is None:
            continue
        if r.get("state") == "dropped" and r.get("reason") == "capacity" and start <= pts < end:
            observed[pts] += 1
        lead = number(r, "leadMs")
        if r.get("state") != "recognized" or lead is None:
            continue
        arrival = pts - lead / 1000
        for i, limit in enumerate(limits):
            queues[i] = [at for at in queues[i] if at - arrival > .080]
            if len(queues[i]) >= limit:
                if start <= pts < end:
                    predicted[i][pts] += 1
                continue
            queues[i].append(pts)
            if i == 1 and start <= pts < end:
                peak = max(peak, len(queues[i]))
    mismatches = sum((predicted[0] - observed).values()) + sum((observed - predicted[0]).values())
    return dict(limits=limits, actual=sum(observed.values()), simulated=sum(predicted[0].values()),
                unmatched=mismatches, projected=sum(predicted[1].values()) if not mismatches else None,
                projectedPeak=peak if not mismatches else None)


def scene_context(windows):
    """Mirror the pass-by background gate. This counts decisions, not real-world sounds."""
    labels = collections.Counter()
    for window in windows:
        primary = str(window.get("top", "")).split(",", 1)[0].split(":", 1)[0]
        if re.fullmatch(r"[a-z0-9_]{1,60}", primary):
            labels[primary] += 1
    return dict(windows=len(windows), firstLabel=dict(labels.most_common(8)),
                enginePresent=sum(r.get("enginePresent") == "1" for r in windows),
                musicHigh=sum(v >= .5 for v in values(windows, "music")),
                engineReasons=counts(windows, "engineReason"),
                passBlockedByBackground=sum(r.get("passBlocked") == "1" if "passBlocked" in r
                                            else (number(r,"background") or 0) >= .68 for r in windows))


def report(rows, detail):
    starts = [r for r in rows if r.get("type") == "start"]
    if len(starts) != 1:
        raise ValueError("Ожидается один отрывок в каждом файле")
    meta = starts[0]
    clip = name(meta, "clip")
    a, b = number(meta, "start"), number(meta, "end")
    if clip == "?" or a is None or b is None or not 0 <= a < b <= a + 86400:
        raise ValueError("Неизвестный отрывок или неверные границы")

    def within(r):
        pts = number(r, "pts")
        return pts is not None and a <= pts < b

    rows = rows[rows.index(meta) + 1:]
    finish = next((r for r in rows if r.get("type") == "finish"), {})
    if finish:
        rows = rows[:rows.index(finish)]
    plays = [r for r in rows if r.get("type") == "play" and within(r)]
    pcm = [r for r in rows if r.get("type") == "pcm" and within(r)]
    hits = [r for r in rows if r.get("type") == "motionHit" and within(r)]
    attempts = [r for r in rows if r.get("type") in ("motionHit","motionSkip") and within(r)]
    eligible = [r for r in attempts if r.get("eligible") == "1"]
    motion = [r for r in rows if r.get("type") == "motion" and within(r)]
    events = [r for r in rows if r.get("type") == "event" and within(r)]
    signals = []
    spans = collections.defaultdict(list)
    windows = []
    confirmed = []
    music = []
    until = -math.inf
    for r in rows:
        kind, pts = r.get("type"), number(r, "pts")
        if kind == "reset":
            until = -math.inf
        if pts is None:
            continue
        if kind in ("signal", "window"):
            end = number(r, "end")
            if end is None or end <= pts:
                continue
            spans[kind].append((pts, end))
            if kind == "signal" and pts < b and end > a:
                signals.append(r)
            if kind == "window":
                # EngineBed only consumes the new portion of each overlapping window.
                if max(a, pts, until) < min(b, end):
                    windows.append(r)
                    if (number(r, "rawMusic") or 0) >= 0.70:
                        music.append((max(pts, until), end))
                    if r.get("engineConfirmed") == "1":
                        pickup = min(0.5, max(0, (number(r, "pickupMs") or 0) / 1000))
                        confirmed.append((max(pts, until - pickup), end))
                until = max(until, end)

    signal = union(spans["signal"], a, b)
    analysis = union(spans["window"], a, b)
    stages, losses = bed_coverage(rows, a, b)
    bed = stages["scheduled"]
    rotor, _ = bed_coverage(rows, a, b, phase="rotor")
    # A quiet candidate may be finalized by the following window. Attribute it
    # to the onset, not to the window end or the time the command was issued.
    compact_pts = {round(pts, 5) for pts in values(rows, "compactPTS") if a <= pts < b}
    scheduled_blasts = {round(float(r["pts"]), 5) for r in events
                        if r.get("phase") == "accent" and r.get("kind") == "blast"
                        and r.get("state") == "scheduled" and r.get("compactBlast") != "0"}
    music = union(music, a, b)
    confirmed = union(confirmed, a, b)
    gaps = uncovered(confirmed, bed)
    internal = uncovered([(bed[0][0], bed[-1][1])], bed) if bed else []
    controls = ("route", "channels", "track", "language", "strength", "mode", "source",
                "rate", "delay", "output", "videoWidth", "videoHeight")
    identity = {}
    for k in controls:
        # A channel change can be shorter than the interval between play samples.
        samples = [meta] + plays + (pcm if k == "channels" else [])
        identity[k] = sorted({name(r, k) if k in ("rate", "delay") else str(r[k])
                              for r in samples if r.get(k) not in (None, "", "?")
                              and not (k == "channels" and number(r, k) == 0)})
    condition = {k: [name({k: v}, k) for v in vals] for k, vals in identity.items() if k != "source"}
    frames = values(plays, "droppedFrames")
    dropped = int(sum(max(0, y - x) for x, y in zip(frames, frames[1:]))) if len(frames) >= 2 else None
    issues = quality(a, b, finish, plays, pcm, signal, analysis)
    summary = dict(clip=clip, start=a, end=b, condition=condition,
                   complete=not issues, issues=issues, finish=name(finish, "reason"),
                   playbackErrors=[{k: name(row, k) for k in ("kind", "domain", "code") if k in row}
                                   for row in rows if row.get("type") == "playbackError"],
                   lastPTS=number(finish, "pts"), playSamples=len(plays),
                   status=counts(plays, "status"), droppedFrames=dropped,
                   resets=counts([r for r in rows if r.get("type") == "reset" and within(r)], "reason"),
                   aheadMs=stats([v * 1000 for v in values(pcm, "ahead")]),
                   outputLatencyMs=stats([v * 1000 for v in values(plays, "outputLatency")]),
                   ioBufferMs=stats([v * 1000 for v in values(plays, "ioBufferDuration")]),
                   motorMs=stats(values(hits, "motorMs")), motionWindows=len(motion),
                   inputs=counts(pcm, "input"), sourceChannels=counts(plays, "sourceChannels"),
                   codecs=counts(plays, "audioCodec"), nativeReads=counts(
                       [r for r in rows if r.get("type") == "nativeRead"], "stage"),
                   motionReasons=counts(attempts, "reason"), motionEligible=len(eligible),
                   motionLevels={k:stats(values(eligible,k)) for k in ("noiseMg","thresholdMg","peakMg")},
                   sensorIntervalMs=stats([x for x in values(motion, "intervalMs") if x > 0]),
                   energy={k: stats(values(signals, k), 5) for k in
                           ("rms", "bass", "treble", "peak", "lfe", "front", "centre", "surround")},
                   signalSec=seconds(signal), analysisSec=seconds(analysis),
                   musicSec=seconds(music), musicBedSec=round(seconds(music) - seconds(uncovered(music, bed)), 3),
                   rotorSec=seconds(rotor["scheduled"]), rotorRecognizedSec=seconds(rotor["recognized"]),
                   compactBlastCandidates=len(compact_pts),
                   compactBlastScheduled=len(compact_pts & scheduled_blasts),
                   enginePickupMs=round(sum(values(windows, "pickupMs")), 1),
                   signalGaps=largest(uncovered([(a, b)], signal)),
                   confirmedSec=seconds(confirmed), **bed_metrics(stages, losses, a, b),
                   lostBedGaps=largest(uncovered(stages["recognized"], bed)),
                   confirmedWithoutBedSec=seconds(gaps), bedGaps=largest(gaps),
                   betweenBeds=largest(internal), engine=stats(values(windows, "engine")),
                   speechDrops=int(sum(values(windows, "speechDrops"))),
                   sideDuplicates=int(sum(values(windows, "sideDuplicates"))),
                   terrainCandidates=counts([r for r in windows if number(r, "curbHits")], "terrainState"),
                   impactCandidates=counts([r for r in windows if number(r, "impactHits")], "impactState"),
                   context=scene_context(windows),
                   terrain=counts(windows, "terrainState"), impact=counts(windows, "impactState"),
                   cpu=stats(values(plays, "cpu")), memory=stats(values(plays, "memory")),
                   thermal=stats(values(plays, "thermal")), volume=stats(values(plays, "volume")),
                   phases={p: phase_stats(events, p) for p in ("bed", "rotor", "accent", "tail")})
    # Audio delivery can fail during the reload, before the measured scene.
    # Exclude original-quality pre-roll, even if it delivered valid PCM.
    requested = next((i for i, r in enumerate(rows)
                      if r.get("type") == "qualitySwitch" and r.get("stage") == "requested"), None)
    if requested is not None:
        trial = rows[requested:]
        resumed = next((r for r in trial if r.get("type") == "qualitySwitch" and r.get("stage") == "resumed"), {})
        outputs = [r for r in trial if r.get("type") == "nativeInput"]
        mixes = [r for r in trial if r.get("type") == "nativeRead" and r.get("stage") == "mixAttached"]
        summary["qualitySwitch"] = dict(
            original=name(trial[0], "mode"), resumed=name(resumed, "mode"), cap=name(trial[0], "quality"),
            outputChannels=values(outputs, "requested"),
            beforeReady=sum(number(r, "ready") == 0 for r in outputs + mixes),
            timeouts=sum(r.get("type") == "audioTimeout" for r in trial),
            readStages=counts([r for r in trial if r.get("type") == "nativeRead"], "stage"))
    if detail:
        summary["segments"] = []
        start = a
        while start < b:
            end = min(start + 10, b)
            local = [r for r in events if start <= float(r["pts"]) < end]
            scheduled = [r for r in local if r.get("state") == "scheduled" and r.get("phase") == "accent"]
            samples = [r for r in signals if float(r["pts"]) < end and float(r["end"]) > start]

            summary["segments"].append(dict(
                start=start, end=end, signalSec=seconds(union(signal, start, end)),
                confirmedSec=seconds(union(confirmed, start, end)), **bed_metrics(stages, losses, start, end),
                confirmedWithoutBedSec=seconds(union(gaps, start, end)),
                rms=stats(values(samples, "rms"), 5), bass=stats(values(samples, "bass"), 5),
                curbFrames=timed_hits(samples, "curb", start, end), impactFrames=timed_hits(samples, "impact", start, end),
                accents=counts(scheduled, "kind"), shapes=counts(scheduled, "shape"),
                dropped=counts([r for r in local if r.get("state") == "dropped"], "reason"),
                leadMs=stats(values(local, "leadMs")), offsetMs=stats(values(scheduled, "offsetMs"))))
            start = end
    return summary, identity


def compare(new, old):
    """Do not publish a numerical A/B delta across different playback routes."""
    current, conditions = new
    prior, previous = old
    reasons = [k for k in ("clip", "start", "end") if current[k] != prior[k]]
    for field in conditions:
        if conditions[field] != previous[field] or len(conditions[field]) > 1:
            reasons.append(field)
        elif not conditions[field] and field not in ("language", "videoWidth", "videoHeight"):
            reasons.append(field)
        elif conditions[field] == ["unknown"]:
            reasons.append(field)
    if not current["complete"] or not prior["complete"]:
        reasons.append("incomplete")
    if reasons:
        return {"incompatible": reasons}

    def metrics(clip):
        accent = clip["phases"]["accent"]
        losses = clip["bedLossByReasonSec"]
        return dict(signalSec=clip["signalSec"], analysisSec=clip["analysisSec"],
                    confirmedSec=clip["confirmedSec"], confirmedWithoutBedSec=clip["confirmedWithoutBedSec"],
                    recognizedBedSec=clip["recognizedBedSec"], queuedBedSec=clip["queuedBedSec"],
                    bedSec=clip["bedSec"], lostBedSec=clip["lostBedSec"],
                    musicBedSec=clip["musicBedSec"], rotorSec=clip["rotorSec"],
                    compactBlastScheduled=clip["compactBlastScheduled"],
                    capacitySec=losses.get("capacity", 0), tooEarlySec=losses.get("tooEarly", 0),
                    accents=accent["scheduled"], droppedAccents=accent["dropped"],
                    p95AbsOffsetMs=accent["absOffsetMs"].get("p95"),
                    p50LeadMs=accent["leadMs"].get("p50"), cpuP50=clip["cpu"].get("p50"))

    left, right = metrics(prior), metrics(current)
    return {"delta": {k: round(right[k] - left[k], 3) for k in left
                      if left[k] is not None and right[k] is not None}}


def timestamp(seconds):
    millis = round(seconds * 1000)
    hours, remainder = divmod(millis, 3600000)
    minutes, remainder = divmod(remainder, 60000)
    return f"{hours:02}:{minutes:02}:{remainder / 1000:06.3f}"


def compact(mapping):
    return ", ".join(f"{key} {value}" for key, value in mapping.items()) or "—"


def ranges(spans):
    return ", ".join(f"{timestamp(a)}–{timestamp(b)}" for a, b in spans) or "—"


def markdown(reports):
    yield "# Чувство звука · диагностика"
    yield ""
    yield ("Все интервалы указаны по времени фильма. Перекрытия учтены один раз. "
           "Покрытие очереди — минимум, подтверждённый командой или сбросом после приёма. "
           "Команды Core Haptics учитываются по плановой длительности, даже если позже их прервали. "
           "Физический отклик по ним определить нельзя.")
    yield ""
    yield ("Потери — распознанный фон без команды. При повторных попытках учитывается самая дальняя "
           "достигнутая стадия. capacity означает переполнение очереди, tooEarly — выход за горизонт "
           "планирования, mixed — несколько причин одной стадии, unattributed — нет точной причины, "
           "включая обрезанные начала событий.")
    yield ""
    yield ("Отрицательный запас означает позднее распознавание. Положительное смещение означает позднюю "
           "команду. Паузы в подтверждённом фоне требуют проверки на слух. "
           "Метка двигателя сама по себе не гарантирует достаточную энергию сигнала.")
    yield ""
    yield ("Для сравнения требуется активная отдача, PCM до последних двух секунд отрывка "
           "и покрытие сигналом и анализом не менее 95 %. Задержка аудиовыхода приведена отдельно.")
    for s in reports:
        yield ""
        state = "завершено" if s["complete"] else "неполные данные · " + ", ".join(s["issues"])
        yield f"## {s['clip']} · {timestamp(s['start'])}–{timestamp(s['end'])} · {state}"
        yield ""
        for error in s["playbackErrors"]:
            yield "Ошибка плеера · " + compact(error)
            yield ""
        yield " · ".join(f"{k} {', '.join(v)}" for k, v in s["condition"].items() if v)
        yield ""
        if switch := s.get("qualitySwitch"):
            outputs = ", ".join(f"{v:g}" for v in switch["outputChannels"]) or "—"
            yield (f"Смена качества · {switch['original']} → {switch['resumed'] or '—'} · {switch['cap']} · "
                   f"каналы SampleBufferOutput по порядку подключения · {outputs} · "
                   f"подключено до готовности {switch['beforeReady']} · "
                   f"таймаутов {switch['timeouts']} · этапы чтения · {compact(switch['readStages'])}")
            yield ""
        yield f"Длительность {s['end'] - s['start']:.2f} с · сигнал {s['signalSec']} с · анализ {s['analysisSec']} с"
        yield ""
        margin = s["aheadMs"]
        yield (f"Опережение PCM p05 / p50 / p95, мс · {margin.get('p05', '—')} / "
               f"{margin.get('p50', '—')} / {margin.get('p95', '—')}")
        yield ""
        yield (f"Задержка аудиовыхода p50 {s['outputLatencyMs'].get('p50', '—')} мс · "
               f"буфер ввода-вывода p50 {s['ioBufferMs'].get('p50', '—')} мс")
        yield ""
        yield "Уровни сигнала p50 / p95 · " + compact({
            k: f"{v['p50']} / {v['p95']}" for k, v in s["energy"].items() if v
        })
        yield ""
        yield (f"Двигатель подтверждён {s['confirmedSec']} с · "
               f"подтверждено без команды фона {s['confirmedWithoutBedSec']} с")
        yield ""
        yield (f"Распознано фона {s['recognizedBedSec']} с · прошло через очередь ≥ {s['queuedBedSec']} с · "
               f"запланировано в Core Haptics {s['bedSec']} с · прервано команд {s['phases']['bed']['interrupted']}")
        yield ""
        yield f"Потери фона {s['lostBedSec']} с · по причинам, с · {compact(s['bedLossByReasonSec'])}"
        if "queueReplay" in s:
            replay = s["queueReplay"]
            yield ""
            if replay.get("projected") is None:
                yield "Оценка другой ёмкости пропущена. Нет совпадения исходной модели с данными при скорости 1×."
            else:
                initial, trial = replay["limits"]
                yield (f"Расчёт по журналу при 1× · лимит {initial} блоков воспроизводит все "
                       f"потери от переполнения ({replay['actual']}) по времени. При лимите {trial} "
                       f"прогноз потерь {replay['projected']} блоков, пик заполнения {replay['projectedPeak']}. "
                       "На устройстве альтернативный лимит не проверялся.")
        context = s["context"]
        if s["inputs"]:
            yield ""
            yield ("Источник PCM · " + compact(s["inputs"]) + " · каналы исходной дорожки " +
                   ", ".join(s["sourceChannels"]) + " · кодек " + ", ".join(s["codecs"]))
        if context["engineReasons"]:
            yield ""
            yield "Подтверждение двигателя по окнам · " + compact(context["engineReasons"])
        if s["musicSec"]:
            yield ""
            yield (f"Музыка с оценкой модели ≥ 0,70 · {s['musicSec']} с · фон двигателя внутри "
                   f"{s['musicBedSec']} с. Оценка модели не измеряет громкость.")
        if s["rotorRecognizedSec"] or s["compactBlastCandidates"] or s["enginePickupMs"]:
            yield ""
            yield (f"Фон вертолёта · подготовлено {s['rotorRecognizedSec']} с · команды {s['rotorSec']} с · "
                   f"малые взрывы · команд {s['compactBlastScheduled']} из {s['compactBlastCandidates']} кандидатов · "
                   f"повторный анализ начала гула {s['enginePickupMs']} мс")
        yield ""
        yield (f"Окон анализа {context['windows']} · двигатель с учётом удержания {context['enginePresent']} · "
               f"оценка музыки ≥ 0,5 в {context['musicHigh']} · "
               f"поиск проезда пропущен из-за фона в {context['passBlockedByBackground']}")
        yield ""
        yield "Первые метки Sound Analysis в общем миксе, число окон · " + compact(context["firstLabel"])
        for key, title in (("lostBedGaps", "Распознан фон без команды"),
                           ("bedGaps", "Подтверждён двигатель без команды фона"),
                           ("betweenBeds", "Интервалы между блоками фона, включая естественные паузы"),
                           ("signalGaps", "Пробелы в диагностике сигнала")):
            if s[key]:
                yield ""
                yield f"{title}, до пяти самых длинных от 100 мс · {ranges(s[key])}"
        yield ""
        yield "| Слой | Кандидаты | Поздние | Команды | Отклонения | Запас p05 / p50, мс | Смещение p50 / p95, мс |"
        yield "|---|---:|---:|---:|---:|---:|---:|"
        for key, title in (("bed", "Двигатель"), ("rotor", "Вертолёт"), ("accent", "Акценты"), ("tail", "Продолжения")):
            p = s["phases"][key]
            lead, delay = p["leadMs"], p["offsetMs"]
            late = p["lateRecognition"] if lead else "—"
            yield (f"| {title} | {p['recognized']} | {late} | {p['scheduled']} | {p['dropped']} | "
                   f"{lead.get('p05', '—')} / {lead.get('p50', '—')} | "
                   f"{delay.get('p50', '—')} / {delay.get('p95', '—')} |")
        accent = s["phases"]["accent"]
        if accent["droppedByShape"]:
            yield ""
            yield "Отклонённые рисунки акцентов · " + " · ".join(
                f"{shape} ({compact(reasons)})" for shape, reasons in accent["droppedByShape"].items())
        for label, data in [("Типы акцентов", accent["kinds"]), ("Рисунки акцентов", accent["shapes"]),
                            ("Импульсы внутри рисунков", accent["taps"]), ("Состояния при замерах", s["status"]),
                            ("Окна с признаками неровностей покрытия", s["terrainCandidates"]),
                            ("Окна с признаками столкновения", s["impactCandidates"]),
                            ("Сбросы", s["resets"])] + [
                                (f"Причины отклонения {k}", p["droppedReasons"]) for k, p in s["phases"].items()]:
            if data:
                yield ""
                yield f"{label} · {compact(data)}"
        cpu = s["cpu"]
        motor = s["motorMs"]
        if s["motionReasons"]:
            yield ""
            yield (f"Пригодных акцентов для акселерометра {s['motionEligible']} · "
                   + compact(s["motionReasons"]))
            yield ""
            yield "Медианы изменений ускорения в тысячных g · " + compact({
                k: v['p50'] for k, v in s["motionLevels"].items() if v})
        yield ""
        if motor:
            yield (f"Оценка акселерометра по отдельным импульсам · замеров {motor['n']} · "
                   f"смещение p50 / p95 {motor['p50']} / {motor['p95']} мс · "
                   f"шаг сенсора p50 {s['sensorIntervalMs'].get('p50', '—')} мс")
        else:
            yield (f"Окон замера движения {s['motionWindows']} · шаг сенсора p50 "
                   f"{s['sensorIntervalMs'].get('p50', '—')} мс · нет надёжных оценок отклика мотора.")
        yield ""
        yield (f"CPU p50 / p95 {cpu.get('p50', '—')} / {cpu.get('p95', '—')} % · "
               f"пик памяти {s['memory'].get('max', '—')} МиБ · "
               f"максимальное тепловое состояние {s['thermal'].get('max', '—')} · "
               f"прирост счётчика пропущенных кадров {s['droppedFrames'] if s['droppedFrames'] is not None else '—'}")
        if "comparison" in s:
            result = s["comparison"]
            yield ""
            if "delta" in result:
                yield "Изменение относительно исходного прогона · " + compact(result["delta"])
            else:
                yield "Сравнение пропущено · " + ", ".join(result["incompatible"])
        if "segments" in s:
            yield ""
            yield ("Детализация по 10 с. Дорога и удар показывают число 5-мс кадров микса "
                   "с подходящими акустическими признаками. Один звук может включать много кадров.")
            yield ""
            yield ("| Начало | Сигнал, с | Двигатель, с | Фон распознан / очередь ≥ / команды, с | "
                   "Потери фона, с | Двигатель без фона, с | Дорога | Удар | Акценты | Отклонения, шт. | Запас p05, мс |")
            yield "|---|---:|---:|---:|---|---:|---:|---:|---|---|---:|"
            for t in s["segments"]:
                road, impact = t["curbFrames"], t["impactFrames"]
                yield (f"| {timestamp(t['start'])} | {t['signalSec']} | {t['confirmedSec']} | "
                       f"{t['recognizedBedSec']} / {t['queuedBedSec']} / {t['bedSec']} | {compact(t['bedLossByReasonSec'])} | "
                       f"{t['confirmedWithoutBedSec']} | {road if road is not None else '—'} | "
                       f"{impact if impact is not None else '—'} | {compact(t['accents'])} | {compact(t['dropped'])} | "
                       f"{t['leadMs'].get('p05', '—')} |")


def load(paths, detail, queue_replay=None):
    results = {}
    for path in paths:
        files = sorted(path.glob("*.jsonl")) if path.is_dir() else [path]
        if not files:
            raise ValueError("В каталоге нет файлов JSONL")
        for file in files:
            with file.open(encoding="utf-8") as stream:
                rows = [json.loads(line) for line in stream if line.strip()]
            if any(not isinstance(row, dict) for row in rows):
                raise ValueError("Ожидается один объект на строку")
            result = report(rows, detail)
            if queue_replay:
                s = result[0]
                s["queueReplay"] = replay_bed_queue(rows, s["start"], s["end"], queue_replay) if (
                    s["complete"] and result[1]["rate"] == ["1.0"]
                ) else {}
            key = result[0]["clip"]
            if key in results:
                raise ValueError("Повтор отрывка в одном наборе. Для сравнения используйте --baseline")
            results[key] = result
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("paths", type=Path, nargs="+", help="JSONL files or directories")
    parser.add_argument("--baseline", type=Path, action="append", default=[], help="Earlier file or directory (repeatable)")
    parser.add_argument("--detail", action="store_true", help="Include 10 s segments")
    parser.add_argument("--json", action="store_true", help="Print JSON instead of Markdown")
    parser.add_argument("--strict", action="store_true", help="Exit 1 on incomplete or incompatible traces")
    parser.add_argument("--queue-replay", nargs=2, type=int, metavar=("CURRENT", "TRIAL"),
                        help="Check bed queue capacity against recorded drop times before estimating a new limit at 1x")
    args = parser.parse_args()
    if args.queue_replay and not all(0 < n <= 1024 for n in args.queue_replay):
        parser.error("Допустимая ёмкость очереди от 1 до 1024 блоков")
    try:
        baseline = load(args.baseline, False)
        runs = load(args.paths, args.detail, args.queue_replay)
    except OSError:
        parser.error("Не удалось прочитать файл диагностики")
    except (ValueError, KeyError) as err:
        parser.error(str(err))
    reports = []
    for clip, run in runs.items():
        result = run[0]
        if baseline:
            result["comparison"] = compare(run, baseline[clip]) if clip in baseline else {"incompatible": ["missingClip"]}
        reports.append(result)
    if args.json:
        print(json.dumps(reports, indent=2, ensure_ascii=False, allow_nan=False))
    else:
        print("\n".join(markdown(reports)))
    if args.strict and any(not r["complete"] or "incompatible" in r.get("comparison", {}) for r in reports):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
