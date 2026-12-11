# renovate-azure-devops-marketplace

To allow Renovate to update Azure DevOps Marketplace extensions for Azure Pipelines, this repo generates a file with all versions of all tasks currently published to the Azure DevOps marketplace.

## Contents

### `01-update-extension-cache.ps1`

Refreshes the separate cache checkout with the latest data from the Visual Studio Azure DevOps Marketplace. Pass its path with `-CachePath` (defaults to `.cache`).

### `.cache`

The `cache` branch contains this data independently of `main`. Its `extensions.json` file contains a list of all public extensions published in the Azure Pipelines category on the Visual Studio Azure DevOps Marketplace.

Publisher folders are sharded by their first character, uppercased: for example,
`S/SciPlay/pagerduty-change-event`. Digits use their own shard; other initial
characters use `_`. Publisher and extension names retain their original spelling.
Each extension folder contains:

 * `extension.json` - the list of all versions of the extension ever published to the Azure DevOps Marketplace.

And then per version the data for that specific extension version.

 * `extension.vsomanifest` - the manifest data that contains the contribution-id for each task.
 * `task.json` - the manifest data for that specific task version.

### `02-generate-renovate-data-marketplace.ps1`

Uses the cache checkout to generate the datafile used by [Renovate](https://github.com/renovatebot/renovate). Pass its path with `-CachePath` (defaults to `.cache`).

The generator stores per-extension task summaries under `.cache/.summaries`,
outside the raw publisher trees. A normal run reparses only extensions whose Git
tree, summary format, or generator fingerprint changed, then assembles the entire
published JSON from all current summaries. Shared task names and IDs retain versions
from every contributing extension.

Use `-FullRebuild` to ignore the summaries for the authoritative result and reread
all raw manifests. With an existing compatible baseline, this also compares the
incremental and full results, reports drift, and refreshes the summaries. A failed
full build does not publish an incremental fallback. `-ReportPath` saves the
comparison and read counts; `-Verbose` enables per-version diagnostics.

Known missing contribution directories remain excluded, as in the original full
generator. Task records with missing identifiers retain the original key-generation
behavior rather than silently changing published data. Diagnostics are retained in
summaries and reported even when those summaries are reused. Restoring raw files changes the
extension's tree and invalidates its summary. Unreadable or malformed required JSON
fails the build rather than producing a trusted summary.

### `03-generate-renovate-data-builtin.ps1`

Uses the API of an actual Azure DevOps organization to retrieve the latest available tasks that ship with the product.

### `azure-pipelines-marketplace-tasks.json`

The latest data file containing the data retrieved from the Azure DevOps Marketplace used by [Renovate](https://github.com/renovatebot/renovate) to propose updates to your Azure Pipelines workflows.

### `azure-pipelines-builtin-tasks.json`

 The latest data file containing the data retrieved from Azure DevOps used by [Renovate](https://github.com/renovatebot/renovate) to propose updates to your Azure Pipelines workflows.
 
## How is it used

The data in this repository is updated daily through a GitHub Action, and the updated datafile is commited to this repository.

Monday through Saturday use incremental marketplace generation. Sunday at 04:05 UTC
performs a full rebuild instead; manual runs can select `full_rebuild`. The built-in
task data is always regenerated. Full marketplace rebuilds read the existing raw
cache, not a fresh download of all Marketplace history.

The workflow checks out `main` into `src` and `cache` into its sibling `.cache`.
`Initialize-MarketplaceCache.ps1 -CachePath ../.cache` migrates an older cache to
shards once, preserving publisher subtree IDs. It requires a clean, separate cache
checkout. Commit the migrated/refreshed raw cache before generating summaries; the
first generation automatically populates every summary and later runs reuse them.
The workflow handles initialization, raw cache commits, summary commits, and
published JSON commits in that order.

For a local bootstrap, run the initializer from `src`, commit the cache changes,
then set `$env:SKIP_COMMIT = "true"` and run
`.\02-generate-renovate-data-marketplace.ps1 -CachePath ../.cache -FullRebuild`.
Commit `.summaries` on the cache branch and the generated JSON on the source branch
only after reviewing the result. A non-Git or dirty raw cache uses an explicitly
reported full, non-caching build. Rebuilding summaries cannot recover raw files
that are missing from the cache.

Renovate [downloads the datafile from this repository on a regular basis and updates the main repository](https://github.com/renovatebot/renovate/blob/main/tools/static-data/generate-azure-pipelines-marketplace-tasks.mjs). The [file used by the current version of Renovate can be found here](https://github.com/renovatebot/renovate/blob/main/data/azure-pipelines-marketplace-tasks.json).
