# worklog-for-claude

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**English** | [한국어](README.ko.md)

worklog-for-claude keeps a diary of what you build with [Claude Code](https://claude.com/claude-code), Anthropic's AI coding tool: what you asked for, what changed, how many tokens it used and roughly what it cost. Entries go to a Markdown file in your repo, a database in the note-taking app Notion, or both.

![Notion database of worklog entries grouped by day, with columns for title, model, project, cost, tokens and duration](docs/notion-preview.png)

An entry in `.worklogs/YYYY-MM-DD.md` looks like this:

```markdown
## 14:30

### Request
- Stop the migration script from sending entries twice

### Summary
- Added a .migrated file that remembers entries already sent

### Changed Files
- `scripts/notion-migrate-worklogs.sh`: skip known entries

### Token Usage
- Model: claude-sonnet-4-6
- This session: 52,340 tokens · $1.089
```

## Install

You need the `claude` CLI, Python, `git`, `curl` and `jq`. The installer doesn't check for `jq`, but without it Claude Code sessions are not logged.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kangraemin/worklog-for-claude/main/install.sh)
```

The installer asks for the language, scope (all projects or this one), storage, Notion details if needed, whether git should track `.worklogs/`, and when to write. To change your answers later, run it again or use `/worklog-config`.

**Read [Known problems](#known-problems) first**, especially if you use other git hooks.

## Commands

| In Claude Code | What it does |
|---|---|
| `/worklog` | Write an entry now |
| `/worklog-config` | Show or change settings, for example `/worklog-config lang en` |
| `/worklog-migrate` | Preview sending old Markdown entries to Notion; add `--all` to send them |
| `/worklog-update` | Check for a new version and install it |

`/worklog-migrate` also takes `--date YYYY-MM-DD` and `--delete-after`, which deletes a file once all its entries have been sent.

## How it works

```mermaid
flowchart TD
  C["git commit"] --> Q{"Inside Claude Code?"}
  Q -- yes --> M["Leave a marker"] --> S["Claude finishes: Stop hook asks for /worklog"]
  Q -- no --> P["claude -p writes a summary"]
  S --> W["worklog-write.sh"]
  P --> W
  W --> F[".worklogs/ file"]
  W --> N["Notion page"]
```

**Inside Claude Code**, the git hook only leaves a small marker. When Claude finishes, a [Stop hook](hooks/stop.sh) (a script that runs at that moment) finds it and asks for `/worklog`, so the entry is written with the whole conversation in view. The same hook asks Claude to commit and push if tracked files have uncommitted changes.

**In a plain terminal**, the [post-commit hook](hooks/post-commit.sh) asks `claude -p` for a summary based on the commit message and the names of the changed files. The commit is already made, but your prompt waits for the summary. If that fails, the entry contains the commit message and file list.

**Tokens and cost** come from the session logs Claude Code keeps on your machine. [`token-cost.py`](scripts/token-cost.py) adds up this project's usage since its last entry and applies a price table. A project's first entry counts the latest session only. [`duration.py`](scripts/duration.py) adds up the durations recorded in the same logs, not the time on the clock.

**Migration is safe to repeat.** The [migration script](scripts/notion-migrate-worklogs.sh) remembers what it has sent and skips it next time. Entries sent to Notion when they were written are recorded too.

## Notion setup

1. Create an integration at [notion.so/my-integrations](https://www.notion.so/my-integrations).
2. Connect it to the Notion page that should hold the database.
3. Run the installer, choose a Notion option, and enter the token and the page's URL. The installer creates the database.

If Notion can't be reached, the local file is still written, unless you chose Notion only.

- **New token?** Replace `NOTION_TOKEN` in `~/.claude/.env` (or `.claude/.env` for a single-project install). If it belongs to a different integration, connect that one to the database too.
- **"Not a database" error?** `NOTION_DB_ID` may be a page ID. Open the database in Notion and copy the ID that comes before `?v=` in the URL.

## Settings

These live under `env` in Claude Code's `settings.json`. The token goes in `.env`.

| Variable | Values | Used when unset |
|---|---|---|
| `WORKLOG_TIMING` | `stop` (automatic), `manual` (only `/worklog`) | `stop` |
| `WORKLOG_DEST` | `git` (local file), `notion` (local file and Notion), `notion-only` | `git` |
| `WORKLOG_GIT_TRACK` | `true`, `false` | `true` |
| `WORKLOG_LANG` | `ko`, `en` | `ko` |
| `WORKLOG_AUTO_UPDATE` | `true`, `false` (turns off the daily self-update) | `true` |
| `NOTION_DB_ID` | Database ID | none |
| `AI_WORKLOG_DIR` | Install folder, set by the installer | `~/.claude` |
| `NOTION_TOKEN` | Notion integration token (in `.env`) | none |

## Known problems

- **Cost is an estimate.** It uses the [official price list](https://platform.claude.com/docs/en/about-claude/pricing) as checked on 2026-12-25. A model missing from it counts as $0. Non-token charges such as web search are left out.
- **A global install changes git's `core.hooksPath`.** Your repo's `.git/hooks` still run through small forwarder files. A tool that writes into that folder, such as `git lfs install`, may report that a hook already exists. If you already had a `core.hooksPath` with its own `post-commit`, it is left alone and the installer prints the line to add.
- **Updates install themselves.** Once a day, the tool downloads the newest files from the `main` branch and replaces its own. Set `WORKLOG_AUTO_UPDATE=false` to turn this off; `/worklog-update` still works.
- **Old entries can be sent twice.** Entries that went to Notion before this version were not recorded, so `/worklog-migrate --all` sends them again. Use `--date` to pick days.

## Uninstall

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kangraemin/worklog-for-claude/main/uninstall.sh)
```

Your `.worklogs/` files and `.env` stay. The uninstaller removes only hooks that point to files it installed. A hook file that still holds your own code stays registered.

## Tests

The ten Python files in [`tests/`](tests) cover installing, the hooks, writing entries and migration:

```bash
python3 -m pytest tests/
```

## License

[MIT](LICENSE)
