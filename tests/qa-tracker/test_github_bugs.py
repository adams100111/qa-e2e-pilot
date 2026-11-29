"""bugsTo both (ADR-0037): GitHub issues for developers, ClickUp cards for the business view.

GitHub is reached through a fake standing in for the gh CLI (no network); ClickUp through the
in-memory folder of test_clickup_runs.
"""
from __future__ import annotations

import argparse
import contextlib
import copy
import io
import json
import os
import re
import shutil
import stat
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "qa-kit" / "scripts"))
import offline_guard  # noqa: E402,F401  (first: no test reaches the network)

from trackers import cli, clickup, core, github, github_bugs, record  # noqa: E402
from trackers.clickup_api import ApiError  # noqa: E402
from trackers.ctx import Ctx  # noqa: E402
from test_clickup_runs import LABEL, RunsBase  # noqa: E402

REPO = "acme/shop"
QA_KIT = ROOT / "qa-kit"


class GhFake:
    """An in-memory GitHub repository, in the shape gh's JSON output has. Records every write."""

    def __init__(self):
        self.issues_by_n: dict = {}
        self.comments_by_n: dict = {}
        self.writes: list = []
        self.labels: set = set()
        self.open_prs: set = set()
        self.fail: set = set()  # method names that raise GhError
        self.n = 0

    def _check(self, what):
        if what in self.fail:
            raise github.GhError(f"gh {what}: HTTP 502")

    def add(self, title, body, state="OPEN", labels=(), prs=()):
        self.n += 1
        self.issues_by_n[self.n] = {"number": self.n, "title": title, "body": body, "state": state,
                                    "labels": [{"name": x} for x in labels],
                                    "url": f"https://github.com/{REPO}/issues/{self.n}",
                                    "closedByPullRequestsReferences": [
                                        {"number": p, "url": f"https://github.com/{REPO}/pull/{p}"} for p in prs]}
        return self.issues_by_n[self.n]

    def issues(self, label):
        self._check("list")
        return [copy.deepcopy(i) for i in self.issues_by_n.values()
                if label in {x["name"] for x in i["labels"]}]

    def ensure_label(self, label):
        self._check("label")
        if label not in self.labels:
            self.writes.append(("label", label))
            self.labels.add(label)

    def create(self, title, body, label):
        self._check("create")
        self.writes.append(("create", title))
        i = self.add(title, body, labels=[label])
        return {"number": i["number"], "url": i["url"]}

    def edit(self, number, title, body):
        self._check("edit")
        self.writes.append(("edit", number))
        self.issues_by_n[number].update(title=title, body=body)

    def comment(self, number, text):
        self._check("comment")
        self.writes.append(("comment", number, text))
        self.comments_by_n.setdefault(number, []).append(text)

    def comments(self, number):
        return list(self.comments_by_n.get(number, []))

    def reopen(self, number):
        self._check("reopen")
        self.writes.append(("reopen", number))
        self.issues_by_n[number]["state"] = "OPEN"

    def pr_open(self, pr):
        return int(pr["number"]) in self.open_prs


class BothBase(RunsBase):
    def setUp(self):
        super().setUp()
        self.gh = GhFake()
        self.edit_cfg(lambda d: d.update(bugsTo="both", github={"repo": REPO},
                                         wording={"allow": ["automated"]}))

    def ctx(self, apply=True, **extra):
        cfg = core.load_config(self.tmp)
        self.out = io.StringIO()
        ns = dict(only=[], overwrite=[], transport=self.fake, gh=self.gh, run="r1", label=None, spec=None)
        ns.update(extra)
        return Ctx(project=self.tmp, cfg=cfg, catalog=core.load_catalog(self.tmp, cfg),
                   log=core.ActionLog(apply=apply, out=self.out), cache=core.MapCache(self.tmp),
                   args=argparse.Namespace(**ns))

    def run_both(self, verb, apply=True, **extra):
        """Run a verb; returns (lines, the one-line error or None)."""
        ctx = self.ctx(apply, **extra)
        err = None
        try:
            getattr(clickup, verb)(ctx)
        except (github.BugsError, github.GhError, ApiError) as exc:
            err = str(exc)
        return [ln for ln in self.out.getvalue().splitlines() if ln], err

    def ref1(self):
        return self.ref("TC-A-002", "Wrong password shows no error message")

    def issue_for(self, ref):
        found = [i for i in self.gh.issues_by_n.values() if f"<!-- qa-kit:ref={ref} -->" in i["body"]]
        self.assertEqual(len(found), 1, ref)
        return found[0]

    def card_for(self, ref):
        found = [t for t in self.bug_tasks() if clickup.bug_key(t["values"].get("f-ref")) == ref]
        self.assertEqual(len(found), 1, ref)
        return found[0]


class ConfigTests(BothBase):
    def test_both_loads_with_defaults(self):
        cfg = core.load_config(self.tmp)
        self.assertEqual(cfg["bugsTo"], "both")
        self.assertEqual(cfg["github"], {"repo": REPO, "label": "qa-bug"})
        self.assertEqual(cfg["record"], {"dir": "docs/qa"})

    def test_both_needs_a_repo_and_the_clickup_backend(self):
        self.edit_cfg(lambda d: d.update(github={}))
        with self.assertRaisesRegex(core.ConfigError, "github.repo"):
            core.load_config(self.tmp)
        self.edit_cfg(lambda d: d.update(github={"repo": REPO}, backend="local"))
        with self.assertRaisesRegex(core.ConfigError, "bugsTo both needs the clickup backend"):
            core.load_config(self.tmp)

    def test_bad_github_and_record_values(self):
        for over, word in (({"github": {"repo": "not a repo"}}, "github.repo"),
                           ({"github": {"repo": "a/b/c"}}, "github.repo"),
                           ({"github": {"repo": REPO, "label": ""}}, "github.label"),
                           ({"github": {"repo": REPO, "label": "a,b"}}, "github.label"),
                           ({"github": "acme/shop"}, "github must be an object"),
                           ({"record": {"dir": "/etc"}}, "record.dir"),
                           ({"record": {"dir": "../out"}}, "record.dir"),
                           ({"record": {"dir": ""}}, "record.dir")):
            self.edit_cfg(lambda d, over=over: d.update(over))
            with self.assertRaisesRegex(core.ConfigError, re.escape(word)):
                core.load_config(self.tmp)
            self.edit_cfg(lambda d: d.update(github={"repo": REPO}, record={"dir": "docs/qa"}))


class PushBugBothTests(BothBase):
    def test_files_the_card_and_the_issue_with_one_ref(self):
        lines, err = self.run_both("push_bug")
        self.assertIsNone(err, lines)
        ref = self.ref1()
        card = self.card_for(ref)
        self.assertEqual(card["values"]["f-ref"], ref)
        issue = self.issue_for(ref)
        self.assertEqual(issue["title"], "Wrong password shows no error message")
        self.assertEqual([x["name"] for x in issue["labels"]], ["qa-bug"])
        body = issue["body"]
        self.assertTrue(body.startswith(f"<!-- qa-kit:ref={ref} -->\n"), body)
        for needle in (f"QA ref: `{ref}`", f"ClickUp card: https://app.clickup.com/t/{card['id']}",
                       "## Steps to reproduce\n1. Open the sign-in page.\n2. Enter a wrong password and submit.",
                       "## What should happen\nA red message says the password is wrong.",
                       "## What happened\nThe page reloads with no message.",
                       "- Suspected layer: FE/route (sign-in form)", "- Criterion: C2 (persona user)",
                       "- Case: TC-A-002", "- First seen in run: r1", "- Last seen in run: r1",
                       "- Page: Not recorded.", "`.qa/runs/r1/evidence/user/C2/screenshot.png`"):
            self.assertIn(needle, body)
        self.assertEqual(len(self.gh.issues_by_n), 3)
        self.assertEqual(len(self.bug_tasks()), 3)
        self.assertIn(("label", "qa-bug"), self.gh.writes)

    def test_the_card_never_mentions_github(self):
        self.run_both("push_bug")
        sent = json.dumps(self.fake.calls).lower()
        for word in ("github", "issue", "qa-kit:ref", "#1", "evidence/"):
            self.assertNotIn(word, sent)

    def test_page_requests_and_console_come_from_the_row(self):
        bugs = self.tmp / ".qa/runs/r1/bugs/bugs.json"
        rows = json.loads(bugs.read_text())
        rows[0].update(url="https://shop.test/sign-in", requests=["POST /api/session 500"],
                       console=["TypeError: x is undefined"])
        bugs.write_text(json.dumps(rows))
        self.run_both("push_bug")
        body = self.issue_for(self.ref1())["body"]
        self.assertIn("- Page: https://shop.test/sign-in", body)
        self.assertIn("## Failing requests\n- `POST /api/session 500`", body)
        self.assertIn("## Console\n- `TypeError: x is undefined`", body)

    def test_secrets_are_masked_in_the_issue(self):
        bugs = self.tmp / ".qa/runs/r1/bugs/bugs.json"
        rows = json.loads(bugs.read_text())
        rows[0]["console"] = ["Authorization: Bearer abc.def.ghi"]
        bugs.write_text(json.dumps(rows))
        self.run_both("push_bug")
        self.assertNotIn("abc.def.ghi", json.dumps(self.gh.issues_by_n))

    def test_rerun_writes_nothing_on_either_side(self):
        self.run_both("push_bug")
        self.fake.calls.clear()
        self.gh.writes.clear()
        lines, err = self.run_both("push_bug")
        self.assertIsNone(err, lines)
        self.assertEqual(self.fake.calls, [])
        self.assertEqual(self.gh.writes, [])
        # a second machine (no cache) finds both sides again
        self.clear_cache()
        self.run_both("push_bug")
        self.assertEqual((self.fake.calls, self.gh.writes), ([], []))

    def test_an_issue_with_the_marker_is_updated_not_duplicated(self):
        ref = self.ref1()
        old = self.gh.add("Old title", f"<!-- qa-kit:ref={ref} -->\nold text\n- First seen in run: r0\n",
                          labels=["qa-bug"])
        self.run_both("push_bug")
        self.assertEqual(len([i for i in self.gh.issues_by_n.values() if ref in i["body"]]), 1)
        self.assertIn(("edit", old["number"]), self.gh.writes)
        self.assertNotIn(("create", "Wrong password shows no error message"), self.gh.writes)
        self.assertIn("- First seen in run: r0", old["body"])  # kept from the issue
        self.assertIn("- Last seen in run: r1", old["body"])

    def test_closed_issue_seen_again_is_reopened_once(self):
        ref = self.ref1()
        old = self.gh.add("Wrong password shows no error message",
                          f"<!-- qa-kit:ref={ref} -->\n- First seen in run: r0\n- Last seen in run: r0\n",
                          state="CLOSED", labels=["qa-bug"])
        self.run_both("push_bug")
        self.assertEqual(old["state"], "OPEN")
        self.assertEqual(self.gh.comments(old["number"]), ["Seen again in run r1."])
        self.gh.writes.clear()
        self.run_both("push_bug")
        self.assertEqual(self.gh.writes, [])

    def test_dry_run_reads_but_writes_nowhere(self):
        lines, err = self.run_both("push_bug", apply=False)
        self.assertIsNone(err, lines)
        self.assertEqual((self.fake.calls, self.gh.writes), ([], []))
        self.assertTrue(any(ln.startswith("DRY\tissue-create\t") for ln in lines), lines)

    def test_github_failure_exits_1_after_the_cards_and_a_rerun_completes(self):
        self.gh.fail = {"create"}
        lines, err = self.run_both("push_bug")
        self.assertRegex(err or "", r"^github: 3 bugs have no issue yet; run push-bug again$")
        self.assertEqual(len(self.bug_tasks()), 3)  # the ClickUp side was done
        self.gh.fail = set()
        self.fake.calls.clear()
        lines, err = self.run_both("push_bug")
        self.assertIsNone(err, lines)
        self.assertEqual(len(self.gh.issues_by_n), 3)
        self.assertEqual(self.fake.writes("POST", r"/task$"), [])  # no second card

    def test_clickup_failure_still_files_the_issue_and_a_rerun_links_the_card(self):
        real = self.fake.request

        def refuse_creates(method, path, body=None):
            if method == "POST" and re.fullmatch(r"/v2/list/905/task", path):
                raise ApiError(method, path, 400, "bad request")
            return real(method, path, body)
        with mock.patch.object(self.fake, "request", side_effect=refuse_creates):
            lines, err = self.run_both("push_bug")
        self.assertEqual(err, "clickup: 3 bugs have no card yet; run push-bug again")
        issue = self.issue_for(self.ref1())
        self.assertIn("ClickUp card: not filed yet", issue["body"])
        lines, err = self.run_both("push_bug")
        self.assertIsNone(err, lines)
        card = self.card_for(self.ref1())
        self.assertIn(f"ClickUp card: https://app.clickup.com/t/{card['id']}", issue["body"])
        self.assertEqual(len(self.gh.issues_by_n), 3)

    def test_clickup_unreachable_still_files_the_issues(self):
        real = self.fake.request

        def denied(method, path, body=None):
            if path == "/v2/folder/9003":
                raise ApiError(method, path, 401, "token")
            return real(method, path, body)
        with mock.patch.object(self.fake, "request", side_effect=denied):
            lines, err = self.run_both("push_bug")
        self.assertTrue((err or "").startswith("GET /v2/folder/9003 -> HTTP 401"), err)
        self.assertEqual(len(self.gh.issues_by_n), 3)

    def test_a_lettered_ref_is_still_the_same_bug(self):
        ref = self.ref1()
        self.fake.add_task("x1", "Wrong password shows no error message", "905", "fixing",
                           {"f-ref": f"{ref}-f", "f-found": "2026-11-01 v1.4.29"})
        self.edit_cfg(lambda d: d.update(bugsTo="same"))
        self.run_both("push_bug")
        self.assertEqual(self.fake.comments["x1"], [f"Still happens on {LABEL}."])
        names = [c[2]["name"] for c in self.fake.writes("POST", r"/v2/list/905/task$")]
        self.assertNotIn("Wrong password shows no error message", names)

    def test_same_never_calls_github(self):
        self.edit_cfg(lambda d: d.update(bugsTo="same"))
        self.gh.fail = {"list", "create", "label"}
        lines, err = self.run_both("push_bug")
        self.assertIsNone(err, lines)
        self.assertEqual(self.gh.issues_by_n, {})


class SyncBugsTests(BothBase):
    def linked(self, tid, key, status, issue_state="OPEN", labels=("qa-bug",), prs=(), ref_value=None):
        self.fake.add_task(tid, f"Bug {tid}", "905", status, {"f-ref": ref_value or key})
        self.gh.add(f"Bug {tid}", f"<!-- qa-kit:ref={key} -->\nbody", state=issue_state, labels=labels, prs=prs)

    def test_issue_state_and_labels_set_the_card_status(self):
        keys = {t: f"{i:012x}" for i, t in enumerate(("c1", "c2", "c3", "c4", "c5"), 1)}
        self.linked("c1", keys["c1"], "open", issue_state="CLOSED")
        self.linked("c2", keys["c2"], "open", labels=("qa-bug", "qa:fixing"))
        self.linked("c3", keys["c3"], "open", prs=(41,))
        self.gh.open_prs = {41}
        self.linked("c4", keys["c4"], "open", labels=("qa-bug", "qa:triaged"))
        self.linked("c5", keys["c5"], "open")
        lines, err = self.run_both("sync_bugs")
        self.assertIsNone(err, lines)
        status = {t: self.fake.tasks[t]["status"]["status"] for t in keys}
        self.assertEqual(status, {"c1": "retest", "c2": "fixing", "c3": "fixing", "c4": "triaged", "c5": "open"})
        self.assertEqual(self.fake.tasks["c1"]["values"]["f-ref"], f"{keys['c1']}-r")
        self.assertEqual(self.fake.tasks["c2"]["values"]["f-ref"], f"{keys['c2']}-f")
        self.assertEqual(self.fake.tasks["c5"]["values"]["f-ref"], keys["c5"])
        self.assertEqual(self.gh.writes, [])  # ClickUp never writes to GitHub
        self.fake.calls.clear()
        self.run_both("sync_bugs")
        self.assertEqual(self.fake.calls, [])

    def test_a_merged_or_closed_pr_is_not_fixing(self):
        self.linked("c1", "a" * 12, "open", prs=(42,))
        self.run_both("sync_bugs")
        self.assertEqual(self.fake.tasks["c1"]["status"]["status"], "open")

    def test_custom_status_names(self):
        self.edit_cfg(lambda d: d.update(statuses={
            "case": ["to test", "testing", "failed", "blocked", "passed", "skipped"],
            "bug": ["new", "seen", "in progress", "check again", "done"]}))
        self.linked("c1", "b" * 12, "new", issue_state="CLOSED")
        self.run_both("sync_bugs")
        self.assertEqual(self.fake.tasks["c1"]["status"]["status"], "check again")

    def test_a_card_a_person_moved_is_left_alone(self):
        self.linked("c1", "c" * 12, "triaged", issue_state="CLOSED")  # the tool last wrote open
        lines, err = self.run_both("sync_bugs")
        self.assertIsNone(err, lines)
        self.assertEqual(self.fake.tasks["c1"]["status"]["status"], "triaged")
        self.assertIn("SKIP\tchanged-by-person\tBug c1", lines)
        self.assertEqual(self.fake.calls, [])

    def test_a_closed_card_never_moves_back(self):
        self.linked("c1", "d" * 12, "closed", labels=("qa-bug", "qa:fixing"), ref_value="d" * 12 + "-c")
        self.run_both("sync_bugs")
        self.assertEqual(self.fake.tasks["c1"]["status"]["status"], "closed")
        self.assertEqual(self.fake.calls, [])

    def test_a_move_that_stopped_half_way_is_finished(self):
        self.linked("c1", "e" * 12, "open", issue_state="CLOSED", ref_value="e" * 12 + "-or")
        self.run_both("sync_bugs")
        self.assertEqual(self.fake.tasks["c1"]["status"]["status"], "retest")
        self.assertEqual(self.fake.tasks["c1"]["values"]["f-ref"], "e" * 12 + "-r")

    def test_dry_by_default_and_unlinked_cards_untouched(self):
        self.linked("c1", "f" * 12, "open", issue_state="CLOSED")
        self.fake.add_task("c2", "No issue", "905", "open", {"f-ref": "0" * 12})
        lines, err = self.run_both("sync_bugs", apply=False)
        self.assertIsNone(err, lines)
        self.assertIn("DRY\tstatus\tBug c1: retest", lines)
        self.assertEqual(self.fake.calls, [])
        self.assertEqual(self.fake.tasks["c1"]["status"]["status"], "open")

    def test_not_both_does_nothing(self):
        self.edit_cfg(lambda d: d.update(bugsTo="same"))
        self.gh.fail = {"list"}
        lines, err = self.run_both("sync_bugs")
        self.assertIsNone(err)
        self.assertEqual(self.fake.calls, [])

    def test_github_unreachable_exits_1(self):
        self.gh.fail = {"list"}
        lines, err = self.run_both("sync_bugs")
        self.assertEqual(err, "gh list: HTTP 502")


class RetestBothTests(BothBase):
    def setUp(self):
        super().setUp()
        self.run_both("push_bug")
        self.card = self.card_for(self.ref1())
        self.issue = self.issue_for(self.ref1())
        self.gh.writes.clear()
        self.fake.calls.clear()

    def set_verdict(self, verdict):
        cp = self.tmp / ".qa/runs/r1/checkpoint.json"
        data = json.loads(cp.read_text())
        data["criteria"][1]["verdict"] = verdict
        cp.write_text(json.dumps(data))

    def test_retest_passed_closes_the_card_and_comments_the_issue(self):
        self.card["status"]["status"] = "retest"
        self.issue["state"] = "CLOSED"
        self.set_verdict("pass")
        lines, err = self.run_both("update_retest")
        self.assertIsNone(err, lines)
        self.assertEqual(self.card["status"]["status"], "closed")
        self.assertEqual(self.card["values"]["f-ref"], f"{self.ref1()}-c")
        self.assertEqual(self.gh.comments(self.issue["number"]), ["Retest passed in run r1. The QA card is closed."])
        self.assertEqual(self.issue["state"], "CLOSED")
        self.gh.writes.clear()
        self.run_both("update_retest")
        self.assertEqual(self.gh.writes, [])

    def test_retest_failed_reopens_the_issue_and_moves_the_card_back(self):
        self.card["status"]["status"] = "retest"
        self.issue["state"] = "CLOSED"
        lines, err = self.run_both("update_retest")
        self.assertIsNone(err, lines)
        self.assertEqual(self.card["status"]["status"], "open")
        self.assertEqual(self.issue["state"], "OPEN")
        self.assertEqual(self.gh.comments(self.issue["number"]), ["Retest failed in run r1. The QA card is open again."])

    def test_retest_failed_with_fixing_label_goes_to_fixing(self):
        self.card["status"]["status"] = "retest"
        self.issue["labels"].append({"name": "qa:fixing"})
        self.run_both("update_retest")
        self.assertEqual(self.card["status"]["status"], "fixing")
        self.assertNotIn(("reopen", self.issue["number"]), self.gh.writes)  # it was open

    def test_github_failure_leaves_the_card_in_retest_for_a_rerun(self):
        self.card["status"]["status"] = "retest"
        self.set_verdict("pass")
        self.gh.fail = {"comment"}
        lines, err = self.run_both("update_retest")
        self.assertEqual(err, "github: 1 bug was not updated; run update-retest again")
        self.assertEqual(self.card["status"]["status"], "retest")
        self.gh.fail = set()
        self.run_both("update_retest")
        self.assertEqual(self.card["status"]["status"], "closed")


class ExportRecordTests(BothBase):
    def setUp(self):
        super().setUp()
        spec = self.tmp / ".qa/specs/checkout"
        spec.mkdir(parents=True)
        (spec / "scenarios.md").write_text("# Scenarios\n\nSign in.\n")
        shutil.copy(self.tmp / ".qa/runs/r1/checklist.json", spec / "checklist.json")
        (self.tmp / ".qa/runs/r1/report.md").write_text("# Report r1\n")
        ev = self.tmp / ".qa/runs/r1/evidence/user/C2"
        ev.mkdir(parents=True)
        (ev / "screenshot.png").write_bytes(b"png")
        self.run_both("push_bug")

    def test_dry_by_default(self):
        lines, err = self.run_both("export_record", apply=False, spec="checkout")
        self.assertIsNone(err, lines)
        self.assertFalse((self.tmp / "docs/qa").exists())
        self.assertIn("DRY\twrite\tdocs/qa/checkout/bugs.md", lines)

    def test_writes_the_record_and_no_evidence(self):
        self.card_for(self.ref1())["status"]["status"] = "fixing"
        lines, err = self.run_both("export_record", spec="checkout")
        self.assertIsNone(err, lines)
        out = self.tmp / "docs/qa/checkout"
        self.assertEqual(sorted(p.name for p in out.iterdir()),
                         ["bugs.md", "checklist.json", "report.md", "scenarios.md"])
        self.assertEqual((out / "report.md").read_text(), "# Report r1\n")
        self.assertEqual((out / "scenarios.md").read_text(), "# Scenarios\n\nSign in.\n")
        bugs = (out / "bugs.md").read_text()
        issue = self.issue_for(self.ref1())
        self.assertIn("| Ref | Title | GitHub issue | ClickUp status | Criterion | First seen run |", bugs)
        self.assertIn(f"| `{self.ref1()}` | Wrong password shows no error message | "
                      f"[#{issue['number']}]({issue['url']}) | fixing | C2 | r1 |", bugs)
        self.assertEqual(len([ln for ln in bugs.splitlines() if ln.startswith("| `")]), 3)
        self.assertFalse(list(out.rglob("*.png")))
        # unchanged files are not written again
        lines, _ = self.run_both("export_record", spec="checkout")
        self.assertEqual([ln for ln in lines if ln.startswith("APPLY\twrite")], [])

    def test_record_dir_is_configurable(self):
        self.edit_cfg(lambda d: d.update(record={"dir": "qa-record"}))
        self.run_both("export_record", spec="checkout")
        self.assertTrue((self.tmp / "qa-record/checkout/bugs.md").is_file())

    def test_unknown_spec_is_an_error(self):
        with self.assertRaisesRegex(record.RecordError, "no spec"):
            record.export_record(self.ctx(spec="nope"))


class CliTests(unittest.TestCase):
    """The real gh wrapper through the CLI, with a stub gh named by the test-only variable."""

    def setUp(self):
        base = RunsBase("run")
        base.setUp()
        self.addCleanup(base.tearDown)
        self.base = base
        self.tmp = base.tmp
        base.edit_cfg(lambda d: d.update(bugsTo="both", github={"repo": REPO}, wording={"allow": ["automated"]}))
        self.log = self.tmp / "gh-calls.jsonl"
        stub = self.tmp / "gh-stub.py"
        stub.write_text(textwrap.dedent(f"""\
            import json, sys
            args = sys.argv[1:]
            body = sys.stdin.read() if "--body-file" in args else None
            with open({str(self.log)!r}, "a") as fh:
                fh.write(json.dumps({{"args": args, "body": body}}) + "\\n")
            if args[:2] == ["issue", "create"]:
                n = sum(1 for _ in open({str(self.log)!r}))
                print("https://github.com/{REPO}/issues/%d" % n)
            elif args[:2] in (["issue", "list"], ["label", "list"]):
                print("[]")
            """))
        self.stub = f"{sys.executable} {stub}"

    def run_cli(self, *argv, env=None):
        out, err = io.StringIO(), io.StringIO()
        environ = {"QA_KIT_TRACKER_CONFIG": str(self.tmp / "none.json")}
        environ.update(env or {})
        with mock.patch.object(clickup, "transport_for", return_value=self.base.fake), \
                mock.patch.dict(os.environ, environ), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = cli.main(list(argv) + ["--project", str(self.tmp)])
        return rc, out.getvalue(), err.getvalue()

    def calls(self):
        return [json.loads(ln) for ln in self.log.read_text().splitlines()] if self.log.exists() else []

    def test_gh_command_is_honoured_only_under_the_test_flag(self):
        rc, out, err = self.run_cli("push-bug", "--apply", "--run", "r1",
                                    env={github.GH_CMD_ENV: self.stub, github.TEST_ENV: "1"})
        self.assertEqual(rc, 0, out + err)
        calls = self.calls()
        lists = [c["args"] for c in calls if c["args"][:2] == ["issue", "list"]]
        self.assertEqual(lists[0][:2], ["issue", "list"])
        self.assertIn("--repo", lists[0])
        self.assertEqual(lists[0][lists[0].index("--repo") + 1], REPO)
        self.assertEqual(lists[0][lists[0].index("--label") + 1], "qa-bug")
        creates = [c for c in calls if c["args"][:2] == ["issue", "create"]]
        self.assertEqual(len(creates), 3)
        a = creates[0]["args"]
        self.assertEqual(a[a.index("--title") + 1], "Wrong password shows no error message")
        self.assertEqual(a[a.index("--label") + 1], "qa-bug")
        self.assertEqual(a[a.index("--body-file") + 1], "-")
        self.assertIn("<!-- qa-kit:ref=", creates[0]["body"])
        self.assertTrue(any(c["args"][:2] == ["label", "create"] for c in calls))

    def test_without_the_test_flag_the_variable_is_ignored_and_offline_refuses(self):
        rc, out, err = self.run_cli("push-bug", "--apply", "--run", "r1", env={github.GH_CMD_ENV: self.stub})
        self.assertEqual(rc, 1)
        self.assertEqual(self.calls(), [])
        self.assertEqual(err.splitlines()[-1], "error: github: gh list: not run while QA_KIT_TRACKER_OFFLINE is set")

    def test_sync_bugs_and_export_record_need_no_catalog(self):
        shutil.rmtree(self.tmp / "catalog")
        env = {github.GH_CMD_ENV: self.stub, github.TEST_ENV: "1"}
        rc, out, err = self.run_cli("sync-bugs", env=env)
        self.assertEqual(rc, 0, out + err)
        self.assertIn("SUMMARY ", out)
        rc, out, err = self.run_cli("export-record", env=env)
        self.assertEqual((rc, err), (1, "error: export-record needs --spec <target>\n"))


class CommandTests(unittest.TestCase):
    def test_question_two_offers_both(self):
        text = (QA_KIT / "core" / "commands" / "qa-tracker.md").read_text()
        q2 = text[text.index("**Question 2."):text.index("**Question 3.")]
        self.assertIn("Both: GitHub issues for developers, ClickUp cards for the business view", q2)
        for needle in ("bugsTo: both", "github.repo", "git remote"):
            self.assertIn(needle, q2)
        self.assertIn("both", text[text.index("--reconfigure"):text.index("## The token")])

    def test_clickup_seed_names_the_new_verbs_and_keys(self):
        text = (QA_KIT / "templates" / "trackers" / "clickup.md").read_text()
        for needle in ("`sync-bugs`", "`export-record", "`github.repo`", "`github.label`", "`record.dir`",
                       "`both`"):
            self.assertIn(needle, text)


if __name__ == "__main__":
    unittest.main()
