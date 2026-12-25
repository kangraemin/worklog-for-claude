#!/usr/bin/env python3
"""세션 JSONL에서 durationMs를 합산하여 실제 Claude 작업 시간을 계산한다.

Usage:
    python3 ~/.claude/scripts/duration.py <snapshot_unix_timestamp> [project_cwd]

    snapshot_unix_timestamp: ~/.claude/worklogs/.snapshot의 timestamp (unix epoch)
    project_cwd: 프로젝트 경로 (기본: 현재 디렉토리)

Output:
    <total_seconds>,<total_minutes>
    예: 584.9,10
"""

import json
import glob
import os
import re
import sys
from datetime import datetime, timezone


def encode_project_path(cwd: str) -> str:
    # Claude Code 는 영문·숫자가 아닌 글자를 모두 '-' 로 바꾼다
    return re.sub(r"[^A-Za-z0-9]", "-", cwd)


def sum_duration_ms(jsonl_path: str, after_iso: str) -> int:
    total_ms = 0
    with open(jsonl_path) as f:
        for line in f:
            try:
                obj = json.loads(line.strip())
                if obj.get("durationMs") and obj.get("timestamp", "") > after_iso:
                    total_ms += obj["durationMs"]
            except (json.JSONDecodeError, KeyError):
                continue
    return total_ms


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
        print("Usage: duration.py <snapshot_unix_timestamp> [project_cwd]", file=sys.stderr)
        sys.exit(1)

    latest_only = sys.argv[1] == "latest"
    snapshot_ts = 0 if latest_only else int(sys.argv[1])
    cwd = sys.argv[2] if len(sys.argv) > 2 else os.getcwd()

    # Convert unix timestamp to ISO for comparison
    after_iso = datetime.fromtimestamp(snapshot_ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")

    # Find JSONL
    encoded = encode_project_path(cwd)
    project_dir = os.path.expanduser(f"~/.claude/projects/{encoded}")

    if not os.path.isdir(project_dir):
        print("0,0")
        sys.exit(0)

    pattern = os.path.join(project_dir, "*.jsonl")
    jsonl_files = glob.glob(pattern)
    if latest_only:
        jsonl_files = latest_session_files(project_dir)

    if not jsonl_files:
        print("0,0")
        sys.exit(0)

    total_ms = 0
    for jsonl_path in jsonl_files:
        total_ms += sum_duration_ms(jsonl_path, after_iso)
    total_sec = total_ms / 1000
    total_min = round(total_ms / 60000)

    print(f"{total_sec:.1f},{total_min}")


if __name__ == "__main__":
    main()
