---
description: Pick where test cases, runs and bugs live (local files, GitHub or ClickUp) and write the project's QA tracker rules and config.
argument-hint: "[--reconfigure | --global | --spec <target> | --clicks [--spec <target>]]"
disable-model-invocation: false
---

Set up the QA tracker for this project. You ask a few questions, then write two files: rules a
person can read (`docs/agents/qa-tracker.md`) and config the scripts read
(`docs/agents/qa-tracker.json`). Full input: `$ARGUMENTS`. With `--reconfigure`, show the current
answers first and change only what the user changes; when the bugs answer changes to `both`, ask for
the repository as Question 2 does, and when it changes away from `both`, keep the `github` key as it
is (the scripts stop using it). With `--clicks`, do only "The clicks, in a
browser" below (for the project folder, or with `--spec <target>` for that spec), then stop: it
finishes or resumes the clicks an earlier setup left.

This is a conversation, not a script. Explore, say what you found, ask one question at a time, then
write. Never write a file before the user has seen what goes into it.

## The token

The ClickUp token is only ever referenced as the environment variable that holds it (default
`CLICKUP_API_TOKEN`) inside a command. Never read it into the conversation, print, echo, paste, log or store it,
and never ask the person for it. Step 3 (first setup) is the one place where you call the ClickUp API
yourself: to list workspaces, spaces and folders, and to create the QA folder after a yes. For
everything else (checking a pasted folder or list URL, creating the spec's subfolder, lists and
tickets) only the tracker script talks to ClickUp.

## Machine and spec levels

With `--global`, do only this: ask for the ClickUp workspace and the name of the environment variable
that holds the token (default `CLICKUP_API_TOKEN`), and write them to `~/.config/qa-kit/tracker.json`
after showing the user the content. Never ask for the token, never write it anywhere. Then stop.

With `--spec <target>`, do only this. First read `docs/agents/qa-tracker.json`. If it is missing or
its `backend` is not `clickup`, stop and tell the person to run `/qa-tracker` first.

Ask one question: create a subfolder for the spec in the QA folder, or use a ClickUp folder or list
URL the person pastes.
- Subfolder: save `specs.<target>.enabled: true` in `docs/agents/qa-tracker.json`.
- Pasted URL: parse the id out of the URL and show it to the person. Save it under `specs.<target>`
  with `enabled: true`: `folder` for a folder URL, `list` for a list URL.

Then run the build dry, without `--apply`, and show the output:
```
bash "${CLAUDE_PLUGIN_ROOT}/scripts/tracker.sh" spec-init --spec <target>
```
The dry run changes nothing. It reads that folder or list through the tracker's own transport and
fails with a one-line error when the id is wrong: then remove the saved id and ask again. Do not check
the id any other way. When it prints `MANUAL` lines (statuses or fields the QA folder still lacks),
offer "The clicks, in a browser" below for this spec, then run the dry build again. Run it again with
`--apply` only after the person says yes. Under
`autonomousSetup` ask nothing: an enabled spec is built, a spec that is not enabled is left alone.
Then stop.

## 1. Explore

Read what exists. Do not assume.

- `git remote -v`: is there a remote, and is it GitHub?
- `docs/agents/issue-tracker.md`: where the project already tracks issues.
- `docs/agents/qa-tracker.md` and `docs/agents/qa-tracker.json`: a previous setup.
- Any catalog: the `catalog` path in an existing config, else `.qa/catalog/`, else `docs/qa/catalog/`.
- `CLAUDE.md` and `AGENTS.md` at the repo root, and whether either has an `## Agent skills` section.

## 2. Say what you found

Two or three lines: the remote, the issue tracker file if any, whether a catalog or an earlier
setup exists. Then start the questions.

## 3. Ask, one at a time

Lead each question with the recommended answer so the user can accept it in a word. Wait for the
answer before the next question.

**Question 1. "Where do test cases, runs and bugs live?"**
- Local files: recommended when there is no remote. Cases stay in the catalog; runs and bugs are
  written as Markdown files under `.qa/tracker/`.
- GitHub: recommended when the remote is GitHub. Not yet available in this version: the rules are
  written and the config is saved, but the scripts exit 2 until the adapter ships. Say so plainly.
- ClickUp: ask these follow-ups one at a time. You may list workspaces, spaces and folders through
  the ClickUp API, under the token rule above: name the token only as its environment variable inside
  the command.
  1. The workspace.
  2. The space in that workspace.
  3. The folder in that space. If there is no folder for QA yet, offer to create one and say the
     name you would use. Create it with `POST /v2/space/{space_id}/folder` and the body
     `{"name": "<folder name>"}` only after the user says yes. If they say no, tell them how to make
     it by hand: open the space in ClickUp, choose "+ New Folder", name it, then tell you the name so you can look up its id.
  4. **"Keep the guides as tasks, or move them into one "QA Guide" doc?"** Recommended: doc. With
     doc, each guide file is a page of one "QA Guide" doc in the space; sign-off criteria stay as
     tasks.

  Record `ids.workspace`, `ids.space` and `ids.folder` in `docs/agents/qa-tracker.json`, and the
  guide answer as `guideAs`: `doc` or `tasks`.
- Other: ask the user to describe the workflow in one paragraph. Record it as prose.

**Question 2. "Where do bugs go?"**
- The same tracker: recommended, except in the case below.
- Both: GitHub issues for developers, ClickUp cards for the business view (recommended when the
  remote is GitHub and the tracker is ClickUp). Offer it only when the answer to Question 1 is
  ClickUp. Then ask for the GitHub repository, offering the `owner/name` parsed from the GitHub
  remote that `git remote -v` showed. Check that `gh` is installed and signed in with
  `gh auth status` (it prints no token) and, if not, tell the person to run `gh auth login`
  themselves. Never ask for a GitHub token, read one or store one.
- The issue tracker the project already uses. If `docs/agents/issue-tracker.md` exists, read it and
  offer that tracker by name.

Record the answer as `bugsTo` in `docs/agents/qa-tracker.json`: `same` for the same tracker,
`issue-tracker` for the project's issue tracker, `bugsTo: both` for both. With both, also write
`github.repo` (`owner/name`) and leave `github.label` at `qa-bug` unless the person names another.
With `issue-tracker`, `push-bug` and `update-retest` do nothing and say so. With both, `push-bug`
files each bug as a ClickUp card and a GitHub issue that share one reference, `sync-bugs` moves the
cards from the issues' state, and `export-record --spec <target>` writes the spec's record into the
repository.

**Question 3. "Keep the default statuses?"**
Recommended: yes.
- Case statuses: `to test`, `testing`, `failed`, `blocked`, `passed`, `skipped`.
- Bug statuses: `open`, `triaged`, `fixing`, `retest`, `closed`.

If the user says no, collect the project's own name for each status so nothing is created twice.
The tool reads the names by position, so keep this order and give exactly one name per status: six
for cases (to test, testing, failed, blocked, passed, skipped) and five for bugs (open, triaged,
fixing, retest, closed).

## 4. Draft and confirm

Show the user the draft of each file below. Let them edit it. Write only after they agree.

## 5. Write

1. `docs/agents/qa-tracker.md`: copy `${CLAUDE_PLUGIN_ROOT}/templates/trackers/<backend>.md` for the chosen
   backend, then add this project's answers (workspace and folder names, where bugs go, any custom
   statuses). For "Other", write only this file, with the user's prose in place of the seed.
   For ClickUp, also append `${CLAUDE_PLUGIN_ROOT}/templates/trackers/writing-rules.md` to
   `docs/agents/qa-tracker.md`, only if they are not already there (its `# Writing for ClickUp`
   heading), so the writing rules sit beside the answers once.
2. `docs/agents/qa-tracker.json`: start from `${CLAUDE_PLUGIN_ROOT}/templates/qa-tracker-config.json` and set
   `backend` (`local`, `clickup`, `github` or `other`), `catalog` if it is not the default, the
   statuses if the user changed them, `ids` and `guideAs` for ClickUp, and `bugsTo` with `github`
   when bugs go to both. Keep every other key. For "Other",
   write `backend: "other"` and nothing else beyond the template defaults. `validate` and
   `results` still work (they need no tracker); every other verb exits 2.
   Never put the ClickUp token, or any other secret, in this file.
3. The pointer in `CLAUDE.md` if it exists, else `AGENTS.md` if it exists, else ask which to create.
   Never create one when the other exists. Add or update this under `## Agent skills`:

   ```
   ### QA tracker

   Test cases, runs and bugs are tracked in <Backend>. See docs/agents/qa-tracker.md.
   ```

## 6. ClickUp only: build the structure

After the files are written, run the setup dry:

```
bash ${CLAUDE_PLUGIN_ROOT}/scripts/tracker.sh init
```

Show the user the output: what it would create, and the numbered list of clicks for the parts the
ClickUp API cannot create (custom fields, list-specific statuses). Run
`bash ${CLAUDE_PLUGIN_ROOT}/scripts/tracker.sh init --apply` only after the user says yes. When it printed
`MANUAL` lines, offer "The clicks, in a browser" below. If the person says no, tell them to do the
listed clicks by hand and run `init --apply` again, which reads the ids back into the config.

## The clicks, in a browser

This does the `MANUAL` steps for the person in a browser they can see, one at a time, and checks
each one through the ClickUp API.
It uses the browser driver the engine resolved for this project. Load
`/qa-e2e-pilot:driving-browser-qa` for its base directory; the driver command is
`<that directory>/../../scripts/browser.sh`. Run `bash <that command> driver` once:
- `both` or `agent-browser`: run every browser call below as
  `bash <that command> <capability> '<json>' --lane clicks`. The `clicks` session is separate from
  any QA run's session. Give the calls a long timeout. Never call `agent-browser` directly.
- `playwright`: use the Playwright browser tools (`mcp__plugin_playwright_playwright__browser_*`).

It needs a visible browser on the person's own screen, because the person signs in there
themselves. Say so when you offer it.

Under `autonomousSetup`, do not offer it: nobody is there to sign in. Print the click list instead.

Rules for the whole step:
- Never read, type, paste or store the person's ClickUp password, two-factor code or any sign-in
  detail. Never fill a field on a sign-in, two-factor or single sign-on page, and take no snapshot or
  screenshot while one is open. Never save the browser's session, cookies or storage
  (no `save-state`, no `--state`).
- Never delete, rename, archive, move or edit anything that exists in ClickUp. Only add the fields
  and statuses the plan names, with exactly its names, types and options. If a dialog would remove
  or rename a status or a field, cancel it and stop.
- Open only the folder and the lists the plan names, by their `url`. Never open the settings of any
  other list, folder or space.
- Find every control from a fresh `browser_snapshot`, by its role and label, never by coordinates.
  Take a new snapshot after every action.

1. **Read the plan.** It is a read and changes nothing:
   ```
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/tracker.sh" init --manual-json
   ```
   For a spec: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/tracker.sh" spec-init --spec <target> --manual-json`.
   It prints one JSON object. `items` holds the steps in the order of the `MANUAL` lines. Each has
   `n`, `key`, `text` (the `MANUAL` line), `scope` (`list` or `folder`), `list` (`name`, `id`,
   `url`; empty for the folder), `kind` (`field` or `status`), `action`, `name`, and for a field
   `fieldType`, `options` and `relatedList`. `folder.url` opens the folder. `present` holds each
   field ClickUp already has, with `ok: false` when its type or an option is wrong. No items and
   every `present` entry `ok`: go to step 6.
2. **Offer.** Say: "I can do these <N> clicks for you in a browser you can see. You sign in to
   ClickUp yourself; I never see or type your password." If the person says no, print the `MANUAL`
   lines and stop.
3. **Open a window the person can see, and check it.** On agent-browser first run
   `bash <that command> open-session --headed --lane clicks`. Then open `https://app.clickup.com`
   (`browser_navigate`). Run `browser_evaluate` with
   `() => navigator.userAgent`: `HeadlessChrome` in the answer means a headless browser. Then ask
   "Do you see a browser window with ClickUp open?" Headless, a no, or a command that fails to open the
   window means the browser is not on the person's screen: this session runs over SSH, in a container
   or in the cloud; the project attaches to a browser on another machine; or, on Playwright, the
   browser server was started with `--headless`. Then stop: close the session, say which, relay the
   command's message, print the `MANUAL` lines, and say what fixes it (run this command on the person's own machine; on
   Playwright also without `--headless`).
4. **Sign in.** Ask the person to sign in in that window, two-factor step included, and to tell you
   when they are done. Wait for them. Then take one snapshot: the workspace sidebar must show. A
   sign-in page means they are not done: ask again.
5. **One item at a time, in order.**
   1. Read the plan again. When the item's `key` is no longer in `items`, it is done: go to the next.
   2. When `action` is not `add`, or a list item has no `list.id`, stop: a person decides it.
   3. Open `list.url` (scope `list`) or `folder.url` (scope `folder`). A folder item goes on the
      folder, so every list in it gets it.
   4. A field: open the custom field settings of that list or folder, create a field of type
      `fieldType` named `name`, add each of `options` in order (drop down, labels), and for a
      relationship pick the list `relatedList` names, or any task when it is empty. A status: open
      the status settings of that list or folder and add a status named `name`. When ClickUp asks to
      give the list statuses of its own, accept: it copies the current ones. Check that every status
      that was there is still there, then save.
   5. Read the plan again. The item is done when its `key` is gone from `items` and, for a field,
      its entry in `present` has `ok: true`.
   6. When 3, 4 or 5 does not work, stop at once. Do not try other controls to get around it.

   When you stop, say at which step and why, then print every item not done yet as the old click
   list (`MANUAL\t<n>. <text>`), and tell the person to do those by hand. Then go to step 6.
   Close the browser when the items are done and whenever you stop:
   `bash <that command> browser_close '{}' --lane clicks` on agent-browser, `browser_close` on
   Playwright. Never `close-run`: it would close the sessions of a QA run that is still open.
6. **Finish.** Run `init --apply` (or `spec-init --spec <target>` dry, then with `--apply`): it
   reads the new ids back into the config and makes the views that were waiting for a field. When this
   runs from "6. ClickUp only" above, the person's yes to `--apply` covers it; with `--clicks`, ask first. Say
   which items were done and which are left.

## 7. Finish

Say what was written, one line per file. Remind the user that the token, if any, comes from the
environment variable `CLICKUP_API_TOKEN` and is never stored in the repo. With bugs in both, say that
GitHub is reached through `gh` and its own sign-in, and that no GitHub token is stored either.
