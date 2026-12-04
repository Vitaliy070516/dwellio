#!/usr/bin/env python3
"""Порівняння відбитка відновленої бази з маніфестом бекапу (День 20).

    verify-manifest.py <dump.manifest.json> '<json з scripts/sql/backup-manifest.sql>'

Спільне для scripts/restore-drill.sh (одноразова база) і scripts/restore-prod.sh (прод після restore).
Код виходу 0 — усе збігається; 1 — розбіжність (таблиці друкуються з позначкою MISMATCH).
"""
import json
import sys


def main() -> int:
    with open(sys.argv[1], encoding="utf-8") as f:
        expected = json.load(f)["database"]
    actual = json.loads(sys.argv[2])

    ok = True
    for key in ("server_version_num", "extensions", "indexes"):
        if expected[key] != actual[key]:
            ok = False
            print(f"  {key}: expected {expected[key]!r}, got {actual[key]!r}")

    for table in sorted(set(expected["tables"]) | set(actual["tables"])):
        e, a = expected["tables"].get(table), actual["tables"].get(table)
        ok &= e == a
        print(f"  {table:<24} {str(e):>8} → {str(a):<8} {'ok' if e == a else 'MISMATCH'}")

    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
