---
name: ado-issue-context
description: Pull full Azure DevOps context for a work item (bug/task/PBI) — the work item itself, its comments and revision history, every linked TFVC changeset with base/after diffs, and prior changeset history (with originating work items) for every AOT object those changesets touch. Use when asked to gather ADO context/history for an issue, pull an ADO work item for analysis, or investigate a bug's change history before diagnosing it. Produces raw context only — pair with the d365fo-mcp-tools MCP server and the ado-diagnose-fix skill to actually analyze it.
---

# ADO Issue Context Pull

This skill only gathers evidence. It does not diagnose the issue, propose a
fix, or suggest tests — that is the job of the `ado-diagnose-fix` skill,
working from the folder this produces.

Determine the work item id from the user's request — a bare number
(`45213`), or a work item URL
(`https://dev.azure.com/<org>/<project>/_workitems/edit/45213`). If the user
gave neither, ask before proceeding. If the user described the issue in
free text with no id, ask them for the work item id/link rather than
guessing — do not search ADO by keyword in this skill.

---

## Phase 0 — Check for prior analysis

Before fetching anything new, check whether this exact work item has
already been investigated — in this environment, in *any* prior session
(not just the current one), or in a different chat entirely:

```powershell
Test-Path "C:\Reviews\WorkItem_<id>\DIAGNOSIS.md"
```

```
session_store_sql (source: "local"):
SELECT session_id, substr(user_message,1,150) FROM turns
WHERE user_message LIKE '%<id>%' LIMIT 20
```

A prior session on this machine may have gone deeper than a fresh pull
would — e.g. it may have asked the user for internal process
documentation, iterated on a fix, or validated code that this pull alone
won't surface. If either check turns up a prior `DIAGNOSIS.md` /
`root-causes.json`, or a substantial prior session discussing this id:

- Say so explicitly and summarize what was already found *before* doing any
  new work. Do not silently re-derive the analysis from scratch — an
  independent re-derivation risks landing on a weaker answer than one that
  already exists (e.g. guessing at object names the prior pass had already
  correctly identified).
- Still refresh the ADO pull below — comments/state may have moved on — but
  treat the prior artifact as a baseline to confirm, correct, or extend,
  not as something to ignore or unknowingly duplicate.
- If the current request goes further than the prior one (e.g. "also check
  linked work items"), build on the prior analysis rather than starting
  over.

Only skip straight to Phase 1 if nothing prior is found.

---

## Phase 1 — Fetch

```powershell
& "K:\K\Get-AdoIssueContext.ps1" -WorkItemId <id> -Organization <org> -Project <project>
```

Adjust the script path to wherever it's installed in this environment.
`-Organization`/`-Project` can be omitted if the script's own defaults have
already been set for this org/project. This uses the same DPAPI-encrypted
PAT as the `review-shelveset` skill,
stored at `$env:USERPROFILE\.d365fo-review\pat.xml`. If the script reports no
stored PAT, stop and tell the user to run:

```powershell
& "K:\K\Get-ShelvesetForReview.ps1" -SetCredential -Organization <org>
```

Do not attempt to create, request, paste, or store a PAT yourself. Never put
a token on a command line. This is the user's action, not yours.

The script is read-only against Azure DevOps: it does not comment on, edit,
resolve, or link the work item, and does not touch the workspace or
`PackagesLocalDirectory`. If it fails for any reason, report the actual
error and stop. Do not fall back to `tf.exe`, browser scraping, or any other
retrieval path.

By default it also fetches full base/after diffs for up to 3 prior
("historical") changesets per touched object. For a work item touching many
objects this can be slow — if the user wants a faster/lighter pull, or the
first run is taking too long, re-run with `-HistoryDepth 0` (metadata-only
history, no extra diffs) or a smaller `-HistoryLookback`.

The script writes to `C:\Reviews\WorkItem_<id>\`.

---

## Phase 2 — Orient

Read `SUMMARY.md` first for a human-readable rollup, then `manifest.json`
for the structured version. State back to the user: the work item title,
type, and state; how many changesets are linked; how many distinct AOT
objects those changesets touch; and how much prior history was found per
object. If `linkedChangesets` is empty, say so explicitly — it means the
work item has no TFVC changeset artifact links, so there is no code change
evidence to analyze from ADO alone (the code diagnosis would then need to
start from the object(s) named in the work item description, if any).

| File / folder | What it is |
|---|---|
| `workitem.json` | Full work item fields + relations (`$expand=all`) |
| `comments.json` | Discussion thread |
| `revisions.json` | Full field-level revision history |
| `manifest.json` | Structured rollup: linked changesets, touched objects, prior-history counts |
| `linked-changesets\<id>\` | `manifest.json`, `changes.diff`, `base\`, `after\` for each changeset linked to the work item |
| `object-history\<Model>_<Kind>_<Name>\history.json` | Prior changesets touching that object — author, date, comment, and the work item(s) each was raised for |
| `object-history\...\history\<changesetId>\` | Full base/after diff for the N most recent prior changesets (`N` = `-HistoryDepth`) |

`comments.json` and `revisions.json` often contain the most direct clues to
repro steps and what was already tried — read them, don't just skim
`workitem.json`.

---

## Phase 3 — Hand off

This skill's job ends at "context gathered." Do not attempt root-cause
analysis, fix proposals, or test planning here even if it seems obvious —
that belongs to the analysis/diagnosis skill, which should:

- Use the `d365fo-mcp-tools` MCP server to ground every touched object
  (`get_object_info`, `get_method`, `find_references`, `extension_info`,
  etc.) against the live codebase — this folder gives *what changed and
  when*, not *why it's structured that way*.
- Read `object-history` for each touched object to see whether this is a
  recurring problem area (repeated prior changesets/work items against the
  same object is itself a signal).
- Cross-reference `comments.json`/`revisions.json` against the diffs to
  check whether the linked changeset(s) actually address what the work item
  describes.

If the user asked for analysis in the same request that triggered this
skill, say what you found here, then continue into that analysis using the
d365fo MCP tools — do not stop and wait unless something above came back
empty or failed.

---

## Ground rules

- Read-only against ADO. Never comment, edit, resolve, or link the work
  item from this skill.
- Do not modify anything under `linked-changesets\` or `object-history\` —
  they are evidence, same as `base/`/`after/` in the shelveset skill.
- Cite specific changeset ids, comment text, or revision fields for any
  claim you make when orienting the user — do not summarize from memory
  after reading once.
- If a fetch step fails partway (e.g. one linked changeset 404s, or history
  search fails for one object), report exactly which one and continue with
  the rest — do not abort the whole pull over one failure.
