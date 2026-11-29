"""`tracker.sh export-record --spec <target>`: the spec's QA record as files in the project (ADR-0037).

Writes `<record.dir>/<target>/` (default `docs/qa/<target>/`): `scenarios.md` and `checklist.json`
copied from `.qa/specs/<target>/`, the report.md of the spec's latest run, and `bugs.md`, one row
per bug of the spec's runs with the reference its GitHub issue and ClickUp card share. It never
copies a screenshot or other evidence and never commits: it prints what it wrote, and a person
commits it. Dry run unless `--apply`; a file that already holds the same bytes is not written.
"""
from __future__ import annotations

import json
import os
import tempfile
from pathlib import Path
from typing import Dict, List, Optional

from trackers import cards, clickup, github
from trackers.clickup import _bug_rows, bug_fingerprint, bug_key
from trackers.core import _cid, _rows, case_results, redact
from trackers.ctx import run_dir_for

SPEC_FILES = ("scenarios.md", "checklist.json")
REPORT = "report.md"
BUGS = "bugs.md"
NONE = "-"


class RecordError(Exception):
    """The record cannot be written; one line for the person."""


def _write(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def _criteria(spec: Path) -> set:
    try:
        data = json.loads((spec / "checklist.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return set()
    return {c for c in (_cid(r) for r in _rows(data, "criteria", "rows", "checklist", "items")) if c}


def spec_runs(project: Path, ids: set) -> List[Path]:
    """The runs that recorded a result for one of the spec's criteria, oldest first."""
    root = Path(project) / ".qa" / "runs"
    found = []
    for d in root.iterdir() if root.is_dir() else []:
        cp = d / "checkpoint.json"
        if not cp.is_file():
            continue
        try:
            rows = _rows(json.loads(cp.read_text(encoding="utf-8")), "criteria")
        except (OSError, ValueError):
            continue
        if not ids or any(_cid(r) in ids for r in rows):
            found.append(((cp.stat().st_mtime, d.name), d))
    return [d for _, d in sorted(found)]


def _cell(text: str) -> str:
    return " ".join(str(text or "").split()).replace("|", "\\|") or NONE


def _bugs(ctx, runs: List[Path], ids: set) -> Dict[str, dict]:
    """Per fingerprint, first seen first: title, criterion and the run it was first seen in."""
    out: Dict[str, dict] = {}
    for run in runs:
        results = case_results(run)
        for row in _bug_rows(run):
            title = str(row.get("title") or "").strip()
            criterion = str(row.get("criterionId") or row.get("criterion_id") or "")
            if row.get("duplicateOf") or not title or (ids and criterion not in ids):
                continue
            ref = bug_fingerprint(results, row)
            out.setdefault(ref, {"title": redact(title, ctx.cfg), "criterion": criterion, "first": run.name})
    return out


def _issues(ctx, refs) -> Dict[str, str]:
    if ctx.cfg.get("bugsTo") != "both" or not refs:
        return {}
    gh = github.gh_for(ctx)
    found = github.by_ref(gh.issues(github.settings(ctx.cfg)["label"]))
    return {ref: ", ".join(f"[#{i.get('number')}]({i.get('url')})" for i in found[ref])
            for ref in refs if ref in found}


def _statuses(ctx, refs) -> Dict[str, str]:
    """The live status of each bug's card: its open card, else the newest one."""
    if ctx.cfg.get("backend") != "clickup" or ctx.cfg.get("bugsTo") == "issue-tracker" or not refs:
        return {}
    from trackers.github_bugs import _Bugs
    m = _Bugs(ctx)
    name = (m.cfg.get("lists") or {}).get("bugs") or clickup.BUGS_LIST
    bid = m.list_id(name)
    fid = m.field_id(name, "Ref") if bid else None
    if fid is None:
        return {}
    out: Dict[str, str] = {}
    for t in m.tasks_in(bid):
        key = bug_key(m.live_field(t, fid))
        if key in refs and (key not in out or not clickup._is_closed(t, m.bug_closed)):
            out[key] = str((t.get("status") or {}).get("status") or "")
    return out


def bugs_md(ctx, target: str, bugs: Dict[str, dict]) -> str:
    lines = [f"# Bugs: {target}", "",
             "Written by `tracker.sh export-record`. The Ref is the reference the GitHub issue and the "
             "ClickUp card share.", ""]
    if not bugs:
        return "\n".join(lines + ["No bugs were recorded for this spec.", ""])
    issues = _issues(ctx, set(bugs))
    statuses = _statuses(ctx, set(bugs))
    lines += ["| Ref | Title | GitHub issue | ClickUp status | Criterion | First seen run |",
              "|---|---|---|---|---|---|"]
    for ref, b in bugs.items():
        lines.append(f"| `{ref}` | {_cell(b['title'])} | {issues.get(ref) or NONE} | {_cell(statuses.get(ref))} | "
                     f"{_cell(b['criterion'])} | {_cell(b['first'])} |")
    return "\n".join(lines + [""])


def record_dir(ctx, target: str) -> Path:
    project = Path(ctx.project).resolve()
    rel = str((ctx.cfg.get("record") or {}).get("dir") or "docs/qa")
    dest = (project / rel / target).resolve()
    if project not in dest.parents:
        raise RecordError("record.dir must be a relative path inside the project")
    return dest


def export_record(ctx) -> None:
    target = getattr(ctx.args, "spec", None)
    if not target:
        raise RecordError("export-record needs --spec <target>")
    project = Path(ctx.project)
    spec = cards.spec_dir(project, target)
    if not spec.is_dir():
        raise RecordError(f"no spec {target} under .qa/specs")
    ids = _criteria(spec)
    runs = spec_runs(project, ids)
    run_arg = getattr(ctx.args, "run", None)
    latest: Optional[Path] = run_dir_for(project, run_arg) if run_arg else (runs[-1] if runs else None)
    files: Dict[str, bytes] = {}
    for name in SPEC_FILES:
        if (spec / name).is_file():
            files[name] = (spec / name).read_bytes()
        else:
            ctx.log.skip("record-missing", f".qa/specs/{target}/{name}: not there")
    if latest is not None and (latest / REPORT).is_file():
        files[REPORT] = (latest / REPORT).read_bytes()
    else:
        ctx.log.skip("record-missing", f"{REPORT}: no run of this spec has one")
    files[BUGS] = bugs_md(ctx, target, _bugs(ctx, runs, ids)).encode("utf-8")
    dest = record_dir(ctx, target)
    for name, data in files.items():
        path = dest / name
        if path.is_file() and path.read_bytes() == data:
            continue
        rel = path.relative_to(Path(ctx.project).resolve()).as_posix()
        ctx.log.act("write", rel, lambda path=path, data=data: _write(path, data))
