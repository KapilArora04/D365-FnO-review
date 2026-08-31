#Requires -Version 7.0
<#
.SYNOPSIS
    Installs the ADO diagnose/review skill set (SKILL.md files + supporting
    PowerShell scripts) for the current Windows user, and points the skill
    files at wherever the scripts end up on this machine.

.DESCRIPTION
    - Copies scripts\*.ps1 to -ScriptsPath (default: K:\K, matching the
      original authoring machine's convention; override if K:\ isn't your
      convention).
    - Copies skills\* into $env:USERPROFILE\.copilot\skills\*.
    - Rewrites the hardcoded "K:\K\..." script paths inside the copied
      SKILL.md files to match -ScriptsPath.
    - Does NOT touch mcp-config.json / d365fo-mcp.json / your PAT — those are
      environment-specific and must be configured by hand (see README.md).

.EXAMPLE
    .\install.ps1

.EXAMPLE
    .\install.ps1 -ScriptsPath "D:\Tools\AdoScripts"
#>
[CmdletBinding()]
param(
    [string]$ScriptsPath = 'K:\K'
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot

# ---- 1. Scripts -----------------------------------------------------------
New-Item -ItemType Directory -Force -Path $ScriptsPath | Out-Null
Copy-Item "$here\scripts\Get-AdoIssueContext.ps1"   "$ScriptsPath\Get-AdoIssueContext.ps1"   -Force
Copy-Item "$here\scripts\Get-ShelvesetForReview.ps1" "$ScriptsPath\Get-ShelvesetForReview.ps1" -Force
Write-Host "Scripts copied to $ScriptsPath"

# ---- 2. Skills --------------------------------------------------------------
$skillsRoot = Join-Path $env:USERPROFILE '.copilot\skills'
foreach ($skill in 'ado-issue-context', 'ado-diagnose-fix', 'review-shelveset') {
    $dest = Join-Path $skillsRoot $skill
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Copy-Item "$here\skills\$skill\SKILL.md" "$dest\SKILL.md" -Force

    # Point the skill at this machine's script location.
    (Get-Content "$dest\SKILL.md" -Raw) -replace [regex]::Escape('K:\K'), [regex]::Escape($ScriptsPath).Replace('\\', '\') `
        | Set-Content "$dest\SKILL.md" -NoNewline
}
Write-Host "Skills installed to $skillsRoot"

Write-Host ""
Write-Host "Next steps (see README.md for detail):"
Write-Host "  1. Configure config\d365fo-mcp.template.json for this machine's D365FO env, save under"
Write-Host "     %LOCALAPPDATA%\d365fo-mcp\installation\config\d365fo-mcp.json"
Write-Host "  2. Merge config\mcp-config.template.json (with paths filled in) into"
Write-Host "     %USERPROFILE%\.copilot\mcp-config.json"
Write-Host "  3. Run: & `"$ScriptsPath\Get-ShelvesetForReview.ps1`" -SetCredential -Organization <your-org>   (stores your ADO PAT)"
Write-Host "  4. Restart/reload Copilot CLI so the new skills + MCP server are picked up."
