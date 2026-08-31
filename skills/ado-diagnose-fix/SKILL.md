---
name: ado-diagnose-fix
description: Diagnose an ADO work item's root cause(s) and propose a fix, grounded in live D365FO code via the d365fo-mcp-tools MCP server. Consumes the folder produced by the ado-issue-context skill. Use when asked to diagnose a bug, find the root cause of a work item, propose a fix/solution for an ADO issue, or do root-cause analysis before a code review. Produces a diagnosis only — pair with the review-shelveset skill once code exists to verify the fix actually covers every root cause found here.
---

# ADO Diagnose & Propose Fix

This is Component 1 of a two-component workflow. Component 2
(`review-shelveset`) verifies that an actual code change covers what this
skill finds — it reads this skill's output but does not run it. Do not
review code in this skill; if a shelveset/changeset already exists, hand off
to `review-shelveset` instead of eyeballing a diff here.

Determine the work item id the same way `ado-issue-context` does. If the
evidence folder `C:\Reviews\WorkItem_<id>\` does not exist yet, run that
skill first — do not proceed on a partial or remembered picture of the work
item. That skill's Phase 0 already checks for a prior `DIAGNOSIS.md`/
`root-causes.json` and prior sessions on this id — if this skill is invoked
directly (not via `ado-issue-context`) and the evidence folder already
exists, do that same check yourself before analyzing: read any existing
`DIAGNOSIS.md`/`root-causes.json` in the folder, and query
`session_store_sql` (source: `"local"`) for prior sessions mentioning the
id. Treat what you find as a baseline to confirm, correct, or extend —
producing an independent analysis that contradicts or is weaker than one
that already exists (e.g. missing an object a prior pass had already
identified) is a regression, not fresh value.

---

## Phase 1 — Orient

Read `SUMMARY.md` and `manifest.json` from the evidence folder. State back:
title, type, state, how many changesets are linked (if any), how many
objects touched. If `linkedChangesets` is empty, say so — the diagnosis
must be built from the description/comments/code alone, not from a diff.

---

## Phase 2 — Build the comment timeline

Read `comments.json` **sorted chronologically, in full** — not just the
newest comment or a `Custom.RootCauseSummary`-style field. Those
summary fields are a snapshot opinion at one point in time and are
frequently stale by the time you read them.

For every comment, extract, with its date and author:

- A root-cause hypothesis, technical or functional.
- A claim that a fix was written, applied, or deployed anywhere (dev box,
  environment URL, "code has been applied", etc.) — even with no linked
  changeset.
- A claim that a fix was tested and the result — fixed, partially fixed,
  still broken, new symptom found.
- An open question or explicit "not sure if this is a bug" — these mean the
  investigation is incomplete; do not resolve them yourself by picking the
  more convenient interpretation.

Build this as an explicit timeline before writing anything else. A later
comment overrides an earlier one only for the specific claim it addresses —
it does not retroactively make the earlier comment's still-open questions
resolved.

---

## Phase 3 — Ground every technical claim in live code

Use `d365fo-mcp-tools` for every object named in the work item or comments.
Do not reason about D365FO/X++ behavior from memory — this codebase is
heavily customized.

- `get_object_info` / `get_method` — read the actual current source of the
  implicated method(s)/table(s); quote it, don't paraphrase a comment's
  description of it.
- `find_references` — who else calls the implicated method; needed later
  for the fix's blast radius.
- `extension_info(mode="coc"/"events")` — anything else already wrapping
  this method.
- `search` / `batch_get_info` — resolve any object named ambiguously.
- `get_knowledge` — relevant X++/D365FO rules (e.g. set-based operation
  semantics, enum conventions) before asserting something is wrong.

**Do not identify "the" implicated object by guessing a class name from a
comment's plain-English paraphrase** (e.g. a comment calling something "the
inventory recalc batch job" does not mean a class with "Recalc" and
"Batch" in its name — the real class in one prior case turned out to be
named after the invoicing phase of the process, not the symptom described
in the comment). Guessing at naming patterns and settling for
the closest-sounding search hit is the most common way this skill produces
a wrong or incomplete root cause. Instead:

- Trace the actual pipeline forward from the triggering business event
  (e.g. "transfer order confirmed" → search for the field/table that links
  it to what breaks, `find_references` on that field, follow the call chain
  method-by-method) rather than backward from a guessed class name.
- Run broad/wildcard `search` queries on the domain noun alone (e.g. just
  `"VMI"`, not `"VMI batch"`) and read through the full result list before
  concluding an object doesn't exist in the index.
- If the business domain is unfamiliar and the work item/comments don't
  name a concrete object, ask the user whether they have internal process
  documentation (a process flow, FDD, runbook) before guessing at
  architecture from ADO text alone — a functional process map is often the
  fastest route to the right object name.
- Treat a search that returns zero or only weakly-related results as a
  signal to broaden the search, not as evidence the logic doesn't exist.

Read-only. Do not call `d365fo_file`, `build_d365fo_project`,
`trigger_db_sync`, `run_bp_check`, `run_systest_class`,
`update_symbol_index`, `undo_last_modification`, or any other mutating tool
— this skill proposes a fix, it does not write one.

---

## Phase 3a — Build the execution tree

Once the implicated method/table is identified, build an explicit call
tree from every distinct **entry point** down to it — don't stop at the one
path the bug report happens to describe.

- Read the implicated method's own source (`get_method`), then walk
  **upward**: use `find_references`, scoped with `ownerName` (or an
  `Owner.method` string), to find real callers. For commonly-named methods
  (`run`, `process`, `runProcess`, `main`) an unscoped `find_references` is
  name-only and returns dozens of unrelated classes — always scope it, and
  if it still comes back near-empty or self-referential, read the likely
  caller's source directly (`get_method`) instead of trusting the index.
- Do this for **every** plausible trigger, not just the first one found —
  batch jobs, interactive forms, mobile/WHS execution, and auto-despatch
  frequently all funnel into the same shared method from different
  entry points. Missing a sibling entry path is how a "fixed" bug comes
  back from a different trigger.
- Render the result as a tree (entry point at the top, one line per hop,
  annotated with the object/model), and mark the **convergence point(s)** —
  the method(s) where multiple entry paths meet before reaching the
  implicated symptom. The convergence point is usually the right place for
  a fix; a fix placed upstream of it only covers the one path it was
  written against.

---

## Phase 4 — Detect ghost fixes

Cross-check Phase 2's "fix applied/tested" claims against Phase 3's live
code read:

- If a comment says code was applied/tested but the live code does **not**
  contain that change, and no changeset is linked, say so explicitly:
  the fix exists only in an environment this analysis cannot see, or was
  reverted, or was never actually committed. Do not describe the work item
  as "not yet implemented" without checking for this first — check, then
  report which is true.
- If a comment's technical wording doesn't match real metadata (e.g. an
  enum value attributed to the wrong enum), verify against `get_object_info`
  and flag the mismatch rather than silently repeating or silently
  correcting it without comment.

---

## Phase 5 — Check recurring-defect history

Read `object-history\<Model>_<Kind>_<Name>\history.json` for each touched
object. Repeated prior changesets/work items against the same object is a
signal the area is fragile — say so if it applies, citing the prior
changeset ids and work items.

---

## Phase 6 — Enumerate root causes with confidence

Produce a list of root causes, each tagged:

- **Confirmed** — reproduced against live code in Phase 3, explains the
  reported symptom directly.
- **Probable** — explains the originally reported symptom but comments show
  it does not cover all observed cases, or it hasn't been checked against
  live code.
- **Unresolved** — comments explicitly say investigation is ongoing, or a
  fix for it was tried and did not work.

A work item can have more than one root cause at different confidence
levels simultaneously (this is common, not an edge case) — do not collapse
them into a single narrative because it reads more cleanly.

---

## Phase 7 — Propose the fix

For each **Confirmed** cause only: propose the specific code change
(method/table, exact condition), state why it's correct given the Phase 3
read, and state any guardrail the business/comments explicitly required
(e.g. "must not extend to status X").

**Re-trace the execution tree from Phase 3a with the fix mentally overlaid**
at its proposed location. This is a static re-walk, not a live/compiled
execution — go entry path by entry path and confirm each one still reaches
the fix (i.e. the fix sits at or after the convergence point, not upstream
of it on only one branch). List every entry path found in Phase 3a and
mark it covered/not-covered by the fix explicitly; a fix that only covers
some entry paths is a partial fix and must be reported as such, not
rounded up to "fixed".

Before writing the proposed code into `DIAGNOSIS.md`, validate it with the
read-only static checkers (these are not on the disallowed-tool list — they
don't touch the workspace or a live environment):

- `validate_code(mode="references")` — every type/field/method/enum/label
  referenced by the proposed fix must resolve against the live index; treat
  any unresolved symbol as a sign the fix targets the wrong object or a
  hallucinated signature, not something to note and move past.
- `validate_code(mode="syntax")` — BP/style rule check on the proposed code.

Report the validation result in the diagnosis (e.g. "0 hallucinated
references, 0 BP violations" or the specific findings) so the reader knows
the fix was checked against the live codebase, not just reasoned about.

For **Probable**/**Unresolved** causes: do not propose a fix. State what
additional evidence or investigation (SME input, more sample data, TC
verification of a specific mechanism) is needed before one can be proposed
responsibly.

State explicitly what the Confirmed-cause fix will **not** resolve, so
nobody mistakes a partial fix for a complete one.

---

## Phase 8 — Write outputs

Write two files to the evidence folder:

**`DIAGNOSIS.md`** — human-readable: Issue Summary, Execution Tree (from
Phase 3a — every entry path, the convergence point(s), and for the
proposed fix which entry paths are covered vs. not), Root Causes (table:
description | confidence | evidence citation), Proposed Fix (Confirmed
causes only), Explicitly Unresolved Items, Test/Validation Plan (one entry
per root cause, tied to it — not a generic regression checklist),
Evidence Trail (dated, quoting comment text/author), and the date/comment
count this analysis was built from (so staleness is visible on re-read).

**`root-causes.json`** — machine-readable, for `review-shelveset` to
cross-check a future diff against:

```json
{
  "workItemId": 446561,
  "analyzedAsOfCommentCount": 17,
  "analyzedAsOfDate": "2026-08-31",
  "rootCauses": [
    {
      "id": "rc1",
      "description": "Receipt rows with StatusReceipt::Received and blank DateFinancial are excluded from the on-hand sum",
      "confidence": "confirmed",
      "proposedFix": "Add OR-branch to insertInventTransData WHERE clause for StatusReceipt::Received + DatePhysical <= reportDate",
      "object": "InventOnHandQtyHelper.insertInventTransData"
    },
    {
      "id": "rc2",
      "description": "Grouping by InventLocationId (warehouse) can split one logical on-hand balance into a negative row in one warehouse and a positive row in another",
      "confidence": "unresolved",
      "proposedFix": null,
      "object": "InventOnHandQtyHelper.insertInventTransData"
    }
  ]
}
```

---

## Ground rules

- Check for prior analysis (evidence-folder `DIAGNOSIS.md` and
  `session_store_sql` history on this work item id) before researching from
  scratch — see Phase 1. Do not skip this to save time; re-deriving a
  weaker answer than one that already exists is the failure mode this rule
  exists to prevent.
- Do not settle for the closest-sounding search hit when identifying an
  implicated object — see the anti-guessing guidance in Phase 3. If you
  cannot find the real object after a broadened search, say so explicitly
  rather than substituting a plausible-sounding one.
- Build and re-trace the execution tree (Phase 3a, Phase 7) for every fix
  proposal — a fix is only "Confirmed" complete if it covers every entry
  path found, not just the one path named in the bug report. Report partial
  coverage explicitly rather than rounding up to "fixed".
- Cite the tool result, diff hunk, or comment (with date/author) for every
  substantive claim. If you did not verify it, say so.
- Never present a Probable or Unresolved cause's fix as settled.
- Never claim "no code exists" without checking live code first (Phase 4).
- Do not modify anything under the evidence folder except to add
  `DIAGNOSIS.md` and `root-causes.json`.
- Read-only against ADO and against the codebase — this skill diagnoses and
  proposes, it never writes production code or comments back to the work
  item.
- If the user asked for this analysis in the same request that required
  `ado-issue-context` to run first, continue straight into this skill after
  that fetch — do not stop and wait unless the fetch came back empty or
  failed.
