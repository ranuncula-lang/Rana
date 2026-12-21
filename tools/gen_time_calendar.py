#!/usr/bin/env python3
"""Writes tests/scala-cases/x_time_calendar.rana: 3005 times of the years 1 to 9999 at eight offsets, with the
ISO 8601 text, the day of the week and the round trips that Python's datetime gives (A77). The case is kept in the
repository; this script only shows how it was made (it is not run by the tests). Run it from the repository root."""
import datetime, random

random.seed(1)
E = datetime.datetime(1970, 1, 1)
lo = int((datetime.datetime(1, 1, 2) - E).total_seconds() * 1000)
hi = int((datetime.datetime(9999, 12, 30) - E).total_seconds() * 1000)
vals = [random.randint(lo, hi) for _ in range(3000)] + [0, -1, 951782400000, 951868800000, -2208988800001]
items, outs = [], []
for v in vals:
    o = random.choice([0, 540, -300, 330, -90, 59, -1439, 1439])
    d = E + datetime.timedelta(milliseconds=v + o * 60000)
    s = '%04d-%02d-%02dT%02d:%02d:%02d.%03d' % (d.year, d.month, d.day, d.hour, d.minute, d.second, d.microsecond // 1000)
    if o == 0:
        s += 'Z'
    else:
        a = abs(o)
        s += '%s%02d:%02d' % ('+' if o > 0 else '-', a // 60, a % 60)
    outs.append(f";; out: {s} {d.isoweekday()} Ok {v} True")
    items.append(f"(Pair {o} {v})")
parts = [items[i:i + 200] for i in range(0, len(items), 200)]
src = outs + [
    ";; A77-2, A77-4, A77-5, A77-6, A77-7: 3005 times of the years 1 to 9999 at eight offsets, as Python's datetime",
    ";; writes them (tools/gen_time_calendar.py made this file): Time.write-iso, Time.weekday, Time.parse-iso of what",
    ";; write-iso wrote, and Time.to-ms of what Time.of-ms gave",
    "project { entry: Main.main, },",
    "",
    "line: Pair Num Num -> Text,",
    "line: \\p. case p",
    "  | Pair o v -> \"\\(Time.write-iso o v) \\(Time.weekday (Time.of-ms o v)) \\(inspect (Time.parse-iso (Time.write-iso o v))) \\(inspect (= (Time.to-ms o (Time.of-ms o v)) (Ok v)))\",",
    "",
]
for k, p in enumerate(parts):
    src.append(f"part{k}: [")
    src += ["  " + " ".join(p[i:i + 4]) for i in range(0, len(p), 4)]
    src.append("],")
src.append("")
src.append("main: do {")
src += [f"  Io.println (Text.join \"\\n\" (map line part{k}))," for k in range(len(parts))]
src.append("},")
open("tests/scala-cases/x_time_calendar.rana", "w").write("\n".join(src) + "\n")
