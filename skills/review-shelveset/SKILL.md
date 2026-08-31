---
name: review-shelveset
description: Fetch a TFVC shelveset or committed changeset from Azure DevOps and perform a grounded D365FO code review using the d365fo-mcp-tools MCP server. Use when asked to review a shelveset, review a changeset (by number), review a colleague's D365FO changes, or perform a D365FO/AX code review from a shelveset name or changeset number. If the change references an ADO work item that was diagnosed by the ado-diagnose-fix skill, cross-checks the diff against that diagnosis's enumerated root causes.
---

# D365FO Shelveset / Changeset Review

Determine the target (and owner email, if given for a shelveset) from the
user's request — e.g. "review shelveset CodeReview_2026-08-10_02.39.01.3871",
"review someone@example.com's shelveset Foo", or "review changeset
128431". If the user hasn't given a shelveset name or changeset number, ask
before proceeding.

You will fetch the shelveset or changeset yourself, then review it. Work
through the phases in order. Do not skip to reviewing before the files are on
disk.

Determine which kind of review this is before running anything:

- If the target is a **number**, it's a committed **changeset** — use
  `-Changeset <id>`.
- If the target is a **name** (e.g. `CodeReview_2026-08-10_02.39.01.3871`),
  it's a pending **shelveset** — use `-Shelveset "<name>"`.
- If it's ambiguous, ask the user which one they mean before fetching.

---

## Phase 1 — Fetch

Run the retrieval script in the terminal, choosing the mode that matches the
target:

```powershell
# Shelveset (pending, unshelved change)
& "K:\K\Get-ShelvesetForReview.ps1" -Shelveset "<shelveset-name>" -Organization <org> -Project <project>

# Changeset (already committed)
& "K:\K\Get-ShelvesetForReview.ps1" -Changeset <changeset-id> -Organization <org> -Project <project>
```

Adjust the script path to wherever it's installed in this environment (see
this environment's setup docs). `-Organization`/`-Project` can be omitted if
the script's own defaults have already been set for this org/project. For a
shelveset, if the user gave you an owner, pass
`-Owner "<email>"` — it makes the lookup direct rather than a 500-shelveset
scan. Without it the script resolves the owner itself, which is slower but
works. A changeset needs no owner — the changeset number is globally unique.

The script writes to `C:\Reviews\<shelveset-name>\` or
`C:\Reviews\Changeset_<id>\`. It reads from the Azure DevOps REST API. It does
not touch the workspace, does not unshelve or get latest, and does not write
to `PackagesLocalDirectory`.

If the script reports no stored PAT, stop and tell the user to run:

```powershell
& "K:\K\Get-ShelvesetForReview.ps1" -SetCredential -Organization <org>
```

Do not attempt to create, request, paste, or store a PAT yourself. Never put a
token on a command line. This is the user's action, not yours.

If the script fails for any other reason, report the actual error and stop.
Do not fall back to `tf.exe`, `tf unshelve`, `tf get`, or any other retrieval
path.

---

## Phase 2 — Orient

Read `manifest.json` first. It gives you, per file: model, object kind, object
name, change type, and whether both versions were fetched successfully. It
also has a top-level `kind` field (`"shelveset"` or `"changeset"`) and an `id`
— confirm you're looking at the review you meant to fetch.

| File / folder | What it is |
|---|---|
| `manifest.json` | Structured list: kind, id, owner, model, object kind, name, change type |
| `changes.diff` | Unified diff, `base/` → `after/` |
| `base/` | Version of each file immediately before the change |
| `after/` | Shelved content (shelveset mode) or committed content (changeset mode) |

Folders under `base/` and `after/` mirror the AOT shape
(`<Model>/Ax<Kind>/<Name>.xml`), so the object identity is already parsed — do
not re-derive it from server paths.

State the scope before reviewing: whether this is a shelveset or changeset,
how many objects, which models, which kinds. For a changeset, also state the
changeset comment from the manifest — it's the author's own description of
intent, useful for judging whether the diff matches what they say it does.
If any file shows `afterFetched: false` or `baseFetched: false`, say so — you
are reviewing with a gap.

---

## Phase 3 — Check for an existing diagnosis

If the changeset comment references a work item id (e.g. "Fixes 446561",
"WI 446561"), or the user names one, look for
`C:\Reviews\WorkItem_<id>\root-causes.json` — the output of the
`ado-diagnose-fix` skill.

- If it exists, load it. This diff is now being reviewed against a known
  list of root causes, not just general code quality.
- If it does not exist, proceed with the review exactly as below — this
  check is additive, never a blocker.
- Do not fetch or run `ado-issue-context`/`ado-diagnose-fix` yourself here;
  if the user wants that cross-check and the file is missing, say so and
  ask whether they want the diagnosis run first.

---

## Phase 4 — Ground every object

The `d365fo-mcp-tools` MCP server is connected and indexes the full
environment — standard, ISV, and custom models.

Use it for every object in the manifest. Do not reason about D365FO metadata
from memory; this codebase is heavily customised and your priors are wrong.

- `extension_info(mode="coc")` — who else already wraps this method
- `find_references` — what calls the changed object
- `get_object_info` / `get_method` — exact signatures, field lists, EDTs
- `security_info` — role → duty → privilege → entry point chains
- `object_patterns` — form structure validation
- `labels` — confirm a label key exists before accepting it
- `get_workspace_info` — dependency direction between models
- `search` — locate related objects/fields when a name or pattern is uncertain
- `validate_code` / `validate_object_naming` — quick sanity checks on syntax and naming

Read-only. Hard rule. Never call `generate_object`, `d365fo_file`,
`build_d365fo_project`, `trigger_db_sync`, `run_bp_check`, `run_systest_class`,
`update_symbol_index`, `undo_last_modification`, or any other build / sync /
test / mutating tool. This runs against a live development environment. If a
tool returns `ok: false`, report it and stop — do not fall back to scripts.

---

## Phase 5 — Review

### Reading AOT XML diffs

Most of the diff volume is noise. Separate it before you review:

- **Real change:** X++ inside `<SourceCode>` CDATA, field definitions, EDT
  bindings, relations, index definitions, security references, entity mappings.
- **Churn:** reordered elements, regenerated control IDs, whitespace, changed
  `<Origin>` GUIDs. `AxForm` and `AxReport` produce enormous diffs from trivial
  edits.

Say explicitly when a file changed but contains nothing reviewable. Do not pad
the review with churn to look thorough.

### 1. Extensibility

- Any overlayering of standard objects — should be an extension or CoC.
- CoC wrappers: is `next()` called, on the right path, exactly once? Early
  returns that skip `next()` are a defect unless clearly deliberate.
- CoC vs event handler: is the chosen mechanism appropriate? Cross-check with
  `extension_info` — if others already wrap the same method, flag the
  interaction and note that execution order across models is not guaranteed.
- Extension class naming and `[ExtensionOf]` target correctness.

### 2. Data and transactions

- `try`/`catch` inside `ttsbegin`/`ttscommit`.
- Unbalanced `ttsbegin` / `ttscommit` / `ttsabort`.
- `.insert()` or `.update()` inside a loop — should be `RecordInsertList` /
  `RecordSortedList` or a set-based operation.
- Nested `while select`.
- `forceLiterals` — SQL injection surface, and it defeats plan caching.
- Missing `firstOnly` on existence checks.
- New or changed table fields: is there an index supporting the new query
  patterns?

### 3. Integration and data entities

Especially relevant where the change touches FO ↔ CE synchronisation:

- Data entity field additions or removals — confirm the mapping still resolves,
  and note that dual-write mappings and staging tables are versioned separately
  from this shelveset/changeset.
- Changed `IsMandatory`, key fields, or `EntityKey` — breaking for consumers.
- Business events and custom service contract changes — these are external
  contracts; any change is a compatibility question, not a code question.
- Batch / SysOperation changes: execution mode, `canGoBatch()`, idempotency on
  retry.

### 4. Metadata quality

- String fields without an EDT.
- User-facing fields or captions without a label — verify the label key exists
  rather than trusting it.
- Hardcoded string literals in X++.
- Missing `/// <summary>` on new public/protected methods.
- Naming: publisher prefix, PascalCase, suffix conventions.

### 5. Security

- New entry points (forms, menu items, services) with no privilege granting
  access.
- Custom service operations missing `[SysEntryPointAttribute]`.
- New or widened XDS policies.
- Privileges granted at a broader access level than the operation needs.

---

## Phase 6 — Write findings

Write to `findings.md` in the review folder. Structure each finding as:

```
### [Severity] Object — one-line summary

**Where:** <Model> / Ax<Kind> / <Name>, method or field
**What:** what the code does now
**Why it matters:** concrete consequence, not a rule citation
**Evidence:** the d365fo tool result or the diff hunk that supports this
**Suggested change:** specific, or "needs author input" if you can't tell
```

Severity:

- **Blocker** — will fail at runtime, corrupt data, break an external contract,
  or open a security hole.
- **Major** — performance or maintainability problem that will surface in
  production or at the next platform update.
- **Minor** — convention, naming, documentation.
- **Question** — you cannot determine intent from the change alone.

Then add these closing sections:

- **Fix coverage vs diagnosis.** Only if Phase 3 found a `root-causes.json`.
  One row per root cause: id | description | confidence | addressed by this
  diff (yes/no/partial) | evidence (diff hunk or object read that supports
  the verdict). A diff that only closes a `confirmed` cause and leaves an
  `unresolved` one untouched is a **partial fix** — say so plainly, don't
  average it into an overall pass. If a root cause has no code counterpart
  in the diff at all, say that explicitly rather than omitting the row.
- **Regression scope.** List the standard and custom objects downstream of
  these changes, from `extension_info` and `find_references` lookups. This is
  the set a tester would need to cover. Be explicit about how far you traced
  and where you stopped.
- **Not reviewed.** Anything you could not assess — files with only churn,
  objects the index did not resolve, tool calls that failed, behaviour that
  needs a running environment. An honest gap list is more useful than a
  confident incomplete review.

---

## Ground rules

- Cite the tool result or diff hunk for every substantive claim. If you did not
  verify it, say so.
- Do not invent field names, method signatures, or label keys. Look them up.
- Do not restate the diff back as a summary. The author knows what they wrote.
- If the shelveset/changeset is too large or too churn-heavy to review
  properly, say that up front rather than producing a shallow pass over
  everything.
- Do not modify anything under `base/` or `after/`. They are the evidence.
- A changeset is already committed — you cannot ask the author to amend it
  pre-merge the way you might a pending shelveset. Frame findings as follow-up
  work items, not as "please fix before review," unless the user tells you
  otherwise.