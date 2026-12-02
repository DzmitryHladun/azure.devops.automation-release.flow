# Release branch

Creates release branches in a set of Azure DevOps repos at a configured day and time. Polled
from a pipeline, it works out the most recent scheduled cut, names the branch for it, and
creates that branch in every repo that does not have one yet.

This is step 1 of the [release flow](../README.md#release-flow). The script is not tied to an
organization, project or repository: everything specific lives in the shared instance config
under [`configs/`](../configs/example.json) — the top-level `train` and `repositories` blocks and
this automation's `releaseBranch` section.

| File | Purpose |
|------|---------|
| `New-ReleaseBranch.ps1` | Works out whether a cut is due, names the branch, creates it in each repo. |

## Usage

```powershell
cd release-branch
$cfg = '..\configs\example.json'
.\New-ReleaseBranch.ps1 -ConfigPath $cfg -WhatIf                          # what a run now would do
.\New-ReleaseBranch.ps1 -ConfigPath $cfg -Now '2026-12-03 15:30' -WhatIf  # what a run then would do
.\New-ReleaseBranch.ps1 -ConfigPath $cfg                                  # cut whatever is due
.\New-ReleaseBranch.ps1 -ConfigPath $cfg -Force                           # cut a missed branch late
```

`-Now` without a UTC offset is read in the config's time zone; `2026-12-03T15:30:00Z` is UTC.
Locally the script authenticates with the Azure CLI:

```powershell
az login --scope 499b84ac-1321-427f-aa17-267ca6975798/.default
```

## How a run decides

1. **The last cut.** The most recent scheduled moment at or before now — the configured weekday
   and time in the configured time zone, so it follows daylight saving.
2. **The branch.** `train.branchName` with its tokens filled in for that cut.
3. **Each repo:**

| Repo state | Result |
|------------|--------|
| a branch under the train prefix exists | `exists` — left alone |
| missing, within `catchUpHours` of the cut | `created` from the head of `releaseSourceBranch` |
| missing, later than `catchUpHours` | `missed` — warns, creates nothing, unless `-Force` |
| the repo or source branch cannot be read, or the create is rejected | `failed` |

Running it again is always safe: an existing branch is never touched, so a rerun only fills gaps.
Repos are independent — one failure does not stop the others — and any `failed` repo makes the
run exit non-zero. `-WhatIf` reports `would create` instead of creating. A pipeline run that
created a branch tags itself `release-flow-changed`, which the release manifest can trigger on.

`missed` exists so that a branch deleted on purpose is not recreated by the next poll, and a
pipeline that was down for days does not cut a stale train. A repo added to the config mid-week
reports `missed` until the next cut, or until you run once with `-Force`.

## Config reference

### Shared blocks

| Key | Default | Meaning |
|-----|---------|---------|
| `collectionUri` / `organization` | `SYSTEM_COLLECTIONURI` | Organization: `https://dev.azure.com/<org>`, `https://<org>.visualstudio.com`, a Server collection, or `organization` as shorthand for the first. |
| `project` | `SYSTEM_TEAMPROJECT` | Project holding the repositories. |
| `repositories[].name` | required | Repository name. |
| `repositories[].releaseSourceBranch` | the repo's default branch | Branch to cut from — `main` in a flow where releases merge back into `main`. |
| `train.branchName` | required | Branch name template, e.g. `release/{train}`. |
| `train.existingBranchPrefix` | `branchName` up to and including `{train}` | A branch starting with this counts as already cut. |
| `train.trainOffsetWeeks` | `0` | Weeks between the cut and the week the train is named after. |
| `train.sprint.anchorDate` | — | Any day in the first week of a known sprint. |
| `train.sprint.anchorNumber` | `1` | That sprint's number. |
| `train.sprint.lengthWeeks` | required with `sprint` | Weeks per sprint. |

Without `collectionUri` / `organization` / `project` the script uses the organization and project
of the pipeline running it, so a config that omits them needs them set to run locally.

### `releaseBranch.schedule`

| Key | Default | Meaning |
|-----|---------|---------|
| `dayOfWeek` | required | `Monday` … `Sunday`. |
| `time` | required | `HH:mm`, in `timeZone`. |
| `timeZone` | required | Time zone id. |
| `intervalWeeks` | `1` | Cut every N weeks. |
| `anchorDate` | required when `intervalWeeks` > 1 | A `yyyy-MM-dd` cut date on `dayOfWeek`; cuts fall a whole number of intervals from it. |
| `catchUpHours` | `24` | How long after the cut a missing branch is still created. Keep it longer than the polling interval. |

Use a **Windows time zone id** such as `GMT Standard Time`, `W. Europe Standard Time` or `UTC`:
it works in Windows PowerShell 5.1 and in PowerShell 7 on Linux. IANA ids such as
`Europe/London` work only in PowerShell 7.

A cut time that falls in a spring-forward gap moves to the first time after it.

### Tokens

Tokens in `train.branchName` and `train.existingBranchPrefix`. The **train date** is the cut date
plus `trainOffsetWeeks` weeks.

| Token | Value |
|-------|-------|
| `{train}` | ISO week of the train date, `yyyy.ww` |
| `{sprint}` | sprint number of the train date's week, counted from `sprint.anchorDate` in steps of `lengthWeeks` (before the anchor too) |
| `{sprintWeek}` | week within that sprint, from 1 |
| `{date:<format>}` | the cut date in a .NET format, e.g. `{date:yyyyMMdd}` |

An unknown token, or `{sprint}` without a `sprint` block, is an error before any API call.

The default `existingBranchPrefix` means a hand-cut `release/2026.49-hotfix` also counts as
train 2026.49 being cut. The release manifest and the cherry-pick automation find release
branches by the same prefix.

**Example.** A team that cuts on Thursday for the train shipping the following week, in two-week
sprints, uses `trainOffsetWeeks: 1` and `release/{train}-Sprint-{sprint}.{sprintWeek}`. The cut on
Thursday 26 Nov 2026 (ISO week 48) is then named after week 49:
`release/2026.49-Sprint-35.1` when the sprint anchor makes week 49 the first week of sprint 35.

## Running it from a pipeline

`cicd/release-branch-cut.yaml` runs the script in one stage.

| Parameter | Default | Meaning |
|-----------|---------|---------|
| `configPath` | `configs/example.json` | Which instance to run. |
| `force` | `false` | Pass `-Force`. |

It has no schedule, because the default config is a placeholder; `trigger` and `pr` are `none`.
For a real instance, copy the YAML, set `configPath`'s default to your config and add a polling
schedule — the YAML's header shows an hourly weekday one. Polling is all it needs: the cut time is
in the config, and a run before the cut or after the branch exists changes nothing. Check the
pipeline's settings in Azure DevOps too: a schedule set in the UI overrides the YAML.

### Permissions the pipeline needs

It authenticates as the project's build identity (`<Project> Build Service (<org>)`) with
`SYSTEM_ACCESSTOKEN` — there is no secret to store. On **every configured repository** that
identity needs:

| Permission | Why |
|------------|-----|
| **Read** | to read the repo, its default branch and existing release branches |
| **Create branch** | to create the release branch |

Branch policies do not block creating a branch, so none need changing.

## Limits

- One project per config.
- Weekly-based cadence only (every N weeks on one weekday); no monthly or multi-day schedules.
- Every repo branches from its own source head at the moment of the run; there is no
  cross-repo commit pinning.
- It only creates branches. It does not tag, bump versions, or open pull requests.
