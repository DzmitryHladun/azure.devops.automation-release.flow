<#
.SYNOPSIS
    Cherry-picks tagged, merged pull requests into the release branch through cherry-pick PRs.

.DESCRIPTION
    Finds completed pull requests into each repository's integration branch that carry a
    cherry-pick request tag - the tag QA adds once the change is verified on the test
    environment - and, for each, cherry-picks the PR onto the train's release branch with Azure
    DevOps' server-side cherry-pick and opens a pull request into the release branch. Nothing is
    pushed to a release branch directly, so its branch policies still apply.

    The request tag is consumed: on success it is replaced by the done tag, on a conflict by the
    failed tag plus a comment on the source PR. Re-adding a request tag retries. The cherry-pick
    branch name is deterministic, so a run that stopped half way is completed by the next one
    rather than repeated.

    Nothing about the organization, project, repositories or tag names is built in: all of it
    comes from the shared instance config passed in -ConfigPath. See README.md for the keys.

    Authenticates with SYSTEM_ACCESSTOKEN when running in Azure Pipelines, otherwise with the
    Azure CLI. The identity needs Read, Create branch and Contribute to pull requests on every
    configured repo.

.PARAMETER ConfigPath
    Path to the shared instance config: train naming, repositories, and the cherryPick section.

.PARAMETER PullRequestId
    Process this one pull request only, wherever it is, instead of scanning every repository.

.EXAMPLE
    .\Invoke-ReleaseCherryPick.ps1 -ConfigPath ..\configs\example.json -WhatIf

.EXAMPLE
    .\Invoke-ReleaseCherryPick.ps1 -ConfigPath ..\configs\example.json -PullRequestId 23472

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
    [int]$PullRequestId = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Azure DevOps' well-known Entra application id, used as the token scope.
$script:AdoScope = '499b84ac-1321-427f-aa17-267ca6975798/.default'
$script:Token    = $null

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
        [ValidateSet('Get', 'Post', 'Patch', 'Delete')][string] $Method = 'Get',
        $Body = $null
    )
    if (-not $script:Token) { $script:Token = Get-AdoToken }

    $pairs = @()
    foreach ($key in $Query.Keys) {
        $pairs += ('{0}={1}' -f $key, [uri]::EscapeDataString([string]$Query[$key]))
    }
    $url = '{0}/{1}/_apis/{2}?{3}' -f $script:CollectionUri, $script:ProjectSegment, $Path, ($pairs -join '&')

    $request = @{ Uri = $url; Headers = @{ Authorization = ('Bearer ' + $script:Token) }; UseBasicParsing = $true; Method = $Method }
    if ($null -ne $Body) {
        # UTF-8 bytes, not a string: a BOM or a re-encode here is rejected as a malformed body.
        $json = ConvertTo-Json -InputObject $Body -Depth 8 -Compress
        $request.Body        = [System.Text.Encoding]::UTF8.GetBytes($json)
        $request.ContentType = 'application/json'
    }
    $resp = Invoke-WebRequest @request
    if ([string]::IsNullOrWhiteSpace($resp.Content)) { return $null }
    return ($resp.Content | ConvertFrom-Json)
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

function Get-Refs([string] $RepoId, [string] $Filter) {
    $refs = Invoke-Ado -Path ('git/repositories/{0}/refs' -f $RepoId) -Query @{ 'filter' = $Filter; 'api-version' = '7.1' }
    return @(Get-Prop $refs 'value' @())
}

function Get-PullRequests([string] $RepoId, [hashtable] $Criteria, [int] $Max = 1000) {
    $all  = @()
    $skip = 0
    do {
        $query = @{ 'api-version' = '7.1'; '$top' = 100; '$skip' = $skip }
        foreach ($key in $Criteria.Keys) { $query['searchCriteria.' + $key] = $Criteria[$key] }
        $page = @(Get-Prop (Invoke-Ado -Path ('git/repositories/{0}/pullrequests' -f $RepoId) -Query $query) 'value' @())
        $all += $page
        $skip += 100
    } while ($page.Count -eq 100 -and $skip -lt $Max)
    return $all
}

# Active tags as lower-case name -> name as written; the list omits the property on a PR
# without tags. Tags are case-insensitive in Azure DevOps.
function Get-PrTags($PullRequest) {
    $tags = @{}
    foreach ($label in @(Get-Prop $PullRequest 'labels' @())) {
        if ((Get-Prop $label 'active' $true) -eq $false) { continue }
        $tags[([string]$label.name).ToLowerInvariant()] = [string]$label.name
    }
    return $tags
}

function Get-PrUrl([string] $Repo, [int] $Id) {
    return ('{0}/{1}/_git/{2}/pullrequest/{3}' -f $script:CollectionUri, $script:ProjectSegment, [uri]::EscapeDataString($Repo), $Id)
}

function Format-Tag([string] $Template, [string] $TrainName) {
    return $Template.Replace('{train}', $TrainName)
}

function Add-PrTag($Repo, [int] $Id, [string] $Name) {
    if ($PSCmdlet.ShouldProcess(("PR {0} in {1}" -f $Id, $Repo.name), ("Add tag {0}" -f $Name))) {
        [void](Invoke-Ado -Method Post -Body @{ name = $Name } -Query @{ 'api-version' = '7.1' } `
                          -Path ('git/repositories/{0}/pullRequests/{1}/labels' -f $Repo.id, $Id))
    }
}

function Remove-PrTag($Repo, [int] $Id, [string] $Name) {
    if ($PSCmdlet.ShouldProcess(("PR {0} in {1}" -f $Id, $Repo.name), ("Remove tag {0}" -f $Name))) {
        [void](Invoke-Ado -Method Delete -Query @{ 'api-version' = '7.1' } `
                          -Path ('git/repositories/{0}/pullRequests/{1}/labels/{2}' -f $Repo.id, $Id, [uri]::EscapeDataString($Name)))
    }
}

# Consumes the request tag and records the outcome for the train, so the request does not fire
# again and the source PR shows what happened.
function Set-OutcomeTags($Request, [string] $Outcome) {
    $done   = Format-Tag $script:DoneTag   $Request.Train
    $failed = Format-Tag $script:FailedTag $Request.Train
    $tags   = $Request.Tags
    if ($tags.ContainsKey($Request.RequestTag.ToLowerInvariant())) {
        Remove-PrTag $Request.Repo $Request.Id $tags[$Request.RequestTag.ToLowerInvariant()]
    }
    if ($Outcome -eq 'done') {
        if ($tags.ContainsKey($failed.ToLowerInvariant())) { Remove-PrTag $Request.Repo $Request.Id $tags[$failed.ToLowerInvariant()] }
        if (-not $tags.ContainsKey($done.ToLowerInvariant())) { Add-PrTag $Request.Repo $Request.Id $done }
    } elseif (-not $tags.ContainsKey($failed.ToLowerInvariant())) {
        Add-PrTag $Request.Repo $Request.Id $failed
    }
}

# A comment on the source PR naming the reason and the way forward, mentioning its author so
# the failure reaches a person.
function Add-FailureComment($Request, [string] $Branch, [string] $Reason) {
    $author = [string](Get-Prop (Get-Prop $Request.PullRequest 'createdBy') 'id' '')
    $mention = ''
    if ($author) { $mention = '@<{0}> ' -f $author }
    $text = ("{0}The automatic cherry-pick into ``{1}`` failed: {2}`n`n" +
             "Cherry-pick it by hand with the Cherry-pick button on this PR, or resolve the cause and add the ``{3}`` tag again to retry.") -f `
            $mention, $Branch, $Reason, $Request.RequestTag
    if ($PSCmdlet.ShouldProcess(("PR {0} in {1}" -f $Request.Id, $Request.Repo.name), 'Comment on the cherry-pick failure')) {
        [void](Invoke-Ado -Method Post -Query @{ 'api-version' = '7.1' } `
                          -Path ('git/repositories/{0}/pullRequests/{1}/threads' -f $Request.Repo.id, $Request.Id) `
                          -Body @{ status = 1; comments = @(@{ parentCommentId = 0; commentType = 1; content = $text }) })
    }
}

# Server-side cherry-pick of the whole PR onto the release branch, into the generated branch.
# The operation is asynchronous, so it is polled until it settles.
function Invoke-CherryPick($Request, [string] $Branch, [string] $Generated) {
    $op = Invoke-Ado -Method Post -Query @{ 'api-version' = '7.1' } -Path ('git/repositories/{0}/cherryPicks' -f $Request.Repo.id) -Body @{
        source           = @{ pullRequestId = $Request.Id }
        ontoRefName      = 'refs/heads/' + $Branch
        generatedRefName = 'refs/heads/' + $Generated
        repository       = @{ id = $Request.Repo.id }
    }
    $deadline = (Get-Date).AddSeconds($script:TimeoutSeconds)
    while (@('queued', 'inProgress') -contains [string]$op.status) {
        if ((Get-Date) -gt $deadline) { throw ("cherry-pick {0} still {1} after {2} s" -f $op.cherryPickId, $op.status, $script:TimeoutSeconds) }
        Start-Sleep -Seconds 3
        $op = Invoke-Ado -Query @{ 'api-version' = '7.1' } -Path ('git/repositories/{0}/cherryPicks/{1}' -f $Request.Repo.id, $op.cherryPickId)
    }
    return $op
}

function New-CherryPickPullRequest($Request, [string] $Branch, [string] $Generated) {
    $source = $Request.PullRequest
    $items  = Invoke-Ado -Query @{ 'api-version' = '7.1' } -Path ('git/repositories/{0}/pullRequests/{1}/workitems' -f $Request.Repo.id, $Request.Id)
    $body = [ordered]@{
        sourceRefName = 'refs/heads/' + $Generated
        targetRefName = 'refs/heads/' + $Branch
        title         = $script:TitleFormat.Replace('{train}', $Request.Train).Replace('{title}', [string]$source.title).Replace('{pr}', [string]$Request.Id)
        description   = ("Cherry-pick of !{0} for {1}, requested by the ``{2}`` tag.`n`n{3}" -f $Request.Id, $Request.Train, $Request.RequestTag, [string](Get-Prop $source 'description' ''))
        workItemRefs  = @(@(Get-Prop $items 'value' @()) | ForEach-Object { @{ id = [string]$_.id } })
    }
    if ($body.description.Length -gt 4000) { $body.description = $body.description.Substring(0, 4000) }
    $author = [string](Get-Prop (Get-Prop $source 'createdBy') 'id' '')
    if ($script:AddAuthorAsReviewer -and $author) { $body.reviewers = @(@{ id = $author }) }

    $created = Invoke-Ado -Method Post -Body $body -Query @{ 'api-version' = '7.1' } -Path ('git/repositories/{0}/pullrequests' -f $Request.Repo.id)
    if ($script:AutoComplete) {
        [void](Invoke-Ado -Method Patch -Query @{ 'api-version' = '7.1' } `
                          -Path ('git/repositories/{0}/pullrequests/{1}' -f $Request.Repo.id, $created.pullRequestId) -Body @{
            autoCompleteSetBy = @{ id = [string]$created.createdBy.id }
            completionOptions = @{ mergeStrategy = 'squash'; deleteSourceBranch = $true }
        })
    }
    return $created
}

function New-Result($Request, [string] $Result, [string] $Detail) {
    return [pscustomobject]@{ Repo = $Request.Repo.name; PR = $Request.Id; Train = $Request.Train; Result = $Result; Detail = $Detail }
}

# One request: PR x train. Finishes an earlier half-done run instead of repeating it, then
# cherry-picks, opens the PR and records the outcome on the source PR.
function Invoke-Request($Request) {
    $branch = $Request.Branches[$Request.Train]
    if (-not $branch) {
        Write-Warning ("{0} PR {1}: no release branch for train {2}; left tagged for a later run." -f $Request.Repo.name, $Request.Id, $Request.Train)
        return (New-Result $Request 'skipped' ('no branch for ' + $Request.Train))
    }
    $generated = $script:GeneratedBranch.Replace('{pr}', [string]$Request.Id).Replace('{train}', $Request.Train)

    $existing = @(Get-PullRequests $Request.Repo.id @{
        status        = 'all'
        sourceRefName = 'refs/heads/' + $generated
        targetRefName = 'refs/heads/' + $branch
    } 100 | Where-Object { $_.status -ne 'abandoned' }) | Select-Object -First 1
    if ($existing) {
        Set-OutcomeTags $Request 'done'
        return (New-Result $Request 'exists' (Get-PrUrl $Request.Repo.name ([int]$existing.pullRequestId)))
    }

    $branchExists = @(Get-Refs $Request.Repo.id ('heads/' + $generated) | Where-Object { $_.name -eq ('refs/heads/' + $generated) }).Count -gt 0
    if (-not $PSCmdlet.ShouldProcess(("PR {0} in {1}" -f $Request.Id, $Request.Repo.name), ("Cherry-pick onto {0} and open a PR" -f $branch))) {
        $how = 'cherry-pick into ' + $branch
        if ($branchExists) { $how = 'open PR from existing ' + $generated }
        return (New-Result $Request 'would pick' $how)
    }

    if (-not $branchExists) {
        $op = Invoke-CherryPick $Request $branch $generated
        if ([string]$op.status -ne 'completed') {
            $detail  = Get-Prop $op 'detailedStatus'
            $reason  = [string](Get-Prop $detail 'failureMessage' ('status ' + $op.status))
            $conflict = (Get-Prop $detail 'conflict' $false) -eq $true
            if ($conflict) { $reason = 'it conflicts with the release branch. ' + $reason }
            Add-FailureComment $Request $branch $reason
            Set-OutcomeTags $Request 'failed'
            if ($conflict) { return (New-Result $Request 'conflict' $reason) }
            return (New-Result $Request 'failed' $reason)
        }
    }

    $created = New-CherryPickPullRequest $Request $branch $generated
    Set-OutcomeTags $Request 'done'
    $script:Changed = $true
    return (New-Result $Request 'picked' (Get-PrUrl $Request.Repo.name ([int]$created.pullRequestId)))
}

# ---------------------------------------------------------------- main

if (-not (Test-Path -LiteralPath $ConfigPath)) { throw ("Config not found: {0}" -f $ConfigPath) }
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json

$repoConfigs = @(Get-Prop $config 'repositories' @())
if ($repoConfigs.Count -eq 0) { throw 'The config lists no repositories.' }
foreach ($r in $repoConfigs) { if (-not (Get-Prop $r 'name')) { throw 'Every repositories entry needs a name.' } }

# Release branches are found by the train prefix: train.branchName up to and including {train},
# the same prefix release-branch checks before cutting and the manifest reads trains from.
$trainConfig = Get-Prop $config 'train'
$prefixTemplate = [string](Get-Prop $trainConfig 'existingBranchPrefix' '')
if (-not $prefixTemplate) {
    $branchName = [string](Get-Prop $trainConfig 'branchName' 'release/{train}')
    $prefixTemplate = (Split-Template $branchName '{train}' 'train.branchName')[0] + '{train}'
}
$prefixParts  = Split-Template $prefixTemplate '{train}' 'train.existingBranchPrefix'
$trainPattern = [string](Get-Prop $trainConfig 'trainPattern' '\d{4}\.\d{2}')
$trainRegex   = '^refs/heads/' + [regex]::Escape($prefixParts[0]) + '(?<train>' + $trainPattern + ')' + [regex]::Escape($prefixParts[1])

$cp = Get-Prop $config 'cherryPick'
$script:RequestTag          = [string](Get-Prop $cp 'requestTag' 'cherry-pick')
$requestTrainTag            = [string](Get-Prop $cp 'requestTrainTag' 'cherry-pick:{train}')
$script:DoneTag             = [string](Get-Prop $cp 'doneTag' 'cherry-picked:{train}')
$script:FailedTag           = [string](Get-Prop $cp 'failedTag' 'cherry-pick-failed:{train}')
$script:GeneratedBranch     = [string](Get-Prop $cp 'generatedBranch' 'cherry-pick/{pr}-on-{train}')
$script:TitleFormat         = [string](Get-Prop $cp 'titleFormat' '[{train}] {title}')
$script:AddAuthorAsReviewer = (Get-Prop $cp 'addAuthorAsReviewer' $true) -ne $false
$script:AutoComplete        = (Get-Prop $cp 'autoComplete' $false) -eq $true
$script:TimeoutSeconds      = [int](Get-Prop $cp 'timeoutSeconds' 120)
$lookbackDays               = [int](Get-Prop $cp 'lookbackDays' 30)
$trainTagParts = Split-Template $requestTrainTag '{train}' 'cherryPick.requestTrainTag'
[void](Split-Template $script:DoneTag '{train}' 'cherryPick.doneTag')
[void](Split-Template $script:FailedTag '{train}' 'cherryPick.failedTag')
[void](Split-Template $script:GeneratedBranch '{pr}' 'cherryPick.generatedBranch')
[void](Split-Template $script:GeneratedBranch '{train}' 'cherryPick.generatedBranch')
$trainTagRegex = '^' + [regex]::Escape($trainTagParts[0].ToLowerInvariant()) + '(?<train>.+)' + [regex]::Escape($trainTagParts[1].ToLowerInvariant()) + '$'

$script:CollectionUri = Resolve-CollectionUri $config
$project = [string](Get-Prop $config 'project' $env:SYSTEM_TEAMPROJECT)
if (-not $project) { throw 'No project. Set project in the config, or run inside Azure Pipelines.' }
$script:ProjectSegment = [uri]::EscapeDataString($project)
$script:Changed = $false

# -PullRequestId narrows the run to the repository that PR belongs to.
$single = $null
if ($PullRequestId -gt 0) {
    $single = Invoke-Ado -Path ('git/pullrequests/{0}' -f $PullRequestId) -Query @{ 'api-version' = '7.1' }
    $repoConfigs = @($repoConfigs | Where-Object { [string]$_.name -eq [string]$single.repository.name })
    if ($repoConfigs.Count -eq 0) { throw ("PR {0} is in {1}, which is not in the config's repositories." -f $PullRequestId, $single.repository.name) }
}

# Each repo's release branches by train; least-suffixed then highest when a train has several.
$repos = @()
foreach ($rc in $repoConfigs) {
    $info = Invoke-Ado -Path ('git/repositories/{0}' -f [uri]::EscapeDataString([string]$rc.name)) -Query @{ 'api-version' = '7.1' }
    $byTrain = @{}
    foreach ($ref in (Get-Refs $info.id ('heads/' + $prefixParts[0]))) {
        $m = [regex]::Match([string]$ref.name, $trainRegex)
        if ($m.Success) {
            $t = $m.Groups['train'].Value
            if (-not $byTrain.ContainsKey($t)) { $byTrain[$t] = @() }
            $byTrain[$t] += (([string]$ref.name) -replace '^refs/heads/', '')
        }
    }
    $branches = @{}
    foreach ($t in @($byTrain.Keys)) {
        $branches[$t] = @($byTrain[$t] | Sort-Object @{ Expression = { $_.Length } }, @{ Expression = { $_ }; Descending = $true })[0]
    }
    $integration = [string](Get-Prop $rc 'integrationBranch' (Get-Prop $info 'defaultBranch' ''))
    $repos += [pscustomobject]@{ Info = $info; Branches = $branches; Integration = ($integration -replace '^refs/heads/', '') }
}

# The generic request tag means the newest train - the most recently cut release branch,
# where verified work goes - across every configured repo.
$allTrains = @($repos | ForEach-Object { @($_.Branches.Keys) })
$newest = @($allTrains | Sort-Object -Unique @{ Expression = { Get-NaturalKey $_ } }) | Select-Object -Last 1
if ($newest) { Write-Host ("Newest train: {0}" -f $newest) -ForegroundColor Cyan }
else { Write-Warning ("No release branches matching '{0}' in any configured repo." -f $prefixTemplate) }

$minTime = (Get-Date).ToUniversalTime().AddDays(-$lookbackDays).ToString('yyyy-MM-ddTHH:mm:ssZ')
$results = @()
foreach ($repo in $repos) {
    if ($single) {
        # Fetched by id, a PR comes back without its tags, so they are read separately.
        $labels = Invoke-Ado -Query @{ 'api-version' = '7.1' } `
                             -Path ('git/repositories/{0}/pullRequests/{1}/labels' -f $repo.Info.id, $PullRequestId)
        $single | Add-Member -NotePropertyName 'labels' -NotePropertyValue @(Get-Prop $labels 'value' @()) -Force
        $candidates = @($single)
    } else {
        $candidates = @(Get-PullRequests $repo.Info.id @{
            status             = 'completed'
            targetRefName      = 'refs/heads/' + $repo.Integration
            minTime            = $minTime
            queryTimeRangeType = 'closed'
        } 3000)
    }

    foreach ($pr in @($candidates | Sort-Object closedDate)) {
        $tags = Get-PrTags $pr
        if ($tags.Count -eq 0) { continue }
        if ([string]$pr.status -ne 'completed' -or [string]$pr.targetRefName -ne ('refs/heads/' + $repo.Integration)) {
            Write-Warning ("PR {0} is not a completed PR into {1}; ignored." -f $pr.pullRequestId, $repo.Integration)
            continue
        }

        $requests = @()
        if ($tags.ContainsKey($script:RequestTag.ToLowerInvariant()) -and $newest) {
            $requests += [pscustomobject]@{ Train = $newest; RequestTag = $tags[$script:RequestTag.ToLowerInvariant()] }
        }
        foreach ($key in @($tags.Keys)) {
            $m = [regex]::Match($key, $trainTagRegex)
            if ($m.Success) { $requests += [pscustomobject]@{ Train = $m.Groups['train'].Value; RequestTag = $tags[$key] } }
        }

        foreach ($req in $requests) {
            $request = [pscustomobject]@{
                Repo = $repo.Info; Branches = $repo.Branches; Id = [int]$pr.pullRequestId; PullRequest = $pr
                Tags = $tags; Train = $req.Train; RequestTag = $req.RequestTag
            }
            try {
                $results += Invoke-Request $request
            } catch {
                Write-Warning ("{0} PR {1}: {2}" -f $repo.Info.name, $pr.pullRequestId, $_.Exception.Message)
                $results += New-Result $request 'failed' $_.Exception.Message
            }
        }
    }
}

if ($results.Count -eq 0) {
    Write-Host 'No pull requests are tagged for a cherry-pick.' -ForegroundColor Green
} else {
    Write-Host ($results | Format-Table Repo, PR, Train, Result, Detail -AutoSize | Out-String)
}

# Lets a downstream pipeline (the release manifest) trigger only on runs that changed something.
if ($env:TF_BUILD -and $script:Changed) {
    Write-Host '##vso[build.addbuildtag]release-flow-changed'
}

$failed = @($results | Where-Object { $_.Result -eq 'failed' })
if ($failed.Count -gt 0) {
    throw ("{0} cherry-pick request(s) failed: {1}" -f $failed.Count, (($failed | ForEach-Object { '{0} PR {1}' -f $_.Repo, $_.PR }) -join ', '))
}
