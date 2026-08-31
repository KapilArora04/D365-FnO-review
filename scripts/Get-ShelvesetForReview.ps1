#Requires -Version 7.0
<#
.SYNOPSIS
    Pulls a TFVC shelveset OR a committed changeset's changed files into a review
    folder (base + after versions).

.DESCRIPTION
    Uses the Azure DevOps REST API. No workspace mapping, no unshelve/get, no writes to
    PackagesLocalDirectory. Authenticates with a PAT stored DPAPI-encrypted under the
    current Windows user.

    Two mutually exclusive fetch modes:
      -Shelveset <name> [-Owner <email>]   Pending, unshelved review (shelveset).
      -Changeset <id>                      Already-committed review (changeset).

.EXAMPLE
    # One-time: store the PAT
    .\Get-ShelvesetForReview.ps1 -SetCredential -Organization contoso

.EXAMPLE
    .\Get-ShelvesetForReview.ps1 -Shelveset "CodeReview_2026-08-10_02.39.01.3871" `
                                 -Owner "someone@example.com" -Organization contoso -Project MyProject

.EXAMPLE
    .\Get-ShelvesetForReview.ps1 -Changeset 128431 -Organization contoso -Project MyProject
#>
[CmdletBinding(DefaultParameterSetName = 'FetchShelveset')]
param(
    [Parameter(Mandatory, ParameterSetName = 'FetchShelveset')]
    [string]$Shelveset,

    [Parameter(ParameterSetName = 'FetchShelveset')]
    [string]$Owner,

    [Parameter(Mandatory, ParameterSetName = 'FetchChangeset')]
    [int]$Changeset,

    [Parameter(ParameterSetName = 'FetchShelveset')]
    [Parameter(ParameterSetName = 'FetchChangeset')]
    [string]$OutputRoot = 'C:\Reviews',

    [Parameter(ParameterSetName = 'FetchShelveset')]
    [Parameter(ParameterSetName = 'FetchChangeset')]
    [switch]$NoDiff,

    # Set these two for your Azure DevOps org/project, or pass them explicitly
    # on every call: -Organization <org> -Project <project>
    [string]$Organization = '',
    [string]$Project      = '',
    [string]$ApiVersion   = '7.1',

    [Parameter(Mandatory, ParameterSetName = 'SetCred')]
    [switch]$SetCredential
)

$ErrorActionPreference = 'Stop'
$CredPath = Join-Path $env:USERPROFILE '.d365fo-review\pat.xml'
$Mode = $PSCmdlet.ParameterSetName    # FetchShelveset | FetchChangeset | SetCred

if (-not $Organization -or ($Mode -ne 'SetCred' -and -not $Project)) {
    throw "Pass -Organization <org> (and -Project <project>, unless -SetCredential), " +
          "or edit their defaults near the top of this script for your Azure DevOps org/project."
}

# ---------------------------------------------------------------- credential --

if ($SetCredential) {
    $dir = Split-Path $CredPath -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    Write-Host "PAT scope required: Code (Read). Nothing else." -ForegroundColor Yellow
    Write-Host "Create at: https://$Organization.visualstudio.com/_usersSettings/tokens`n"

    $sec = Read-Host -Prompt 'Paste PAT' -AsSecureString
    $sec | Export-Clixml -Path $CredPath          # DPAPI: user + machine bound
    Write-Host "Stored at $CredPath" -ForegroundColor Green
    return
}

if (-not (Test-Path $CredPath)) {
    throw "No stored PAT. Run: .\$($MyInvocation.MyCommand.Name) -SetCredential"
}

$pat = [System.Net.NetworkCredential]::new(
    '', (Import-Clixml -Path $CredPath)
).Password

$Headers = @{
    Authorization = 'Basic ' + [Convert]::ToBase64String(
        [Text.Encoding]::ASCII.GetBytes(":$pat")
    )
}

$Base = "https://dev.azure.com/$Organization"

function Invoke-Ado {
    param([string]$Uri, [hashtable]$ExtraHeaders = @{}, [string]$OutFile)

    $h = $Headers.Clone()
    foreach ($k in $ExtraHeaders.Keys) { $h[$k] = $ExtraHeaders[$k] }

    $splat = @{ Uri = $Uri; Headers = $h; Method = 'Get'; ErrorAction = 'Stop' }
    if ($OutFile) { $splat.OutFile = $OutFile }
    Invoke-RestMethod @splat
}

function Get-AotFacts {
    <# $/D365FO/Trunk/Main-Development/Metadata/<Package>/<Model>/Ax<Kind>/<Name>.xml #>
    param([string]$ServerPath)

    $seg  = $ServerPath.TrimStart('$', '/') -split '/'
    $idx  = [array]::IndexOf($seg, 'Metadata')
    $file = $seg[-1]

    [pscustomobject]@{
        ServerPath = $ServerPath
        Package    = if ($idx -ge 0 -and $seg.Count -gt $idx + 1) { $seg[$idx + 1] } else { $null }
        Model      = if ($idx -ge 0 -and $seg.Count -gt $idx + 2) { $seg[$idx + 2] } else { $null }
        Kind       = ($seg | Where-Object { $_ -match '^Ax[A-Z]' } | Select-Object -First 1) -replace '^Ax', ''
        Name       = [IO.Path]::GetFileNameWithoutExtension($file)
        IsAot      = $file -like '*.xml' -and ($seg -match '^Ax[A-Z]').Count -gt 0
    }
}

function Save-Item {
    param([string]$ServerPath, [string]$VersionType, [string]$Version, [string]$Destination)

    $uri = "$Base/$Project/_apis/tfvc/items" +
           "?path=$([uri]::EscapeDataString($ServerPath))" +
           "&versionDescriptor.versionType=$VersionType" +
           "&versionDescriptor.version=$([uri]::EscapeDataString($Version))" +
           "&api-version=$ApiVersion"

    $dir = Split-Path $Destination -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    Invoke-Ado -Uri $uri -ExtraHeaders @{ Accept = 'application/octet-stream' } -OutFile $Destination
}

# ------------------------------------------------------------- resolve changes --

# Common shape produced regardless of mode:
#   $reviewId       friendly identifier used in folder name / manifest
#   $reviewOwner    owner / author email
#   $reviewComment  shelveset name or changeset comment, for REVIEW.md
#   $changes        array of { changeType, path, afterVersionType, afterVersion,
#                               baseVersionType, baseVersion }

$changes       = $null
$reviewId      = $null
$reviewOwner   = $null
$reviewComment = $null
$kindLabel     = $null   # "shelveset" | "changeset"

if ($Mode -eq 'FetchShelveset') {
    $kindLabel = 'shelveset'
    $reviewId  = $Shelveset

    if (-not $Owner) {
        Write-Host "No -Owner given; searching shelvesets..." -ForegroundColor Yellow
        $all = Invoke-Ado "$Base/_apis/tfvc/shelvesets?`$top=500&api-version=$ApiVersion"
        $hit = $all.value | Where-Object { $_.name -eq $Shelveset }

        if (-not $hit)        { throw "Shelveset '$Shelveset' not found. Pass -Owner explicitly." }
        if ($hit.Count -gt 1) { throw "Multiple owners for '$Shelveset'. Pass -Owner explicitly." }

        $Owner = $hit.owner.uniqueName
        Write-Host "Resolved owner: $Owner" -ForegroundColor Green
    }
    $reviewOwner   = $Owner
    $reviewComment = $Shelveset

    $ShelvesetId = "$Shelveset;$Owner"
    $EncodedId   = [uri]::EscapeDataString($ShelvesetId)

    # The changes endpoint has shipped in two shapes across API versions.
    $rawChanges = $null
    foreach ($u in @(
        "$Base/_apis/tfvc/shelvesets/$EncodedId/changes?`$top=1000&api-version=$ApiVersion",
        "$Base/_apis/tfvc/shelvesets/changes?shelvesetId=$EncodedId&`$top=1000&api-version=$ApiVersion"
    )) {
        try   { $rawChanges = (Invoke-Ado $u).value; break }
        catch { Write-Verbose "Endpoint shape failed: $u" }
    }
    if ($null -eq $rawChanges) { throw "Could not read changes for '$ShelvesetId'." }

    $changes = foreach ($c in $rawChanges) {
        [pscustomobject]@{
            changeType       = $c.changeType
            path             = $c.item.path
            afterVersionType = 'shelveset'
            afterVersion     = $ShelvesetId
            baseVersionType  = 'changeset'
            baseVersion      = $c.item.version
        }
    }
}
elseif ($Mode -eq 'FetchChangeset') {
    $kindLabel = 'changeset'
    $reviewId  = "Changeset_$Changeset"

    $csMeta = Invoke-Ado "$Base/_apis/tfvc/changesets/$Changeset`?api-version=$ApiVersion"
    $reviewOwner   = $csMeta.author.uniqueName
    $reviewComment = $csMeta.comment

    $rawChanges = (Invoke-Ado "$Base/_apis/tfvc/changesets/$Changeset/changes?`$top=1000&api-version=$ApiVersion").value
    if ($null -eq $rawChanges) { throw "Could not read changes for changeset $Changeset." }

    # TFVC changeset numbers are a monotonic, repo-wide version counter, so
    # "the state right before this changeset" for any touched path is simply
    # that path at version = Changeset - 1 (skipped below for 'add' changes).
    $changes = foreach ($c in $rawChanges) {
        [pscustomobject]@{
            changeType       = $c.changeType
            path             = $c.item.path
            afterVersionType = 'changeset'
            afterVersion     = "$Changeset"
            baseVersionType  = 'changeset'
            baseVersion      = "$($Changeset - 1)"
        }
    }
}

Write-Host "$($changes.Count) changed file(s)." -ForegroundColor Cyan

# ------------------------------------------------------------------ fetching --

$ReviewDir = Join-Path $OutputRoot ($reviewId -replace '[^\w\.\-]', '_')
$AfterDir  = Join-Path $ReviewDir 'after'
$BaseDir   = Join-Path $ReviewDir 'base'

foreach ($d in @($AfterDir, $BaseDir)) {
    if (Test-Path $d) { Remove-Item $d -Recurse -Force }
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}

$manifest = foreach ($c in $changes) {
    $path  = $c.path
    $facts = Get-AotFacts $path
    $type  = $c.changeType

    # Mirror the AOT shape, not the full server path.
    $rel = if ($facts.IsAot) {
        Join-Path (Join-Path $facts.Model "Ax$($facts.Kind)") "$($facts.Name).xml"
    } else {
        ($path -replace '^\$/', '') -replace '/', '\'
    }

    $afterOk = $false
    $baseOk  = $false

    if ($type -notmatch 'delete') {
        try {
            Save-Item -ServerPath $path -VersionType $c.afterVersionType `
                      -Version $c.afterVersion -Destination (Join-Path $AfterDir $rel)
            $afterOk = $true
        } catch { Write-Warning "after fetch failed: $path -- $_" }
    }

    if ($type -notmatch 'add' -and $c.baseVersion) {
        try {
            Save-Item -ServerPath $path -VersionType $c.baseVersionType `
                      -Version $c.baseVersion -Destination (Join-Path $BaseDir $rel)
            $baseOk = $true
        } catch { Write-Warning "base fetch failed: $path @ $($c.baseVersion) -- $_" }
    }

    Write-Host ("  [{0,-6}] {1}" -f $type, $rel)

    [pscustomobject]@{
        changeType    = $type
        serverPath    = $path
        relativePath  = $rel
        package       = $facts.Package
        model         = $facts.Model
        objectKind    = $facts.Kind
        objectName    = $facts.Name
        baseVersion   = $c.baseVersion
        afterFetched  = $afterOk
        baseFetched   = $baseOk
    }
}

# ------------------------------------------------------------------- outputs --

$summary = [pscustomobject]@{
    kind        = $kindLabel
    id          = $reviewId
    owner       = $reviewOwner
    comment     = $reviewComment
    project     = $Project
    retrievedAt = (Get-Date).ToString('o')
    fileCount   = $changes.Count
    models      = @($manifest.model | Where-Object { $_ } | Sort-Object -Unique)
    kinds       = @($manifest.objectKind | Where-Object { $_ } | Sort-Object -Unique)
    files       = @($manifest)
}

$summary | ConvertTo-Json -Depth 6 |
    Set-Content (Join-Path $ReviewDir 'manifest.json') -Encoding UTF8

if (-not $NoDiff -and (Get-Command git -ErrorAction SilentlyContinue)) {
    Push-Location $ReviewDir
    git diff --no-index --no-color base after 2>$null |
        Set-Content 'changes.diff' -Encoding UTF8
    Pop-Location
    Write-Host "Diff written to changes.diff" -ForegroundColor Green
}

$objects = $manifest |
    Where-Object objectName |
    ForEach-Object { "- ``$($_.objectKind) $($_.objectName)`` ($($_.model), $($_.changeType))" }

$titleLine = if ($kindLabel -eq 'shelveset') { "Shelveset: $reviewId" } else { "Changeset: $Changeset" }

@"
# Review: $reviewId

Kind: $kindLabel
$titleLine
Owner: $reviewOwner
Comment: $reviewComment
Files: $($changes.Count)
Models: $($summary.models -join ', ')

## Changed objects

$($objects -join "`n")

## Layout

- ``base/``        - version immediately before the change
- ``after/``       - shelved content, or the committed changeset content
- ``changes.diff`` - unified diff, base -> after
- ``manifest.json`` - structured file list

## Prompt

Review the changes in ``changes.diff``. For each object above, use the d365fo MCP
tools to check existing CoC wrappers, usages, and extension strategy before
commenting. Full file context is in ``base/`` and ``after/``.
"@ | Set-Content (Join-Path $ReviewDir 'REVIEW.md') -Encoding UTF8

Write-Host "`nReady: $ReviewDir" -ForegroundColor Green
