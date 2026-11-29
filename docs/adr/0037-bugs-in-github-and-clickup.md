# ADR-0037 — Bugs live in GitHub and ClickUp, joined by one reference

## Status

Accepted (2026-11-29). qa-kit 0.7.0. Extends [ADR-0034](./0034-clickup-spec-layout.md) (the Ref
field, the status letters and the rule that a ticket a person moved is left alone). Engine untouched
([ADR-0022](./0022-qa-kit-process-shell.md)).

## Context

Until 0.6.0 a bug went to one place: the ClickUp Bugs list (`bugsTo: same`) or the project's issue
tracker (`bugsTo: issue-tracker`, where the tracker did nothing). ClickUp is read by managers, testers
and admins and must stay business-only: no code, paths, GitHub or commits. Developers work from
GitHub issues and from files in the repository. Neither list served both readers, so the team copied
bugs by hand and the two copies drifted.

## Decision

**A. A third value, `bugsTo: both`.** Each bug is a card in the ClickUp Bugs list and a GitHub issue.
It needs the `clickup` backend and `github.repo` (`owner/name`); `github.label` defaults to `qa-bug`.
`core.load_config` refuses anything else. `/qa-tracker` offers it as an answer to "Where do bugs go?"
when the tracker is ClickUp, with the repository parsed from the git remote.

**B. The shared reference is the existing bug fingerprint, not a new `QA-BUG-<n>`.** push-bug already
writes `core.fingerprint(case or criterion, persona, title)` (12 hex) into the card's Ref field, and
`sync-run` and `push-docs` find bugs by it. It is computed from the run, so two machines give the same
value with no shared counter, and existing cards are linked without a migration. A running number
would need state that two machines could hand out twice. The card keeps it in Ref and never
mentions GitHub; the issue carries it in a hidden marker `<!-- qa-kit:ref=<fingerprint> -->` and in a
visible "QA ref" line.

**C. Status letters on bug cards.** Once the tool moves a bug card, its Ref takes a status letter, as
a scenario ticket's does (ADR-0034 B): `<fp>-o|t|f|r|c` for open, triaged, fixing, retest, closed, and
`<fp>-<from><to>` while a move is in progress. A bare `<fp>` means the card is where push-bug filed it.
A card whose live status is neither letter's status was moved by a person and is left alone. Every
lookup by Ref compares the fingerprint part only, so lettered cards are still found.

**D. GitHub only through `gh`.** `gh issue list|create|edit|view|comment|reopen`, `gh label list|create`
and `gh pr view`, all with `--repo`. gh carries its own login: no token is read, printed or stored,
and an error is gh's first line, redacted. Issues are found by listing the label (`--state all`) and
matching the marker locally, not with `gh issue list --search`: the search index lags, and a rerun
seconds later would file a second issue. The command is replaced only when `QA_KIT_TRACKER_TEST=1`
and `QA_KIT_TRACKER_GH_CMD` are both set (the `QA_AUTO_TEST` pattern); under
`QA_KIT_TRACKER_OFFLINE=1` the real gh is never run.

**E. push-bug files both sides and says which one failed.** ClickUp first, so the issue can link the
card; then the issue (created, or updated when its title or text changed; a closed issue the bug is
seen in again in a later run is reopened with one comment). A side that fails is reported in one
line, `clickup: …` or `github: …`, and the command exits 1 after the other side is done. A rerun
completes the missing side. `sync-run` files no bugs (it links the bugs push-bug filed and fails
when one is missing), so it is unchanged.

**F. Status moves one way.** `sync-bugs` (dry until `--apply`) reads the issues and moves each linked
card: closed issue to `retest`; open with `qa:fixing` or an open pull request in its closing
references to `fixing`; `qa:triaged` to `triaged`; otherwise `open`. A closed card never moves, and a
card a person moved is left alone. Nothing in ClickUp writes to GitHub. `update-retest` with `both`:
a passed retest comments on the issue and closes the card; a failed one reopens the issue with a
comment and moves the card to `open`, or `fixing` when the issue has that label. GitHub goes first,
so a failed gh call leaves the card in `retest` and a rerun redoes it; comments are not repeated.

**G. The repository record.** `export-record --spec <target>` (dry until `--apply`) writes
`<record.dir>/<target>/` (default `docs/qa`): `scenarios.md` and `checklist.json` from the spec, the
latest run's `report.md`, and `bugs.md` (Ref, title, GitHub issue, ClickUp status, criterion, first
seen run). It copies no screenshot or raw evidence, writes only files whose bytes changed, and never
commits.

## Consequences

- The issue holds what ClickUp must not: layer, paths, requests, console lines. The card text is the
  same as with `same`.
- With `both`, ClickUp bug status follows GitHub; with `same` the team still owns it and the tool still
  never moves a bug.
- The gh calls have run only against a stub and an in-memory fake. The README's "Before you rely on
  it" list has a check for a real repository.
- A label list over 1000 issues would miss the oldest; a project that large needs a narrower label.

## Alternatives considered

- A sequential `QA-BUG-<n>`: readable, but needs a counter shared across machines. Rejected (B).
- Finding the issue with `gh issue list --search`: duplicates on a quick rerun because of index lag.
  Rejected (D).
- Two-way sync: a ClickUp move would have to write to GitHub, and a manager's click could close a
  developer's issue. Rejected.
- The GitHub REST API with a token: a second secret to keep out of files and logs. gh already holds a
  login. Rejected.
