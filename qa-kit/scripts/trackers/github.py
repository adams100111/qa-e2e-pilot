"""GitHub through the gh CLI: the technical side of a bug when `bugsTo` is `both` (ADR-0037).

GitHub is reached only by running `gh`, which carries its own login. This module never reads,
prints or stores a token, and an error message is one line with gh's own words redacted.

The command is `gh`. `QA_KIT_TRACKER_GH_CMD` replaces it only when `QA_KIT_TRACKER_TEST=1` is set
too (the suites); without that the variable is ignored. Under `QA_KIT_TRACKER_OFFLINE=1` the real gh
is never run, so no test reaches GitHub. Tests in the same process put a fake on `ctx.args.gh`.

The issue is the developers' record: steps, expected and actual, suspected layer, run, criterion,
page, failing requests, console lines and the paths of the evidence files (listed, never uploaded),
a hidden marker `<!-- qa-kit:ref=<fingerprint> -->` that finds it again, and the ClickUp card's link.
"""
from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
from pathlib import Path
from typing import Any, Dict, List, Optional

from trackers.clickup_api import OFFLINE_ENV
from trackers.core import ConfigError, redact

GH_CMD_ENV = "QA_KIT_TRACKER_GH_CMD"
TEST_ENV = "QA_KIT_TRACKER_TEST"
FIXING_LABEL = "qa:fixing"
TRIAGED_LABEL = "qa:triaged"
LABEL_DESCRIPTION = "Bug found by a QA run"
MARKER = "<!-- qa-kit:ref={ref} -->"
MARKER_RE = re.compile(r"<!-- qa-kit:ref=([0-9a-f]{12}) -->")
FIRST_SEEN_RE = re.compile(r"^- First seen in run: (\S+)\s*$", re.M)
LAST_SEEN_RE = re.compile(r"^- Last seen in run: (\S+)\s*$", re.M)
LIST_LIMIT = "1000"
ISSUE_FIELDS = "number,title,body,state,labels,url,closedByPullRequestsReferences"
TIMEOUT = 120
NOT_RECORDED = "Not recorded."
# keys of an exported bug row that may hold the page, the failing requests and the console lines
PAGE_KEYS = ("url", "pageUrl", "page", "surface", "route")
REQUEST_KEYS = ("requests", "failingRequests", "network")
CONSOLE_KEYS = ("console", "consoleErrors", "consoleLines")


class GhError(Exception):
    """A gh call failed. The message is one line and never holds a token."""


class BugsError(Exception):
    """One side of the bugs did not complete; the other side was done. One line for the person."""


def settings(cfg: dict) -> Dict[str, str]:
    """`{"repo", "label"}` from `github` (core.load_config checked the shapes)."""
    gh = cfg.get("github") if isinstance(cfg.get("github"), dict) else {}
    repo = gh.get("repo")
    if not isinstance(repo, str) or not repo:
        raise ConfigError("bugsTo both needs github.repo (owner/name)")
    return {"repo": repo, "label": str(gh.get("label") or "qa-bug")}


def _one_line(text: str) -> str:
    line = next((ln.strip() for ln in (text or "").splitlines() if ln.strip()), "")
    return redact(line, {})[:200] or "no message"


class Gh:
    """The gh CLI for one repository. Each method names its call in an error: `gh <op>: <why>`."""

    def __init__(self, repo: str, cmd: Optional[List[str]] = None, offline: bool = False):
        self.repo = repo
        self.cmd = cmd or ["gh"]
        self.offline = offline

    def _run(self, op: str, args: List[str], body: Optional[str] = None) -> str:
        if self.offline:
            raise GhError(f"gh {op}: not run while {OFFLINE_ENV} is set")
        try:
            p = subprocess.run(self.cmd + args, input=body, capture_output=True, text=True, timeout=TIMEOUT)
        except FileNotFoundError:
            raise GhError(f"gh {op}: gh is not installed (install the GitHub CLI, then run gh auth login)") from None
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise GhError(f"gh {op}: {type(exc).__name__}") from None
        if p.returncode != 0:
            raise GhError(f"gh {op}: {_one_line(p.stderr or p.stdout)}")
        return p.stdout

    def _json(self, op: str, args: List[str]) -> Any:
        out = self._run(op, args)
        try:
            return json.loads(out or "null")
        except ValueError:
            raise GhError(f"gh {op}: the answer is not JSON") from None

    def issues(self, label: str) -> List[dict]:
        """Every issue with the label, open and closed. Listed by label and matched on the marker
        here, not searched: the search index lags, so a quick rerun would file a second issue."""
        got = self._json("list", ["issue", "list", "--repo", self.repo, "--label", label, "--state", "all",
                                  "--limit", LIST_LIMIT, "--json", ISSUE_FIELDS])
        return [i for i in got if isinstance(i, dict)] if isinstance(got, list) else []

    def ensure_label(self, label: str) -> None:
        got = self._json("label", ["label", "list", "--repo", self.repo, "--search", label, "--json", "name"])
        names = {str(x.get("name")) for x in got if isinstance(x, dict)} if isinstance(got, list) else set()
        if label not in names:
            self._run("label", ["label", "create", label, "--repo", self.repo, "--description", LABEL_DESCRIPTION])

    def create(self, title: str, body: str, label: str) -> dict:
        out = self._run("create", ["issue", "create", "--repo", self.repo, "--title", title, "--label", label,
                                   "--body-file", "-"], body)
        url = next((ln.strip() for ln in reversed(out.splitlines()) if ln.strip()), "")
        m = re.search(r"/issues/(\d+)$", url)
        if not m:
            raise GhError("gh create: no issue link in the answer")
        return {"number": int(m.group(1)), "url": url}

    def edit(self, number: int, title: str, body: str) -> None:
        self._run("edit", ["issue", "edit", str(number), "--repo", self.repo, "--title", title, "--body-file", "-"], body)

    def comment(self, number: int, text: str) -> None:
        self._run("comment", ["issue", "comment", str(number), "--repo", self.repo, "--body-file", "-"], text)

    def comments(self, number: int) -> List[str]:
        got = self._json("view", ["issue", "view", str(number), "--repo", self.repo, "--json", "comments"])
        rows = got.get("comments") if isinstance(got, dict) else None
        return [str(c.get("body") or "").strip() for c in rows or [] if isinstance(c, dict)]

    def reopen(self, number: int) -> None:
        self._run("reopen", ["issue", "reopen", str(number), "--repo", self.repo])

    def pr_open(self, pr: dict) -> bool:
        """A pull request named in the issue's closing references is still open."""
        ref = str(pr.get("url") or pr.get("number") or "")
        if not ref:
            return False
        got = self._json("pr", ["pr", "view", ref, "--repo", self.repo, "--json", "state"])
        return isinstance(got, dict) and got.get("state") == "OPEN"


def gh_for(ctx) -> Any:
    """`ctx.args.gh` when a test set it, else a Gh for the configured repository."""
    fake = getattr(ctx, "gh", None) or getattr(getattr(ctx, "args", None), "gh", None)
    if fake is not None:
        return fake
    repo = settings(ctx.cfg)["repo"]
    test_cmd = os.environ.get(GH_CMD_ENV) if os.environ.get(TEST_ENV) == "1" else None
    if test_cmd:
        return Gh(repo, shlex.split(test_cmd))
    return Gh(repo, offline=os.environ.get(OFFLINE_ENV) == "1")


# ---------------------------------------------------------------- issues


def marker_of(issue: dict) -> Optional[str]:
    m = MARKER_RE.search(str(issue.get("body") or ""))
    return m.group(1) if m else None


def labels_of(issue: dict) -> set:
    return {str(x.get("name")) for x in issue.get("labels") or [] if isinstance(x, dict)}


def closed(issue: dict) -> bool:
    return str(issue.get("state") or "").upper() == "CLOSED"


def by_ref(issues: List[dict]) -> Dict[str, List[dict]]:
    out: Dict[str, List[dict]] = {}
    for i in issues:
        key = marker_of(i)
        if key:
            out.setdefault(key, []).append(i)
    return out


def _lines(row: dict, keys) -> List[str]:
    for k in keys:
        v = row.get(k)
        if isinstance(v, str) and v.strip():
            return [v.strip()]
        if isinstance(v, list):
            got = [str(x).strip() for x in v if isinstance(x, (str, int, float)) and str(x).strip()]
            if got:
                return got
    return []


def _code(text: str) -> str:
    return "`" + text.replace("`", "'") + "`"


def _bullets(items: List[str]) -> str:
    return "\n".join(f"- {_code(x)}" for x in items) if items else NOT_RECORDED


def evidence_paths(project: Path, run_dir: Path, row: dict) -> List[str]:
    """The row's evidence paths under the run, relative to the project; anything that is not a
    plain path inside the run is left out."""
    try:
        base = Path(run_dir).resolve().relative_to(Path(project).resolve())
    except ValueError:
        base = Path(run_dir)
    out = []
    for p in row.get("evidence") or []:
        if not isinstance(p, str) or not p.strip():
            continue
        rel = Path(p.strip())
        if rel.is_absolute() or ".." in rel.parts:
            continue
        out.append((base / rel).as_posix())
    return out


def issue_body(cfg: dict, ref: str, row: dict, *, run_id: str, first_seen: str, case_id: str,
               card: Optional[str], evidence: List[str]) -> str:
    """The issue text. Every value from the run is redacted (secrets masked); nothing is uploaded."""
    def r(v: Any) -> str:
        return redact(str(v or "").strip(), cfg)

    steps = [r(s) for s in row.get("steps") or [] if str(s).strip()]
    criterion = r(row.get("criterionId") or row.get("criterion_id")) or NOT_RECORDED
    persona = r(row.get("persona"))
    page = _lines(row, PAGE_KEYS)
    parts = [
        MARKER.format(ref=ref),
        f"QA ref: {_code(ref)} · ClickUp card: {card or 'not filed yet'}",
        "## What happened\n" + (r(row.get("actual")) or NOT_RECORDED),
        "## What should happen\n" + (r(row.get("expected")) or NOT_RECORDED),
        "## Steps to reproduce\n" + ("\n".join(f"{i}. {s}" for i, s in enumerate(steps, 1)) or NOT_RECORDED),
        "## Details\n" + "\n".join([
            f"- Severity: {r(row.get('severity')) or NOT_RECORDED}",
            f"- Suspected layer: {r(row.get('layer') or row.get('suspected_layer')) or NOT_RECORDED}",
            f"- Criterion: {criterion}" + (f" (persona {persona})" if persona else ""),
            f"- Case: {r(case_id) or NOT_RECORDED}",
            f"- First seen in run: {r(first_seen)}",
            f"- Last seen in run: {r(run_id)}",
            f"- Page: {r(page[0]) if page else NOT_RECORDED}",
        ]),
        "## Failing requests\n" + _bullets([r(x) for x in _lines(row, REQUEST_KEYS)]),
        "## Console\n" + _bullets([r(x) for x in _lines(row, CONSOLE_KEYS)]),
        "## Evidence\nFiles in the run directory, not uploaded:\n" + _bullets(evidence),
    ]
    return "\n\n".join(parts) + "\n"


def first_seen(issue: Optional[dict], run_id: str) -> str:
    m = FIRST_SEEN_RE.search(str((issue or {}).get("body") or ""))
    return m.group(1) if m else run_id


def last_seen(issue: Optional[dict]) -> Optional[str]:
    m = LAST_SEEN_RE.search(str((issue or {}).get("body") or ""))
    return m.group(1) if m else None
