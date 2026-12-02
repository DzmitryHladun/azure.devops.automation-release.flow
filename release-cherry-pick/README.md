# Release cherry-pick

Cherry-picks merged pull requests into the release branch once QA has verified them. QA tags the
completed PR; a polled run cherry-picks it onto the train's release branch with Azure DevOps'
server-side cherry-pick and opens a **pull request** into the release branch. Nothing is pushed to
a release branch directly, so its branch policies, build validation and reviews still apply.

This is step 2 of the [release flow](../README.md#release-flow). The script is not tied to an
organization, project or repository: everything specific lives in the shared instance config
under [`configs/`](../configs/example.json) — the top-level `train` and `repositories` blocks and
this automation's `cherryPick` section.

| File | Purpose |
|------|---------|
| `Invoke-ReleaseCherryPick.ps1` | Finds tagged PRs, cherry-picks them, opens the PRs, updates the tags. |

## Usage

```powershell
cd release-cherry-pick
$cfg = '..\configs\example.json'
.\Invoke-ReleaseCherryPick.ps1 -ConfigPath $cfg -WhatIf                  # what a run would do
.\Invoke-ReleaseCherryPick.ps1 -ConfigPath $cfg                          # process every tagged PR
.\Invoke-ReleaseCherryPick.ps1 -ConfigPath $cfg -PullRequestId 1234      # just this PR
```

Locally the script authenticates with the Azure CLI:

```powershell
az login --scope 499b84ac-1321-427f-aa17-267ca6975798/.default
```

## How it is used

1. A feature is merged into the integration branch (`develop`) and deployed to test.
2. QA verifies it there, then adds a **request tag** to the completed PR:
   - `cherry-pick` — into the newest release train (the most recently cut release branch);
   - `cherry-pick:2026.49` — into that train, e.g. one still rolling out.
3. The next run cherry-picks the PR and opens `[2026.49] <original title>` into the release
   branch, linked to the same work items, with the original author as reviewer.
4. The request tag is replaced by the outcome on the source PR:

```
cherry-pick | cherry-pick:<train>
   ├─ cherry-pick PR opened → cherry-picked:<train>
   └─ conflict or error     → cherry-pick-failed:<train> + a comment mentioning the PR's author
```

Because the request tag is consumed, each request runs once. **Re-adding** a request tag retries
— after resolving a conflict by hand, or after the release branch moved on. A PR can carry several
train tags to go into several trains.

## How a run decides

For each configured repository:

1. Its release branches are listed under the train prefix (`train.branchName` up to `{train}`).
   The newest train is taken across all repositories; that is what the generic tag means.
2. Completed PRs into `integrationBranch` closed within `lookbackDays` are listed, oldest merge
   first so dependent changes are picked in order, and those with a request tag are kept.
3. For each PR × train requested:

| Situation | Result |
|-----------|--------|
| the train has no release branch in this repo | `skipped` — warns, the tag is left for a later run |
| an open or merged PR already exists from the cherry-pick branch into the release branch | `exists` — only the tags are fixed |
| the cherry-pick branch exists but has no PR (a run stopped half way) | a PR is opened from it — `picked` |
| the cherry-pick succeeds | PR opened — `picked` |
| the cherry-pick conflicts | comment + failed tag — `conflict` |
| anything else fails | comment + failed tag where possible — `failed` |

The cherry-pick branch name is deterministic (`cherry-pick/{pr}-on-{train}`), which is what makes a
rerun finish an interrupted request instead of repeating it.

A `conflict` is a normal outcome and is reported on the source PR, so the run stays green. Any
`failed` request makes the run exit non-zero. `-WhatIf` reports `would pick` and writes nothing —
no cherry-pick, PR, tag or comment. A pipeline run that opened a cherry-pick PR tags itself
`release-flow-changed`, which the release manifest can trigger on.

## Config reference

### Shared blocks

| Key | Default | Meaning |
|-----|---------|---------|
| `collectionUri` / `organization` | `SYSTEM_COLLECTIONURI` | Organization: `https://dev.azure.com/<org>`, `https://<org>.visualstudio.com`, a Server collection, or `organization` as shorthand for the first. |
| `project` | `SYSTEM_TEAMPROJECT` | Project holding the repositories. |
| `repositories[].name` | required | Repository name. |
| `repositories[].integrationBranch` | the repo's default branch | Branch whose completed PRs can be tagged — `develop` in the target flow. |
| `train.branchName` | `release/{train}` | Up to and including `{train}` it is the train prefix the release branch is found by. |
| `train.existingBranchPrefix` | derived from `branchName` | Overrides the train prefix. |
| `train.trainPattern` | `\d{4}\.\d{2}` | Regex a train name matches. |

When a train has several branches under the prefix, the least-suffixed, then highest, is used —
the same rule the release manifest uses.

### `cherryPick`

| Key | Default | Meaning |
|-----|---------|---------|
| `requestTag` | `cherry-pick` | Pick into the newest train. |
| `requestTrainTag` | `cherry-pick:{train}` | Pick into a named train. |
| `doneTag` | `cherry-picked:{train}` | Written once the cherry-pick PR exists. |
| `failedTag` | `cherry-pick-failed:{train}` | Written on a conflict or error. |
| `generatedBranch` | `cherry-pick/{pr}-on-{train}` | Cherry-pick branch; needs `{pr}` and `{train}`. |
| `titleFormat` | `[{train}] {title}` | Cherry-pick PR title; `{pr}` is also available. |
| `lookbackDays` | `30` | How far back completed PRs are scanned. |
| `addAuthorAsReviewer` | `true` | Add the original PR's author as a reviewer. |
| `autoComplete` | `false` | Set auto-complete (squash, delete the cherry-pick branch) so the PR merges once its policies pass. |
| `timeoutSeconds` | `120` | How long to wait for a cherry-pick operation to finish. |

Tags are matched case-insensitively, as Azure DevOps treats them.

## Running it from a pipeline

`cicd/release-cherry-pick.yaml` runs the script in one stage.

| Parameter | Default | Meaning |
|-----------|---------|---------|
| `configPath` | `configs/example.json` | Which instance to run. |
| `pullRequestId` | `0` | Process one PR only; `0` scans everything. |

It has no schedule, because the default config is a placeholder; `trigger` and `pr` are `none`.
For a real instance, copy the YAML, set `configPath`'s default to your config and add a polling
schedule — the YAML's header shows an every-15-minutes weekday one. A run with nothing tagged
changes nothing.

### Permissions the pipeline needs

It authenticates as the project's build identity (`<Project> Build Service (<org>)`) with
`SYSTEM_ACCESSTOKEN` — there is no secret to store. On **every configured repository** that
identity needs:

| Permission | Why |
|------------|-----|
| **Read** | to read branches and pull requests |
| **Create branch** | the cherry-pick creates `cherry-pick/…` branches |
| **Contribute to pull requests** | to open the PR, set tags and comment |

Release-branch policies apply to the cherry-pick PR as to any other. If policies require approval,
the PR waits for it; `autoComplete` only merges once they pass.

## Limits

- Only completed PRs into `integrationBranch` are considered; a PR tagged elsewhere is ignored.
- The whole PR is cherry-picked, not a selection of its commits.
- A change that depends on another change not yet in the release branch will conflict; pick the
  dependency first, or let the conflict comment route it to a person.
- Tagging is how requests are made and how state is kept, so removing an outcome tag by hand
  forgets that state; the deterministic branch name still stops a duplicate PR.
- Bringing release fixes back into `develop`, and releases into `main`, are not automated here.
