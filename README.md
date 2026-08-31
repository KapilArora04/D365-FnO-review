# ADO Diagnose/Review Skill Set — Setup Package

This package lets another developer reproduce the same D365FO ADO
diagnosis workflow: pulling Azure DevOps work-item/changeset context,
grounding root-cause analysis in live X++ code, and reviewing shelvesets —
all through three Copilot CLI skills backed by two PowerShell scripts and
the `d365fo-mcp-tools` MCP server.

## What's in here

```
skills/
  ado-issue-context/SKILL.md   - pulls a work item + comments + linked changesets + object history
  ado-diagnose-fix/SKILL.md    - builds root causes + execution tree + proposes/validates a fix
  review-shelveset/SKILL.md    - fetches & reviews a shelveset/changeset, cross-checks vs root-causes.json
scripts/
  Get-AdoIssueContext.ps1      - the script ado-issue-context actually runs
  Get-ShelvesetForReview.ps1   - the script review-shelveset actually runs (also stores the shared PAT)
config/
  mcp-config.template.json     - sanitized template for ~/.copilot/mcp-config.json (d365fo-mcp-tools entry)
  d365fo-mcp.template.json     - sanitized template for the d365fo-mcp bridge's own config file
install.ps1                    - copies everything into place for the CURRENT Windows user
```

## Prerequisites

- **PowerShell 7+** (`pwsh`) — the scripts use `#Requires -Version 7.0`.
- **Node.js** + npm — required to run the `d365fo-mcp` MCP server.
- **`d365fo-mcp` npm package** installed globally, and its bridge
  (`D365MetadataBridge.exe`) available locally — this is the tool that
  backs every `d365fo-mcp-tools-*` MCP call (get_object_info, find_references,
  validate_code, etc.). Install/configure per that package's own docs; this
  package only wires the *skills* on top of it.
- **Access to a D365FO PackagesLocalDirectory** and, for full functionality,
  a Visual Studio solution/model to target.
- **Azure DevOps PAT** with at least: Work Items (read), Code (read), for
  the org/project the scripts will query. Pass `-Organization <org>
  -Project <project>` on each call, or set the (blank-by-default) values
  near the top of each script once for your own org/project.
- **A drive/folder both scripts can live in** — the original scripts default
  the skill files to `K:\K\...`; `install.ps1` lets you pick a different
  path and rewrites the skill files to match.

## Setup (recommended — automated)

```powershell
cd path\to\ado-d365fo-skills-package
.\install.ps1                              # scripts -> K:\K, skills -> ~\.copilot\skills
# or, if you don't use a K:\ drive convention:
.\install.ps1 -ScriptsPath "D:\Tools\AdoScripts"
```

Then finish the manual steps it prints (MCP config + PAT — see below).

## Setup (manual)

1. **Copy the scripts** to a stable path, e.g. `K:\K\`:
   - `Get-AdoIssueContext.ps1`
   - `Get-ShelvesetForReview.ps1`

2. **Copy the skills** into `%USERPROFILE%\.copilot\skills\<skill-name>\SKILL.md`
   for each of `ado-issue-context`, `ado-diagnose-fix`, `review-shelveset`.
   If your scripts aren't at `K:\K\...`, find/replace that path inside the
   copied `SKILL.md` files to match wherever you put them (see the `&
   "K:\K\..."` lines).

3. **Configure the D365FO MCP server** for your own environment:
   - Fill in `config\d365fo-mcp.template.json` with your real
     `packagePath`, `customModels`, `workspace.modelName/path`, `naming.prefix`,
     and `bridge.exePath`, then save it as
     `%LOCALAPPDATA%\d365fo-mcp\installation\config\d365fo-mcp.json`
     (path depends on how you installed `d365fo-mcp`; check its own setup docs).
   - Fill in `config\mcp-config.template.json`'s `args`/`env` paths (where
     `d365fo-mcp`'s `dist\index.js` and the config file above actually live
     on your machine) and merge the `d365fo-mcp-tools` entry into your
     `%USERPROFILE%\.copilot\mcp-config.json` (don't overwrite other
     servers already configured there).

4. **Store your Azure DevOps PAT** (one-time, shared by both scripts,
   DPAPI-encrypted under your own Windows user — not portable between
   machines/users, every developer must run this themselves):
   ```powershell
   & "K:\K\Get-ShelvesetForReview.ps1" -SetCredential -Organization <your-org>
   ```

5. **Restart Copilot CLI** (or reload extensions) so the new skills and MCP
   server are picked up.

## Verifying it works

```powershell
& "K:\K\Get-AdoIssueContext.ps1" -WorkItemId <a-real-work-item-id> -Organization <your-org> -Project <your-project>
```
should write to `C:\Reviews\WorkItem_<id>\`. Then, in Copilot CLI, ask it to
"diagnose work item <id>" — it should invoke `ado-issue-context` followed by
`ado-diagnose-fix` automatically.

## Notes / things intentionally NOT included

- **No PAT / credential file is shared here.** `pat.xml` is DPAPI-encrypted
  per-user-per-machine and would not decrypt anywhere else even if copied —
  each developer must run `-SetCredential` themselves.
- **No absolute machine paths** (npm global install location, AppData
  paths, PackagesLocalDirectory) are shared as-is — they're templated in
  `config/*.template.json` because they differ per machine/install.
- Default ADO org/project are **blank** in the scripts — you must either
  pass `-Organization`/`-Project` on every call, or edit the two defaults
  near the top of each `.ps1` once for your org/project.
