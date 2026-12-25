#!/bin/bash
# worklog-write.sh — 워크로그 작성 핵심 스크립트
# 모든 호출 경로(post-commit hook, /worklog 스킬)에서 이 스크립트를 사용한다.
#
# Usage:
#   worklog-write.sh <summary_file> [--project NAME] [--date YYYY-MM-DD] [--model MODEL]
#
#   summary_file: 요약 텍스트가 담긴 파일 경로 (- 이면 stdin)
#   summary에는 요청사항 + 작업내용이 포함되어야 함
#
# 환경변수:
#   AI_WORKLOG_DIR    스크립트 디렉토리 (필수)
#   WORKLOG_DEST      저장 대상: git | notion | notion-only
#   WORKLOG_GIT_TRACK git 추적 여부: true | false
#   WORKLOG_LANG      언어: ko | en
#   NOTION_DB_ID      Notion DB ID (notion 모드 시)

set -euo pipefail

PYTHON=$(command -v python3 2>/dev/null || command -v python 2>/dev/null || echo python3)

# ── 파라미터 파싱 ─────────────────────────────────────────────────────────────
SUMMARY_FILE=""
PROJECT=""
DATE=$(date +%Y-%m-%d)
MODEL="${WORKLOG_MODEL:-claude-sonnet-4-6}"
NO_COST=false

while [ $# -gt 0 ]; do
  case "$1" in
    --project)  PROJECT="$2"; shift 2 ;;
    --date)     DATE="$2"; shift 2 ;;
    --model)    MODEL="$2"; shift 2 ;;
    --no-cost)  NO_COST=true; shift ;;
    *)          SUMMARY_FILE="$1"; shift ;;
  esac
done

if [ -z "$SUMMARY_FILE" ]; then
  echo "Usage: worklog-write.sh <summary_file> [--project NAME] [--date YYYY-MM-DD] [--model MODEL]" >&2
  exit 1
fi

# 요약 텍스트 읽기
if [ "$SUMMARY_FILE" = "-" ]; then
  SUMMARY=$(cat)
else
  SUMMARY=$(cat "$SUMMARY_FILE")
fi

if [ -z "$SUMMARY" ]; then
  echo "Error: empty summary" >&2
  exit 1
fi

# ── 기본값 설정 ───────────────────────────────────────────────────────────────
AI_WORKLOG_DIR="${AI_WORKLOG_DIR:-$HOME/.claude}"

# settings.json env 로드 (NOTION_DB_ID 등 Notion 전송에 필요한 값)
_load_settings_env() {
  local f="$1"
  [ -f "$f" ] || return 0
  # eval 금지: 레포의 settings.json 은 남이 만든 값일 수 있다. 정해진 키만 읽는다.
  local key value
  while IFS='=' read -r key value; do
    [ -n "$key" ] && export "$key=$value"
  done < <($PYTHON -c "
import json, re, sys
try:
    cfg = json.load(open(sys.argv[1]))
    for k, v in cfg.get('env', {}).items():
        if re.fullmatch(r'WORKLOG_[A-Z_]+|NOTION_DB_ID', k):
            print(f'{k}={v}')
except: pass
" "$f" 2>/dev/null || true)
}
# 글로벌 → 프로젝트 순서로 로드 (프로젝트가 덮어씀)
_load_settings_env "$AI_WORKLOG_DIR/settings.json"
_PROJECT_CWD_EARLY=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
[ -f "$_PROJECT_CWD_EARLY/.claude/settings.json" ] && _load_settings_env "$_PROJECT_CWD_EARLY/.claude/settings.json"

WORKLOG_DEST="${WORKLOG_DEST:-git}"
WORKLOG_GIT_TRACK="${WORKLOG_GIT_TRACK:-true}"
WORKLOG_LANG="${WORKLOG_LANG:-ko}"
PROJECT_CWD=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
PROJECT="${PROJECT:-$(basename "$PROJECT_CWD")}"
TIMESTAMP=$(date +%H:%M)
DATETIME=$(date +%Y-%m-%dT%H:%M:00%z)

# ── 스냅샷 읽기 ──────────────────────────────────────────────────────────────
SNAPSHOT_DIR="$HOME/.claude/worklogs"
SNAPSHOT_FILE="$SNAPSHOT_DIR/.snapshot"
mkdir -p "$SNAPSHOT_DIR"

# 프로젝트마다 따로 잰다. 이 프로젝트의 기록이 없으면 latest (가장 최근 세션만)
SNAPSHOT_TS=$($PYTHON - "$SNAPSHOT_FILE" "$PROJECT_CWD" 2>/dev/null <<'PY' || echo latest
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
if "projects" in d:
    print(d["projects"].get(sys.argv[2]) or "latest")
else:  # 예전 형식
    print(d.get("timestamp") or "latest")
PY
)

# ── 토큰/비용 계산 ───────────────────────────────────────────────────────────
TOKEN_COST_SCRIPT="$AI_WORKLOG_DIR/scripts/token-cost.py"
DURATION_SCRIPT="$AI_WORKLOG_DIR/scripts/duration.py"

TOKENS=0
COST="0.000"
DURATION_MIN=0

if [ "$NO_COST" = "false" ]; then
  if [ -f "$TOKEN_COST_SCRIPT" ]; then
    TC_OUTPUT=$($PYTHON "$TOKEN_COST_SCRIPT" "$SNAPSHOT_TS" "$PROJECT_CWD" 2>/dev/null || echo "0,0.000,")
    TOKENS=$(echo "$TC_OUTPUT" | cut -d, -f1)
    COST=$(echo "$TC_OUTPUT" | cut -d, -f2)
    TC_MODEL=$(echo "$TC_OUTPUT" | cut -d, -f3)
    if [ -n "$TC_MODEL" ]; then
      MODEL="$TC_MODEL"
    fi
  fi

  if [ -f "$DURATION_SCRIPT" ]; then
    DUR_OUTPUT=$($PYTHON "$DURATION_SCRIPT" "$SNAPSHOT_TS" "$PROJECT_CWD" 2>/dev/null || echo "0,0")
    DURATION_MIN=$(echo "$DUR_OUTPUT" | cut -d, -f2)
  fi
fi

# ── 변경 파일 목록 ───────────────────────────────────────────────────────────
CHANGED_FILES=$(git diff HEAD~1 HEAD --stat 2>/dev/null || echo "")

# ── 워크로그 엔트리 조합 ─────────────────────────────────────────────────────
if [ "$NO_COST" = "true" ]; then
  ENTRY="---

## $TIMESTAMP (auto)

$SUMMARY"
else
  # 토큰 콤마 포맷팅 (1234567 → 1,234,567)
  TOKENS_FMT=$(printf "%'d" "$TOKENS" 2>/dev/null || echo "$TOKENS")

  if [ "$WORKLOG_LANG" = "en" ]; then
    TOKEN_HEADER="### Token Usage"
    TOKEN_MODEL="- Model: $MODEL"
    if [ "$TOKENS" -gt 0 ] 2>/dev/null; then
      TOKEN_COST_LINE="- This session: ${TOKENS_FMT} tokens · \$$COST"
    else
      TOKEN_COST_LINE="- This session: \$$COST"
    fi
  else
    TOKEN_HEADER="### 토큰 사용량"
    TOKEN_MODEL="- 모델: $MODEL"
    if [ "$TOKENS" -gt 0 ] 2>/dev/null; then
      TOKEN_COST_LINE="- 이번 작업: ${TOKENS_FMT} 토큰 · \$$COST"
    else
      TOKEN_COST_LINE="- 이번 작업: \$$COST"
    fi
  fi

  ENTRY="---

## $TIMESTAMP

$SUMMARY

$TOKEN_HEADER
$TOKEN_MODEL
$TOKEN_COST_LINE"
fi

# ── 로컬 파일 저장 ───────────────────────────────────────────────────────────
if [ "$WORKLOG_DEST" != "notion-only" ]; then
  WORKLOG_DIR="$PROJECT_CWD/.worklogs"
  WORKLOG_FILE="$WORKLOG_DIR/$DATE.md"
  mkdir -p "$WORKLOG_DIR"

  # 파일 없으면 헤더 생성
  if [ ! -f "$WORKLOG_FILE" ]; then
    echo "# Worklog: $PROJECT — $DATE" > "$WORKLOG_FILE"
  fi

  echo "" >> "$WORKLOG_FILE"
  echo "$ENTRY" >> "$WORKLOG_FILE"

  # git 추적
  if [ "$WORKLOG_GIT_TRACK" = "true" ]; then
    git add "$WORKLOG_DIR/" 2>/dev/null || true
  fi
fi

# ── Notion 전송 ──────────────────────────────────────────────────────────────
NOTION_SCRIPT="$AI_WORKLOG_DIR/scripts/notion-worklog.sh"

if [ "$WORKLOG_DEST" = "notion" ] || [ "$WORKLOG_DEST" = "notion-only" ]; then
  if [ -f "$NOTION_SCRIPT" ] && [ -n "${NOTION_DB_ID:-}" ]; then
    # Title: 요약에서 첫 내용 줄 추출 (### 헤더 스킵, - 제거)
    TITLE=$(echo "$SUMMARY" | grep -v '^\s*$' | grep -v '^###' | head -1 | sed 's/^- //')

    if bash "$NOTION_SCRIPT" \
      "$TITLE" \
      "$DATE" \
      "$PROJECT" \
      "$COST" \
      "$DURATION_MIN" \
      "$MODEL" \
      "$TOKENS" \
      "$DATETIME" \
      "$ENTRY" 2>/dev/null; then
      echo "Notion 전송 완료"
      # 나중에 /worklog-migrate 가 같은 항목을 또 보내지 않게 적어 둔다
      MIGRATE_SCRIPT="$AI_WORKLOG_DIR/scripts/notion-migrate-worklogs.sh"
      if [ "$WORKLOG_DEST" = "notion" ] && [ -f "$MIGRATE_SCRIPT" ]; then
        _ENTRY_FILE=$(mktemp)
        printf '%s\n' "$ENTRY" > "$_ENTRY_FILE"
        bash "$MIGRATE_SCRIPT" --record-sent "$_ENTRY_FILE" --date "$DATE" "$WORKLOG_DIR" >/dev/null 2>&1 \
          || echo "worklog-for-claude: 전송 기록(.migrated) 실패" >&2
        rm -f "$_ENTRY_FILE"
        [ "$WORKLOG_GIT_TRACK" = "true" ] && git add "$WORKLOG_DIR/.migrated" 2>/dev/null || true
      fi
    else
      echo "Notion 전송 실패" >&2
    fi
  fi
fi

# ── 스냅샷 갱신 ──────────────────────────────────────────────────────────────
NOW_TS=$(date +%s)
$PYTHON - "$SNAPSHOT_FILE" "$PROJECT_CWD" "$NOW_TS" 2>/dev/null <<'PY' || echo "worklog-for-claude: snapshot 갱신 실패 ($SNAPSHOT_FILE)" >&2
import json, os, sys
path, cwd, now = sys.argv[1], sys.argv[2], int(sys.argv[3])
try:
    d = json.load(open(path))
    projects = dict(d.get("projects") or {})
except Exception:
    projects = {}
projects[cwd] = now
tmp = f"{path}.{os.getpid()}"
with open(tmp, "w") as f:
    json.dump({"timestamp": now, "projects": projects}, f)
os.replace(tmp, path)
PY

# ── pending 마커 정리 ─────────────────────────────────────────────────────────
PENDING_DIR="$HOME/.claude/worklogs/.pending"
if [ -d "$PENDING_DIR" ]; then
  for _pf in "$PENDING_DIR"/*.json; do
    [ -f "$_pf" ] || continue
    _pcwd=$($PYTHON -c "import json; print(json.load(open('$_pf')).get('project_cwd',''))" 2>/dev/null || echo "")
    [ "$_pcwd" = "$PROJECT_CWD" ] && rm -f "$_pf"
  done
fi

echo "워크로그 작성 완료: $DATE $TIMESTAMP"
