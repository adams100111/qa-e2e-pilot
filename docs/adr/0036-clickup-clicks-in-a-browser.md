# ADR-0036 — The ClickUp clicks the API cannot do run in an attended browser

## Status

Accepted (2026-11-29). qa-kit 0.6.0. Extends [ADR-0034](./0034-clickup-spec-layout.md) (the layout and
its one-time folder setup). Engine untouched ([ADR-0022](./0022-qa-kit-process-shell.md)).

## Context

The ClickUp API cannot create custom fields or list statuses. `tracker.sh init` and `spec-init` print
those steps as `MANUAL` lines, and until now a person clicked them by hand and ran `init` again. A
first setup is about sixteen of them, each with an exact name, type and option list, and a typo is
found only when a later push fails.

## Decision

**A. The plan is data.** `init --manual-json` and `spec-init --manual-json` print one JSON object:
`items`, one per `MANUAL` line in the same order with the same text, each with its scope (`list` or
`folder`), list name, id and URL, kind (`field` or `status`), action, name, and for a field its type,
the API types that fit and its options. Both outputs come from the same collected steps, so they
cannot disagree. The text output is unchanged. The flag is a read and refuses `--apply`.

**B. The same read verifies.** The JSON also lists `present`: each field the plan needs that ClickUp
already has, with its id, type and `ok` when the type fits and every option is there. A step is done
when its `key` has left `items` and, for a field, its `present` entry is `ok`. Re-reading the plan
before and after each click makes the step idempotent: a resumed run skips what is there.

**C. An attended browser step in `/qa-tracker`, not a skill.** "The clicks, in a browser" is a section
of the command, offered after `init --apply` and after a `spec-init` that lists clicks, and run on its
own with `/qa-tracker --clicks [--spec <target>]`. qa-kit ships commands, not skills, and the step
needs the command's context (the config, the yes to `--apply`, the closing `init`).

**D. The person signs in; the agent never touches credentials.** The browser must be on the person's
screen. The step checks for a headless browser (`HeadlessChrome` in the user agent) and asks whether
the window shows; headless or remote means it prints the click list and stops. It never reads, types
or stores a password or two-factor code, takes no snapshot while a sign-in page is open, and saves no
session.

**E. Add only, and only where the plan says.** It opens only the folder and lists the plan names, adds
only the fields and statuses listed with their exact names, types and options, and never deletes,
renames, archives, moves or edits anything. A `change-type` item, a list with no id, a control it
cannot find or a click that does not verify stops the step at once; the rest is printed as the old
click list. Controls are found from snapshots by role and label, never by coordinates.

**F. Every harness.** The section renders for Claude, Codex, Pi and opencode. A new render token,
`{{BROWSER_TOOLS}}`, names the Playwright tools by each harness's prefix; `tests/qakit-adapters`
checks that prefix against the engine's `harness-profiles.json`.

## Consequences

- A person's setup is: sign in once, watch, answer one question about the window.
- The browser part has not run against a real ClickUp workspace: ClickUp's settings screens can move,
  which is why the step finds controls from snapshots and stops rather than guesses. The README's
  "Before you rely on it" list has a check for it.
- `init --apply` at the end reads the ids back and creates the views that waited for a field, as before.

## Alternatives considered

- A Playwright script with fixed selectors: breaks on the next ClickUp layout change and needs the
  session stored to run. Rejected.
- Asking for the password to sign in for the person: never. Rejected.
- A separate verify verb: the JSON read already answers "did it take" for every item. Not needed.
