# QA tracker: ClickUp

Test cases, runs and bugs are mirrored into a ClickUp folder. The catalog in this repository stays
the source of truth for cases.

## Setup

- The token comes from the environment variable `CLICKUP_API_TOKEN`. It is never written to a file.
- The workspace, space and folder ids are in `docs/agents/qa-tracker.json`.
- Some parts of the layout cannot be created through the ClickUp API: custom fields and
  list-specific statuses. `tracker.sh init` prints a numbered click list with exact names.
  `/qa-tracker --clicks` does them in a browser you can see after you sign in yourself, checks each
  one through the API and stops at the first it cannot finish. Or do them by hand. Then run
  `init --apply` again so it reads the ids back into the config.
- When `guideAs` is `doc`, the guides live in the "QA Guide" doc in the folder's space, one page per
  guide file. Sign-off criteria stay as tasks in the guide list.

## Who owns what

- The status of a case belongs to the tester. The tool changes it in two cases only:
  `push-results` moves a case from `to test` to `testing` when `statusCeiling` is `testing`, and
  `push-plan` sets retired or orphaned cases, and guide tasks retired into the doc, to `skipped`.
  With your own status names, the first and second case statuses and the last one play those roles.
- The tool writes only its own fields, "Last check result" and "Last check run", and adds comments.
- Bugs are created in `open` (the first bug status). With `bugsTo` `same` the tool never moves or
  closes a bug: the team owns bug status. With `bugsTo` `both` the developers' GitHub issue owns it:
  `sync-bugs` moves the card from the issue's state and `update-retest` closes a card whose retest
  passed. A card a person moved is still left alone, and a closed card never moves back.
- If a person edits a case description in ClickUp, the tool reports it as drift and skips that case
  until someone copies the edit into the catalog or passes `--overwrite`. Drift detection works on a
  machine that holds the last-pushed cache (`.qa/tracker-map.json`); without it, the catalog wins.
- Nothing is ever deleted. A case the catalog no longer lists is tagged `retired`, gets a comment,
  and is set to `skipped`.

## Commands

Run them as `bash <qa-kit>/scripts/tracker.sh <verb>`. Each verb is a dry run until you add `--apply`.

- `init`: builds the folder from the config: guide list or doc, one list per area, a Runs list, a
  Bugs list. Prints the clicks it cannot do itself. `--manual-json` prints them as one JSON object
  instead, with what the API read found, and changes nothing.
- `push-plan`: sends the catalog to ClickUp. Creates missing cases and updates the ones whose content
  changed.
- `pull-plan`: reads cases added in ClickUp and writes them as drafts to `.qa/tracker/pulled/`,
  never into the catalog. Copy what you want into the catalog by hand. Edits are reported, not
  merged.
- `push-run`: creates the run record with its build, environment and counts.
- `push-results`: writes each case's result into "Last check result" and "Last check run" and adds
  a comment with the evidence summary.
- `push-bug`: files each new bug with its case link, severity, steps, expected and actual. A bug that
  is already open gets a "still happens" comment instead of a second task. With `bugsTo` `both` it
  also files the GitHub issue (see below).
- `update-retest`: for bugs in `retest`, comments whether the linked case passed on this run. It
  never closes the bug, except with `bugsTo` `both`: a retest that passed closes the card and comments
  on the issue; one that failed reopens the issue with a comment and moves the card back to `open`
  (`fixing` when the issue has the `qa:fixing` label).
- `sync-bugs`: with `bugsTo` `both`, moves each bug card to the status its GitHub issue gives: a
  closed issue is `retest`, an open one with the `qa:fixing` label or an open pull request linked to
  it is `fixing`, the `qa:triaged` label is `triaged`, any other open issue is `open`. It reads GitHub
  and never writes to it.
- `export-record --spec <target>`: writes the spec's QA record into the repository, under
  `record.dir` (default `docs/qa/<target>/`): the scenarios, the checklist, the latest run's report
  and a table of the spec's bugs. It copies no screenshots or other evidence and never commits.
- `lint --spec <target>`: checks `tracker-cards.json` against the checklist and the writing rules.
  Needs no token.
- `spec-init --spec <target>`: creates the spec's subfolder and Overview doc, or binds the folder or
  list the person gave.
- `push-scenarios --spec <target>`: writes the scenario tickets and check subtasks into the spec's
  run list.
- `sync-run --spec <target> --run <run-id>`: moves each ticket to the status its result gives and
  attaches evidence. `--retest` reuses the last list.
- `push-docs --spec <target> [--run <run-id>]`: writes the Overview, Scenarios and Results pages.
- `spec-note --spec <target> --file <path> [--blocked]`: comments the coverage note on the run
  summary ticket. `--blocked` also sets it to `blocked`.
- `spec-status --spec <target>`: prints the spec's links and whether ClickUp is behind.
- `status`: shows what each verb would change, including drift.
- `validate`: checks the catalog against the schema. Exit 0 only when it is clean.
- `results`: prints each case's result for a run, as JSON.

## Config keys and flags

Flags, added after the verb:

- `--run <run-id>`: the run under `.qa/runs/` to send. Default: the newest run with a checkpoint.
- `--label <text>`: the run's name in ClickUp. Default: the run date plus the build version.
- `--only <area file> ...`: `push-plan` sends only these catalog areas, and retires nothing.
- `--overwrite <case id> ...`: `push-plan` replaces these cases' descriptions even when someone
  edited them in ClickUp.

Keys in `docs/agents/qa-tracker.json`:

- `statusCeiling`: `none` (the default) never moves a case. `testing` lets `push-results` move a
  case from `to test` to `testing`, and no further.
- `lists.guide`, `lists.runs`, `lists.bugs`: list names, when you want something other than
  "00 – Guide & Sign-off", "Runs" and "Bugs".
- `wording.allow`: phrases the forbidden-word check lets through. "AI" is a forbidden word in
  generated text (run names, results, comments and bugs), so a product named "AI …" must be listed
  here, or every item that names it is skipped.
- `bugsTo`: `same` (the default) files bugs in the Bugs list. `issue-tracker` leaves bugs to the
  project's issue tracker, and `push-bug` and `update-retest` do nothing. `both` files each bug twice:
  a card in the Bugs list for the business view and a GitHub issue for developers.
- `github.repo`: the GitHub repository for the issues, as `owner/name`. Needed with `both`.
- `github.label`: the label every issue gets and is listed by. Default `qa-bug`.
- `record.dir`: where `export-record` writes, relative to the repository. Default `docs/qa`.

## Bugs in GitHub and ClickUp (`bugsTo` `both`)

- GitHub is reached only through the `gh` command, signed in with `gh auth login`. No GitHub token
  is read, printed or stored by the tool.
- The card and the issue share one reference, the bug's Ref (12 letters and digits). The card
  keeps it in its Ref field and never mentions GitHub. The issue carries it in a hidden marker,
  which is how a rerun finds the issue again and updates it instead of filing a second one.
- The issue is the developers' record: title, steps, expected and actual, suspected layer, run,
  criterion, page, failing requests, console lines, the paths of the evidence files under
  `.qa/runs/` (listed, not uploaded) and a link to the card.
- `push-bug` files the card first, then the issue. When one side fails it says which in one line and
  exits 1 after doing the other side; run it again to complete the missing side.
- Status moves one way, GitHub to ClickUp. Changing a card never changes the issue.

## Rules

- Read `writing-rules.md` (appended to `docs/agents/qa-tracker.md` at setup) before
  writing any text for ClickUp. `lint` enforces what a script can.
- Text sent to ClickUp is read by testers and customers. It is checked against the forbidden words in
  the config, and passwords are masked. An item that fails is skipped, not sent in part.
- ClickUp allows about 100 requests a minute. The tool waits between writes.
