#Requires -Version 7.0
<#
.SYNOPSIS
    Pulls full Azure DevOps context for a work item (bug/task/PBI) into an
    analysis folder: work item detail, comments, revision history, every
    linked TFVC changeset (with base/after diffs), the AOT objects those
    changesets touch, and — for each touched object — the prior changeset
    history and the work items that produced those prior changes.

.DESCRIPTION
    Read-only. Uses the Azure DevOps REST API and the SAME DPAPI-encrypted PAT
    used by Get-ShelvesetForReview.ps1 (stored at
    $env:USERPROFILE\.d365fo-review\pat.xml). Does not touch the workspace,
    does not unshelve/get, does not write to PackagesLocalDirectory.

    Output is purely for a later analysis/review skill to consume — this
    script does not itself diagnose or propose anything.

.EXAMPLE
    .\Get-AdoIssueContext.ps1 -WorkItemId 45213 -Organization contoso -Project MyProject

.EXAMPLE
    # Fewer/faster: skip full diffs for historical (non-linked) changesets
    .\Get-AdoIssueContext.ps1 -WorkItemId 45213 -Organization contoso -Project MyProject -HistoryDepth 0

.EXAMPLE
    # One-time, shared with Get-ShelvesetForReview.ps1
    .\Get-ShelvesetForReview.ps1 -SetCredential -Organization contoso
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$WorkItemId,                 # accepts a bare id or a work item URL

    [string]$OutputRoot   = 'C:\Reviews',

    # How many *prior, not-already-linked* changesets per touched object get
    # full base/after diffs fetched (most recent first). Metadata for up to
    # -HistoryLookback changesets is always listed regardless of this value.
    [int]$HistoryDepth    = 3,

    # Max prior changesets to list (metadata only) per touched object.
    [int]$HistoryLookback = 30,

    [switch]$NoDiff,

    # Set these two for your Azure DevOps org/project, or pass them explicitly
    # on every call: -Organization <org> -Project <project>
    [string]$Organization = '',
    [string]$Project      = '',
    [string]$ApiVersion   = '7.1'
)

$ErrorActionPreference = 'Stop'
$CredPath = Join-Path $env:USERPROFILE '.d365fo-review\pat.xml'

if (-not $Organization -or -not $Project) {
    throw "Pass -Organization <org> -Project <project>, or edit their defaults " +
          "near the top of this script for your Azure DevOps org/project."
}

# ---------------------------------------------------------------- credential --

if (-not (Test-Path $CredPath)) {
    throw "No stored PAT. Run: & `".\Get-ShelvesetForReview.ps1`" -SetCredential " +
          "(shared credential store used by both scripts)."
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

function Save-ChangesetFiles {
    <#
      Fetches every changed file in $ChangesetId into $Destination\base and
      $Destination\after, mirroring the AOT shape. Returns the per-file
      manifest array (same shape as Get-ShelvesetForReview.ps1 produces).
    #>
    param([int]$ChangesetId, [string]$Destination)

    $AfterDir = Join-Path $Destination 'after'
    $BaseDir  = Join-Path $Destination 'base'
    foreach ($d in @($AfterDir, $BaseDir)) {
        if (Test-Path $d) { Remove-Item $d -Recurse -Force }
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }

    $rawChanges = (Invoke-Ado "$Base/$Project/_apis/tfvc/changesets/$ChangesetId/changes?`$top=1000&api-version=$ApiVersion").value
    if ($null -eq $rawChanges) { throw "Could not read changes for changeset $ChangesetId." }

    foreach ($c in $rawChanges) {
        $path  = $c.item.path
        $facts = Get-AotFacts $path
        $type  = $c.changeType

        $rel = if ($facts.IsAot) {
            Join-Path (Join-Path $facts.Model "Ax$($facts.Kind)") "$($facts.Name).xml"
        } else {
            ($path -replace '^\$/', '') -replace '/', '\'
        }

        $afterOk = $false
        $baseOk  = $false

        if ($type -notmatch 'delete') {
            try {
                Save-Item -ServerPath $path -VersionType 'changeset' -Version "$ChangesetId" `
                          -Destination (Join-Path $AfterDir $rel)
                $afterOk = $true
            } catch { Write-Warning "after fetch failed: $path @ $ChangesetId -- $_" }
        }
        if ($type -notmatch 'add') {
            try {
                Save-Item -ServerPath $path -VersionType 'changeset' -Version "$($ChangesetId - 1)" `
                          -Destination (Join-Path $BaseDir $rel)
                $baseOk = $true
            } catch { Write-Warning "base fetch failed: $path @ $($ChangesetId - 1) -- $_" }
        }

        [pscustomobject]@{
            changeType   = $type
            serverPath   = $path
            relativePath = $rel
            package      = $facts.Package
            model        = $facts.Model
            objectKind   = $facts.Kind
            objectName   = $facts.Name
            afterFetched = $afterOk
            baseFetched  = $baseOk
        }
    }
}

function Get-ChangesetWorkItems {
    param([int]$ChangesetId)
    try {
        (Invoke-Ado "$Base/$Project/_apis/tfvc/changesets/$ChangesetId/workItems?api-version=$ApiVersion").value
    } catch {
        Write-Warning "could not read work items for changeset $ChangesetId -- $_"
        @()
    }
}

# --------------------------------------------------------------- resolve WI --

$WorkItemId = ($WorkItemId -replace '.*/_workitems/edit/', '') -replace '\D', ''
if (-not $WorkItemId) { throw "Could not parse a work item id from the -WorkItemId value given." }

Write-Host "Fetching work item $WorkItemId..." -ForegroundColor Cyan
$wi = Invoke-Ado "$Base/$Project/_apis/wit/workitems/$WorkItemId`?`$expand=all&api-version=$ApiVersion"

$comments = try {
    (Invoke-Ado "$Base/$Project/_apis/wit/workItems/$WorkItemId/comments?api-version=7.1-preview.3").comments
} catch { Write-Warning "comments fetch failed -- $_"; @() }

$revisions = try {
    (Invoke-Ado "$Base/$Project/_apis/wit/workitems/$WorkItemId/revisions?api-version=$ApiVersion").value
} catch { Write-Warning "revisions fetch failed -- $_"; @() }

$title = $wi.fields.'System.Title'
$type  = $wi.fields.'System.WorkItemType'
$state = $wi.fields.'System.State'

Write-Host "  [$type #$WorkItemId] $title ($state)" -ForegroundColor Green

# Linked TFVC changesets, from ArtifactLink relations.
$linkedChangesetIds = @(
    $wi.relations |
        Where-Object { $_.rel -eq 'ArtifactLink' -and $_.url -match 'VersionControl%2FChangeset%2F(\d+)' } |
        ForEach-Object { [int]$Matches[1] } |
        Sort-Object -Unique
)

Write-Host "  Linked changesets: $($linkedChangesetIds -join ', ')" -ForegroundColor Cyan

# ------------------------------------------------------------------- output --

$ReviewDir       = Join-Path $OutputRoot ("WorkItem_$WorkItemId")
$ChangesetsDir   = Join-Path $ReviewDir 'linked-changesets'
$ObjHistoryDir   = Join-Path $ReviewDir 'object-history'

foreach ($d in @($ReviewDir, $ChangesetsDir, $ObjHistoryDir)) {
    if (Test-Path $d) { Remove-Item $d -Recurse -Force }
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}

$wi        | ConvertTo-Json -Depth 12 | Set-Content (Join-Path $ReviewDir 'workitem.json')  -Encoding UTF8
$comments  | ConvertTo-Json -Depth 12 | Set-Content (Join-Path $ReviewDir 'comments.json')  -Encoding UTF8
$revisions | ConvertTo-Json -Depth 12 | Set-Content (Join-Path $ReviewDir 'revisions.json') -Encoding UTF8

# ------------------------------------------------------- linked changesets --

$allTouchedObjects = @{}   # key: "Model|Kind|Name" -> representative serverPath
$linkedManifests    = @()

foreach ($csId in $linkedChangesetIds) {
    Write-Host "Fetching linked changeset $csId..." -ForegroundColor Cyan
    $csMeta = Invoke-Ado "$Base/_apis/tfvc/changesets/$csId`?api-version=$ApiVersion"
    $csDir  = Join-Path $ChangesetsDir "$csId"
    New-Item -ItemType Directory -Path $csDir -Force | Out-Null

    $fileManifest = Save-ChangesetFiles -ChangesetId $csId -Destination $csDir
    $csWorkItems  = Get-ChangesetWorkItems -ChangesetId $csId

    foreach ($f in ($fileManifest | Where-Object objectName)) {
        $key = "$($f.model)|$($f.objectKind)|$($f.objectName)"
        if (-not $allTouchedObjects.ContainsKey($key)) {
            $allTouchedObjects[$key] = $f.serverPath
        }
    }

    $csSummary = [pscustomobject]@{
        changesetId  = $csId
        author       = $csMeta.author.uniqueName
        createdDate  = $csMeta.createdDate
        comment      = $csMeta.comment
        fileCount    = $fileManifest.Count
        workItems    = @($csWorkItems | ForEach-Object { [pscustomobject]@{ id = $_.id; url = $_.url } })
        files        = @($fileManifest)
    }
    $csSummary | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $csDir 'manifest.json') -Encoding UTF8

    if (-not $NoDiff -and (Get-Command git -ErrorAction SilentlyContinue)) {
        Push-Location $csDir
        git diff --no-index --no-color base after 2>$null | Set-Content 'changes.diff' -Encoding UTF8
        Pop-Location
    }

    $linkedManifests += $csSummary
}

# -------------------------------------------------- broader object history --
# For every AOT object touched by a linked changeset, list its prior
# changeset history (older modifications) and who/what raised them.

$objectHistorySummaries = @()

foreach ($key in $allTouchedObjects.Keys) {
    $parts       = $key -split '\|'
    $model, $kind, $name = $parts[0], $parts[1], $parts[2]
    $serverPath  = $allTouchedObjects[$key]

    Write-Host "Searching history for $kind $name ($model)..." -ForegroundColor Cyan

    $histUri = "$Base/$Project/_apis/tfvc/changesets" +
               "?searchCriteria.itemPath=$([uri]::EscapeDataString($serverPath))" +
               "&`$top=$HistoryLookback&api-version=$ApiVersion"

    $priorChangesets = try { (Invoke-Ado $histUri).value } catch {
        Write-Warning "history search failed for $serverPath -- $_"
        @()
    }

    # Exclude changesets already fetched as directly-linked.
    $priorOnly = @($priorChangesets | Where-Object { $linkedChangesetIds -notcontains $_.changesetId })

    $safeName   = ($name -replace '[^\w\.\-]', '_')
    $objDir     = Join-Path $ObjHistoryDir "$($model)_$($kind)_$safeName"
    New-Item -ItemType Directory -Path $objDir -Force | Out-Null

    $priorEntries = @()
    $depthLeft    = $HistoryDepth

    foreach ($pc in $priorOnly) {
        $pcWorkItems = Get-ChangesetWorkItems -ChangesetId $pc.changesetId

        $entry = [pscustomobject]@{
            changesetId  = $pc.changesetId
            author       = $pc.author.uniqueName
            createdDate  = $pc.createdDate
            comment      = $pc.comment
            workItems    = @($pcWorkItems | ForEach-Object { [pscustomobject]@{ id = $_.id; url = $_.url } })
            diffFetched  = $false
        }

        if ($depthLeft -gt 0) {
            $diffDir = Join-Path $objDir "history\$($pc.changesetId)"
            try {
                Save-ChangesetFiles -ChangesetId $pc.changesetId -Destination $diffDir | Out-Null
                if (-not $NoDiff -and (Get-Command git -ErrorAction SilentlyContinue)) {
                    Push-Location $diffDir
                    git diff --no-index --no-color base after 2>$null | Set-Content 'changes.diff' -Encoding UTF8
                    Pop-Location
                }
                $entry.diffFetched = $true
                $depthLeft--
            } catch { Write-Warning "diff fetch failed for prior changeset $($pc.changesetId) -- $_" }
        }

        $priorEntries += $entry
    }

    $objSummary = [pscustomobject]@{
        model            = $model
        objectKind       = $kind
        objectName       = $name
        serverPath       = $serverPath
        priorChangesets  = @($priorEntries)
        lookbackApplied  = $HistoryLookback
        diffsFetched     = @($priorEntries | Where-Object diffFetched).Count
    }
    $objSummary | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $objDir 'history.json') -Encoding UTF8

    $objectHistorySummaries += $objSummary
}

# --------------------------------------------------------------- manifest --

$manifest = [pscustomobject]@{
    workItemId        = [int]$WorkItemId
    title             = $title
    type              = $type
    state             = $state
    project           = $Project
    retrievedAt       = (Get-Date).ToString('o')
    linkedChangesets  = @($linkedManifests | ForEach-Object {
        [pscustomobject]@{ id = $_.changesetId; author = $_.author; date = $_.createdDate; comment = $_.comment; fileCount = $_.fileCount }
    })
    touchedObjects    = @($objectHistorySummaries | ForEach-Object {
        [pscustomobject]@{ model = $_.model; kind = $_.objectKind; name = $_.objectName; priorChangesetCount = $_.priorChangesets.Count; diffsFetched = $_.diffsFetched }
    })
}
$manifest | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $ReviewDir 'manifest.json') -Encoding UTF8

# ------------------------------------------------------------------ SUMMARY --

$objLines = $objectHistorySummaries | ForEach-Object {
    "- ``$($_.objectKind) $($_.objectName)`` ($($_.model)) — $($_.priorChangesets.Count) prior changeset(s), $($_.diffsFetched) with full diff"
}
$csLines = $linkedManifests | ForEach-Object {
    "- Changeset $($_.changesetId) by $($_.author) ($($_.createdDate)): $($_.comment)"
}

@"
# ADO Context: Work Item $WorkItemId

Type: $type
Title: $title
State: $state

## Linked changesets

$($csLines -join "`n")

## Touched objects & prior history

$($objLines -join "`n")

## Layout

- ``workitem.json``       - full work item fields + relations (\$expand=all)
- ``comments.json``       - discussion thread
- ``revisions.json``      - full field-level revision history
- ``manifest.json``       - structured rollup of everything below
- ``linked-changesets\<id>\`` - manifest.json, changes.diff, base/, after/ for each changeset linked to this work item
- ``object-history\<Model>_<Kind>_<Name>\history.json`` - prior changesets touching that object (author, date, comment, associated work items), plus base/after diffs under ``history\<changesetId>\`` for the $HistoryDepth most recent

## Prompt

This is raw ADO context only — no diagnosis performed. Hand this folder to the
D365FO analysis/review skill along with the D365FO MCP tools to determine root
cause, probability, fix, and test scope.
"@ | Set-Content (Join-Path $ReviewDir 'SUMMARY.md') -Encoding UTF8

Write-Host "`nReady: $ReviewDir" -ForegroundColor Green
