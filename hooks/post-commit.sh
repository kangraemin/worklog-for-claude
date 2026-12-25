#!/bin/bash
# git post-commit hook — 커밋 후 자동 워크로그 작성
# install.sh에서 git hooks 경로에 설치됨 (전역 또는 로컬)

# ── 레포 자체 hook 이어 주기 ─────────────────────────────────────────────────
# 아래의 어떤 조기 종료보다 먼저 실행한다.
_is_ours() {
  grep -qE '(worklog-for-claude|ai-worklog) hooks/post-commit\.sh' "$1" 2>/dev/null
}

_COMMON=$(git rev-parse --git-common-dir 2>/dev/null || echo .git)
REPO_HOOKS="$_COMMON/hooks"

# 이어 준 hook 이 다시 이 스크립트를 부르면 여기서 끝낸다 (무한 반복 방지)
_CHAIN_KEY="$(cd "$_COMMON" 2>/dev/null && pwd):$(git rev-parse HEAD 2>/dev/null)"
[ "${WORKLOG_CHAINED:-}" = "$_CHAIN_KEY" ] && exit 0
export WORKLOG_CHAINED="$_CHAIN_KEY"

# 예전 버전이 자기 자신을 .local 로 저장해 둔 경우 지운다
if _is_ours "$REPO_HOOKS/post-commit.local"; then
  rm -f "$REPO_HOOKS/post-commit.local"
fi

# 전역 hooksPath 사용 중이면 git 이 .git/hooks/post-commit 을 건너뛰므로 여기서 실행
_GLOBAL_HP=$(git config --global core.hooksPath 2>/dev/null || true)
if [ -n "$_GLOBAL_HP" ] && [ "$_GLOBAL_HP" = "$(git config core.hooksPath 2>/dev/null)" ] \
   && [ -x "$REPO_HOOKS/post-commit" ] && ! _is_ours "$REPO_HOOKS/post-commit"; then
  "$REPO_HOOKS/post-commit"
fi
[ -x "$REPO_HOOKS/post-commit.local" ] && "$REPO_HOOKS/post-commit.local"

# ── WORKLOG_TIMING 체크 ──────────────────────────────────────────────────────
# manual이면 스킵 (stop이 기본)
[ "${WORKLOG_TIMING:-stop}" = "manual" ] && exit 0

# ── Claude Code 세션 내에서는 pending 마커 작성 후 종료 ──────────────────────
# claude -p 중첩 실행이 불가하므로 마커를 남기고 Stop hook에서 /worklog 요청
if [ -n "${CLAUDECODE:-}" ]; then
  _PYTHON=$(command -v python3 2>/dev/null || command -v python 2>/dev/null || echo python3)
  _CHANGED=$(git diff HEAD~1 HEAD --name-only 2>/dev/null || echo "")
  _NON_WL=$(echo "$_CHANGED" | grep -v '^\.worklogs/' | grep -v '^$' || true)
  if [ -n "$_NON_WL" ]; then
    _PENDING_DIR="$HOME/.claude/worklogs/.pending"
    mkdir -p "$_PENDING_DIR"
    _PROJECT_CWD=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
    _COMMIT_MSG=$(git log -1 --pretty=%B 2>/dev/null || echo "")
    _TS=$(date +%s)
    _PENDING_FILE="$_PENDING_DIR/${_TS}.json"
    $_PYTHON -c "
import json, sys
data = {
  'commit_msg': sys.argv[1],
  'changed_files': sys.argv[2],
  'project_cwd': sys.argv[3],
}
with open(sys.argv[4], 'w') as f:
    json.dump(data, f)
" "$_COMMIT_MSG" "$_NON_WL" "$_PROJECT_CWD" "$_PENDING_FILE" 2>/dev/null || true
  fi
  exit 0
fi

PYTHON=$(command -v python3 2>/dev/null || command -v python 2>/dev/null || echo python3)

# ── AI_WORKLOG_DIR 탐색 ─────────────────────────────────────────────────────
# 로컬 설치 우선: .claude/settings.json이 있으면 거기서 읽기
# 사용자가 이 레포에 직접 설치한 경우(.git/hooks 에 우리 래퍼)에만 믿는다
if [ -z "${AI_WORKLOG_DIR:-}" ] && _is_ours "$REPO_HOOKS/post-commit"; then
  LOCAL_SETTINGS="$(git rev-parse --show-toplevel 2>/dev/null)/.claude/settings.json"
  if [ -f "$LOCAL_SETTINGS" ]; then
    AI_WORKLOG_DIR=$($PYTHON -c "
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
    print(cfg.get('env', {}).get('AI_WORKLOG_DIR', ''))
except:
    pass
" "$LOCAL_SETTINGS" 2>/dev/null || true)
  fi
fi
AI_WORKLOG_DIR="${AI_WORKLOG_DIR:-$HOME/.claude}"
WRITE_SCRIPT="$AI_WORKLOG_DIR/scripts/worklog-write.sh"

if [ ! -f "$WRITE_SCRIPT" ]; then
  echo "worklog-for-claude: worklog-write.sh not found at $WRITE_SCRIPT" >&2
  echo "worklog-for-claude: AI_WORKLOG_DIR=$AI_WORKLOG_DIR — reinstall may be needed" >&2
  exit 0
fi

# ── 환경변수 로드 ────────────────────────────────────────────────────────────
# settings.json의 env를 읽어서 export (eval 없이 안전하게 로드)
SETTINGS_FILE="$AI_WORKLOG_DIR/settings.json"
if [ -f "$SETTINGS_FILE" ]; then
  while IFS='=' read -r key value; do
    [ -n "$key" ] && export "$key=$value"
  done < <(_SETTINGS_PATH="$SETTINGS_FILE" $PYTHON -c "
import json, sys, os
try:
    cfg = json.load(open(os.environ.get('_SETTINGS_PATH', '')))
    for k, v in cfg.get('env', {}).items():
        print(f'{k}={v}')
except:
    pass
" 2>/dev/null || true)
fi

# ── 컨텍스트 수집 ────────────────────────────────────────────────────────────
COMMIT_MSG=$(git log -1 --pretty=%B 2>/dev/null || echo "")
LANG_OPT="${WORKLOG_LANG:-ko}"

# 변경 파일 목록: 파일명만 추출
CHANGED_FILES=$(git diff HEAD~1 HEAD --name-only 2>/dev/null || echo "")

# ── .worklogs/ 만 변경된 커밋이면 스킵 (무한루프 방지) ────────────────────────
NON_WORKLOG=$(echo "$CHANGED_FILES" | grep -v '^\.worklogs/' | grep -v '^$')
[ -z "$NON_WORKLOG" ] && exit 0

# ── claude -p 로 요약 생성 시도 ──────────────────────────────────────────────
# 터미널에서 직접 git commit 할 때만 도달 (CLAUDECODE 미설정)
# 상한: 이 스크립트 한 번(= 커밋 1건)에 claude -p 는 최대 1회.
# 이어 준 hook 이 다시 불러도 위의 WORKLOG_CHAINED 검사에서 끝난다.
CLAUDE_P_MAX=1
CLAUDE_P_CALLS=0
SUMMARY=""
if command -v claude &>/dev/null; then
  if [ "$LANG_OPT" = "en" ]; then
    PROMPT="Based on this git commit, write a brief worklog entry.

Commit message: $COMMIT_MSG

Changed files:
$CHANGED_FILES

Write in this EXACT format (no code fences, no extra text):
### Request
- What was requested (infer from commit message)

### Summary
- What was done (2-3 lines max, be specific about the actual changes)

### Changed Files
- \`filename\`: one-line description of what changed in this file
(Write a description for EACH file listed above)
"
  else
    PROMPT="이 git 커밋을 기반으로 워크로그 엔트리를 작성해줘.

커밋 메시지: $COMMIT_MSG

변경 파일:
$CHANGED_FILES

아래 형식으로 정확히 작성 (코드 펜스 없이, 추가 텍스트 없이):
### 요청사항
- 커밋 메시지에서 요청 의도를 추론하여 작성

### 작업 내용
- 실제 변경한 내용을 구체적으로 2-3줄 이내 작성

### 변경 파일
- \`파일명\`: 이 파일에서 변경한 내용 한 줄 설명
(위에 나열된 모든 파일에 대해 각각 설명을 작성)
"
  fi

  if [ "$CLAUDE_P_CALLS" -lt "$CLAUDE_P_MAX" ]; then
    CLAUDE_P_CALLS=$((CLAUDE_P_CALLS + 1))
    SUMMARY=$(claude -p "$PROMPT" 2>/dev/null) || SUMMARY=""
  fi
fi

# ── fallback: auto 포맷 ─────────────────────────────────────────────────────
if [ -z "$SUMMARY" ]; then
  if [ "$LANG_OPT" = "en" ]; then
    SUMMARY="### Summary
- $COMMIT_MSG

### Changed Files
$(echo "$CHANGED_FILES" | grep -v '^$' | sed 's|.*|&: (auto)|' | sed 's/^/- `/' | sed 's/: /`: /')"
  else
    SUMMARY="### 작업 내용
- $COMMIT_MSG

### 변경 파일
$(echo "$CHANGED_FILES" | grep -v '^$' | sed 's|.*|&: (auto)|' | sed 's/^/- `/' | sed 's/: /`: /')"
  fi
fi

# ── worklog-write.sh 호출 ────────────────────────────────────────────────────
TMPFILE=$(mktemp)
echo "$SUMMARY" > "$TMPFILE"

bash "$WRITE_SCRIPT" "$TMPFILE" 2>/dev/null || true

rm -f "$TMPFILE"
exit 0
