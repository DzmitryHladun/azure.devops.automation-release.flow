# Release manifest

Generates a **components being released** table for a release train and writes it into an
Azure DevOps dashboard Markdown widget. Versions, links and deployment status are all read from
Azure DevOps, so nothing is typed by hand. Below the components it lists the train's
**cherry-picks**: what has entered the release branch, and what QA has tagged that has not yet.

This is step 3 of the [release flow](../README.md#release-flow). The script is not tied to an
organization, project or repository: everything specific lives in the shared instance config
under [`configs/`](../configs/example.json) — the top-level `train` and `repositories` blocks and
this automation's `releaseManifest` section.

| File | Purpose |
|------|---------|
| `New-ReleaseManifest.ps1` | Resolves versions, links, deployment status and cherry-picks from Azure DevOps. |
| `release-components.md` | Generated output (gitignored) — the file the widget renders. |

## Usage

```powershell
cd release-manifest
$cfg = '..\configs\example.json'
.\New-ReleaseManifest.ps1 -ConfigPath $cfg -Train auto                    # the current train
.\New-ReleaseManifest.ps1 -ConfigPath $cfg -Train auto -Target previous    # the train before it
.\New-ReleaseManifest.ps1 -ConfigPath $cfg -Train 2026.46                  # a specific train
.\New-ReleaseManifest.ps1 -ConfigPath $cfg -Train 2026.46 -Compare         # also diff against the widget
```

The release train is the only input. Locally the script authenticates with the Azure CLI; if it
reports it cannot get a token:

```powershell
az login --scope 499b84ac-1321-427f-aa17-267ca6975798/.default
```

## Config reference

### Shared blocks

| Key | Default | Meaning |
|-----|---------|---------|
| `collectionUri` / `organization` | `SYSTEM_COLLECTIONURI` | Organization: `https://dev.azure.com/<org>`, `https://<org>.visualstudio.com`, a Server collection, or `organization` as shorthand for the first. |
| `project` | `SYSTEM_TEAMPROJECT` | Project holding the repos, releases and dashboard. |
| `train.branchName` | `release/{train}` | Release branch template. Up to and including `{train}` it is the **train prefix** (`release/{train}`); any suffix after it is allowed. |
| `train.existingBranchPrefix` | derived from `branchName` | Overrides the train prefix. |
| `train.trainPattern` | `\d{4}\.\d{2}` | Regex a train name matches, used to read trains out of branch names. |
| `repositories[]` | — | Repos with release branches. Their cherry-picks are listed; `integrationBranch` (default: the repo's default branch) is where tagged PRs are found. |

Without `collectionUri` / `organization` / `project` the script uses the organization and project
of the pipeline running it, so a config that omits them needs them set to run locally.

### `releaseManifest`

| Key | Default | Meaning |
|-----|---------|---------|
| `trainAutoDetect` | `isoWeek` | How `-Train auto` picks a train — see below. |
| `trainSourceRepo` | first `branch` component's repo, else the first `repositories` entry | Repo whose release branches define the trains. |
| `tagFormat` | `{prefix}.{train}.{n}` | Tag name for `tag` components. `{train}` and `{n}` (the build ordinal) are required; `{prefix}` is the component's `tagPrefix`. A component can set its own `tagFormat`. |
| `releaseLookbackDays` | `45` | How far back classic releases are indexed for status. |
| `gateEnvironmentPattern` | `(?i)pre.?prod` | Release environment that counts as the pre-production gate. |
| `ignoreEnvironmentPattern` | `(?i)staging\|sync\|test` | Release environments that are neither gate nor region. |
| `targets.current` | — | `{ "dashboardId", "widgetId", "team"? }` — the widget for the current train. |
| `targets.previous` | — | The same for the previous train. Optional; turn the pipeline's `previous` parameter off without it. |
| `titleFormat` | `Release {0}. Last update {1} UTC` | Heading, with `{0}` the train and `{1}` the UTC timestamp. |
| `showCherryPicks` | `true` | Add the cherry-pick section. |
| `components` | required | What ships — see [Components](#components). |

`trainAutoDetect`:

- **`newestBranch`** — the newest train with a release branch; `-Target previous` takes the one
  before it. Trains sort naturally, so `Sprint-10` follows `Sprint-9`.
- **`isoWeek`** — the train named after the current ISO week (`yyyy.ww`), so a new train starts
  every Monday; `-Target previous` uses the week before. For teams that name a train after the
  week it ships but cut the branch a week ahead, where the newest branch has not started yet. The
  branch still has to exist: an early-cut or skipped week warns and falls back to the newest
  train that is not in the future. Only meaningful when trains are named `yyyy.ww`.

Set `team` on a target when the dashboard belongs to a team rather than the project.
`-DashboardId` / `-WidgetId` override a target for a single run. Generating without publishing
needs no target at all. Keys the script does not read are ignored.

## Components

Each entry in `components` has a `name`, a `kind` and the fields that kind needs.

| kind | Needs | Version comes from | Status comes from |
|------|-------|--------------------|-------------------|
| `branch` | `repo` | newest branch under the train prefix | the newest release built from that branch |
| `tag` | `repo`, `tagPrefix` and/or `tagFormat` | highest `{n}` among tags matching `tagFormat` | the newest release built from that tag |
| `group` | `children` | nothing itself — a `##` heading with its own table | — |

Optional fields:

- `"enabled": false` — keep the entry but leave it off the dashboard.
- `"optional": true` (`branch`) — omit the row when the train has no branch, instead of warning.
- `"preferReleaseDefinitionId": N` — pin which release definition supplies the status when a ref
  feeds more than one. Otherwise the lowest definition id wins, with a warning.
- `"tagFormat"` (`tag`) — this component's own tag naming.

Tag and branch components resolve without naming a release definition: a classic release records
both the repo and the ref it was built from in `artifacts[].definitionReference`, so one pass
over recent releases indexes the whole project. The repo is part of that key, because two repos
can cut release branches of the same name.

### Omitted, not unresolved

No component ships every train, so a `tag` component with nothing tagged for the train is simply
omitted, and a group left with no rows prints no heading. Nothing has to be maintained per train.
A repo whose deployables come and go independently is best configured as a group of tag
components, one per prefix.

That silence would hide a typo, so a `tagPrefix` / `tagFormat` matching **no** tag at all in the
repo is treated as a configuration error: it warns and renders `**UNRESOLVED**`. A `branch`
component with no branch for the train does the same unless it is `optional`.

## Output

A table of the standalone components, then one `##` section and table per group, then the
cherry-picks. Component rows follow the order in the config. Every component row carries two
links:

- **Version** → the source: the branch, the tag, or the build.
- **Status** → the release deploying it (or the build, when there is no release).

| Status | Meaning |
|--------|---------|
| `live` | every production region succeeded |
| `3/6 live` | partially rolled out |
| `pre-prod` | the pre-production gate succeeded, no region live yet |
| `pending` | not through pre-production |
| `build only` | a build exists for this version but no release ran it |
| `no release` | nothing found for the version at all |

Regions are whatever release environments are left after the gate and the ignored environments
are set aside, so a new region counts itself without a config change.

### Cherry-picks

For each of the shared `repositories`, the `## Cherry-picks` table lists:

| Rows | Status |
|------|--------|
| every PR into the train's release branch — automated or by hand — oldest first | `merged`, `PR open`, `draft PR`, `abandoned` |
| PRs into `integrationBranch` (closed within `cherryPick.lookbackDays`) carrying a request tag for this train, or the generic request tag while this is the newest train | `requested` |
| the same, carrying the failed tag for this train | `conflict` |

The Change cell links the original PR when the description names one (`!123`, which the
cherry-pick automation always writes), otherwise the PR itself. Tag names come from the
`cherryPick` section, with the same defaults as the cherry-pick automation. A repo that cannot be
read warns and is left out; the rest of the manifest is still published. With no rows the section
is omitted.

The heading's time is stamped when the data is **read**, not when the widget is written — the
pipeline sends the generated file verbatim. Because it changes every run, every run writes: the
widget shows "last refreshed", which makes a stale dashboard obvious.

## How it reaches the dashboard

The script writes the markdown **into the widget** through the Dashboards REST API, so nothing is
committed:

```powershell
.\New-ReleaseManifest.ps1 -ConfigPath $cfg -Train auto -Publish            # generate and publish
.\New-ReleaseManifest.ps1 -ConfigPath $cfg -Train auto -Publish -WhatIf    # show what would be published
.\New-ReleaseManifest.ps1 -ConfigPath $cfg -PublishFile .\release-components.md   # publish an existing file
```

The widget must stay in **inline markdown** mode. Pointed at a file in a repo, its settings would
stop being the markdown and there would be nothing to update. Publishing is a no-op when the
widget already matches, so re-sending the same file leaves the widget and its eTag alone.

## Running it from a pipeline

`cicd/release-manifest-dashboard.yaml` refreshes the dashboard without committing anything.
**Generate** runs the script and keeps the markdown as a build artifact; **Publish** writes that
same artifact into the widget, byte for byte, so the dashboard shows exactly what was archived.

| Parameter | Default | Meaning |
|-----------|---------|---------|
| `configPath` | `configs/example.json` | Which instance to run. |
| `train` | `auto` | Pin a train; the previous widget is always auto-detected. |
| `previous` | `true` | Also generate and publish `targets.previous`. |
| `dashboardId` | blank | Override the config's dashboard for one run. |

It has no schedule, and `trigger` and `pr` are `none`, so it only runs when queued by hand, with
`configPath` set to a real config. For a real instance, copy the YAML, set `configPath`'s default
to your config and add a `schedules:` block, for example `cron: "0 7-18 * * Mon-Fri"` for hourly
on weekdays.

### Refreshing as soon as the flow changes something

The release-branch and cherry-pick automations tag their own run `release-flow-changed` when it
created a branch or a cherry-pick PR. In the instance copy, add a pipeline resource trigger per
upstream pipeline, filtered on that tag, so the dashboard refreshes within minutes of a change but
not after every no-op poll:

```yaml
resources:
  pipelines:
    - pipeline: releaseBranch
      source: '<release-branch pipeline name>'
      trigger:
        tags: [ release-flow-changed ]
    - pipeline: cherryPick
      source: '<cherry-pick pipeline name>'
      trigger:
        tags: [ release-flow-changed ]
```

The pipeline names are whatever the instance registered them as, which is why this lives in the
instance copy rather than the generic YAML.

### Permissions the pipeline needs

It authenticates as the project's build identity (`<Project> Build Service (<org>)`) with
`SYSTEM_ACCESSTOKEN` — there is no secret to store. That identity needs:

| Permission | Why |
|------------|-----|
| **Edit** on the target dashboard | to write the manifest into the widget |
| **Read** on Code (component repos and `repositories`) | to list release branches, tags and pull requests |
| **View builds** | to resolve build numbers and links |
| **View releases** | to resolve release status and links |

**View releases** is the one most likely to be missing — grant it under Pipelines → Releases →
Security. **Edit on the dashboard** only shows up at the Publish stage: the build identity is not a
dashboard editor by default.

## Limits

- One project per config: repos, releases and the dashboard must share it.
- Status comes from **classic** releases created in the last `releaseLookbackDays`. A ref
  deployed only by a YAML pipeline shows `build only`.
- Every component needs a release branch or a train-numbered tag. A pipeline that builds from
  `main` with no train marker cannot be listed.
- The status vocabulary and table headings are fixed.
- `**UNRESOLVED**` plus a warning means a configuration error, not a quiet train.
