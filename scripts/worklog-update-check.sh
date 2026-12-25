#!/bin/bash
# worklog-for-claude 자동 업데이트 체커
# Usage: worklog-update-check.sh [--force] [--check-only]
#   --force      : 24h throttle 무시하고 즉시 체크
#   --check-only : 버전 확인만 (업데이트 안 함)

set -euo pipefail

PYTHON=$(command -v python3 2>/dev/null || command -v python 2>/dev/null || echo python3)

REPO="kangraemin/worklog-for-claude"
RAW_BASE="https://raw.githubusercontent.com/$REPO/main"
API_URL="https://api.github.com/repos/$REPO/commits/main"

AI_WORKLOG_DIR="${AI_WORKLOG_DIR:-$HOME/.claude}"
VERSION_FILE="$AI_WORKLOG_DIR/.version"
CHECKED_FILE="$AI_WORKLOG_DIR/.version-checked"

FORCE=false
CHECK_ONLY=false
for arg in "$@"; do
  case $arg in
    --force)      FORCE=true ;;
    --check-only) CHECK_ONLY=true ;;
  esac
done

# ── 누락 hook 검증 (매 세션) ──────────────────────────────────────────────────
_ensure_hook() {
  local sf="$1" event="$2" cmd="$3" timeout="$4" is_async="$5" matcher="${6:-}"
  [ -f "$sf" ] || return 0
  local basename added
  basename=$(basename "$cmd")
  added=$($PYTHON -c "
import json, os, sys
sf, event, cmd = sys.argv[1], sys.argv[2], sys.argv[3]
timeout, is_async, matcher = int(sys.argv[4]), sys.argv[5] == 'true', sys.argv[6]
cfg = json.load(open(sf))
hooks = cfg.setdefault('hooks', {})
# 파일 이름이 아니라 전체 경로로 비교 (다른 도구의 stop.sh 와 구분)
def norm(s):
    return os.path.expanduser(s.replace(chr(36) + '{HOME}', '~').replace(chr(36) + 'HOME', '~'))
for groups in hooks.values():
    for group in groups:
        for h in group.get('hooks', []):
            if norm(cmd) in norm(h.get('command', '')):
                sys.exit(0)
entries = hooks.setdefault(event, [])
hook = {'type': 'command', 'command': cmd, 'timeout': timeout}
if is_async:
    hook['async'] = True
entry = {'hooks': [hook]}
if matcher:
    entry['matcher'] = matcher
entries.append(entry)
with open(sf, 'w') as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write('\n')
print('added')
" "$sf" "$event" "$cmd" "$timeout" "$is_async" "$matcher" 2>/dev/null) || return 0
  [ "$added" = "added" ] && echo -e "${_G:-}✓${_N:-}  ${event} hook 등록: $basename" >&2
  return 0
}

# 한 프로젝트 설치는 그 프로젝트의 settings.json 만 건드린다
SETTINGS="$AI_WORKLOG_DIR/settings.json"
_ensure_hook "$SETTINGS" "PostToolUse"  "$AI_WORKLOG_DIR/hooks/worklog.sh"           5  true  ""     || true
_ensure_hook "$SETTINGS" "PostToolUse"  "$AI_WORKLOG_DIR/hooks/on-commit.sh"         5  false "Bash" || true
_ensure_hook "$SETTINGS" "SessionStart" "$AI_WORKLOG_DIR/scripts/worklog-update-check.sh"   15  false ""     || true
_ensure_hook "$SETTINGS" "SessionEnd"   "$AI_WORKLOG_DIR/hooks/session-end.sh"      15  false ""     || true
_ensure_hook "$SETTINGS" "Stop"         "$AI_WORKLOG_DIR/hooks/stop.sh"             15  false ""     || true

# ── 자동 업데이트 끄기: WORKLOG_AUTO_UPDATE=false ─────────────────────────────
# --force (/worklog-update) 와 --check-only 는 그대로 동작
if [ "${WORKLOG_AUTO_UPDATE:-true}" = "false" ] && [ "$FORCE" = false ] && [ "$CHECK_ONLY" = false ]; then
  exit 0
fi

# ── 공용 hook 파일은 관리 블록만 바꾼다 (install.sh 의 install_file 과 같은 규칙) ──
# 새 파일($1)에 사용자가 덧붙인 내용($2)을 합쳐 $1 에 다시 쓴다
_keep_user_hook_lines() {
  local new="$1" cur="$2" file="$3"
  case "$file" in
    hooks/worklog.sh|hooks/on-commit.sh|hooks/session-end.sh|hooks/stop.sh) ;;
    *) return 0 ;;
  esac
  [ -f "$cur" ] || return 0
  $PYTHON - "$new" "$cur" <<'PY'
import re, sys
new_path, cur_path = sys.argv[1], sys.argv[2]
src = open(new_path, encoding="utf-8").read()
dst = open(cur_path, encoding="utf-8").read()

def block(text, name):
    start = text.find(f"# --- {name} start ---")
    end_marker = f"# --- {name} end ---"
    end = text.find(end_marker)
    return None if start == -1 or end < start else (start, end + len(end_marker))

new_block = block(src, "worklog-for-claude")
if not new_block:
    sys.exit(0)  # 블록이 없는 새 파일은 그대로 교체
managed = src[new_block[0]:new_block[1]]
old = block(dst, "worklog-for-claude") or block(dst, "ai-worklog")
if old:
    merged = dst[:old[0]] + managed + dst[old[1]:]
else:
    exit_line = re.search(r"^exit\s+0\s*$", dst, re.MULTILINE)
    if exit_line:
        merged = dst[:exit_line.start()] + managed + "\n\n" + dst[exit_line.start():]
    else:
        merged = dst.rstrip("\n") + "\n\n" + managed + "\n"
open(new_path, "w", encoding="utf-8").write(merged)
PY
}

# ── critical 파일 무결성 검증 + 자동 복구 (24h throttle 무관) ────────────────
# 외부 도구(git lfs install 등)가 hook을 덮어씌운 경우 자동 복구.
# marker 문자열로 검증 — grep 매칭 안 되면 GitHub에서 해당 파일만 재다운로드.
_C_Y='\033[1;33m' _C_N='\033[0m'
_restore_critical() {
  local file="$1"
  local marker="$2"
  local path="$AI_WORKLOG_DIR/$file"
  if [ -f "$path" ] && grep -q "$marker" "$path" 2>/dev/null; then
    return 0
  fi
  local tmp
  tmp=$(mktemp) || return 0
  if curl -sf --max-time 5 "$RAW_BASE/$file" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
    if [[ "$file" == *.sh ]] && ! bash -n "$tmp" 2>/dev/null; then
      rm -f "$tmp"
      return 0
    fi
    mkdir -p "$(dirname "$path")"
    if ! _keep_user_hook_lines "$tmp" "$path" "$file"; then rm -f "$tmp"; return 0; fi
    mv "$tmp" "$path"
    chmod +x "$path" 2>/dev/null || true
    echo -e "${_C_Y}⚠${_C_N}  worklog-for-claude: 무결성 복구 — $file" >&2
  else
    rm -f "$tmp"
  fi
}

_restore_critical "git-hooks/post-commit"    "worklog-for-claude"
_restore_critical "hooks/post-commit.sh"     "커밋 후 자동 워크로그"
_restore_critical "hooks/stop.sh"            "pending worklog 마커"
_restore_critical "hooks/worklog.sh"         "worklog-for-claude"
_restore_critical "scripts/worklog-write.sh" "worklog-write.sh — 워크로그 작성"

# ── 24시간 throttle ───────────────────────────────────────────────────────────
if [ "$FORCE" = false ] && [ "$CHECK_ONLY" = false ] && [ -f "$CHECKED_FILE" ]; then
  LAST=$(cat "$CHECKED_FILE" 2>/dev/null || echo 0)
  NOW=$(date +%s)
  DIFF=$(( NOW - LAST ))
  if [ "$DIFF" -lt 86400 ]; then
    exit 0
  fi
fi

# ── 최신 SHA 조회 ────────────────────────────────────────────────────────────
LATEST_SHA=$(curl -sf --max-time 5 "$API_URL" 2>/dev/null | $PYTHON -c "
import json, sys
try:
    d = json.load(sys.stdin)
    print(d['sha'][:7])
except:
    sys.exit(1)
" 2>/dev/null) || {
  # 네트워크 실패 시 조용히 종료
  exit 0
}

# 체크 타임스탬프 갱신
date +%s > "$CHECKED_FILE"

# ── 설치된 버전 확인 ─────────────────────────────────────────────────────────
INSTALLED_SHA=$(cat "$VERSION_FILE" 2>/dev/null || echo "unknown")

if [ "$CHECK_ONLY" = true ]; then
  echo "installed: $INSTALLED_SHA"
  echo "latest:    $LATEST_SHA"
  if [ "$LATEST_SHA" = "$INSTALLED_SHA" ]; then
    echo "status: up-to-date"
  else
    echo "status: update-available"
  fi
  exit 0
fi

# ── 업데이트 필요 없으면 종료 ────────────────────────────────────────────────
if [ "$LATEST_SHA" = "$INSTALLED_SHA" ]; then
  exit 0
fi

# ── bootstrap: 자기 자신을 먼저 업데이트 후 재실행 ────────────────────────────
# 옛날 버전의 FILES 배열이 불완전할 수 있으므로,
# 새 버전의 worklog-update-check.sh로 교체 후 재실행해서 전체 파일을 받는다.
SELF_SCRIPT="$AI_WORKLOG_DIR/scripts/worklog-update-check.sh"
if [ "${_UPDATE_BOOTSTRAPPED:-}" != "1" ]; then
  SELF_TMP=$(mktemp) || { echo "worklog-for-claude: mktemp failed" >&2; exit 0; }
  trap 'rm -f "$SELF_TMP"' EXIT
  if curl -sf --max-time 10 "$RAW_BASE/scripts/worklog-update-check.sh" -o "$SELF_TMP" 2>/dev/null; then
    # 무결성 검증: 비어있지 않고, 유효한 bash 구문이어야 함
    if [ -s "$SELF_TMP" ] && bash -n "$SELF_TMP" 2>/dev/null; then
      if ! cmp -s "$SELF_TMP" "$SELF_SCRIPT"; then
        mv "$SELF_TMP" "$SELF_SCRIPT"
        chmod +x "$SELF_SCRIPT"
        trap - EXIT
        export _UPDATE_BOOTSTRAPPED=1
        exec bash "$SELF_SCRIPT" --force
      fi
    else
      echo "worklog-for-claude: 다운로드 파일 검증 실패, 업데이트 건너뜀" >&2
    fi
  fi
  rm -f "$SELF_TMP"
  trap - EXIT
fi

# ── 파일 다운로드 + 교체 ─────────────────────────────────────────────────────
FILES=(
  # scripts
  "scripts/worklog-write.sh"
  "scripts/notion-worklog.sh"
  "scripts/notion-create-db.sh"
  "scripts/notion-migrate-worklogs.sh"
  "scripts/token-cost.py"
  "scripts/duration.py"
  "scripts/worklog-update-check.sh"
  "scripts/healthcheck.sh"
  # hooks
  "hooks/post-commit.sh"
  "hooks/on-commit.sh"
  "hooks/worklog.sh"
  "hooks/session-end.sh"
  "hooks/stop.sh"
  # git-hooks
  "git-hooks/post-commit"
  "git-hooks/repo-hook"
  # commands
  "commands/worklog.md"
  "commands/worklog-update.md"
  "commands/worklog-migrate.md"
  "commands/worklog-config.md"
  # rules
  "rules/worklog-rules.md"
  "rules/auto-commit-rules.md"
  # install
  "install.sh"
)

_G='\033[0;32m' _D='\033[2m' _R='\033[0;31m' _B='\033[1m' _N='\033[0m'

FAILED=0
UPDATED=0
UNCHANGED=0
for file in "${FILES[@]}"; do
  dst="$AI_WORKLOG_DIR/$file"
  mkdir -p "$(dirname "$dst")"

  tmp=$(mktemp) || { FAILED=$(( FAILED + 1 )); continue; }
  if curl -sf --max-time 10 "$RAW_BASE/$file" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
    # .sh 파일이면 bash 구문 검증
    if [[ "$file" == *.sh ]] && ! bash -n "$tmp" 2>/dev/null; then
      rm -f "$tmp"
      echo -e "${_R}✗${_N}  ${file} (구문 오류)" >&2
      FAILED=$(( FAILED + 1 ))
      continue
    fi
    if ! _keep_user_hook_lines "$tmp" "$dst" "$file"; then
      rm -f "$tmp"
      echo -e "${_R}✗${_N}  ${file} (합치기 실패, 그대로 둠)" >&2
      FAILED=$(( FAILED + 1 ))
      continue
    fi
    if [ -f "$dst" ] && cmp -s "$tmp" "$dst"; then
      echo -e "${_D}·  ${file}${_N}" >&2
      UNCHANGED=$(( UNCHANGED + 1 ))
      rm -f "$tmp"
    else
      mv "$tmp" "$dst"
      chmod +x "$dst" 2>/dev/null || true
      echo -e "${_G}✓${_N}  ${file}" >&2
      UPDATED=$(( UPDATED + 1 ))
    fi
  else
    rm -f "$tmp"
    echo -e "${_R}✗${_N}  ${file}" >&2
    FAILED=$(( FAILED + 1 ))
  fi
done

if [ "$FAILED" -gt 0 ]; then
  echo "worklog-for-claude: 업데이트 일부 실패 ($FAILED개). 다음 실행 시 재시도합니다." >&2
  exit 0
fi

# ── post-update: WORKLOG_TIMING=each-commit → stop 마이그레이션 ──────────────
_migrate_timing() {
  local sf="$1"
  [ -f "$sf" ] || return 0
  $PYTHON -c "
import json, sys
sf = sys.argv[1]
with open(sf) as f: cfg = json.load(f)
env = cfg.get('env', {})
if env.get('WORKLOG_TIMING') == 'each-commit':
    env['WORKLOG_TIMING'] = 'stop'
    cfg['env'] = env
    with open(sf, 'w') as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
        f.write('\n')
    print('migrated')
" "$sf" 2>/dev/null
}

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || echo "")
for _sf in "$HOME/.claude/settings.json" ${REPO_ROOT:+"$REPO_ROOT/.claude/settings.json"}; do
  result=$(_migrate_timing "$_sf")
  [ "$result" = "migrated" ] && echo -e "${_G}✓${_N}  WORKLOG_TIMING: each-commit → stop ($_sf)" >&2
done

# ── post-update: git hook 재설치 ──────────────────────────────────────────────
_is_ours() {
  grep -qE '(worklog-for-claude|ai-worklog) hooks/post-commit\.sh' "$1" 2>/dev/null
}
HOOK_SRC="$AI_WORKLOG_DIR/git-hooks/post-commit"
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || echo "")
if [ -n "$REPO_ROOT" ] && [ -f "$HOOK_SRC" ]; then
  _COMMON=$(cd "$REPO_ROOT" && git rev-parse --git-common-dir)
  case "$_COMMON" in /*) ;; *) _COMMON="$REPO_ROOT/$_COMMON" ;; esac
  HOOK_DST="$_COMMON/hooks/post-commit"
  # 예전 버전이 자기 자신을 .local 로 저장해 둔 경우 지운다
  if _is_ours "$HOOK_DST.local"; then rm -f "$HOOK_DST.local"; fi
  if _is_ours "$HOOK_DST"; then
    cp "$HOOK_SRC" "$HOOK_DST"
    chmod +x "$HOOK_DST"
  elif [ "$AI_WORKLOG_DIR" -ef "$REPO_ROOT/.claude" ]; then
    # 이 프로젝트에 설치한 경우에만 새로 건다. 남의 hook 은 .local 로 보존
    if [ -f "$HOOK_DST" ] && [ -f "$HOOK_DST.local" ]; then
      echo "worklog-for-claude: $HOOK_DST 와 .local 이 이미 있어 git hook 은 그대로 둡니다" >&2
    else
      mkdir -p "$_COMMON/hooks"
      if [ -f "$HOOK_DST" ]; then mv "$HOOK_DST" "$HOOK_DST.local"; fi
      cp "$HOOK_SRC" "$HOOK_DST"
      chmod +x "$HOOK_DST"
    fi
  fi
fi

# 전역 설치: 레포 자체 hook 전달 파일 만들기
FORWARD_SRC="$AI_WORKLOG_DIR/git-hooks/repo-hook"
if [ -f "$FORWARD_SRC" ] && [ "$(git config --global core.hooksPath 2>/dev/null || true)" = "$AI_WORKLOG_DIR/git-hooks" ]; then
  for _name in applypatch-msg pre-applypatch post-applypatch pre-commit pre-merge-commit \
               prepare-commit-msg commit-msg pre-rebase post-checkout post-merge pre-push \
               post-rewrite pre-auto-gc sendemail-validate pre-receive update post-receive post-update; do
    _dst="$AI_WORKLOG_DIR/git-hooks/$_name"
    if [ ! -e "$_dst" ] || grep -q "worklog-for-claude repo hook forwarder" "$_dst" 2>/dev/null; then
      cp "$FORWARD_SRC" "$_dst"
      chmod +x "$_dst"
    fi
  done
fi

# ── 버전 파일 갱신 ───────────────────────────────────────────────────────────
echo "$LATEST_SHA" > "$VERSION_FILE"

echo -e "\n${_G}✓${_N}  ${_B}worklog-for-claude${_N} $INSTALLED_SHA → $LATEST_SHA — ${_G}${UPDATED}개 업데이트${_N}, ${_D}${UNCHANGED}개 변경 없음${_N}" >&2
echo "worklog-for-claude $INSTALLED_SHA → $LATEST_SHA 업데이트 완료 (${UPDATED}개 파일)"
