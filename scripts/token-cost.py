#!/usr/bin/env python3
"""프로젝트 JSONL에서 토큰 사용량과 비용을 계산한다.

Usage:
    python3 ~/.claude/scripts/token-cost.py <snapshot_unix_timestamp> [project_cwd]

    snapshot_unix_timestamp: ~/.claude/worklogs/.snapshot의 timestamp (unix epoch, 0이면 전체,
        latest 면 가장 최근 세션만 — 그 프로젝트의 첫 기록)
    project_cwd: 프로젝트 경로 (기본: 현재 디렉토리)

Output:
    <total_tokens>,<total_cost>,<last_model>
    예: 52340,0.234,claude-sonnet-4-6
"""

import json
import glob
import os
import re
import sys
from datetime import datetime, timezone

# USD per 1M tokens: (input, output, 5m cache write, 1h cache write, cache read)
# https://platform.claude.com/docs/en/about-claude/pricing — 2026-12-25 확인
PRICING = {
    "claude-fable-5-2": (8, 40, 10, 16, 0.2),
    "claude-mythos-5-2": (8, 40, 10, 16, 0.2),
    "claude-fable-5-1": (10, 50, 12.5, 20, 0.25),
    "claude-mythos-5-1": (10, 50, 12.5, 20, 0.25),
    "claude-fable-5": (10, 50, 12.5, 20, 1),
    "claude-mythos-5": (10, 50, 12.5, 20, 1),
    "claude-opus-5-6": (4, 20, 5, 8, 0.2),
    "claude-opus-5-5": (4, 20, 5, 8, 0.2),
    "claude-opus-5": (5, 25, 6.25, 10, 0.5),
    "claude-opus-4-8": (5, 25, 6.25, 10, 0.5),
    "claude-opus-4-7": (5, 25, 6.25, 10, 0.5),
    "claude-opus-4-6": (5, 25, 6.25, 10, 0.5),
    "claude-opus-4-5": (5, 25, 6.25, 10, 0.5),
    "claude-opus-4-1": (15, 75, 18.75, 30, 1.5),
    "claude-opus-4": (15, 75, 18.75, 30, 1.5),
    "claude-sonnet-5-6": (2, 10, 2.5, 4, 0.1),
    "claude-sonnet-5-5": (2, 10, 2.5, 4, 0.1),
    "claude-sonnet-5": (2, 10, 2.5, 4, 0.2),
    "claude-sonnet-4-6": (3, 15, 3.75, 6, 0.3),
    "claude-sonnet-4-5": (3, 15, 3.75, 6, 0.3),
    "claude-sonnet-4": (3, 15, 3.75, 6, 0.3),
    "claude-haiku-5-5": (0.1, 0.5, 0.125, 0.2, 0.01),
    "claude-haiku-4-5": (1, 5, 1.25, 2, 0.1),
}
# Haiku 5.5 는 프롬프트(입력 + 캐시 읽기/쓰기)가 10만 토큰을 넘으면 비싼 단가
HAIKU_55_LONG = (0.50, 2.50, 0.625, 1.0, 0.05)
# fast mode 입력 단가 (출력·캐시도 같은 배수로 오른다)
FAST_INPUT = {
    "claude-fable-5-2": 16, "claude-mythos-5-2": 16,
    "claude-opus-5-6": 8, "claude-opus-5-5": 8, "claude-opus-5": 10,
}


def normalize_model(model: str) -> str:
    """claude-sonnet-4-6-20250514, claude-opus-5-5[1m] → 가격표의 키"""
    return re.sub(r"(-\d{8})?(\[1m\])?$", "", model or "")


def calc_cost(model: str, usage: dict) -> float:
    name = normalize_model(model)
    price = PRICING.get(name)
    if not price:
        return 0.0

    input_tokens = usage.get("input_tokens", 0)
    output_tokens = usage.get("output_tokens", 0)
    cache_read = usage.get("cache_read_input_tokens", 0)
    cache_creation = usage.get("cache_creation_input_tokens", 0)
    write_1h = (usage.get("cache_creation") or {}).get("ephemeral_1h_input_tokens", 0)
    write_5m = max(cache_creation - write_1h, 0)

    if name == "claude-haiku-5-5" and input_tokens + cache_read + cache_creation > 100_000:
        price = HAIKU_55_LONG
    multiplier = 1.0
    if usage.get("speed") == "fast" and name in FAST_INPUT:
        multiplier *= FAST_INPUT[name] / price[0]
    if usage.get("inference_geo") == "us":
        multiplier *= 1.1

    p_in, p_out, p_5m, p_1h, p_read = price
    return multiplier * (
        input_tokens * p_in
        + output_tokens * p_out
        + write_5m * p_5m
        + write_1h * p_1h
        + cache_read * p_read
    ) / 1_000_000


def encode_project_path(cwd: str) -> str:
    # Claude Code 는 영문·숫자가 아닌 글자를 모두 '-' 로 바꾼다
    return re.sub(r"[^A-Za-z0-9]", "-", cwd)


def process_jsonl(jsonl_path, after_iso, seen):
    total_tokens = 0
    total_cost = 0.0
    last_model = ""

    with open(jsonl_path) as f:
        for line in f:
            try:
                obj = json.loads(line.strip())
                if obj.get("type") != "assistant":
                    continue
                ts = obj.get("timestamp", "")
                if ts <= after_iso:
                    continue

                msg = obj.get("message", {})
                model = msg.get("model", "")
                usage = msg.get("usage", {})

                # 응답 하나가 여러 줄에 같은 usage 로 저장된다 → 한 번만 센다
                msg_id = msg.get("id")
                if msg_id:
                    if msg_id in seen:
                        continue
                    seen.add(msg_id)

                if model:
                    last_model = normalize_model(model)

                tokens = (
                    usage.get("input_tokens", 0)
                    + usage.get("output_tokens", 0)
                    + usage.get("cache_read_input_tokens", 0)
                    + usage.get("cache_creation_input_tokens", 0)
                )
                total_tokens += tokens
                total_cost += calc_cost(model, usage)
            except (json.JSONDecodeError, KeyError):
                continue

    return total_tokens, total_cost, last_model


def latest_session_files(project_dir):
    """첫 기록용: 가장 최근에 쓴 세션 로그 하나와 그 하위 에이전트 로그"""
    top = glob.glob(os.path.join(project_dir, "*.jsonl"))
    if not top:
        return []
    newest = max(top, key=os.path.getmtime)
    sub = os.path.join(newest[: -len(".jsonl")], "**", "*.jsonl")
    return [newest] + glob.glob(sub, recursive=True)


def main():
    if len(sys.argv) < 2:
        print("Usage: token-cost.py <snapshot_unix_timestamp> [project_cwd]", file=sys.stderr)
        sys.exit(1)

    latest_only = sys.argv[1] == "latest"
    snapshot_ts = 0 if latest_only else int(sys.argv[1])
    cwd = sys.argv[2] if len(sys.argv) > 2 else os.getcwd()

    if snapshot_ts == 0:
        after_iso = ""
    else:
        after_iso = datetime.fromtimestamp(snapshot_ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")

    encoded = encode_project_path(cwd)
    project_dir = os.path.expanduser(f"~/.claude/projects/{encoded}")

    if not os.path.isdir(project_dir):
        print("0,0.000")
        sys.exit(0)

    # 하위 에이전트 로그(<session>/subagents/)까지 포함
    pattern = os.path.join(project_dir, "**", "*.jsonl")
    jsonl_files = glob.glob(pattern, recursive=True)
    if latest_only:
        jsonl_files = latest_session_files(project_dir)

    if not jsonl_files:
        print("0,0.000")
        sys.exit(0)

    grand_tokens = 0
    grand_cost = 0.0
    grand_model = ""

    seen = set()
    for jsonl_path in jsonl_files:
        tokens, cost, model = process_jsonl(jsonl_path, after_iso, seen)
        grand_tokens += tokens
        grand_cost += cost
        if model:
            grand_model = model

    print(f"{grand_tokens},{grand_cost:.3f},{grand_model}")


if __name__ == "__main__":
    main()
