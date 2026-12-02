<#
.SYNOPSIS
    Cuts release branches in a set of Azure DevOps repos at a configured day and time.

.DESCRIPTION
    Works out the most recent scheduled cut moment from the config, names the release branch
    for it, and creates that branch in every configured repo that does not have one yet.

    Meant to be polled - for example hourly from a pipeline. The cut time lives in the config,
    not in the pipeline, so a run before the cut moment, or after the branch exists, changes
    nothing. A repo whose branch is missing for longer than releaseBranch.schedule.catchUpHours after the cut
    is reported as missed instead of being cut late.

    Nothing about the organization, project, repositories, naming or timing is built in: all of
    it comes from the shared instance config passed in -ConfigPath. See README.md for the keys.

    Authenticates with SYSTEM_ACCESSTOKEN when running in Azure Pipelines, otherwise with the
    Azure CLI. The identity needs Read and Create branch on every configured repo.

.PARAMETER ConfigPath
    Path to the shared instance config: train naming, repositories, and the schedule in its
    releaseBranch section.

.PARAMETER Now
    Moment to evaluate the schedule at, instead of the current time - for testing. A value
    without a UTC offset is read in the config's time zone.

.PARAMETER Force
    Cut a missing branch even when the cut is older than releaseBranch.schedule.catchUpHours. Existing
    branches are still left alone.

.EXAMPLE
    .\New-ReleaseBranch.ps1 -ConfigPath ..\configs\example.json -WhatIf

.EXAMPLE
    .\New-ReleaseBranch.ps1 -ConfigPath ..\configs\example.json -Now '2026-11-26 15:30' -WhatIf

.EXAMPLE
    .\New-ReleaseBranch.ps1 -ConfigPath ..\configs\example.json -Force

.NOTES
    Requirements: Windows PowerShell 5.1 or PowerShell 7+. No modules. Azure CLI for local
    runs; in Azure Pipelines map SYSTEM_ACCESSTOKEN into the step's env.
#>
#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param (
    [Parameter(Mandatory)]
    [string]$ConfigPath,

    [Parameter()]
    [Nullable[datetime]]$Now = $null,

    [Parameter()]
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Azure DevOps' well-known Entra application id, used as the token scope.
$script:AdoScope = '499b84ac-1321-427f-aa17-267ca6975798/.default'
$script:ZeroId   = '0000000000000000000000000000000000000000'
$script:Token    = $null
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture

function Get-Prop($Object, [string] $Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value) { return $Default }
    return $p.Value
}

function Get-AdoToken {
    # An Azure Pipelines run supplies the build identity's token; operators use the Azure CLI.
    if ($env:SYSTEM_ACCESSTOKEN) {
        Write-Verbose 'Using SYSTEM_ACCESSTOKEN from the pipeline environment.'
        return $env:SYSTEM_ACCESSTOKEN
    }
    try {
        $raw = & az account get-access-token --scope $script:AdoScope --query accessToken -o tsv
    } catch {
        throw ("Azure CLI token request failed: {0}. Run: az login --scope {1}" -f $_.Exception.Message, $script:AdoScope)
    }
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) {
        throw ("Could not acquire an Azure DevOps token. Run: az login --scope {0}" -f $script:AdoScope)
    }
    return ([string]$raw).Trim()
}

# The organization comes from the config (collectionUri, or organization as shorthand for
# dev.azure.com), else from the pipeline that is running the script.
function Resolve-CollectionUri($Config) {
    $uri = [string](Get-Prop $Config 'collectionUri' '')
    if (-not $uri) {
        $org = [string](Get-Prop $Config 'organization' '')
        if ($org) { $uri = 'https://dev.azure.com/' + [uri]::EscapeDataString($org) }
    }
    if (-not $uri) { $uri = [string]$env:SYSTEM_COLLECTIONURI }
    if (-not $uri) {
        throw 'No organization. Set collectionUri or organization in the config, or run inside Azure Pipelines.'
    }
    return $uri.TrimEnd('/')
}

function Invoke-Ado {
    param(
        [Parameter(Mandatory = $true)][string] $Path,
        [hashtable] $Query = @{},
        [ValidateSet('Get', 'Post')][string] $Method = 'Get',
        [string] $Body
    )
    if (-not $script:Token) { $script:Token = Get-AdoToken }

    $pairs = @()
    foreach ($key in $Query.Keys) {
        $pairs += ('{0}={1}' -f $key, [uri]::EscapeDataString([string]$Query[$key]))
    }
    $url = '{0}/{1}/_apis/{2}?{3}' -f $script:CollectionUri, $script:ProjectSegment, $Path, ($pairs -join '&')

    $headers = @{ Authorization = ('Bearer ' + $script:Token) }
    if ($Method -eq 'Post') {
        # UTF-8 bytes, not a string: a BOM or a re-encode here is rejected as a malformed body.
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $resp = Invoke-WebRequest -Uri $url -Headers $headers -UseBasicParsing -Method Post `
                                  -ContentType 'application/json' -Body $bytes
    } else {
        $resp = Invoke-WebRequest -Uri $url -Headers $headers -UseBasicParsing -Method Get
    }
    return ($resp.Content | ConvertFrom-Json)
}

# Splits a naming template such as 'release/{train}' around one placeholder.
function Split-Template([string] $Template, [string] $Placeholder, [string] $Key) {
    $i = $Template.IndexOf($Placeholder)
    if ($i -lt 0) { throw ("{0} '{1}' must contain {2}." -f $Key, $Template, $Placeholder) }
    return @($Template.Substring(0, $i), $Template.Substring($i + $Placeholder.Length))
}

# ISO-8601 week number. .NET's System.Globalization.ISOWeek does not exist in Windows
# PowerShell 5.1, so this is the standard by-hand form: the week containing the Thursday of
# this date's week, which also gives the correct week-year across a new year.
function Get-IsoWeekTrain([datetime] $Date) {
    $day = [int]$script:Invariant.Calendar.GetDayOfWeek($Date)
    if ($day -eq 0) { $day = 7 }
    $thursday = $Date.AddDays(4 - $day)
    $week = [math]::Floor(($thursday.DayOfYear - 1) / 7) + 1
    return ('{0}.{1}' -f $thursday.Year, $week.ToString('00'))
}

function Get-Monday([datetime] $Date) {
    return $Date.Date.AddDays(-(((([int]$Date.DayOfWeek) + 6) % 7)))
}

# pwsh 7's ConvertFrom-Json turns ISO date strings into DateTime; Windows PowerShell leaves them
# as strings. Accept both.
function ConvertTo-ConfigDate($Value, [string] $Key) {
    if ($Value -is [datetime]) { return $Value.Date }
    try {
        return [datetime]::ParseExact([string]$Value, 'yyyy-MM-dd', $script:Invariant)
    } catch {
        throw ("{0} '{1}' is not a yyyy-MM-dd date." -f $Key, $Value)
    }
}

function Get-TimeZone([string] $Id) {
    try {
        return [System.TimeZoneInfo]::FindSystemTimeZoneById($Id)
    } catch {
        throw ("Time zone '{0}' not found. Use a Windows id such as 'GMT Standard Time' - it works on every platform, while IANA ids such as 'Europe/London' need PowerShell 7." -f $Id)
    }
}

# The most recent scheduled cut at or before the given moment, in the schedule's time zone:
# the configured weekday and time, stepping back a week at a time past any week that is not on
# the interval.
function Get-LastCut($Schedule, [datetime] $NowUtc) {
    $nowLocal = [datetime]::SpecifyKind([System.TimeZoneInfo]::ConvertTimeFromUtc($NowUtc, $Schedule.TimeZone), 'Unspecified')
    $back     = ((([int]$nowLocal.DayOfWeek) - ([int]$Schedule.DayOfWeek)) + 7) % 7
    $date     = $nowLocal.Date.AddDays(-$back)

    for ($i = 0; $i -lt 60; $i++) {
        $local = $date.Add($Schedule.Time)
        $onInterval = $true
        if ($Schedule.IntervalWeeks -gt 1) {
            $weeks = [int](($date - $Schedule.AnchorDate).TotalDays / 7)
            $onInterval = ((($weeks % $Schedule.IntervalWeeks) + $Schedule.IntervalWeeks) % $Schedule.IntervalWeeks) -eq 0
        }
        if ($local -le $nowLocal -and $onInterval) {
            # A cut time inside a spring-forward gap does not exist; take the first moment after it.
            while ($Schedule.TimeZone.IsInvalidTime($local)) { $local = $local.AddMinutes(30) }
            return [pscustomobject]@{
                Date  = $date
                Local = $local
                Utc   = [System.TimeZoneInfo]::ConvertTimeToUtc($local, $Schedule.TimeZone)
            }
        }
        $date = $date.AddDays(-7)
    }
    throw 'No scheduled cut found in the last 60 weeks - check schedule.'
}

# Fills {train}, {sprint}, {sprintWeek} and {date:<format>} in a branch template. The train
# date is the cut date moved on by trainOffsetWeeks, so a branch cut ahead of its ship week is
# named after the week it ships.
function Expand-BranchTemplate([string] $Template, [datetime] $CutDate, [string] $Key) {
    $trainDate = $CutDate.AddDays(7 * $script:TrainOffsetWeeks)
    $text = $Template.Replace('{train}', (Get-IsoWeekTrain $trainDate))

    if ($text.Contains('{sprint}') -or $text.Contains('{sprintWeek}')) {
        if (-not $script:Sprint) { throw ("{0} uses {{sprint}} or {{sprintWeek}}, but the config has no sprint block." -f $Key) }
        $weeks  = [int](((Get-Monday $trainDate) - $script:Sprint.AnchorMonday).TotalDays / 7)
        $len    = $script:Sprint.LengthWeeks
        $number = $script:Sprint.AnchorNumber + [int][math]::Floor($weeks / $len)
        $week   = ((($weeks % $len) + $len) % $len) + 1
        $text = $text.Replace('{sprint}', [string]$number).Replace('{sprintWeek}', [string]$week)
    }

    $text = [regex]::Replace($text, '\{date:([^}]+)\}', { param($m) $CutDate.ToString($m.Groups[1].Value, $script:Invariant) })
    $left = [regex]::Match($text, '\{[^}]*\}')
    if ($left.Success) { throw ("{0} has an unknown token {1}." -f $Key, $left.Value) }
    return $text
}

function Get-Refs([string] $RepoId, [string] $Filter) {
    $refs = Invoke-Ado -Path ('git/repositories/{0}/refs' -f $RepoId) -Query @{
        'filter'      = $Filter
        'api-version' = '7.1'
    }
    return @(Get-Prop $refs 'value' @())
}

function New-Result([string] $Repo, [string] $Result, [string] $Commit = '', [string] $Detail = '') {
    return [pscustomobject]@{ Repo = $Repo; Result = $Result; Commit = $Commit; Detail = $Detail }
}

# One repo: leave it alone when the train already has a branch, report a missed cut when the
# catch-up window has passed, otherwise branch from the head of the source branch.
function Invoke-RepoCut($RepoConfig, [string] $Branch, [string] $ExistingPrefix, [double] $HoursLate) {
    $name = [string](Get-Prop $RepoConfig 'name' '')
    try {
        $repo = Invoke-Ado -Path ('git/repositories/{0}' -f [uri]::EscapeDataString($name)) -Query @{ 'api-version' = '7.1' }

        $existing = @(Get-Refs $repo.id ('heads/' + $ExistingPrefix))
        if ($existing.Count -gt 0) {
            $names = ($existing | ForEach-Object { ([string]$_.name) -replace '^refs/heads/', '' }) -join ', '
            return (New-Result $name 'exists' '' $names)
        }

        if ($HoursLate -gt $script:CatchUpHours -and -not $Force) {
            Write-Warning ("{0}: missed the cut {1:N1} h ago and no '{2}*' branch exists. Rerun with -Force to cut it now." -f $name, $HoursLate, $ExistingPrefix)
            return (New-Result $name 'missed' '' ('{0:N1} h late' -f $HoursLate))
        }

        $source = [string](Get-Prop $RepoConfig 'releaseSourceBranch' (Get-Prop $repo 'defaultBranch' ''))
        if (-not $source) { throw 'the repo has no default branch; set releaseSourceBranch' }
        $source = $source -replace '^refs/heads/', ''
        $head = @(Get-Refs $repo.id ('heads/' + $source) | Where-Object { $_.name -eq ('refs/heads/' + $source) }) | Select-Object -First 1
        if (-not $head) { throw ("source branch '{0}' not found" -f $source) }
        $commit = [string]$head.objectId

        if (-not $PSCmdlet.ShouldProcess(("{0} at {1} ({2})" -f $name, $source, $commit.Substring(0, 8)), ("Create branch {0}" -f $Branch))) {
            return (New-Result $name 'would create' $commit.Substring(0, 8) ('from ' + $source))
        }

        $body = ConvertTo-Json -Compress -InputObject @([ordered]@{
            name        = 'refs/heads/' + $Branch
            oldObjectId = $script:ZeroId
            newObjectId = $commit
        })
        $update = Invoke-Ado -Method Post -Body $body -Path ('git/repositories/{0}/refs' -f $repo.id) -Query @{ 'api-version' = '7.1' }
        $status = @(Get-Prop $update 'value' @()) | Select-Object -First 1
        if (-not $status -or -not (Get-Prop $status 'success' $false)) {
            throw ("ref update rejected: {0}" -f (Get-Prop $status 'updateStatus' 'no status returned'))
        }
        return (New-Result $name 'created' $commit.Substring(0, 8) ('from ' + $source))
    } catch {
        Write-Warning ("{0}: {1}" -f $name, $_.Exception.Message)
        return (New-Result $name 'failed' '' $_.Exception.Message)
    }
}

# ---------------------------------------------------------------- main

if (-not (Test-Path -LiteralPath $ConfigPath)) { throw ("Config not found: {0}" -f $ConfigPath) }
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json

$repos = @(Get-Prop $config 'repositories' @())
if ($repos.Count -eq 0) { throw 'The config lists no repositories.' }
foreach ($r in $repos) {
    if (-not (Get-Prop $r 'name')) { throw 'Every repositories entry needs a name.' }
}

# The shared instance config: repositories and train naming at the top, the schedule in this
# automation's releaseBranch section.
$trainConfig = Get-Prop $config 'train'
if (-not $trainConfig) { throw 'The config has no train block.' }
$sched = Get-Prop (Get-Prop $config 'releaseBranch') 'schedule'
if (-not $sched) { throw 'The config has no releaseBranch.schedule block.' }
try {
    $dayOfWeek = [System.DayOfWeek][Enum]::Parse([System.DayOfWeek], [string](Get-Prop $sched 'dayOfWeek' ''), $true)
} catch {
    throw ("releaseBranch.schedule.dayOfWeek '{0}' is not a day name such as Thursday." -f (Get-Prop $sched 'dayOfWeek' ''))
}
$timeText = [string](Get-Prop $sched 'time' '')
$cutTime  = [timespan]::Zero
if (-not [timespan]::TryParseExact($timeText, 'hh\:mm', $script:Invariant, [ref]$cutTime)) {
    throw ("releaseBranch.schedule.time '{0}' is not HH:mm." -f $timeText)
}
$timeZoneId = [string](Get-Prop $sched 'timeZone' '')
if (-not $timeZoneId) { throw 'releaseBranch.schedule.timeZone is required, e.g. "GMT Standard Time" or "UTC".' }
$interval = [int](Get-Prop $sched 'intervalWeeks' 1)
if ($interval -lt 1) { throw 'releaseBranch.schedule.intervalWeeks must be 1 or more.' }
$anchor = $null
if ($interval -gt 1) {
    $anchorValue = Get-Prop $sched 'anchorDate'
    if (-not $anchorValue) { throw 'releaseBranch.schedule.anchorDate is required when intervalWeeks is more than 1.' }
    $anchor = ConvertTo-ConfigDate $anchorValue 'releaseBranch.schedule.anchorDate'
    if ($anchor.DayOfWeek -ne $dayOfWeek) {
        throw ("releaseBranch.schedule.anchorDate {0:yyyy-MM-dd} is a {1}, not a {2}." -f $anchor, $anchor.DayOfWeek, $dayOfWeek)
    }
}
$schedule = [pscustomobject]@{
    DayOfWeek     = $dayOfWeek
    Time          = $cutTime
    TimeZone      = Get-TimeZone $timeZoneId
    IntervalWeeks = $interval
    AnchorDate    = $anchor
}
$script:CatchUpHours = [double](Get-Prop $sched 'catchUpHours' 24)

# Naming.
$script:TrainOffsetWeeks = [int](Get-Prop $trainConfig 'trainOffsetWeeks' 0)
$script:Sprint = $null
$sprintConfig = Get-Prop $trainConfig 'sprint'
if ($sprintConfig) {
    $length = [int](Get-Prop $sprintConfig 'lengthWeeks' 0)
    if ($length -lt 1) { throw 'train.sprint.lengthWeeks must be 1 or more.' }
    $script:Sprint = [pscustomobject]@{
        AnchorMonday = Get-Monday (ConvertTo-ConfigDate (Get-Prop $sprintConfig 'anchorDate') 'train.sprint.anchorDate')
        AnchorNumber = [int](Get-Prop $sprintConfig 'anchorNumber' 1)
        LengthWeeks  = $length
    }
}
$branchTemplate = [string](Get-Prop $trainConfig 'branchName' '')
if (-not $branchTemplate) { throw 'train.branchName is required, e.g. "release/{train}".' }
# What counts as "already cut": by default everything up to {train}, so a hand-cut branch with a
# different suffix for the same train also counts.
$prefixTemplate = [string](Get-Prop $trainConfig 'existingBranchPrefix' '')
if (-not $prefixTemplate) {
    $prefixTemplate = $branchTemplate
    if ($branchTemplate.Contains('{train}')) { $prefixTemplate = (Split-Template $branchTemplate '{train}' 'train.branchName')[0] + '{train}' }
}

# The moment being evaluated, then the cut it falls after.
if ($null -eq $Now) {
    $nowUtc = [datetime]::UtcNow
} elseif ($Now.Kind -eq 'Utc') {
    $nowUtc = $Now
} elseif ($Now.Kind -eq 'Local') {
    $nowUtc = $Now.ToUniversalTime()
} else {
    $nowUtc = [System.TimeZoneInfo]::ConvertTimeToUtc($Now, $schedule.TimeZone)
}
$cut       = Get-LastCut $schedule $nowUtc
$branch    = Expand-BranchTemplate $branchTemplate $cut.Date 'train.branchName'
$prefix    = Expand-BranchTemplate $prefixTemplate $cut.Date 'train.existingBranchPrefix'
$hoursLate = ($nowUtc - $cut.Utc).TotalHours

# Resolved only now, so a config error above is reported before any Azure DevOps call.
$script:CollectionUri = Resolve-CollectionUri $config
$project = [string](Get-Prop $config 'project' $env:SYSTEM_TEAMPROJECT)
if (-not $project) { throw 'No project. Set project in the config, or run inside Azure Pipelines.' }
$script:ProjectSegment = [uri]::EscapeDataString($project)

Write-Host ("Last scheduled cut: {0} {1:dd MMM yyyy HH:mm} {2} ({3:yyyy-MM-dd HH:mm} UTC), {4:N1} h ago." -f `
            $cut.Local.DayOfWeek, $cut.Local, $timeZoneId, $cut.Utc, $hoursLate) -ForegroundColor Cyan
Write-Host ("Branch: {0}  (already cut if any branch starts with '{1}')" -f $branch, $prefix) -ForegroundColor Cyan

$results = @()
foreach ($r in $repos) {
    $results += Invoke-RepoCut $r $branch $prefix $hoursLate
}

Write-Host ($results | Format-Table Repo, Result, Commit, Detail -AutoSize | Out-String)

# Lets a downstream pipeline (the release manifest) trigger only on runs that changed something.
if ($env:TF_BUILD -and @($results | Where-Object { $_.Result -eq 'created' }).Count -gt 0) {
    Write-Host '##vso[build.addbuildtag]release-flow-changed'
}

$failed = @($results | Where-Object { $_.Result -eq 'failed' })
if ($failed.Count -gt 0) {
    throw ("{0} of {1} repo(s) failed: {2}" -f $failed.Count, $results.Count, (($failed | ForEach-Object { $_.Repo }) -join ', '))
}
