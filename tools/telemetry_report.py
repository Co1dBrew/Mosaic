#!/usr/bin/env python3
"""
把 App 导出的埋点 JSONL 汇总成分析口径（docs/TRACKING_SPEC.md §5）。

这是埋点链路的「消费」端：采集 → 落盘 → 本脚本 → Quick BI / 复盘。

用法
    python3 tools/telemetry_report.py events.jsonl              # 打印报告
    python3 tools/telemetry_report.py events.jsonl --csv out/   # 另导出 CSV 给 BI

只依赖标准库，不需要 pandas。
"""

from __future__ import annotations

import argparse
import csv
import json
import os
import sys
from collections import Counter, defaultdict
from datetime import datetime, timezone


# --------------------------------------------------------------------------- #
# 载入
# --------------------------------------------------------------------------- #

def load(path: str) -> list[dict]:
    events, bad = [], 0
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                events.append(json.loads(line))
            except json.JSONDecodeError:
                bad += 1
    if bad:
        print(f"⚠️  跳过 {bad} 行无法解析的记录", file=sys.stderr)
    return events


def day_of(event: dict) -> str:
    """事件所属自然日（本地时区，TRACKING_SPEC §5）。"""
    ts = event["ts"] / 1000
    return datetime.fromtimestamp(ts, tz=timezone.utc).astimezone().strftime("%Y-%m-%d")


def percentile(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = min(int(round(p / 100 * (len(ordered) - 1))), len(ordered) - 1)
    return ordered[idx]


# --------------------------------------------------------------------------- #
# 口径
# --------------------------------------------------------------------------- #

def activity(events: list[dict]) -> list[dict]:
    """§5.1 DAU 与人均使用时长。"""
    dau: dict[str, set] = defaultdict(set)
    session_ms: dict[str, int] = defaultdict(int)
    for e in events:
        day = day_of(e)
        if e["event_name"] == "app_launch":
            dau[day].add(e["install_id"])
        elif e["event_name"] == "app_background":
            session_ms[day] += e.get("session_ms", 0)
    rows = []
    for day in sorted(dau):
        users = len(dau[day])
        rows.append({
            "day": day,
            "dau": users,
            "avg_session_min": round(session_ms[day] / users / 60000, 1) if users else 0.0,
        })
    return rows


def retention(events: list[dict]) -> list[dict]:
    """§5.2 Cohort 留存，口径与 Quick BI 手游看板对齐。"""
    active: dict[str, set] = defaultdict(set)   # install_id -> {day}
    for e in events:
        if e["event_name"] == "app_launch":
            active[e["install_id"]].add(day_of(e))

    cohorts: dict[str, list[str]] = defaultdict(list)
    for install, days in active.items():
        cohorts[min(days)].append(install)

    rows = []
    for d0 in sorted(cohorts):
        base = datetime.strptime(d0, "%Y-%m-%d")
        members = cohorts[d0]
        row = {"cohort": d0, "size": len(members)}
        for n in (1, 7, 30):
            target = (base + __import__("datetime").timedelta(days=n)).strftime("%Y-%m-%d")
            kept = sum(1 for m in members if target in active[m])
            row[f"d{n}"] = round(kept / len(members), 4) if members else 0.0
        rows.append(row)
    return rows


def creation_funnel(events: list[dict]) -> list[dict]:
    """§5.3 创作漏斗。重点看第 3 步 —— 多模态混排到底有没有人用。"""
    steps = [
        ("app_launch", lambda e: True),
        ("note_create", lambda e: True),
        ("block_add(非文字)", lambda e: e.get("block_kind") != "text"),
        ("summary_generate", lambda e: True),
        ("summary_view", lambda e: True),
    ]
    reached: list[set] = []
    for name, predicate in steps:
        base = name.split("(")[0]
        reached.append({e["install_id"] for e in events
                        if e["event_name"] == base and predicate(e)})

    rows, previous = [], None
    for (name, _), users in zip(steps, reached):
        rows.append({
            "step": name,
            "users": len(users),
            "conversion": round(len(users) / len(previous), 4) if previous else 1.0,
        })
        previous = users if users else previous
    return rows


def search_quality(events: list[dict]) -> dict:
    """§5.4 检索质量。`click_rank1_rate` 是线上版的 Recall@1。"""
    queries = [e for e in events if e["event_name"] == "search_query"]
    results = [e for e in events if e["event_name"] == "search_result"]
    empties = [e for e in events if e["event_name"] == "search_no_result"]
    clicks = [e for e in events if e["event_name"] == "search_result_click"]
    opens = [e for e in events if e["event_name"] == "search_open"]
    abandons = [e for e in events if e["event_name"] == "search_abandon"]

    by_mode: dict[str, list[float]] = defaultdict(list)
    for e in results:
        by_mode[e.get("retrieval_mode", "unknown")].append(e.get("latency_ms", 0))

    rank1 = sum(1 for e in clicks if e.get("rank") == 1)
    short_empty = sum(1 for e in empties if e.get("query_len", 99) < 3)

    return {
        "queries": len(queries),
        "no_result_rate": round(len(empties) / len(queries), 4) if queries else 0.0,
        "short_query_share_of_empty": round(short_empty / len(empties), 4) if empties else 0.0,
        "click_rank1_rate": round(rank1 / len(results), 4) if results else 0.0,
        "abandon_rate": round(len(abandons) / len(opens), 4) if opens else 0.0,
        "latency_p50_ms": {m: round(percentile(v, 50)) for m, v in by_mode.items()},
        "latency_p95_ms": {m: round(percentile(v, 95)) for m, v in by_mode.items()},
        "query_lang": dict(Counter(e.get("query_lang", "?") for e in queries)),
    }


def block_mix(events: list[dict]) -> dict:
    """产品核心主张的验证：一条笔记真的会混装多类媒体吗。"""
    adds = [e for e in events if e["event_name"] == "block_add"]
    return {
        "by_kind": dict(Counter(e.get("block_kind", "?") for e in adds)),
        "non_text_share": round(
            sum(1 for e in adds if e.get("block_kind") != "text") / len(adds), 4
        ) if adds else 0.0,
    }


# --------------------------------------------------------------------------- #
# 输出
# --------------------------------------------------------------------------- #

def table(title: str, rows: list[dict]) -> None:
    print(f"\n── {title} " + "─" * max(0, 56 - len(title)))
    if not rows:
        print("  （无数据）")
        return
    headers = list(rows[0].keys())
    widths = [max(len(h), *(len(str(r[h])) for r in rows)) for h in headers]
    print("  " + "  ".join(h.ljust(w) for h, w in zip(headers, widths)))
    for r in rows:
        print("  " + "  ".join(str(r[h]).ljust(w) for h, w in zip(headers, widths)))


def main() -> int:
    ap = argparse.ArgumentParser(description="Mosaic 埋点汇总")
    ap.add_argument("jsonl", help="App 设置页导出的 events.jsonl")
    ap.add_argument("--csv", metavar="DIR", help="同时把各表导出为 CSV，供 Quick BI 导入")
    args = ap.parse_args()

    events = load(args.jsonl)
    if not events:
        print("没有可用事件。", file=sys.stderr)
        return 1

    span = f"{day_of(min(events, key=lambda e: e['ts']))} ~ {day_of(max(events, key=lambda e: e['ts']))}"
    print(f"事件 {len(events)} 条 | 设备 {len({e['install_id'] for e in events})} 台 | 区间 {span}")

    act, ret, fun = activity(events), retention(events), creation_funnel(events)
    table("活跃 (§5.1)", act)
    table("Cohort 留存 (§5.2)", ret)
    table("创作漏斗 (§5.3)", fun)

    print("\n── 检索质量 (§5.4) " + "─" * 40)
    for key, value in search_quality(events).items():
        print(f"  {key:28s} {value}")

    print("\n── 多模态使用 " + "─" * 45)
    for key, value in block_mix(events).items():
        print(f"  {key:28s} {value}")

    if args.csv:
        os.makedirs(args.csv, exist_ok=True)
        for name, rows in (("activity", act), ("retention", ret), ("funnel", fun)):
            path = os.path.join(args.csv, f"{name}.csv")
            with open(path, "w", newline="", encoding="utf-8-sig") as fh:
                writer = csv.DictWriter(fh, fieldnames=list(rows[0].keys()))
                writer.writeheader()
                writer.writerows(rows)
            print(f"\n已导出 {path}")

    return 0


if __name__ == "__main__":
    sys.exit(main())
