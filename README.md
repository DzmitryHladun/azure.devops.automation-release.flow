# Azure DevOps - Release automation flow

Automation that operates on Azure DevOps itself — dashboards, work items, pipelines, reporting —
as opposed to the product code or its infrastructure.

| Directory | Purpose |
|-----------|---------|
| `configs/` | Shared instance configs — one file per organization / release flow, starting from `example.json`. |
| `release-branch/` | Creates release branches in a set of repos at a scheduled day and time. |
| `release-cherry-pick/` | Cherry-picks QA-tagged, merged PRs into the release branch through cherry-pick PRs. |
| `release-manifest/` | Publishes a train's components, deployment status and cherry-picks to a dashboard widget. |
| `cicd/` | Azure Pipelines YAML for the automations above. |

## Conventions

One directory per automation, each self-contained in code with its own README. Configuration is
shared: an instance is one file under `configs/`, with common blocks at the top and one section
per automation. Pipeline YAML lives in `cicd/`, named after the automation it runs.

Automations authenticate with `SYSTEM_ACCESSTOKEN` in a pipeline and the Azure CLI locally —
there is no secret to store for Azure DevOps' own APIs. Anything that does need a secret takes it
from a variable group linked to Key Vault, never inline in YAML.

PowerShell follows the conventions in the DevOps repo's `.claude/rules/powershell.md`:
comment-based help with `.PARAMETER` and `.NOTES`, `Set-StrictMode -Version Latest`,
`$ErrorActionPreference = 'Stop'`, `[CmdletBinding(SupportsShouldProcess)]` with `-WhatIf` on
anything that mutates state, `Verb-Noun` naming, and no `2>$null` error swallowing. Those rule
files are not copied here — see `.claude/rules/` in the `DevOps` repo.

## Release flow

The three release automations form one flow for this branching model:

```
feature ──PR──▶ develop ──(test env, QA verifies, tags the PR)──┐
                                                                 ▼
main ──cut──▶ release/<train> ◀──cherry-pick PR── 2. release-cherry-pick
   1. release-branch                │
                                    └──▶ 3. release-manifest (dashboard: components, status, cherry-picks)
release/<train> ──▶ main ──▶ develop        (back-merge; not automated yet)
```

1. **[release-branch](release-branch/README.md)** cuts `release/<train>` from `main` in every
   repo when the configured weekday, time and time zone come round.
2. **[release-cherry-pick](release-cherry-pick/README.md)** picks each merged `develop` PR that QA
   has tagged `cherry-pick` (or `cherry-pick:<train>`) into the release branch through a
   cherry-pick PR, and records the outcome as a tag on the source PR.
3. **[release-manifest](release-manifest/README.md)** shows the train on a dashboard: component
   versions and per-region deployment status, plus every PR entering the release branch and every
   request still pending or in conflict.

Steps 1 and 2 tag a pipeline run `release-flow-changed` when they change something, so step 3's
pipeline can trigger on them and refresh within minutes.

All three read the same instance config, so the train naming (`train.branchName`) and the
repositories are defined once: the branch the cutter creates is the branch cherry-picks target
and the dashboard reads.

```json
{
  "organization": "…", "project": "…",
  "train":        { "branchName": "release/{train}-Sprint-{sprint}.{sprintWeek}", … },
  "repositories": [ { "name": "Web", "integrationBranch": "develop", "releaseSourceBranch": "main" } ],
  "releaseBranch":   { "schedule": { … } },
  "cherryPick":      { "requestTag": "cherry-pick", … },
  "releaseManifest": { "targets": { … }, "components": [ … ] }
}
```

`organization` and `project` are optional: without them each script uses the organization and
project of the pipeline running it. Every pipeline defaults to `configs/example.json` and has no
schedule; an instance copies the YAML, points `configPath` at its own file and adds a schedule,
as each automation's README describes.
