"""`bugsTo: both` (ADR-0037): each bug is a ClickUp card for the business view and a GitHub issue
for developers, joined by one reference, the bug's fingerprint.

The card keeps the fingerprint in its Ref field and never mentions GitHub; the issue carries it in a
hidden marker. `push-bug` files both sides, ClickUp first so the issue can link the card; a side that
fails is reported in one line and exits 1 after the other side is done, and a rerun completes it.
`sync-bugs` moves cards from the issues' state, one way (GitHub to ClickUp). `update-retest` closes
a card whose retest passed and reopens the issue of one whose retest failed. A card a person moved
is left alone (the Ref letter rule of ADR-0034 C) and a closed card never moves back.
"""
from __future__ import annotations

from typing import Any, Dict, List, Optional

from trackers import clickup, github
from trackers.clickup import (_bug_rows, _is_closed, _keep_cache, _Mirror, _status_of, _Sync, bug_fingerprint,
                              bug_key, bug_ref, card_url, parse_bug_ref)
from trackers.clickup_api import ApiError
from trackers.core import ConfigError, case_results, redact, same_status, status_name
from trackers.ctx import run_dir_for

RETEST_PASSED_TEXT = "Retest passed in run {run}. The QA card is closed."
RETEST_FAILED_TEXT = "Retest failed in run {run}. The QA card is {where}."
SEEN_AGAIN_TEXT = "Seen again in run {run}."


def _count(n: int, one: str, many: str) -> str:
    return f"{n} {one if n == 1 else many}"


# ---------------------------------------------------------------- push-bug


def _rows(ctx) -> List[dict]:
    """The run's exported bugs, one per fingerprint, as push-bug files them: `{ref, row, case}`."""
    run_dir = run_dir_for(ctx.project, getattr(ctx.args, "run", None))
    results = case_results(run_dir)
    out, seen = [], set()
    for row in _bug_rows(run_dir):
        if row.get("duplicateOf") or not str(row.get("title") or "").strip():
            continue
        ref = bug_fingerprint(results, row)
        if ref in seen:
            continue
        seen.add(ref)
        criterion = str(row.get("criterionId") or row.get("criterion_id") or "")
        out.append({"ref": ref, "row": row, "case": clickup._case_of(results, criterion)})
    return out


def push_bug(ctx) -> None:
    """File each bug of the run as a card and an issue. Raises `BugsError` (or the ClickUp error)
    after both sides ran when either left a bug unfiled."""
    cards: Dict[str, dict] = {}
    clickup_error: Optional[Exception] = None
    try:
        with _keep_cache(ctx):
            clickup._push_bug(ctx, cards)
    except (ApiError, ConfigError) as exc:
        clickup_error = exc  # the GitHub side still runs; this is raised after it
    rows = _rows(ctx)
    try:
        missing = _push_issues(ctx, rows, cards)
    except github.GhError as exc:
        if clickup_error is not None:
            raise clickup_error
        raise github.BugsError(f"github: {exc}") from None
    if clickup_error is not None:
        raise clickup_error
    problems = []
    no_card = [r for r in rows if r["ref"] not in cards]
    if no_card:
        problems.append(f"clickup: {_count(len(no_card), 'bug has', 'bugs have')} no card yet; run push-bug again")
    if missing:
        problems.append(f"github: {_count(missing, 'bug has', 'bugs have')} no issue yet; run push-bug again")
    if problems:
        raise github.BugsError("; ".join(problems))


def _push_issues(ctx, rows: List[dict], cards: Dict[str, dict]) -> int:
    """Create or update one issue per bug; returns how many bugs are left without one."""
    if not rows:
        return 0
    gh = github.gh_for(ctx)
    label = github.settings(ctx.cfg)["label"]
    found = github.by_ref(gh.issues(label))
    run_dir = run_dir_for(ctx.project, getattr(ctx.args, "run", None))
    run_id = run_dir.name
    log = ctx.log
    labelled: List[bool] = []
    missing = 0
    for item in rows:
        ref, row = item["ref"], item["row"]
        title = redact(str(row.get("title") or "").strip(), ctx.cfg)
        have = found.get(ref) or []
        if len(have) > 1:
            log.skip("duplicate-issue", f"{ref}: " + ", ".join(f"#{i.get('number')}" for i in have))
            missing += 1
            continue
        issue = have[0] if have else None
        body = github.issue_body(ctx.cfg, ref, row, run_id=run_id, first_seen=github.first_seen(issue, run_id),
                                 case_id=item["case"], card=card_url(cards.get(ref)),
                                 evidence=github.evidence_paths(ctx.project, run_dir, row))
        try:
            if issue is None:
                def create(title=title, body=body):
                    if not labelled:
                        gh.ensure_label(label)
                        labelled.append(True)
                    return gh.create(title, body, label)
                log.act("issue-create", f"{ref}: {title}", create)
                continue
            n = issue.get("number")
            if github.closed(issue) and github.last_seen(issue) != run_id:
                log.act("issue-reopen", f"{ref}: #{n} seen again",
                        lambda n=n, t=SEEN_AGAIN_TEXT.format(run=run_id): (gh.reopen(n), gh.comment(n, t)))
            if issue.get("title") != title or str(issue.get("body") or "") != body:
                log.act("issue-update", f"{ref}: #{n}", lambda n=n, title=title, body=body: gh.edit(n, title, body))
        except github.GhError as exc:
            log.skip("github", f"{ref}: {exc}")
            missing += 1
    return missing


# ---------------------------------------------------------------- card moves


class _Bugs(_Sync):
    """The Bugs list without a run: the list, its fields and the card moves."""

    list_id = _Mirror.list_id
    field_id = _Mirror.field_id
    live_field = staticmethod(_Mirror.live_field)
    tasks_in = _Mirror.tasks_in

    def __init__(self, ctx):
        super().__init__(ctx)
        self.field_defs: Dict[str, List[dict]] = {}
        self.missing_fields: set = set()
        self.missing_options: set = set()
        self._person: set = set()


def person_changed(m, t: dict) -> None:
    """A card a person moved: left alone, reported once, not a failure (ADR-0034 C)."""
    if str(t.get("id")) in getattr(m, "_person", set()):
        return
    if not hasattr(m, "_person"):
        m._person = set()
    m._person.add(str(t.get("id")))
    m.log.out.write(f"SKIP\tchanged-by-person\t{t.get('name') or t.get('id')}\n")
    m.log.counts["changed-by-person"] = m.log.counts.get("changed-by-person", 0) + 1


def move_card(m, t: dict, ref_fid: str, role: str, at: Optional[str] = None) -> Optional[bool]:
    """Move a bug card to the status of `role`, writing the Ref's move-in-progress letters first
    and the settled letter after, as a scenario ticket's move does. `at` is where the card stands
    when the caller knows it (update-retest: it is in retest). True when the card is (now) there,
    False when it was left (a person moved it, or it is closed), None when a write failed."""
    now = m.live_field(t, ref_fid)
    p = parse_bug_ref(now)
    if p is None:
        return False
    want = status_name(m.cfg, "bug", role)
    live = _status_of(t)
    if at is None:
        if _is_closed(t, m.bug_closed):
            return False  # never back past closed
        at = next((r for r in (p["role"], p["pending"])
                   if r and same_status(live, status_name(m.cfg, "bug", r))), None)
        if at is None and same_status(live, want):
            at = role
        if at is None:
            person_changed(m, t)
            return False
    if at == role and p["role"] == role and p["pending"] is None:
        return True
    final = bug_ref(p["key"], role)
    mark = bug_ref(p["key"], at, pending=role)
    tid = t["id"]

    def go():
        if at != role:
            if now != mark:
                m.tr.request("POST", f"/v2/task/{tid}/field/{ref_fid}", {"value": mark})
            m.tr.request("PUT", f"/v2/task/{tid}", {"status": want})
        m.tr.request("POST", f"/v2/task/{tid}/field/{ref_fid}", {"value": final})
        return True
    done = bool(m.write("status", f"{t.get('name') or tid}: {want}", go)) or not m.log.apply
    return True if done else None


def issue_role(gh, issue: dict) -> str:
    """The bug role an issue's state gives: closed is retest; fixing by label or an open linked
    pull request; triaged by label; otherwise open."""
    if github.closed(issue):
        return "retest"
    labels = github.labels_of(issue)
    if github.FIXING_LABEL in labels:
        return "fixing"
    if any(gh.pr_open(pr) for pr in issue.get("closedByPullRequestsReferences") or [] if isinstance(pr, dict)):
        return "fixing"
    if github.TRIAGED_LABEL in labels:
        return "triaged"
    return "open"


# ---------------------------------------------------------------- sync-bugs


def sync_bugs(ctx) -> None:
    """`tracker.sh sync-bugs`: each card linked to an issue takes the status the issue gives.
    Reads GitHub, never writes it."""
    if ctx.cfg.get("bugsTo") != "both":
        ctx.log.act("info", "bugsTo is not both: there are no GitHub issues to follow")
        return
    gh = github.gh_for(ctx)
    found = github.by_ref(gh.issues(github.settings(ctx.cfg)["label"]))
    m = _Bugs(ctx)
    name = (m.cfg.get("lists") or {}).get("bugs") or clickup.BUGS_LIST
    bid = m.list_id(name)
    ref_fid = m.field_id(name, "Ref") if bid else None
    if ref_fid is None:
        return
    failed = 0
    for t in m.tasks_in(bid):
        p = parse_bug_ref(m.live_field(t, ref_fid))
        have = found.get(p["key"]) if p else None
        if not have:
            continue
        if len(have) > 1:
            m.log.skip("duplicate-issue", f"{t.get('name')}: " + ", ".join(f"#{i.get('number')}" for i in have))
            continue
        if _is_closed(t, m.bug_closed):
            continue
        try:
            role = issue_role(gh, have[0])
        except github.GhError as exc:
            m.log.skip("github", f"{t.get('name')}: {exc}")
            failed += 1
            continue
        if move_card(m, t, ref_fid, role) is None:
            failed += 1
    if failed:
        raise github.BugsError(f"{_count(failed, 'bug was', 'bugs were')} not synced; run sync-bugs again")


# ---------------------------------------------------------------- update-retest


def update_retest(ctx) -> None:
    """update-retest as for `same`, then per outcome: passed closes the card and comments the
    issue; still failing reopens the issue with a comment and moves the card back to open (fixing
    when the issue has the fixing label). GitHub goes first, so a failed GitHub call leaves the card
    in retest and a rerun redoes it."""
    state: Dict[str, Any] = {"github": 0, "clickup": 0, "issues": None}
    gh_holder: List[Any] = []

    def issues() -> Dict[str, List[dict]]:
        if state["issues"] is None:
            gh_holder.append(github.gh_for(ctx))
            state["issues"] = github.by_ref(gh_holder[0].issues(github.settings(ctx.cfg)["label"]))
        return state["issues"]

    def outcome_of(m, t: dict, outcome: str) -> None:
        name = (m.cfg.get("lists") or {}).get("bugs") or clickup.BUGS_LIST
        ref_fid = m.field_id(name, "Ref")
        if ref_fid is None or parse_bug_ref(m.live_field(t, ref_fid)) is None:
            return
        run_id = m.run_dir.name
        try:
            have = issues().get(bug_key(m.live_field(t, ref_fid))) or []
            issue = have[0] if len(have) == 1 else None
            gh = gh_holder[0]
            if outcome == clickup.RETEST_PASSED:
                role, text = "closed", RETEST_PASSED_TEXT.format(run=run_id)
            else:
                role = "fixing" if issue is not None and github.FIXING_LABEL in github.labels_of(issue) else "open"
                text = RETEST_FAILED_TEXT.format(run=run_id, where="open again" if role == "open" else "back in fixing")
            if issue is not None:
                n = issue.get("number")
                if role != "closed" and github.closed(issue):
                    ctx.log.act("issue-reopen", f"{t.get('name')}: #{n}", lambda n=n: gh.reopen(n))
                if text not in gh.comments(n):
                    ctx.log.act("issue-comment", f"{t.get('name')}: #{n}", lambda n=n, text=text: gh.comment(n, text))
        except github.GhError as exc:
            ctx.log.skip("github", f"{t.get('name')}: {exc}")
            state["github"] += 1
            return
        if move_card(m, t, ref_fid, role, at="retest") is None:
            state["clickup"] += 1

    with _keep_cache(ctx):
        clickup._update_retest(ctx, outcome_of)
    problems = [f"{side}: {_count(state[side], 'bug was', 'bugs were')} not updated"
                for side in ("clickup", "github") if state[side]]
    if problems:
        raise github.BugsError("; ".join(problems) + "; run update-retest again")
