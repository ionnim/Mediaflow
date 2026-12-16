#!/usr/bin/env python3
"""Compare separate iPhone runs at original quality and a 4 Mbps cap.

python3 Scripts/haptics-paired.py --strict --clip f1-2 original/ transcode/
python3 Scripts/haptics-paired.py --strict original/ transcode/ > paired.md

Only the selected local JSONL files are read. Never print raw rows, source
fingerprints, paths, profile details or error text from the device.
"""
import argparse
from collections import Counter, defaultdict, deque
import json
import math
from pathlib import Path
import runpy
from statistics import median
import sys


REPORT = runpy.run_path(str(Path(__file__).with_name("haptics-report.py")))
CLIPS = runpy.run_path(str(Path(__file__).with_name("haptics-run.py")))["CLIPS"]
number, timestamp = REPORT["number"], REPORT["timestamp"]
BANDS = ("rms", "bass", "treble")
RADIUS = 60  # 100 ms bins. Six seconds of post-roll in the paired trials.
FIELDS = {"source": "исходный файл", "track": "дорожка", "language": "язык",
          "strength": "сила", "output": "аудиовыход", "volume": "громкость",
          "rate": "скорость", "delay": "задержка", "thermal": "начальная температура"}


def signal_grid(rows, start, end):
    """Keep actual PTS in every bin. A gap must not shift all subsequent bins."""
    grid = {}
    for r in rows:
        if r.get("type") != "signal":
            continue
        pts, until = number(r, "pts"), number(r, "end")
        if pts is None or until is None or not start <= pts < end or abs(until - pts - .1) > .005:
            continue
        bands = [number(r, key) for key in BANDS]
        if any(v is None or v < 0 for v in bands):
            continue
        features = tuple(math.log(v + 1e-6) for v in bands)
        peaks = tuple(number(r, key) for key in ("peakPts", "edgePts"))
        grid[math.floor(pts * 10 + 1e-5)] = pts, features, peaks
    return grid


def correlation(x, y):
    """Pearson correlation in a log-energy band. Ignore nearly constant bands."""
    n = len(x)
    sx, sy = sum(x), sum(y)
    xx = sum(v*v for v in x) - sx*sx/n
    yy = sum(v*v for v in y) - sy*sy/n
    if min(xx, yy) < n * .01**2:
        return None
    return (sum(a*b for a, b in zip(x, y)) - sx*sy/n) / math.sqrt(xx*yy)


def best_shift(reference, target, *, local=False):
    """Find a match across bands, then refine using local transients."""
    scores = []
    for step in range(-RADIUS, RADIUS + 1):
        pairs = [(r[1], target[i+step][1]) for i, r in reference.items() if i+step in target]
        if len(pairs) < max(45, .90 * len(reference)):
            continue
        x, y = zip(*pairs)
        bands = [v for a, b in zip(zip(*x), zip(*y)) if (v := correlation(a, b)) is not None]
        if len(bands) >= 2:
            scores.append((sum(bands) / len(bands), step))
    if not scores:
        return None
    score, step = max(scores)
    # Test separation on the independent local blocks. On long clips a slow
    # rise from quiet to loud dominates the global variance and can produce
    # a broad peak even when every short block agrees about the exact offset.
    runner_up = max((s for s, d in scores if abs(step-d) >= 3), default=-1)
    if score < .60 or (local and score - runner_up < .06) or abs(step) == RADIUS:
        return None
    coarse = median(target[i+step][0] - r[0] for i, r in reference.items() if i+step in target)
    votes = Counter()
    for i, (pts, _, peaks) in reference.items():
        for j in (i+step-1, i+step, i+step+1):
            if j not in target:
                continue
            other, _, candidates = target[j]
            for a, b in zip(peaks, candidates):
                if a is None or b is None or not pts <= a < pts+.101 or not other <= b < other+.101:
                    continue
                if abs(b-a-coarse) <= .075:
                    votes[round(1000 * (b-a))] += 1
    if votes:
        ms, count = votes.most_common(1)[0]
        if count >= max(10, .25 * len(reference)):
            return ms / 1000, score, True
    return coarse, score, False


def align(original, transcode, start, end):
    ref = signal_grid(original, start, end)
    target = signal_grid(transcode, start - RADIUS/10, end + RADIUS/10)
    result = best_shift(ref, target)
    if not result:
        return None
    offset, score, refined = result
    # Re-estimate independently in ~15 s blocks. A reset, a missing segment
    # or a changing offset must not be hidden by a good global correlation.
    count = max(3, round((end-start)/15))
    blocks = [{} for _ in range(count)]
    for i, row in ref.items():
        blocks[int((row[0]-start) * count / (end-start))][i] = row
    local = [best_shift(block, target, local=True) for block in blocks]
    good = [hit for hit in local if hit]
    edge = math.ceil(count/3)
    if len(good) < count * .65 or not any(local[:edge]) or not any(local[-edge:]):
        return None
    if any(abs(d-offset) > (.050 if refined and peak else .130) for d, _, peak in good):
        return None
    return offset, score, refined, len(good), count, max(abs(d-offset) for d, _, _ in good)


def read(folder, clip):
    with (folder / (clip + ".jsonl")).open(encoding="utf-8") as file:
        rows = [json.loads(line) for line in file if line.strip()]
    if not rows or not all(isinstance(r, dict) for r in rows):
        raise ValueError
    if rows[0].get("type") != "start" or rows[0].get("clip") != clip or rows[-1].get("type") != "finish":
        raise ValueError
    return rows


def on_item_axis(rows):
    """Remote events, PCM and signal already use item time. Only play and
    finish use the engine's source time, which can include a subtitle offset.
    The last playback snapshot is taken immediately before normal completion.
    """
    result = []
    last = None
    for r in rows:
        if r.get("type") == "play":
            last = number(r, "itemTime") if r.get("route") == "remoteBypass" else None
            if last is not None:
                r = dict(r, pts=last)
        if r.get("type") == "finish" and last is not None:
            r = dict(r, pts=last)
        result.append(r)
    return result


def trimmed_accents(rows, start, end):
    """A cropped contour keeps its end PTS, texture and kind, but becomes a tail.
    Match only unambiguous spans. A separately recognized continuation can
    also survive after the original accent was discarded.
    """
    sources = defaultdict(list)
    scheduled = defaultdict(list)
    for r in rows:
        if r.get("type") != "event" or r.get("phase") not in ("accent", "tail"):
            continue
        pts, span = number(r, "pts"), number(r, "span")
        if pts is None or not span or span <= 0:
            continue
        key = (r.get("kind"), r.get("shape"), round(pts + span, 6))
        if r.get("state") == "recognized":
            sources[key].append((pts, r["phase"]))
        elif r.get("state") == "scheduled":
            scheduled[key].append((pts, r["phase"]))
    count = 0
    for key, candidates in sources.items():
        if len(candidates) != 1 or len(scheduled[key]) != 1:
            continue
        pts, phase = candidates[0]
        at, target = scheduled[key][0]
        if phase == "accent" and target == "tail" and start <= pts < at < end:
            count += 1
    return count


def measure(rows, shift=0):
    meta = rows[0]
    start, end = float(meta["start"]) + shift, float(meta["end"]) + shift
    # Recompute union, loss spans and all counts over the same signal, keeping
    # the original history and post-roll. Never trim away uncovered endpoints.
    summary, _ = REPORT["report"]([dict(meta, start=start, end=end)] + rows[1:], False)
    plays = [r for r in rows if r.get("type") == "play" and start <= float(r["pts"]) < end]
    summary["clockDelta"] = REPORT["stats"]([1000 * d for d in REPORT["values"](plays, "clockDelta")])
    summary["clockMapped"] = sum(r.get("clockMapped") == "1" for r in plays)
    summary["trimmedAccents"] = trimmed_accents(rows, start, end)
    return summary


def controls(rows, start, end, original):
    plays = [r for r in rows if r.get("type") == "play"]
    samples = [r for r in plays if start <= float(r["pts"]) < end]
    values = {}
    issues = []
    expected = ("DirectPlay", "original") if original else ("Transcode", "mbps4")
    if not samples or any((r.get("mode"), r.get("quality")) != expected for r in samples):
        issues.append("режим или качество")
    for key in ("source", "track", "language", "strength", "output", "volume", "rate", "delay"):
        observed = {number(r, key) if key in ("rate", "delay", "volume") else r.get(key) for r in samples}
        if len(observed) != 1 or observed.intersection({None, "", "?", "unknown"}):
            issues.append(FIELDS[key])
        else:
            values[key] = observed.pop()
    if values.get("rate") != 1:
        issues.append("скорость")
    initial = number(plays[0], "thermal") if plays else None
    if initial not in (0, 1, 2, 3):
        issues.append("начальная температура")
    values["thermal"] = initial
    # Check playback telemetry as well as decoded PCM. Lookahead can otherwise
    # cover a discontinuity or extend beyond the actual end of viewing.
    times = [start] + [float(r["pts"]) for r in samples] + [end]
    if any(b-a > 2.5 or b-a < -.1 for a, b in zip(times, times[1:])):
        issues.append("разрыв часов плеера")
    # A temporary speed override can leave the selected speed at 1x. The
    # range of PTS minus uptime also detects a pause followed by a catch-up.
    # Allow for ~100 ms quantisation on the loopback route and snapshot jitter.
    drift = [float(r["pts"])-t for r in samples if (t := number(r, "uptime")) is not None]
    if len(drift) != len(samples) or (drift and max(drift)-min(drift) > .35):
        issues.append("расхождение с часами устройства")
    # Brief interruptions can fall between snapshots. Status PTS is in the
    # movie clock, so use the measured 1x mapping from uptime to item time.
    anchor = median(drift) if drift else None
    for r in rows:
        if r.get("type") == "status" and r.get("status") != "active":
            t = number(r, "uptime")
            pos = t + anchor if t is not None and anchor is not None else number(r, "pts")
            if pos is not None and start <= pos < end:
                issues.append("приостановка эффектов")
                break
    if any(r.get("status") != "active" for r in samples):
        issues.append("приостановка эффектов")
    return values, issues


def matching_accents(original, transcode, a, b, shift):
    """One-to-one matches of scheduled accents with the same label, within 100 ms."""
    def accents(rows, offset):
        return sorted((float(r["pts"])-offset, r["kind"]) for r in rows if r.get("type") == "event"
                      and r.get("phase") == "accent" and r.get("state") == "scheduled"
                      and a+offset <= float(r["pts"]) < b+offset)

    pending = defaultdict(deque)
    for t, kind in accents(transcode, shift):
        pending[kind].append(t)
    count = 0
    for t, kind in accents(original, 0):
        times = pending[kind]
        while times and times[0] < t-.100001:
            times.popleft()
        if times and times[0] <= t+.100001:
            times.popleft()
            count += 1
    return count


def matching_bed(original, transcode, a, b, shift):
    """Intersect scheduled spans, including blocks crossing the clip boundaries."""
    def spans(rows, offset):
        stages, _ = REPORT["bed_coverage"](rows, a + offset, b + offset)
        return [(x - offset, y - offset) for x, y in stages["scheduled"]]

    left = spans(original, 0)
    missing = REPORT["uncovered"](left, spans(transcode, shift))
    return REPORT["seconds"](REPORT["uncovered"](left, missing))


def compare(original, transcode):
    transcode = on_item_axis(transcode)
    direct, raw = measure(original), measure(transcode)
    a, b = direct["start"], direct["end"]
    if (a, b) != (raw["start"], raw["end"]) or direct["clip"] != raw["clip"] or b-a != CLIPS[direct["clip"]]:
        raise ValueError
    match = align(original, transcode, a, b)
    shift = match[0] if match else 0
    corrected = measure(transcode, shift)
    left, problems = controls(original, a, b, True)
    right, other = controls(transcode, min(a, a+shift), max(b, b+shift), False)
    problems.extend(other)
    problems.extend(FIELDS[key] for key in left if left.get(key) != right.get(key))
    if not match:
        problems.append("ненадёжное или меняющееся смещение")
    for trial in (direct, raw, corrected):
        if not trial["complete"] or trial["playbackErrors"]:
            problems.append("неполное покрытие или ошибка воспроизведения")
        if not trial["aheadMs"] or not trial["inputs"] or len(trial["condition"]["channels"]) != 1:
            problems.append("вход анализа")
    if not problems:
        corrected["matching"] = matching_accents(original, transcode, a, b, shift)
        corrected["matchingBedSec"] = matching_bed(original, transcode, a, b, shift)
    return direct, raw, corrected, match, (left["thermal"], right["thermal"]), sorted(set(problems))


def metrics(s):
    phases = s["phases"]
    accent = phases["accent"]
    rejected = accent["droppedReasons"]
    return (
        ("Сигнал / анализ, с", f"{s['signalSec']:.2f} / {s['analysisSec']:.2f}"),
        ("Опережение PCM, медиана, мс", s["aheadMs"].get("p50")),
        ("Запас распознавания акцента, медиана, мс", accent["leadMs"].get("p50")),
        ("Акценты, распознано / из них поздно", f"{accent['recognized']} / {accent['lateRecognition']}"),
        ("Акценты, отброшено по времени", sum(rejected.get(k, 0) for k in ("lateAtEnqueue", "lateInQueue"))),
        ("Акценты, сохранилось только затухание", s["trimmedAccents"]),
        ("Акценты, запланировано", accent["scheduled"]),
        ("Из них неровности дороги", accent["shapes"].get("curb", 0)),
        ("Из них проезды", accent["shapes"].get("pass", 0)),
        ("Из них выстрелы и очереди", accent["kinds"].get("crack", 0)),
        ("Из них взрывы", accent["kinds"].get("blast", 0)),
        ("Отклонение времени команды акцента, p95, мс", accent["absOffsetMs"].get("p95")),
        ("Фон двигателя, распознано / запланировано, с", f"{s['recognizedBedSec']:.2f} / {s['bedSec']:.2f}"),
        ("Подтверждён двигатель без команды фона, с", s["confirmedWithoutBedSec"]),
        ("Фон вертолёта, запланировано, с", s["rotorSec"]),
        ("Всего команд с продолжениями", sum(p["scheduled"] for p in phases.values())),
        ("Акселерометр, подтверждено / пригодно", f"{s['motorMs'].get('n', 0)} / {s['motionEligible']}"),
        ("Отклонение по акселерометру, медиана, мс", s["motorMs"].get("p50")),
        ("CPU процесса, медиана, %", s["cpu"].get("p50")),
        ("Отсчёты буферизации", s["status"].get("buffering", 0)),
        ("Пропущено кадров", s["droppedFrames"]),
    )


def render(pair):
    direct, raw, corrected, match, thermal, issues = pair
    status = "пара отклонена · " + ", ".join(issues) if issues else "условия совпали"
    print(f"{timestamp(direct['start'])}–{timestamp(direct['end'])} · {status}\n")
    for title, s, initial in zip(("Оригинал", "4 Мбит/с"), (direct, raw), thermal):
        c = s["condition"]
        volume = s["volume"].get("p50")
        print(f"- {title} · {', '.join(c['mode'])} · {', '.join(c['route'])} "
              f"· дорожка {', '.join(c['track'])} {', '.join(c['language'])} "
              f"· {', '.join(s['codecs'])} · каналов в источнике {', '.join(s['sourceChannels'])} "
              f"· на входе {', '.join(c['channels'])} ({', '.join(s['inputs'])}) · {', '.join(c['output'])} "
              f"· громкость {format(volume, '.1%') if volume is not None else '—'} "
              f"· сила {', '.join(c['strength'])} · скорость {', '.join(c['rate'])}× "
              f"· задержка {', '.join(c['delay'])} с · тепловое состояние в начале / максимум "
              f"{initial if initial is not None else '—'} / {s['thermal'].get('max', '—')}")
    print()
    if match:
        d, score, refined, good, blocks, deviation = match
        precision = "с уточнением по пикам" if refined else "по 100-мс окнам"
        print(f"Смещение HLS относительно оригинала {d*1000:+.0f} мс {precision}. "
              f"Корреляция {score:.3f}. Устойчивых участков {good} из {blocks}, "
              f"максимальное расхождение с общей оценкой {deviation*1000:.0f} мс.\n")
    delta = raw["clockDelta"]
    if delta:
        print(f"По часам движка медиана разности currentTime − sourceTime равна {delta['p50']:+.0f} мс. "
              f"Привязка по картинке отмечена в {raw['clockMapped']} из {raw['playSamples']} отсчётов.\n")
    if issues:
        return
    print("| Показатель | Оригинал | 4 Мбит/с по часам | 4 Мбит/с по звуку |")
    print("|---|---:|---:|---:|")
    for cells in zip(metrics(direct), metrics(raw), metrics(corrected)):
        print("| " + cells[0][0] + " | " + " | ".join("—" if v is None else str(v) for _, v in cells) + " |")
    print(f"\nСовпадений акцентов по метке и времени с допуском 100 мс после выравнивания "
          f"· {corrected['matching']}. Каждый акцент учитывается один раз. "
          f"Фон двигателя совпал по времени на {corrected['matchingBedSec']:.2f} с.\n")


def totals(trials):
    duration = sum(s["end"] - s["start"] for s, _ in trials)
    print(f"## Все выбранные сцены после выравнивания · {duration:.0f} с\n")
    print("| Режим | Сигнал, с | Анализ, с | Акценты распознаны | Из них поздно | Акценты запланированы | Фон, с |")
    print("|---|---:|---:|---:|---:|---:|---:|")
    for label, series in zip(("Оригинал", "4 Мбит/с"), zip(*trials)):
        acc = [s["phases"]["accent"] for s in series]
        print(f"| {label} | {sum(s['signalSec'] for s in series):.2f} | {sum(s['analysisSec'] for s in series):.2f} "
              f"| {sum(p['recognized'] for p in acc)} | {sum(p['lateRecognition'] for p in acc)} "
              f"| {sum(p['scheduled'] for p in acc)} | {sum(s['bedSec'] for s in series):.2f} |")
    print(f"\nПосле выравнивания совпало {sum(s['matching'] for _, s in trials)} акцентов "
          f"и {sum(s['matchingBedSec'] for _, s in trials):.2f} с фона двигателя.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("original", type=Path)
    parser.add_argument("transcode", type=Path)
    parser.add_argument("--clip", choices=CLIPS, action="append")
    parser.add_argument("--strict", action="store_true", help="Fail if any requested pair is missing or rejected")
    args = parser.parse_args()
    failed = False
    valid = []
    print("# Чувство звука · оригинал и 4 Мбит/с\n")
    print("Для HLS позиции play и finish приведены к часам AVPlayer по itemTime, если поле доступно. "
          "Звук и команды уже используют эту шкалу. По часам взяты одинаковые позиции. "
          "По звуку интервал HLS сдвинут по корреляции "
          "громкости и энергии низких и высоких частот. Положительное смещение означает более позднюю "
          "позицию звука в записи HLS. Физическую задержку мотора по нему определить нельзя.\n")
    print("Отрицательный запас означает позднее распознавание. Команды учитываются при планировании, "
          "даже если их позже прервали. Тепловое состояние iOS дано по шкале от 0 до 3.\n")
    print("Акселерометр оценивает начало движения относительно расчётного момента эффекта "
          "только на отдельных импульсах при нулевой громкости. CPU учитывает весь процесс "
          "вместе с воспроизведением видео.\n")
    for clip in dict.fromkeys(args.clip or CLIPS):
        print(f"## {clip}\n")
        try:
            pair = compare(read(args.original, clip), read(args.transcode, clip))
            render(pair)
            failed |= bool(pair[-1])
            if not pair[-1]:
                valid.append((pair[0], pair[2]))
        except (OSError, ValueError, TypeError, KeyError, OverflowError):
            print("Пара отклонена. Проверьте наличие файлов, границы сцены и полноту записей.\n")
            failed = True
    if not failed and len(valid) > 1:
        totals(valid)
    return int(failed and args.strict)


if __name__ == "__main__":
    sys.exit(main())
