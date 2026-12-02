<#
.SYNOPSIS
    Generates a "components being released" markdown table for an Azure DevOps dashboard.

.DESCRIPTION
    Resolves every component in a config file for a release train and writes the markdown a
    dashboard Markdown widget renders: a table of standalone components, then one section and
    table per group. Versions, links and deployment status are read from Azure DevOps, so
    nothing is typed by hand.

    Nothing about the organization, project, repositories or naming conventions is built in:
    all of it comes from the config file passed in -ConfigPath. See README.md for the keys.

    Each row carries two links: the Version cell points at the source (branch, tag or build),
    the Status cell at the release deploying it.

    Authenticates with SYSTEM_ACCESSTOKEN when running in Azure Pipelines, otherwise with the
    Azure CLI. The identity needs read access to Code, Build and Release, and Edit on the
    dashboard to publish.

.PARAMETER ConfigPath
    Path to the config file describing the organization, conventions, dashboard targets and
    components.

.PARAMETER Train
    Release train to resolve, for example 2026.46. Pass 'auto' to detect it from the release
    branches of the config's trainSourceRepo, using its trainAutoDetect strategy.

.PARAMETER PublishFile
    Publish this already-generated markdown file to the widget and stop. Nothing is resolved.

.PARAMETER Target
    'current' or 'previous'. Picks the train auto-detection resolves and the dashboard target
    in the config's targets object.

.PARAMETER OutFile
    Markdown file to write. Defaults to release-components.md (or
    release-components-previous.md for -Target previous) beside this script.

.PARAMETER Compare
    Also diff the generated markdown against the dashboard widget.

.PARAMETER Publish
    Write the markdown straight into the dashboard widget, so the dashboard updates without
    the manifest being committed. Requires the widget to be in inline mode.

.PARAMETER DashboardId
    Dashboard GUID. Overrides the config target's dashboardId.

.PARAMETER WidgetId
    Markdown widget GUID. Overrides the config target's widgetId.

.EXAMPLE
    .\New-ReleaseManifest.ps1 -ConfigPath .\configs\example.json -Train 2026.46

.EXAMPLE
    .\New-ReleaseManifest.ps1 -ConfigPath .\configs\example.json -Train auto -Compare

.EXAMPLE
    .\New-ReleaseManifest.ps1 -ConfigPath .\configs\example.json -Train auto -Publish -WhatIf

.NOTES
    Requirements: Windows PowerShell 5.1 or PowerShell 7+. No modules. Azure CLI for local
    runs; in Azure Pipelines map SYSTEM_ACCESSTOKEN into the step's env.
#>
#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Generate')]
param (
    [Parameter(Mandatory)]
    [string]$ConfigPath,

    # Generate mode: resolve a train and write the manifest.
    [Parameter(Mandatory, ParameterSetName = 'Generate')]
    [string]$Train,

    # Publish mode: send an already-generated manifest to the widget and stop.
    [Parameter(Mandatory, ParameterSetName = 'Publish')]
    [string]$PublishFile,

    [Parameter()]
    [ValidateSet('current', 'previous')]
    [string]$Target = 'current',

    [Parameter(ParameterSetName = 'Generate')]
    [string]$OutFile = '',

    [Parameter(ParameterSetName = 'Generate')]
    [switch]$Compare,

    [Parameter(ParameterSetName = 'Generate')]
    [switch]$Publish,

    [Parameter()]
    [string]$DashboardId = '',

    [Parameter()]
    [string]$WidgetId = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Azure DevOps' well-known Entra application id, used as the token scope.
$script:AdoScope = '499b84ac-1321-427f-aa17-267ca6975798/.default'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$defaultOut = 'release-components.md'
if ($Target -eq 'previous') { $defaultOut = 'release-components-previous.md' }
if (-not $OutFile) { $OutFile = Join-Path $scriptDir $defaultOut }

$script:Token    = $null
$script:Warnings = New-Object System.Collections.ArrayList

function Add-Warn([string] $Message) {
    [void]$script:Warnings.Add($Message)
    Write-Warning $Message
}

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

# Classic release APIs live on a separate host for Azure DevOps Services; Server serves them
# from the collection itself.
function Get-ReleaseCollectionUri([string] $CollectionUri) {
    $hostName = ([uri]$CollectionUri).Host
    if ($hostName -eq 'dev.azure.com') {
        return ($CollectionUri -replace '^https://dev\.azure\.com', 'https://vsrm.dev.azure.com')
    }
    if ($hostName -like '*.visualstudio.com' -and $hostName -notlike '*.vsrm.visualstudio.com') {
        return ($CollectionUri -replace '\.visualstudio\.com', '.vsrm.visualstudio.com')
    }
    return $CollectionUri
}

function Invoke-Ado {
    param(
        [Parameter(Mandatory = $true)][string] $Path,
        [hashtable] $Query = @{},
        [switch] $Vsrm,
        [string] $Team,
        [string] $ContinuationToken,
        [ValidateSet('Get', 'Patch')][string] $Method = 'Get',
        [string] $Body
    )
    if (-not $script:Token) { $script:Token = Get-AdoToken }

    $base = $script:CollectionUri
    if ($Vsrm) { $base = $script:ReleaseCollectionUri }

    $scope = $script:ProjectSegment
    if ($Team) { $scope += '/' + [uri]::EscapeDataString($Team) }

    $pairs = @()
    foreach ($key in $Query.Keys) {
        $pairs += ('{0}={1}' -f $key, [uri]::EscapeDataString([string]$Query[$key]))
    }
    if ($ContinuationToken) {
        $pairs += ('continuationToken={0}' -f [uri]::EscapeDataString($ContinuationToken))
    }
    $url = '{0}/{1}/_apis/{2}?{3}' -f $base, $scope, $Path, ($pairs -join '&')

    $headers = @{ Authorization = ('Bearer ' + $script:Token) }
    if ($Method -eq 'Patch') {
        # UTF-8 bytes, not a string: a BOM or a re-encode here is rejected as a malformed body.
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $resp = Invoke-WebRequest -Uri $url -Headers $headers -UseBasicParsing -Method Patch `
                                  -ContentType 'application/json' -Body $bytes
    } else {
        $resp = Invoke-WebRequest -Uri $url -Headers $headers -UseBasicParsing -Method Get
    }

    $next = $null
    if ($resp.Headers -and $resp.Headers.ContainsKey('x-ms-continuationtoken')) {
        $next = @($resp.Headers['x-ms-continuationtoken'])[0]
    }
    return [pscustomobject]@{
        Data              = ($resp.Content | ConvertFrom-Json)
        ContinuationToken = $next
    }
}

function Get-DashboardWidget {
    if (-not $DashboardId -or -not $WidgetId) {
        throw ("No dashboard target for '{0}'. Set targets.{0}.dashboardId and widgetId in the config, or pass -DashboardId and -WidgetId." -f $Target)
    }
    $dash = Invoke-Ado -Team $script:DashboardTeam -Path ('dashboard/dashboards/{0}' -f $DashboardId) `
                       -Query @{ 'api-version' = '7.1-preview.3' }
    $widget = @($dash.Data.widgets | Where-Object { $_.id -eq $WidgetId }) | Select-Object -First 1
    if (-not $widget) { throw ("Widget {0} not found on dashboard {1}." -f $WidgetId, $DashboardId) }
    return [pscustomobject]@{ Dashboard = $dash.Data; Widget = $widget }
}

# Writes the markdown straight into the widget, so the dashboard updates without the manifest
# being committed. The widget must be in inline mode - if it is ever pointed at a file in a
# repo instead, its settings stop being the markdown and this will not work.
function Publish-DashboardWidget([string] $Markdown) {
    $current = Get-DashboardWidget
    $widget  = $current.Widget

    if ([string]$widget.settings -eq $Markdown) {
        Write-Host 'Dashboard widget already matches - nothing to publish.' -ForegroundColor Green
        return $false
    }

    if (-not $PSCmdlet.ShouldProcess(("widget {0} on dashboard {1}" -f $WidgetId, $DashboardId), 'Publish release manifest')) {
        return $false
    }

    $version = Get-Prop $widget 'settingsVersion' ([pscustomobject]@{ major = 1; minor = 0; patch = 0 })
    $payload = [ordered]@{
        id              = [string]$widget.id
        eTag            = [string]$widget.eTag
        name            = [string]$widget.name
        contributionId  = [string]$widget.contributionId
        position        = [ordered]@{ row = [int]$widget.position.row; column = [int]$widget.position.column }
        size            = [ordered]@{ rowSpan = [int]$widget.size.rowSpan; columnSpan = [int]$widget.size.columnSpan }
        settings        = [string]$Markdown
        settingsVersion = [ordered]@{
            major = [int](Get-Prop $version 'major' 1)
            minor = [int](Get-Prop $version 'minor' 0)
            patch = [int](Get-Prop $version 'patch' 0)
        }
        dashboard       = [ordered]@{ eTag = [string]$current.Dashboard.eTag }
    }
    $body = ConvertTo-Json -InputObject $payload -Depth 4 -Compress

    $updated = Invoke-Ado -Method Patch -Body $body -Team $script:DashboardTeam `
                          -Path ('dashboard/dashboards/{0}/widgets/{1}' -f $DashboardId, $WidgetId) `
                          -Query @{ 'api-version' = '7.1-preview.2' }
    Write-Host ("Published to the dashboard widget (eTag {0} -> {1})." -f $widget.eTag, $updated.Data.eTag) -ForegroundColor Green
    return $true
}

function Get-BuildUrl([int] $BuildId) {
    return ('{0}/{1}/_build/results?buildId={2}&view=results' -f $script:CollectionUri, $script:ProjectSegment, $BuildId)
}

function Get-ReleaseUrl([int] $ReleaseId) {
    return ('{0}/{1}/_releaseProgress?_a=release-pipeline-progress&releaseId={2}' -f $script:CollectionUri, $script:ProjectSegment, $ReleaseId)
}

function Get-RefUrl([string] $Repo, [string] $Ref) {
    # GB = branch, GT = tag
    $version = 'GB' + ($Ref -replace '^refs/heads/', '')
    if ($Ref -like 'refs/tags/*') { $version = 'GT' + ($Ref -replace '^refs/tags/', '') }
    return ('{0}/{1}/_git/{2}?version={3}' -f $script:CollectionUri, $script:ProjectSegment,
            [uri]::EscapeDataString($Repo), [uri]::EscapeDataString($version))
}

# Splits a naming template such as 'release/{train}' around one placeholder.
function Split-Template([string] $Template, [string] $Placeholder, [string] $Key) {
    $i = $Template.IndexOf($Placeholder)
    if ($i -lt 0) { throw ("{0} '{1}' must contain {2}." -f $Key, $Template, $Placeholder) }
    return @($Template.Substring(0, $i), $Template.Substring($i + $Placeholder.Length))
}

# Digit runs are zero-padded so trains sort by number: Sprint-10 after Sprint-9, not before it.
function Get-NaturalKey([string] $Text) {
    return [regex]::Replace($Text, '\d+', { param($m) $m.Value.PadLeft(10, '0') })
}

# One pass over recent releases, indexed by the repo + ref their artifact was built from.
# A release records both in artifacts[].definitionReference, which makes ref -> release
# resolvable without hardcoding a release definition per component. The repo has to be part
# of the key: two repos can cut release branches of the same name.
function Get-IndexKey([string] $Repo, [string] $Ref) {
    return (($Repo + '|' + $Ref).ToLowerInvariant())
}

function Get-ReleaseIndex([int] $LookbackDays) {
    $index = @{}
    $minCreated = (Get-Date).ToUniversalTime().AddDays(-$LookbackDays).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $token = $null
    $pages = 0
    do {
        $page = Invoke-Ado -Vsrm -Path 'release/releases' -ContinuationToken $token -Query @{
            'minCreatedTime' = $minCreated
            '$expand'        = 'artifacts,environments'
            '$top'           = 100
            'api-version'    = '7.1'
        }
        foreach ($rel in $page.Data.value) {
            foreach ($art in (Get-Prop $rel 'artifacts' @())) {
                $defRef = Get-Prop $art 'definitionReference'
                $ref    = Get-Prop (Get-Prop $defRef 'branch') 'name'
                $repo   = Get-Prop (Get-Prop $defRef 'repository') 'name'
                if (-not $ref -or -not $repo) { continue }
                $key = Get-IndexKey $repo $ref
                if (-not $index.ContainsKey($key)) { $index[$key] = New-Object System.Collections.ArrayList }
                [void]$index[$key].Add([pscustomobject]@{
                    ReleaseId    = [int]$rel.id
                    DefId        = [int]$rel.releaseDefinition.id
                    DefName      = [string]$rel.releaseDefinition.name
                    Environments = @(Get-Prop $rel 'environments' @())
                })
            }
        }
        $token = $page.ContinuationToken
        $pages++
    } while ($token -and $pages -lt 60)

    Write-Verbose ("Release index: {0} repo/ref keys over {1} page(s)." -f $index.Count, $pages)
    return $index
}

# 'live' / '3/6 live' / 'pre-prod' / 'pending', from release environments.
function Format-Status([int] $LiveCount, [int] $RegionCount, [bool] $GatePassed) {
    if ($RegionCount -gt 0 -and $LiveCount -eq $RegionCount) { return 'live' }
    if ($LiveCount -gt 0) { return ('{0}/{1} live' -f $LiveCount, $RegionCount) }
    if ($GatePassed) { return 'pre-prod' }
    return 'pending'
}

# Regions are whatever is left once the gate environment and the non-production environments
# are set aside, so a new region counts itself without a config change.
function Get-ReleaseStatus($Release) {
    $envs    = @($Release.Environments)
    $gateEnv = @($envs | Where-Object { $_.name -match $script:GateEnvPattern })
    $regions = @($envs | Where-Object {
        $_.name -notmatch $script:GateEnvPattern -and $_.name -notmatch $script:IgnoreEnvPattern
    })
    $live = @($regions | Where-Object { $_.status -eq 'succeeded' })
    $gate = (@($gateEnv | Where-Object { $_.status -eq 'succeeded' }).Count -gt 0)
    return (Format-Status $live.Count $regions.Count $gate)
}

# Newest release for a ref, preferring a pinned definition when the ref feeds more than one.
function Get-ReleaseForRef([string] $Repo, [string] $Ref, $Component) {
    $key = Get-IndexKey $Repo $Ref
    if (-not $script:ReleaseIndex.ContainsKey($key)) { return $null }
    $candidates = @($script:ReleaseIndex[$key])

    $prefer = Get-Prop $Component 'preferReleaseDefinitionId'
    if ($prefer) {
        $pinned = @($candidates | Where-Object { $_.DefId -eq [int]$prefer })
        if ($pinned.Count -gt 0) { return ($pinned | Sort-Object ReleaseId -Descending | Select-Object -First 1) }
    }

    $defs = @($candidates | Select-Object -ExpandProperty DefId -Unique)
    if ($defs.Count -gt 1) {
        $names = ($candidates | Select-Object -ExpandProperty DefName -Unique) -join ', '
        Add-Warn ("{0} '{1}' feeds {2} release definitions ({3}); taking the lowest definition id. Set preferReleaseDefinitionId to pin it." -f $Repo, $Ref, $defs.Count, $names)
    }
    return ($candidates | Sort-Object DefId, @{ Expression = 'ReleaseId'; Descending = $true } | Select-Object -First 1)
}

function Get-BuildForRef([string] $Ref) {
    $builds = Invoke-Ado -Path 'build/builds' -Query @{
        'branchName'  = $Ref
        '$top'        = 5
        'api-version' = '7.1'
    }
    return ($builds.Data.value | Sort-Object id -Descending | Select-Object -First 1)
}

function New-Row([string] $Name, [string] $Version, [string] $VersionUrl, [string] $Status, [string] $StatusUrl) {
    return [pscustomobject]@{
        Name = $Name; Version = $Version; VersionUrl = $VersionUrl; Status = $Status; StatusUrl = $StatusUrl
    }
}

function Resolve-RefComponent($Component, [string] $Ref, [string] $Version) {
    $repo    = [string](Get-Prop $Component 'repo')
    $release = Get-ReleaseForRef $repo $Ref $Component
    if ($release) {
        return New-Row ([string]$Component.name) $Version (Get-RefUrl $repo $Ref) `
                       (Get-ReleaseStatus $release) (Get-ReleaseUrl $release.ReleaseId)
    }
    $build = Get-BuildForRef $Ref
    if ($build) {
        return New-Row ([string]$Component.name) $Version (Get-RefUrl $repo $Ref) `
                       'build only' (Get-BuildUrl ([int]$build.id))
    }
    return New-Row ([string]$Component.name) $Version (Get-RefUrl $repo $Ref) 'no release' ''
}

function Get-RepoRefs([string] $Repo, [string] $Filter) {
    $refs = Invoke-Ado -Path ('git/repositories/{0}/refs' -f [uri]::EscapeDataString($Repo)) -Query @{
        'filter'      = $Filter
        'api-version' = '7.1'
    }
    return @(Get-Prop $refs.Data 'value' @())
}

# The tag name is tagFormat with {prefix} and {train} filled in and {n} the build ordinal, so
# the highest {n} is the newest tag for the train.
function Resolve-TagComponent($Component) {
    $prefix = [string](Get-Prop $Component 'tagPrefix' '')
    $repo   = [string](Get-Prop $Component 'repo')
    $format = [string](Get-Prop $Component 'tagFormat' $script:TagFormat)
    $withPrefix = $format.Replace('{prefix}', $prefix)
    [void](Split-Template $withPrefix '{train}' 'tagFormat')
    $parts = Split-Template ($withPrefix.Replace('{train}', $script:Train)) '{n}' 'tagFormat'

    $pattern = '^' + [regex]::Escape($parts[0]) + '(\d+)' + [regex]::Escape($parts[1]) + '$'
    $tags = @()
    foreach ($r in (Get-RepoRefs $repo ('tags/' + $parts[0]))) {
        $name = ([string]$r.name) -replace '^refs/tags/', ''
        $m = [regex]::Match($name, $pattern)
        if ($m.Success) { $tags += [pscustomobject]@{ Tag = $name; Ordinal = [int]$m.Groups[1].Value } }
    }
    if ($tags.Count -eq 0) {
        # Components routinely skip trains, so an absent tag is normal and the row is simply
        # omitted. A format that matches NO tags at all is not normal: that is a mistyped
        # tagPrefix or tagFormat, and it warns instead of vanishing quietly.
        $stem = $withPrefix.Substring(0, [math]::Min($withPrefix.IndexOf('{train}'), $withPrefix.IndexOf('{n}')))
        if (@(Get-RepoRefs $repo ('tags/' + $stem)).Count -eq 0) {
            Add-Warn ("No tag starting '{0}' exists in {1} - check tagPrefix / tagFormat." -f $stem, $repo)
            return (New-Row ([string]$Component.name) '**UNRESOLVED**' '' '' '')
        }
        Write-Verbose ("{0}: nothing tagged for train {1}; omitted." -f ([string]$Component.name), $script:Train)
        return $null
    }
    $newest = ($tags | Sort-Object Ordinal -Descending | Select-Object -First 1).Tag
    return Resolve-RefComponent $Component ('refs/tags/' + $newest) $newest
}

function Resolve-BranchComponent($Component) {
    $repo   = [string](Get-Prop $Component 'repo')
    $prefix = $script:TrainBranchPattern.Replace('{train}', $script:Train)
    $names  = @(Get-RepoRefs $repo ('heads/' + $prefix) | ForEach-Object { ([string]$_.name) -replace '^refs/heads/', '' })
    if ($names.Count -eq 0) {
        if ((Get-Prop $Component 'optional' $false) -eq $true) {
            Write-Verbose ("{0}: no release branch on train {1}; omitted." -f ([string]$Component.name), $script:Train)
            return $null
        }
        Add-Warn ("No branch '{0}*' in {1}." -f $prefix, $repo)
        return (New-Row ([string]$Component.name) '**UNRESOLVED**' '' '' '')
    }
    if ($names.Count -gt 1) {
        Add-Warn ("{0} has {1} branches matching '{2}*' ({3}); taking the least-suffixed, highest one." -f $repo, $names.Count, $prefix, ($names -join ', '))
    }
    # Least-suffixed first so release/X-Sprint-33.2 wins over release/X-Sprint-33.2-cherryPick,
    # then highest so Sprint-33.2 wins over Sprint-33.1.
    $branch = $names | Sort-Object @{ Expression = { $_.Length } }, @{ Expression = { $_ }; Descending = $true } | Select-Object -First 1
    return Resolve-RefComponent $Component ('refs/heads/' + $branch) $branch
}

function Resolve-Component($Component) {
    switch ([string](Get-Prop $Component 'kind')) {
        'branch'   { return Resolve-BranchComponent   $Component }
        'tag'      { return Resolve-TagComponent      $Component }
        default    { throw ("Unknown component kind '{0}' for '{1}'." -f (Get-Prop $Component 'kind'), $Component.name) }
    }
}

# ISO-8601 week number. .NET's System.Globalization.ISOWeek does not exist in Windows
# PowerShell 5.1, so this is the standard by-hand form: the week containing the Thursday of
# this date's week, which also gives the correct week-year across a new year.
function Get-IsoWeekTrain([datetime] $Date) {
    $day = [int][System.Globalization.CultureInfo]::InvariantCulture.Calendar.GetDayOfWeek($Date)
    if ($day -eq 0) { $day = 7 }
    $thursday = $Date.AddDays(4 - $day)
    $week = [math]::Floor(($thursday.DayOfYear - 1) / 7) + 1
    return ('{0}.{1}' -f $thursday.Year, $week.ToString('00'))
}

# Every train with a release branch in the repo, oldest first.
function Get-ReleaseTrains([string] $Repo) {
    $parts = Split-Template $script:TrainBranchPattern '{train}' 'train.existingBranchPrefix'
    $regex = '^refs/heads/' + [regex]::Escape($parts[0]) + '(?<train>' + $script:TrainPattern + ')' + [regex]::Escape($parts[1])
    $trains = @()
    foreach ($r in (Get-RepoRefs $Repo ('heads/' + $parts[0]))) {
        $m = [regex]::Match(([string]$r.name), $regex)
        if ($m.Success) { $trains += $m.Groups['train'].Value }
    }
    return @($trains | Sort-Object -Unique @{ Expression = { Get-NaturalKey $_ } })
}

# 'newestBranch' takes the newest train with a release branch, and the one before it for
# -Target previous.
#
# 'isoWeek' takes the train of the current ISO week (yyyy.ww), so a new train starts every
# Monday. This suits teams that name a train after the week it ships in but cut its branch a
# week ahead, where the newest branch is a train that has not started yet. The branch still
# has to exist, so an early-cut or skipped week falls back to the newest train that is not in
# the future rather than resolving everything to nothing.
function Resolve-Train([string] $Requested) {
    if ($Requested -ne 'auto') { return $Requested }

    $repo   = $script:TrainSourceRepo
    $trains = @(Get-ReleaseTrains $repo)
    if ($trains.Count -eq 0) {
        throw ("Could not detect a release train from '{0}' branches in {1}." -f $script:TrainBranchPattern, $repo)
    }

    if ($script:TrainAutoDetect -eq 'newestBranch') {
        $i = $trains.Count - 1
        if ($Target -eq 'previous') { $i-- }
        if ($i -lt 0) { throw ("{0} has only one release train, so there is no previous one." -f $repo) }
        $which = 'newest'
        if ($Target -eq 'previous') { $which = 'second newest' }
        Write-Host ("Train {0} - the {1} release branch in {2}." -f $trains[$i], $which, $repo) -ForegroundColor Cyan
        return $trains[$i]
    }

    $asOf = Get-Date
    if ($Target -eq 'previous') { $asOf = $asOf.AddDays(-7) }
    $candidate = Get-IsoWeekTrain $asOf

    if ($trains -contains $candidate) {
        $which = 'the current ISO week'
        if ($Target -eq 'previous') { $which = 'the previous ISO week' }
        Write-Host ("Train {0} - {1}." -f $candidate, $which) -ForegroundColor Cyan
        return $candidate
    }

    $candidateKey = Get-NaturalKey $candidate
    $earlier = @($trains | Where-Object { (Get-NaturalKey $_) -le $candidateKey })
    $branch  = $script:TrainBranchPattern.Replace('{train}', $candidate)
    if ($earlier.Count -gt 0) {
        $fallback = $earlier[-1]
        Add-Warn ("No '{0}*' branch in {1} for the current week; using {2}, the newest train already cut." -f $branch, $repo, $fallback)
        return $fallback
    }

    $fallback = $trains[0]
    Add-Warn ("No release branch at or before the current week {0} in {1}; using {2}." -f $candidate, $repo, $fallback)
    return $fallback
}

function Format-Cell([string] $Text, [string] $Url) {
    if (-not $Text) { return '' }
    $safe = $Text -replace '\|', '\|'
    if ($Url) { return ('[{0}]({1})' -f $safe, $Url) }
    return $safe
}

function Add-Table([System.Collections.ArrayList] $Lines, [string] $FirstHeader, $Rows) {
    [void]$Lines.Add(('| {0} | Version | Status |' -f $FirstHeader))
    [void]$Lines.Add('|---|---|---|')
    foreach ($row in $Rows) {
        [void]$Lines.Add(('| {0} | {1} | {2} |' -f (Format-Cell $row.Name ''),
                                                   (Format-Cell $row.Version $row.VersionUrl),
                                                   (Format-Cell $row.Status  $row.StatusUrl)))
    }
    [void]$Lines.Add('')
}

function Test-Enabled($Component) {
    return ((Get-Prop $Component 'enabled' $true) -ne $false)
}

# Every enabled leaf component, with groups flattened.
function Get-EnabledLeaves($Components) {
    foreach ($c in @($Components | Where-Object { Test-Enabled $_ })) {
        if ((Get-Prop $c 'kind') -eq 'group') {
            @((Get-Prop $c 'children' @()) | Where-Object { Test-Enabled $_ })
        } else { $c }
    }
}

# ---------------------------------------------------------------- cherry-picks

function Get-PrUrl([string] $Repo, [int] $Id) {
    return ('{0}/{1}/_git/{2}/pullrequest/{3}' -f $script:CollectionUri, $script:ProjectSegment, [uri]::EscapeDataString($Repo), $Id)
}

# The train's release branch in a repo, chosen the same way as a branch component's.
function Get-TrainBranch([string] $Repo, [string] $TrainName) {
    $prefix = $script:TrainBranchPattern.Replace('{train}', $TrainName)
    $names  = @(Get-RepoRefs $Repo ('heads/' + $prefix) | ForEach-Object { ([string]$_.name) -replace '^refs/heads/', '' })
    if ($names.Count -eq 0) { return $null }
    return ($names | Sort-Object @{ Expression = { $_.Length } }, @{ Expression = { $_ }; Descending = $true } | Select-Object -First 1)
}

function Get-PullRequests([string] $Repo, [hashtable] $Criteria, [int] $Max = 1000) {
    $all  = @()
    $skip = 0
    do {
        $query = @{ 'api-version' = '7.1'; '$top' = 100; '$skip' = $skip }
        foreach ($key in $Criteria.Keys) { $query['searchCriteria.' + $key] = $Criteria[$key] }
        $page = @(Get-Prop (Invoke-Ado -Path ('git/repositories/{0}/pullrequests' -f [uri]::EscapeDataString($Repo)) -Query $query).Data 'value' @())
        $all += $page
        $skip += 100
    } while ($page.Count -eq 100 -and $skip -lt $Max)
    return $all
}

# Active tag names, lower-cased; the list omits the property on a PR without tags.
function Get-PrTags($PullRequest) {
    return @(@(Get-Prop $PullRequest 'labels' @()) |
             Where-Object { (Get-Prop $_ 'active' $true) -ne $false } |
             ForEach-Object { ([string]$_.name).ToLowerInvariant() })
}

function Get-PrStatus($PullRequest) {
    switch ([string]$PullRequest.status) {
        'completed' { return 'merged' }
        'abandoned' { return 'abandoned' }
        default {
            if ((Get-Prop $PullRequest 'isDraft' $false) -eq $true) { return 'draft PR' }
            return 'PR open'
        }
    }
}

# What is entering this train's release branch, and what is still waiting to: every PR into the
# branch (automated or by hand), then the PRs QA has tagged for it that have not been picked yet
# or failed to pick. A repo that cannot be read warns and is left out rather than failing the
# whole manifest.
function Add-CherryPickSection([System.Collections.ArrayList] $Lines, $CherryPickConfig) {
    $requestTag      = ([string](Get-Prop $CherryPickConfig 'requestTag' 'cherry-pick')).ToLowerInvariant()
    $requestTrainTag = ([string](Get-Prop $CherryPickConfig 'requestTrainTag' 'cherry-pick:{train}')).Replace('{train}', $script:Train).ToLowerInvariant()
    $failedTag       = ([string](Get-Prop $CherryPickConfig 'failedTag' 'cherry-pick-failed:{train}')).Replace('{train}', $script:Train).ToLowerInvariant()
    $lookbackDays    = [int](Get-Prop $CherryPickConfig 'lookbackDays' 30)
    $minTime         = (Get-Date).ToUniversalTime().AddDays(-$lookbackDays).ToString('yyyy-MM-ddTHH:mm:ssZ')

    # The generic request tag means "the newest train", so it only counts as pending here when
    # this train is the newest across the repositories.
    $allTrains = @()
    foreach ($repoConfig in $script:Repositories) {
        $repo = [string](Get-Prop $repoConfig 'name')
        try {
            $allTrains += @(Get-ReleaseTrains $repo)
        } catch {
            Add-Warn ("Release branches of {0} could not be read: {1}" -f $repo, $_.Exception.Message)
        }
    }
    $newest = @($allTrains | Sort-Object -Unique @{ Expression = { Get-NaturalKey $_ } }) | Select-Object -Last 1
    $isNewest = ($newest -eq $script:Train)

    $rows = @()
    foreach ($repoConfig in $script:Repositories) {
        $repo = [string](Get-Prop $repoConfig 'name')
        try {
            $branch = Get-TrainBranch $repo $script:Train
            if ($branch) {
                $into = @(Get-PullRequests $repo @{ status = 'all'; targetRefName = 'refs/heads/' + $branch })
                foreach ($pr in @($into | Sort-Object creationDate)) {
                    $changeUrl = Get-PrUrl $repo ([int]$pr.pullRequestId)
                    $m = [regex]::Match([string](Get-Prop $pr 'description' ''), '(?<![\w])!(\d+)')
                    if ($m.Success) { $changeUrl = Get-PrUrl $repo ([int]$m.Groups[1].Value) }
                    $rows += [pscustomobject]@{
                        Repo = $repo; Change = [string]$pr.title; ChangeUrl = $changeUrl
                        Status = (Get-PrStatus $pr); StatusUrl = (Get-PrUrl $repo ([int]$pr.pullRequestId))
                    }
                }
            }

            $integration = [string](Get-Prop $repoConfig 'integrationBranch' '')
            if (-not $integration) {
                $info = Invoke-Ado -Path ('git/repositories/{0}' -f [uri]::EscapeDataString($repo)) -Query @{ 'api-version' = '7.1' }
                $integration = [string](Get-Prop $info.Data 'defaultBranch' '')
            }
            $integration = $integration -replace '^refs/heads/', ''
            $merged = @(Get-PullRequests $repo @{
                status             = 'completed'
                targetRefName      = 'refs/heads/' + $integration
                minTime            = $minTime
                queryTimeRangeType = 'closed'
            } 3000)
            foreach ($pr in @($merged | Sort-Object closedDate)) {
                $tags = @(Get-PrTags $pr)
                if ($tags.Count -eq 0) { continue }
                $status = $null
                if ($tags -contains $requestTrainTag -or ($isNewest -and $tags -contains $requestTag)) { $status = 'requested' }
                elseif ($tags -contains $failedTag) { $status = 'conflict' }
                if (-not $status) { continue }
                $url = Get-PrUrl $repo ([int]$pr.pullRequestId)
                $rows += [pscustomobject]@{ Repo = $repo; Change = [string]$pr.title; ChangeUrl = $url; Status = $status; StatusUrl = $url }
            }
        } catch {
            Add-Warn ("Cherry-picks for {0} could not be read: {1}" -f $repo, $_.Exception.Message)
        }
    }

    if ($rows.Count -eq 0) { return }
    [void]$Lines.Add('## Cherry-picks')
    [void]$Lines.Add('')
    [void]$Lines.Add('| Repo | Change | Status |')
    [void]$Lines.Add('|---|---|---|')
    foreach ($row in $rows) {
        [void]$Lines.Add(('| {0} | {1} | {2} |' -f (Format-Cell $row.Repo ''),
                                                   (Format-Cell $row.Change $row.ChangeUrl),
                                                   (Format-Cell $row.Status $row.StatusUrl)))
    }
    [void]$Lines.Add('')
}

# ---------------------------------------------------------------- main

if (-not (Test-Path -LiteralPath $ConfigPath)) { throw ("Config not found: {0}" -f $ConfigPath) }
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json

$script:CollectionUri        = Resolve-CollectionUri $config
$script:ReleaseCollectionUri = Get-ReleaseCollectionUri $script:CollectionUri
$project = [string](Get-Prop $config 'project' $env:SYSTEM_TEAMPROJECT)
if (-not $project) { throw 'No project. Set project in the config, or run inside Azure Pipelines.' }
$script:ProjectSegment = [uri]::EscapeDataString($project)

# The shared instance config: connection and train naming at the top, this automation's own
# settings in its releaseManifest section.
$section = Get-Prop $config 'releaseManifest'
if (-not $section) { throw 'The config has no releaseManifest section.' }
$trainConfig = Get-Prop $config 'train'

# The widget to write to is a config decision, not a constant in the code. An explicit
# -DashboardId / -WidgetId still wins, for a one-off run against a different widget.
$targetConfig = Get-Prop (Get-Prop $section 'targets') $Target
if (-not $DashboardId) { $DashboardId = [string](Get-Prop $targetConfig 'dashboardId' '') }
if (-not $WidgetId)    { $WidgetId    = [string](Get-Prop $targetConfig 'widgetId' '') }
$script:DashboardTeam = [string](Get-Prop $targetConfig 'team' '')

# Publishing a file that was generated earlier, so the dashboard gets exactly the manifest that
# was produced and archived - not a fresh resolve that may have drifted in between.
if ($PSCmdlet.ParameterSetName -eq 'Publish') {
    if (-not (Test-Path -LiteralPath $PublishFile)) { throw ("PublishFile not found: {0}" -f $PublishFile) }
    [void](Publish-DashboardWidget ([System.IO.File]::ReadAllText($PublishFile)))
    return
}

$leaves = @(Get-EnabledLeaves (Get-Prop $section 'components' @()))
if ($leaves.Count -eq 0) { throw 'The releaseManifest section lists no enabled components.' }

# Release branches are found by the train prefix: train.branchName up to and including {train},
# the same prefix release-branch checks before cutting and cherry-pick targets.
$script:TrainBranchPattern = [string](Get-Prop $trainConfig 'existingBranchPrefix' '')
if (-not $script:TrainBranchPattern) {
    $branchName = [string](Get-Prop $trainConfig 'branchName' 'release/{train}')
    $script:TrainBranchPattern = (Split-Template $branchName '{train}' 'train.branchName')[0] + '{train}'
}
$script:TrainPattern       = [string](Get-Prop $trainConfig 'trainPattern' '\d{4}\.\d{2}')
$script:TrainAutoDetect    = [string](Get-Prop $section 'trainAutoDetect' 'isoWeek')
$script:TagFormat          = [string](Get-Prop $section 'tagFormat' '{prefix}.{train}.{n}')
[void](Split-Template $script:TrainBranchPattern '{train}' 'train.existingBranchPrefix')
if (@('isoWeek', 'newestBranch') -notcontains $script:TrainAutoDetect) {
    throw ("releaseManifest.trainAutoDetect '{0}' is not one of isoWeek, newestBranch." -f $script:TrainAutoDetect)
}

$script:Repositories = @(Get-Prop $config 'repositories' @())

# Auto-detection reads the release branches of one repo: the configured one, else the first
# branch component's, else the first of the shared repositories.
$script:TrainSourceRepo = [string](Get-Prop $section 'trainSourceRepo' '')
if (-not $script:TrainSourceRepo) {
    $firstBranch = @($leaves | Where-Object { (Get-Prop $_ 'kind') -eq 'branch' }) | Select-Object -First 1
    if ($firstBranch) { $script:TrainSourceRepo = [string](Get-Prop $firstBranch 'repo') }
}
if (-not $script:TrainSourceRepo -and $script:Repositories.Count -gt 0) {
    $script:TrainSourceRepo = [string](Get-Prop $script:Repositories[0] 'name')
}
if ($Train -eq 'auto' -and -not $script:TrainSourceRepo) {
    throw 'Train auto needs releaseManifest.trainSourceRepo, a branch component or a repositories entry to take it from.'
}

$script:Train            = Resolve-Train $Train
$script:GateEnvPattern   = [string](Get-Prop $section 'gateEnvironmentPattern' '(?i)pre.?prod')
$script:IgnoreEnvPattern = [string](Get-Prop $section 'ignoreEnvironmentPattern' '(?i)staging|sync|test')
$script:Resolutions      = @()

Write-Host ("Resolving train {0} ..." -f $script:Train) -ForegroundColor Cyan
$script:ReleaseIndex = Get-ReleaseIndex ([int](Get-Prop $section 'releaseLookbackDays' 45))

$enabled = @((Get-Prop $section 'components' @()) | Where-Object { Test-Enabled $_ })
$singles = @($enabled | Where-Object { (Get-Prop $_ 'kind') -ne 'group' })
$groups  = @($enabled | Where-Object { (Get-Prop $_ 'kind') -eq 'group' })

$lines = New-Object System.Collections.ArrayList
# Stamped at generation, not at publish: the pipeline sends this file verbatim, so the time
# shown is when the data was actually read from Azure DevOps. InvariantCulture keeps the month
# name English on the Linux build agent whatever its locale is.
$stamp  = [datetime]::UtcNow.ToString('dd MMM yyyy HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
$format = [string](Get-Prop $section 'titleFormat' 'Release {0}. Last update {1} UTC')
[void]$lines.Add('# ' + ($format -f $script:Train, $stamp))
[void]$lines.Add('')

# A resolver returns $null for an optional component that is not on this train; it drops off
# the table rather than showing as unresolved, and a group with nothing left prints no heading.
$rows = @()
foreach ($component in $singles) {
    $row = Resolve-Component $component
    if ($null -eq $row) { continue }
    $rows += $row
    $script:Resolutions += $row
}
Add-Table $lines 'Component' $rows

foreach ($group in $groups) {
    $children = @((Get-Prop $group 'children' @()) | Where-Object { Test-Enabled $_ })
    if ($children.Count -eq 0) { continue }
    $groupRows = @()
    foreach ($child in $children) {
        $row = Resolve-Component $child
        if ($null -eq $row) { continue }
        $groupRows += $row
        $script:Resolutions += $row
    }
    if ($groupRows.Count -eq 0) { continue }
    [void]$lines.Add('## ' + [string]$group.name)
    [void]$lines.Add('')
    Add-Table $lines 'Item' $groupRows
}

if ((Get-Prop $section 'showCherryPicks' $true) -ne $false -and $script:Repositories.Count -gt 0) {
    Add-CherryPickSection $lines (Get-Prop $config 'cherryPick')
}

$markdown = (($lines -join "`n").TrimEnd()) + "`n"
if (-not [System.IO.Path]::IsPathRooted($OutFile)) { $OutFile = Join-Path (Get-Location).Path $OutFile }
# The Markdown widget renders a UTF-8 BOM as a stray glyph, so write without one.
if ($PSCmdlet.ShouldProcess($OutFile, 'Write release manifest')) {
    [System.IO.File]::WriteAllText($OutFile, $markdown, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host ("Wrote {0}" -f $OutFile) -ForegroundColor Green
}

Write-Host ''
$script:Resolutions | ForEach-Object { '{0,-30} {1,-36} {2}' -f $_.Name, $_.Version, $_.Status }
Write-Host ''
if ($script:Warnings.Count -gt 0) {
    Write-Host ("{0} warning(s) above." -f $script:Warnings.Count) -ForegroundColor Yellow
}

if ($Publish) {
    Write-Host ''
    [void](Publish-DashboardWidget $markdown)
}

if ($Compare) {
    Write-Host ''
    Write-Host 'Comparing against the dashboard widget ...' -ForegroundColor Cyan
    $widget = (Get-DashboardWidget).Widget
    Compare-Object -ReferenceObject (([string]$widget.settings) -split "`r?`n") `
                   -DifferenceObject ($markdown -split "`r?`n") |
        ForEach-Object {
            $marker = 'generated only:'
            if ($_.SideIndicator -eq '<=') { $marker = 'live only     :' }
            '{0} {1}' -f $marker, $_.InputObject
        }
}
