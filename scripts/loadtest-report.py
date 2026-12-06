#!/usr/bin/env python3
"""Зведення прогону k6 по часових вікнах (День 23): RPS, p50/p95, помилки за кодами + поди/CPU з watch.csv.

    scripts/loadtest-report.py loadtest/results/<run> [--window 30] [--markdown]

Вхід: k6.csv.gz (k6 --out csv) і watch.csv (scripts/k8s-watch.sh) з одного каталогу. Лише stdlib.
"""
import argparse
import csv
import gzip
import os
from collections import Counter, defaultdict
from datetime import datetime, timezone


def pct(values, p):
    if not values:
        return 0.0
    s = sorted(values)
    k = max(0, min(len(s) - 1, round(p / 100 * (len(s) - 1))))
    return s[k]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('run')
    ap.add_argument('--window', type=int, default=30)
    ap.add_argument('--name', default=None, help='лише запити з цим тегом name (search, listings.show…)')
    ap.add_argument('--markdown', action='store_true')
    a = ap.parse_args()

    dur = defaultdict(list)
    codes = defaultdict(Counter)
    t0 = None
    with gzip.open(os.path.join(a.run, 'k6.csv.gz'), 'rt') as f:
        for row in csv.DictReader(f):
            if row['metric_name'] != 'http_req_duration' or row.get('name') == 'setup':
                continue
            if a.name and row.get('name') != a.name:
                continue
            ts = int(row['timestamp'])
            t0 = ts if t0 is None else min(t0, ts)
            dur[ts].append(float(row['metric_value']))
            codes[ts][row['status']] += 1

    buckets = defaultdict(lambda: {'d': [], 'c': Counter()})
    for ts, values in dur.items():
        b = (ts - t0) // a.window
        buckets[b]['d'].extend(values)
        buckets[b]['c'].update(codes[ts])

    # watch.csv: час UTC без дати → секунди доби; зіставляємо з k6 за тією ж секундою доби.
    pods = defaultdict(list)
    wpath = os.path.join(a.run, 'watch.csv')
    if os.path.exists(wpath):
        day0 = datetime.fromtimestamp(t0, timezone.utc)
        sod0 = day0.hour * 3600 + day0.minute * 60 + day0.second
        with open(wpath) as f:
            for row in csv.DictReader(f):
                h, m, s = map(int, row['time'].split(':'))
                b = (h * 3600 + m * 60 + s - sod0) // a.window
                pods[b].append(row)

    header = ['t, с', 'RPS', 'p50, мс', 'p95, мс', 'помилки', 'коди ≠2xx', 'поди (ready)', 'HPA CPU %', 'CPU web, m']
    rows = []
    for b in sorted(buckets):
        d, c = buckets[b]['d'], buckets[b]['c']
        total = sum(c.values())
        bad = {k: v for k, v in c.items() if not k.startswith('2')}
        w = pods.get(b, [])
        ready = max((int(r['ready'] or 0) for r in w), default=0)
        hpa = max((int(r['hpa_cpu_pct']) for r in w if r['hpa_cpu_pct']), default=0)
        cpu = max((int(r['web_cpu_m']) for r in w if r['web_cpu_m']), default=0)
        rows.append([
            f'{b * a.window}–{(b + 1) * a.window}', f'{total / a.window:.1f}', f'{pct(d, 50):.0f}', f'{pct(d, 95):.0f}',
            f'{100 * sum(bad.values()) / total:.1f}%' if total else '-',
            ' '.join(f'{k}:{v}' for k, v in sorted(bad.items())) or '—',
            str(ready) if w else '?', str(hpa) if w else '?', str(cpu) if w else '?',
        ])

    if a.markdown:
        print('| ' + ' | '.join(header) + ' |')
        print('|' + '---|' * len(header))
        for r in rows:
            print('| ' + ' | '.join(r) + ' |')
    else:
        widths = [max(len(h), *(len(r[i]) for r in rows)) for i, h in enumerate(header)]
        print('  '.join(h.ljust(widths[i]) for i, h in enumerate(header)))
        for r in rows:
            print('  '.join(v.ljust(widths[i]) for i, v in enumerate(r)))


if __name__ == '__main__':
    main()
