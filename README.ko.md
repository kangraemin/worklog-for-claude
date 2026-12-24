# worklog-for-claude

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

[English](README.md) | **한국어**

worklog-for-claude는 AI 코딩 도구 [Claude Code](https://claude.com/claude-code)로 만든 것을 일기처럼 기록해요. 무엇을 요청했고, 무엇이 바뀌었고, 토큰(AI가 글을 세는 단위)을 얼마나 썼고, 비용이 대략 얼마인지 남겨요. 기록은 레포 안의 마크다운 파일이나 노트 앱 Notion의 데이터베이스, 또는 둘 다에 저장돼요.

![날짜별로 묶인 작업 기록 Notion 데이터베이스. 제목, 모델, 프로젝트, 비용, 토큰, 소요 시간 열이 있어요](docs/notion-preview.png)

`.worklogs/YYYY-MM-DD.md`에는 이렇게 남아요.

```markdown
## 14:30

### 요청사항
- 옮기기 스크립트가 같은 기록을 두 번 보내지 않게 고치기

### 작업 내용
- 이미 보낸 기록을 기억하는 .migrated 파일 추가

### 변경 파일
- `scripts/notion-migrate-worklogs.sh`: 이미 보낸 기록은 건너뛰기

### 토큰 사용량
- 모델: claude-sonnet-4-6
- 이번 작업: 52,340 토큰 · $1.089
```

## 설치

`claude` CLI, Python, `git`, `curl`, `jq`가 필요해요. 설치 스크립트가 `jq`는 확인하지 않지만, 없으면 Claude Code 세션이 기록되지 않아요.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kangraemin/worklog-for-claude/main/install.sh)
```

설치 스크립트가 언어, 범위(모든 프로젝트 또는 이 프로젝트만), 저장 위치, 필요하면 Notion 정보, `.worklogs/`를 git으로 추적할지, 언제 기록할지를 물어봐요. 나중에 바꾸려면 다시 실행하거나 `/worklog-config`를 쓰세요.

**[알려진 문제](#알려진-문제)를 먼저 읽어 주세요.** 다른 git 훅을 쓰고 있다면 꼭 확인하세요.

## 명령어

| Claude Code에서 | 하는 일 |
|---|---|
| `/worklog` | 지금 기록 쓰기 |
| `/worklog-config` | 설정 보기와 바꾸기. 예: `/worklog-config lang en` |
| `/worklog-migrate` | 예전 마크다운 기록을 Notion으로 보내기 전에 미리 보기. `--all`을 붙이면 실제로 보내요 |
| `/worklog-update` | 새 버전을 확인하고 설치 |

`/worklog-migrate`에는 `--date YYYY-MM-DD`와 `--delete-after`도 쓸 수 있어요. `--delete-after`는 파일 안의 기록을 모두 보낸 뒤 그 파일을 지워요.

## 동작 방식

```mermaid
flowchart TD
  C["git commit"] --> Q{"Claude Code 안인가요?"}
  Q -- "예" --> M["표시를 남겨요"] --> S["Claude가 끝낼 때 Stop 훅이 /worklog를 요청해요"]
  Q -- "아니요" --> P["claude -p가 요약을 써요"]
  S --> W["worklog-write.sh"]
  P --> W
  W --> F[".worklogs/ 파일"]
  W --> N["Notion 페이지"]
```

**Claude Code 안에서는** git 훅이 작은 표시만 남겨요. Claude가 응답을 끝낼 때 [Stop 훅](hooks/stop.sh)(그 순간 실행되는 스크립트)이 표시를 찾아 `/worklog`를 요청해요. 그래서 대화 전체를 보고 기록을 써요. 추적 중인 파일에 커밋하지 않은 변경이 있으면, 같은 훅이 Claude에게 커밋하고 푸시하라고 해요.

**일반 터미널에서는** [post-commit 훅](hooks/post-commit.sh)이 커밋 메시지와 바뀐 파일 이름을 `claude -p`에 넘겨 요약을 받아요. 커밋은 이미 끝난 상태지만, 요약이 나올 때까지 터미널이 기다려요. 요약에 실패하면 커밋 메시지와 파일 목록을 기록해요.

**토큰과 비용은** Claude Code가 내 컴퓨터에 남기는 세션 로그에서 가져와요. [`token-cost.py`](scripts/token-cost.py)는 마지막 기록 뒤로 이 프로젝트에서 쓴 양을 더하고 가격표를 적용해요. [`duration.py`](scripts/duration.py)는 실제로 흐른 시간이 아니라 같은 로그에 적힌 소요 시간을 더해요.

**옮기기는 여러 번 해도 괜찮아요.** [옮기기 스크립트](scripts/notion-migrate-worklogs.sh)는 이미 보낸 기록을 기억했다가 다음에는 건너뛰어요. 다만 기록을 쓸 때 바로 Notion으로 간 것은 몰라요. [알려진 문제](#알려진-문제)를 보세요.

## Notion 설정

1. [notion.so/my-integrations](https://www.notion.so/my-integrations)에서 통합(integration)을 만들어요.
2. 데이터베이스를 넣을 Notion 페이지에 그 통합을 연결해요.
3. 설치 스크립트를 실행해 Notion이 들어간 항목을 고르고, 토큰과 페이지 URL을 입력해요. 데이터베이스는 설치 스크립트가 만들어요.

Notion에 연결할 수 없어도 로컬 파일은 남아요. Notion에만 저장하도록 골랐다면 남지 않아요.

- **토큰을 새로 받았나요?** `~/.claude/.env`(한 프로젝트에만 설치했다면 `.claude/.env`)의 `NOTION_TOKEN`을 바꾸세요. 다른 통합의 토큰이라면 그 통합도 데이터베이스에 연결해야 해요.
- **"Not a database" 오류가 나나요?** `NOTION_DB_ID`에 페이지 ID가 들어 있을 수 있어요. Notion에서 데이터베이스를 열고 URL의 `?v=` 앞에 있는 ID를 복사하세요.

## 설정

Claude Code `settings.json`의 `env` 아래에 있어요. 토큰은 `.env`에 넣어요.

| 변수 | 값 | 비워 두면 |
|---|---|---|
| `WORKLOG_TIMING` | `stop`(자동), `manual`(`/worklog`를 쓸 때만) | `stop` |
| `WORKLOG_DEST` | `git`(로컬 파일), `notion`(로컬 파일과 Notion), `notion-only` | `git` |
| `WORKLOG_GIT_TRACK` | `true`, `false` | `true` |
| `WORKLOG_LANG` | `ko`, `en` | `ko` |
| `NOTION_DB_ID` | 데이터베이스 ID | 없음 |
| `AI_WORKLOG_DIR` | 설치 폴더. 설치 스크립트가 정해요 | `~/.claude` |
| `NOTION_TOKEN` | Notion 통합 토큰(`.env`에 저장) | 없음 |

## 알려진 문제

- **비용은 추정치이고 $0으로 나올 수 있어요.** 가격표에는 Claude Opus 4.6, Sonnet 4.6, Haiku 4.5만 있고 2026-03-18에 마지막으로 확인했어요. 다른 모델은 $0으로 계산해요.
- **첫 기록은 숫자가 아주 클 수 있어요.** 기준이 될 이전 기록이 없어서, 로그에 남은 프로젝트의 사용량을 전부 더해요.
- **프로젝트를 오가면 사용량이 빠질 수 있어요.** "마지막 기록" 시각을 모든 프로젝트가 같이 써요. 한 프로젝트에서 기록하면 다른 프로젝트에서 그전에 쓴 사용량은 빠져요.
- **전역으로 설치하면 레포에 있던 git 훅이 실행되지 않아요.** git의 `core.hooksPath`를 바꾸기 때문에 git이 `.git/hooks`를 보지 않아요. `.git/hooks/post-commit.local`이라는 파일만 계속 불러요. `pre-commit` 같은 다른 훅은 실행되지 않아요.
- **터미널 커밋이 끝없이 반복될 수 있어요.** 업데이트하거나 한 레포에 두 번 설치하면, 이 도구의 훅이 `.git/hooks/post-commit.local`로 저장돼 자기 자신을 부를 수 있어요. 그 파일에 `worklog-for-claude`라는 말이 있으면 지우세요.
- **업데이트가 저절로 설치돼요.** 하루에 한 번 `main` 브랜치의 최신 파일을 내려받아 바꿔요. 끄는 설정은 없어요.
- **한 프로젝트에만 설치해도 완전히 분리되지 않아요.** `~/.claude/settings.json`이 있으면 업데이트 확인이 거기에도 훅을 추가해요. 셸에 `AI_WORKLOG_DIR`을 설정하지 않으면 터미널 커밋은 기록되지 않아요. `/worklog-update`는 스크립트를 `~/.claude`에서만 찾기 때문에, 전역 설치가 없으면 실패해요.
- **`/worklog-migrate --all`이 기록을 중복으로 보낼 수 있어요.** `WORKLOG_DEST=notion`이면 기록을 쓸 때 이미 Notion으로 보내요. 그런데 옮기기 스크립트에는 그 사실이 남지 않아서 한 번 더 보내요.
- **옮긴 기록은 한국 시간으로 저장돼요.** 어느 시간대에 있든 모든 기록에 UTC+9를 붙여요.
- **`/worklog-config`의 상태 점검은 실행되지 않아요.** 설치 스크립트가 그 점검 스크립트를 복사하지 않아요.

## 제거

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kangraemin/worklog-for-claude/main/uninstall.sh)
```

`.worklogs/` 파일과 `.env`는 남아요. 먼저 `settings.json`을 백업하세요. 제거 스크립트는 명령에 `stop.sh`나 `session-end.sh` 같은 이름이 들어간 훅을 다른 도구의 것이라도 모두 지워요.

## 테스트

[`tests/`](tests)에 있는 Python 파일 아홉 개가 설치, 훅, 기록 쓰기, 옮기기를 다뤄요.

```bash
python3 -m pytest tests/
```

## 라이선스

[MIT](LICENSE)
