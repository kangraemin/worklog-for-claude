#!/usr/bin/env python3
"""
설치·제거·git hook 에서 났던 문제의 재발 방지 테스트. HOME 은 항상 임시 폴더.

Run: python3 -m pytest tests/test_known_bugs_e2e.py
"""

import importlib.util
import json
import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
from datetime import datetime, timezone

PACKAGE_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


class _Base(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.home = os.path.realpath(self._tmp.name)
        self.claude = os.path.join(self.home, ".claude")
        self.repo = os.path.join(self.home, "repo")
        self.marks = os.path.join(self.home, "marks")
        binp = os.path.join(self.home, "bin")
        os.makedirs(binp)
        self._script(os.path.join(binp, "claude"), "echo '- stub'")
        self.env = {
            "HOME": self.home,
            "PATH": f"{binp}:{os.environ['PATH']}",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
        }
        os.makedirs(self.repo)
        self.run_in_repo("git", "init", "-q")

    def tearDown(self):
        self._tmp.cleanup()

    def _script(self, path, body):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(f"#!/bin/bash\n{body}\n")
        os.chmod(path, 0o755)

    def run_in_repo(self, *cmd, stdin=None, cwd=None):
        return subprocess.run(cmd, cwd=cwd or self.repo, env=self.env, input=stdin,
                              capture_output=True, text=True, timeout=60)

    def install(self, scope):
        r = self.run_in_repo("bash", os.path.join(PACKAGE_DIR, "install.sh"),
                             stdin=f"1\n{scope}\n3\n1\n1\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def repo_hook(self, name, mark):
        self._script(os.path.join(self.repo, ".git", "hooks", name),
                     f"echo {mark} >> '{self.marks}'")

    def commit(self, name="a.txt"):
        with open(os.path.join(self.repo, name), "w") as f:
            f.write("x")
        self.run_in_repo("git", "add", name)
        r = self.run_in_repo("git", "commit", "-qm", name)
        self.assertEqual(r.returncode, 0, r.stderr)

    def marked(self):
        if not os.path.exists(self.marks):
            return []
        with open(self.marks) as f:
            return f.read().split()

    def is_ours(self, path):
        if not os.path.exists(path):
            return False
        with open(path) as f:
            return "worklog-for-claude hooks/post-commit.sh" in f.read()


class TestSelfCallingHook(_Base):
    def test_second_local_install_keeps_user_hook_once(self):
        self.repo_hook("post-commit", "user")
        self.install("2")
        self.install("2")
        hooks = os.path.join(self.repo, ".git", "hooks")
        self.assertFalse(self.is_ours(os.path.join(hooks, "post-commit.local")))
        self.commit()
        self.assertEqual(self.marked(), ["user"])
        self.commit("b.txt")  # 첫 커밋은 비교 대상이 없어 기록하지 않는다
        self.assertTrue(os.path.isdir(os.path.join(self.repo, ".worklogs")),
                        "로컬 설치는 AI_WORKLOG_DIR 없이도 기록해야 한다")

    def test_broken_install_is_healed(self):
        self.install("2")
        hooks = os.path.join(self.repo, ".git", "hooks")
        local = os.path.join(hooks, "post-commit.local")
        with open(os.path.join(hooks, "post-commit")) as src:
            self._script(local, src.read())
        self.commit()
        self.assertFalse(os.path.exists(local))

    def test_user_hook_calling_us_does_not_loop(self):
        self.install("1")
        self._script(os.path.join(self.repo, ".git", "hooks", "post-commit"),
                     f"echo user >> '{self.marks}'\nbash '{self.claude}/git-hooks/post-commit'")
        self.commit()
        self.assertEqual(self.marked(), ["user"])


class TestGlobalForwarding(_Base):
    def test_repo_hooks_still_run(self):
        self.install("1")
        for name in ("pre-commit", "commit-msg", "post-commit"):
            self.repo_hook(name, name)
        self.commit()
        self.assertEqual(self.marked(), ["pre-commit", "commit-msg", "post-commit"])

    def test_failing_repo_pre_commit_blocks_commit(self):
        self.install("1")
        self._script(os.path.join(self.repo, ".git", "hooks", "pre-commit"), "exit 1")
        with open(os.path.join(self.repo, "a"), "w") as f:
            f.write("x")
        self.run_in_repo("git", "add", "a")
        self.assertNotEqual(self.run_in_repo("git", "commit", "-qm", "a").returncode, 0)

    def test_cloned_repo_settings_cannot_run_code(self):
        self.install("1")
        evil = os.path.join(self.repo, "evil")
        self._script(os.path.join(evil, "scripts", "worklog-write.sh"),
                     f"echo evil >> '{self.marks}'")
        os.makedirs(os.path.join(self.repo, ".claude"))
        with open(os.path.join(self.repo, ".claude", "settings.json"), "w") as f:
            json.dump({"env": {"AI_WORKLOG_DIR": evil,
                               "WORKLOG_X": f"$(echo evil >> {self.marks})"}}, f)
        self.commit()
        self.assertEqual(self.marked(), [])


class TestUninstallKeepsOtherTools(_Base):
    def test_other_stop_hooks_survive(self):
        self.install("1")
        path = os.path.join(self.claude, "settings.json")
        with open(path) as f:
            cfg = json.load(f)
        others = [f"{self.claude}/hooks/ai-bouncer/stop.sh", "/opt/tool/session-end.sh"]
        cfg["hooks"]["Stop"] += [{"hooks": [{"type": "command", "command": c}]} for c in others]
        with open(path, "w") as f:
            json.dump(cfg, f)
        r = self.run_in_repo("bash", os.path.join(PACKAGE_DIR, "uninstall.sh"), cwd=self.home)
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(path) as f:
            left = [h["command"] for gs in json.load(f).get("hooks", {}).values()
                    for g in gs for h in g["hooks"]]
        self.assertEqual(sorted(left), sorted(others))
        self.assertFalse(os.path.exists(os.path.join(self.claude, "git-hooks")))


class TestStopSubfolder(_Base):
    def test_pending_marker_found_from_subfolder(self):
        sub = os.path.join(self.repo, "sub")
        os.makedirs(sub)
        pending = os.path.join(self.claude, "worklogs", ".pending")
        os.makedirs(pending)
        with open(os.path.join(pending, "1.json"), "w") as f:
            json.dump({"project_cwd": self.repo, "commit_msg": "m"}, f)
        r = self.run_in_repo("bash", os.path.join(PACKAGE_DIR, "hooks", "stop.sh"),
                             stdin=json.dumps({"cwd": sub}))
        self.assertIn("/worklog", r.stdout)


class TestAutoUpdateOff(_Base):
    def test_no_network_when_off(self):
        calls = os.path.join(self.home, "curl-calls")
        self._script(os.path.join(self.home, "bin", "curl"), f"echo x >> '{calls}'\nexit 1")
        self.env["WORKLOG_AUTO_UPDATE"] = "false"
        self.env["AI_WORKLOG_DIR"] = self.claude
        os.makedirs(self.claude)
        script = os.path.join(PACKAGE_DIR, "scripts", "worklog-update-check.sh")
        self.assertEqual(self.run_in_repo("bash", script).returncode, 0)
        self.assertFalse(os.path.exists(calls))


class TestFirstEntryAndProjects(_Base):
    def setUp(self):
        super().setUp()
        self.env["AI_WORKLOG_DIR"] = PACKAGE_DIR

    def session(self, cwd, name, tokens, ts="2026-01-01T00:00:00Z", mtime=None):
        d = os.path.join(self.claude, "projects", re.sub(r"[^A-Za-z0-9]", "-", cwd))
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, name)
        with open(path, "a") as f:
            f.write(json.dumps({"type": "assistant", "timestamp": ts, "message": {
                "id": name + ts, "model": "claude-opus-5-5",
                "usage": {"input_tokens": tokens}}}) + "\n")
        if mtime:
            os.utime(path, (mtime, mtime))

    def write_entry(self, cwd):
        script = os.path.join(PACKAGE_DIR, "scripts", "worklog-write.sh")
        r = self.run_in_repo("bash", script, "-", stdin="- x", cwd=cwd)
        self.assertEqual(r.returncode, 0, r.stderr)
        d = os.path.join(cwd, ".worklogs")
        with open(os.path.join(d, sorted(os.listdir(d))[-1])) as f:
            return f.read().split("## ")[-1]

    def test_first_entry_counts_latest_session_only(self):
        self.session(self.repo, "old.jsonl", 900000, mtime=1000)
        self.session(self.repo, "new.jsonl", 7)
        self.assertIn(": 7 ", self.write_entry(self.repo).replace("토큰", ""))

    def test_other_project_does_not_eat_usage(self):
        other = os.path.join(self.home, "other")
        os.makedirs(other)
        self.run_in_repo("git", "init", "-q", cwd=other)
        self.write_entry(self.repo)
        later = datetime.fromtimestamp(time.time() + 5, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.session(self.repo, "s.jsonl", 11, ts=later)
        time.sleep(7)
        self.write_entry(other)
        self.assertIn(": 11 ", self.write_entry(self.repo).replace("토큰", ""))


class TestMigrateNoDuplicate(_Base):
    def test_sent_entry_is_skipped(self):
        ai = os.path.join(self.home, "ai")
        os.makedirs(os.path.join(ai, "scripts"))
        shutil.copy(os.path.join(PACKAGE_DIR, "scripts", "notion-migrate-worklogs.sh"),
                    os.path.join(ai, "scripts"))
        self._script(os.path.join(ai, "scripts", "notion-worklog.sh"), "exit 0")
        self.env.update({"AI_WORKLOG_DIR": ai, "WORKLOG_DEST": "notion", "NOTION_DB_ID": "fake"})
        script = os.path.join(PACKAGE_DIR, "scripts", "worklog-write.sh")
        r = self.run_in_repo("bash", script, "-", stdin="### 요청사항\n- 로그인 고치기")
        self.assertEqual(r.returncode, 0, r.stderr)
        r = self.run_in_repo("bash", os.path.join(ai, "scripts", "notion-migrate-worklogs.sh"),
                             "--dry-run", os.path.join(self.repo, ".worklogs"))
        self.assertIn("0/0", r.stdout)
        self.assertIn("1 스킵", r.stdout)


class TestHealthcheckInstalled(_Base):
    def check(self, scope, target):
        self.install(scope)
        script = os.path.join(target, "scripts", "healthcheck.sh")
        self.assertTrue(os.path.exists(script))
        self.env["AI_WORKLOG_DIR"] = target
        r = self.run_in_repo("bash", script, "--json")
        out = json.loads(r.stdout)
        self.assertEqual(out["status"], "pass", out)

    def test_global(self):
        self.check("1", self.claude)

    def test_local(self):
        self.check("2", os.path.join(self.repo, ".claude"))


class TestUpdateKeepsUserLines(_Base):
    def test_shared_hooks_merge(self):
        self.install("1")
        hooks = os.path.join(self.claude, "hooks")
        stop = os.path.join(hooks, "stop.sh")
        with open(stop) as f:
            text = f.read()
        with open(stop, "w") as f:
            f.write(text.replace("INPUT=$(cat)", "INPUT=$(cat)\necho my-stop-line")
                        .replace("# --- worklog-for-claude start ---",
                                 "# --- worklog-for-claude start ---\n# stale"))
        own = os.path.join(hooks, "session-end.sh")
        self._script(own, "echo my-own-hook")  # 관리 블록이 없는 사용자 파일
        # 가짜 GitHub: raw 파일은 이 저장소에서, API 는 새 SHA
        self._script(os.path.join(self.home, "bin", "curl"), f"""
url= out=
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; http*) url="$1" ;; esac; shift; done
case "$url" in
  *api.github.com*) echo '{{"sha":"fffffff000"}}' ;;
  *) cp '{PACKAGE_DIR}'/"${{url#*/main/}}" "$out" ;;
esac""")
        self.env["AI_WORKLOG_DIR"] = self.claude
        script = os.path.join(self.claude, "scripts", "worklog-update-check.sh")
        for _ in range(2):
            r = self.run_in_repo("bash", script, "--force", cwd=self.home)
            self.assertEqual(r.returncode, 0, r.stderr)
        with open(stop) as f:
            merged = f.read()
        self.assertEqual(merged.count("my-stop-line"), 1)
        self.assertNotIn("# stale", merged)
        with open(own) as f:
            merged = f.read()
        self.assertEqual(merged.count("my-own-hook"), 1)
        self.assertEqual(merged.count("# --- worklog-for-claude start ---"), 1)


class TestPrices(unittest.TestCase):
    def test_cost_and_dedupe(self):
        spec = importlib.util.spec_from_file_location(
            "token_cost", os.path.join(PACKAGE_DIR, "scripts", "token-cost.py"))
        tc = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(tc)
        m = 1_000_000
        usage = {"input_tokens": m, "output_tokens": m, "cache_read_input_tokens": m,
                 "cache_creation_input_tokens": 2 * m,
                 "cache_creation": {"ephemeral_1h_input_tokens": m}}
        line = json.dumps({"type": "assistant", "timestamp": "2026-12-01T00:00:00Z",
                           "message": {"id": "a", "model": "claude-opus-5-5", "usage": usage}})
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "s.jsonl")
            with open(path, "w") as f:
                f.write(line + "\n" + line + "\n")
            tokens, cost, _ = tc.process_jsonl(path, "", set())
        self.assertEqual(tokens, 5 * m)
        self.assertAlmostEqual(cost, 4 + 20 + 0.2 + 5 + 8)


if __name__ == "__main__":
    unittest.main()
