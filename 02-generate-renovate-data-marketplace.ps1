[CmdletBinding()]
param (
    [string]$CachePath = ".cache",
    [switch]$FullRebuild,
    [string]$ReportPath,
    [string]$MetricsPath
)

$ErrorActionPreference = "Stop"
. "$PSScriptRoot/lib/marketplace-cache.ps1"
$CachePath = (Resolve-Path -LiteralPath $CachePath).ProviderPath
Assert-CacheLayout $CachePath
$clock = [Diagnostics.Stopwatch]::StartNew()
$schemaVersion = 1
$fingerprint = (@($PSCommandPath, "$PSScriptRoot/lib/marketplace-cache.ps1") | ForEach-Object {
    $content = [System.IO.File]::ReadAllText($_).Replace("`r`n", "`n")
    [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($content)))
}) -join ":"
$metrics = [ordered]@{
    mode = "incremental"
    extensions = 0
    summariesReused = 0
    summariesRebuilt = 0
    invalidations = [ordered]@{ missing = 0; invalid = 0; inputsChanged = 0; incompatible = 0 }
    rawExtensionsRead = 0
    rawManifestsRead = 0
    versionsWithoutManifest = 0
    invalidTaskVersions = 0
    sourceWarnings = 0
    noTaskExtensions = 0
    keys = 0
    versionPairs = 0
    elapsedSeconds = 0
}

function Add-TaskVersion {
    param ($Map, [string]$Name, [string]$Version)
    $key = $Name.ToLowerInvariant()
    if (-not $Map.ContainsKey($key)) {
        $Map[$key] = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    }
    [void]$Map[$key].Add($Version)
}

function Merge-TaskMap {
    param ($Destination, $Source)
    foreach ($key in $Source.Keys) {
        foreach ($version in $Source[$key]) { Add-TaskVersion $Destination $key $version }
    }
}

function ConvertTo-CanonicalTasks {
    param ($Map)
    $result = [ordered]@{}
    foreach ($key in ($Map.Keys | Sort-Object)) {
        $result[$key] = [string[]]@($Map[$key] | Sort-Object -Unique -Property { [System.Version]$_ })
    }
    return $result
}

function New-Aggregate {
    $result = @{}
    Add-TaskVersion $result "automatedanalysis-marketplace" "0.198.0"
    Add-TaskVersion $result "automatedanalysis-marketplace" "0.171.0"
    return $result
}

function Read-RawJson {
    param ([string]$Path)
    $metrics.rawManifestsRead++
    $value = [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json -AsHashtable
    if ($value -isnot [System.Collections.IDictionary]) { throw "Expected a JSON object in $Path" }
    return $value
}

function Get-ExtensionTasks {
    param ($Entry)
    $metrics.rawExtensionsRead++
    $diagnostics[$Entry.path] = [System.Collections.Generic.List[string]]::new()
    $result = @{}
    $extensionPath = Join-Path $CachePath $Entry.path
    $metadata = Read-RawJson (Join-Path $extensionPath "extension.json")
    foreach ($version in ($metadata.versions | Where-Object flags -eq 1)) {
        Write-Verbose "$($Entry.publisher)/$($Entry.extension): Processing version $($version.version)"
        $versionPath = Join-Path $extensionPath $version.version
        $manifestPath = Join-Path $versionPath "extension.vsomanifest"
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
            $metrics.versionsWithoutManifest++
            Write-Verbose "No task contribution manifest: $manifestPath"
            continue
        }
        $manifest = Read-RawJson $manifestPath
        foreach ($contribution in ($manifest.contributions | Where-Object type -eq "ms.vss-distributed-task.task")) {
            $taskPath = Join-Path $versionPath ([string]$contribution.properties.name)
            if (-not (Test-Path -LiteralPath $taskPath -PathType Container)) {
                $relative = [IO.Path]::GetRelativePath($CachePath, $taskPath).Replace('\', '/')
                $diagnostics[$Entry.path].Add("Missing task contribution directory (excluded): $relative")
                continue
            }
            $files = Get-ChildItem -LiteralPath $taskPath -Filter task.json -Recurse -File
            foreach ($file in $files) {
                $task = Read-RawJson $file.FullName
                $parsedVersion = $null
                $rawVersion = "0$($task.version.Major).0$($task.version.Minor).0$($task.version.Patch)"
                if (-not [System.Version]::TryParse($rawVersion, [ref]$parsedVersion)) {
                    $metrics.invalidTaskVersions++
                    $diagnostics[$Entry.path].Add("Could not parse task version: $($task.name), $rawVersion")
                    continue
                }
                $prefix = "$($Entry.publisher).$($Entry.extension).$($contribution.id)"
                if ($task.name -isnot [string]) {
                    $diagnostics[$Entry.path].Add("Task has no string name; retaining its legacy key: $([IO.Path]::GetRelativePath($CachePath, $file.FullName).Replace('\', '/'))")
                }
                Add-TaskVersion $result $task.name $parsedVersion.ToString()
                Add-TaskVersion $result "$prefix.$($task.name)" $parsedVersion.ToString()
                if ($task.id -isnot [string]) {
                    $diagnostics[$Entry.path].Add("Task has no string ID; retaining its legacy key: $([IO.Path]::GetRelativePath($CachePath, $file.FullName).Replace('\', '/'))")
                }
                Add-TaskVersion $result $task.id $parsedVersion.ToString()
                Add-TaskVersion $result "$prefix.$($task.id)" $parsedVersion.ToString()
            }
        }
    }
    return (ConvertTo-CanonicalTasks $result)
}

function Test-Summary {
    param ($Summary, $Entry)
    if ($Summary -isnot [System.Collections.IDictionary] -or
        $Summary.schemaVersion -ne $schemaVersion -or $Summary.generatorFingerprint -cne $fingerprint -or
        $Summary.publisher -cne $Entry.publisher -or $Summary.extension -cne $Entry.extension -or
        $Summary.sourceTree -cne $Entry.tree -or $Summary.tasks -isnot [System.Collections.IDictionary] -or
        $Summary.warnings -isnot [array]) {
        return $false
    }
    foreach ($warning in $Summary.warnings) { if ($warning -isnot [string]) { return $false } }
    foreach ($key in $Summary.tasks.Keys) {
        if ($key -isnot [string] -or $key -cne $key.ToLowerInvariant() -or $Summary.tasks[$key] -isnot [array]) { return $false }
        foreach ($version in $Summary.tasks[$key]) {
            $parsed = $null
            if ($version -isnot [string] -or -not [Version]::TryParse($version, [ref]$parsed)) { return $false }
        }
    }
    return $true
}

function Read-SummaryJson {
    param ([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $content = [System.IO.File]::ReadAllText($Path)
    try { return ($content | ConvertFrom-Json -AsHashtable) }
    catch {
        Write-Warning "Invalid summary JSON; rebuilding: $Path. $($_.Exception.Message)"
        return $null
    }
}

function Compare-TaskMaps {
    param ($Incremental, $Full)
    $addedKeys = @($Full.Keys | Where-Object { -not $Incremental.Contains($_) } | Sort-Object)
    $removedKeys = @($Incremental.Keys | Where-Object { -not $Full.Contains($_) } | Sort-Object)
    $changed = [ordered]@{}
    foreach ($key in ($Full.Keys | Sort-Object)) {
        if (-not $Incremental.Contains($key)) { continue }
        $old = [System.Collections.Generic.HashSet[string]]::new([string[]]$Incremental[$key], [StringComparer]::Ordinal)
        $new = [System.Collections.Generic.HashSet[string]]::new([string[]]$Full[$key], [StringComparer]::Ordinal)
        $added = @($Full[$key] | Where-Object { -not $old.Contains($_) })
        $removed = @($Incremental[$key] | Where-Object { -not $new.Contains($_) })
        if ($added.Count -or $removed.Count) { $changed[$key] = @{ added = $added; removed = $removed } }
    }
    return [ordered]@{ addedKeys = $addedKeys; removedKeys = $removedKeys; changedVersions = $changed }
}

$cacheable = $false
$sourceCommit = $null
$trees = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
if (Test-Path -LiteralPath (Join-Path $CachePath ".git")) {
    Assert-CacheRepository $CachePath
    $dirty = Invoke-CacheGit $CachePath @("status", "--porcelain", "-z", "--untracked-files=all", "--", ".", ":(exclude).summaries")
    if (-not $dirty) {
        $cacheable = $true
        $sourceCommit = (Invoke-CacheGit $CachePath @("rev-parse", "HEAD")).Trim()
        $listing = Invoke-CacheGit $CachePath @("ls-tree", "-r", "-d", "-z", $sourceCommit)
        foreach ($item in $listing.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
            if ($item -match '^040000 tree ([0-9a-f]+)\t([^/]+/[^/]+/[^/]+)$') {
                $trees[$Matches[2]] = $Matches[1]
            }
        }
    }
}
if (-not $cacheable) {
    Write-Warning "Raw cache is not a clean committed checkout; performing a full build without reading or writing reusable summaries."
}

$summaryRoot = Join-Path $CachePath ".summaries"
$manifestFile = Join-Path $summaryRoot "manifest.json"
$summaryManifest = if ($cacheable) { Read-SummaryJson $manifestFile } else { $null }
$hasBaseline = $cacheable -and $summaryManifest -is [System.Collections.IDictionary] -and $summaryManifest.schemaVersion -eq $schemaVersion -and
    $summaryManifest.generatorFingerprint -ceq $fingerprint
$doFull = $FullRebuild -or -not $hasBaseline
$metrics.mode = if (-not $cacheable) { "uncached-full" } elseif (-not $hasBaseline) {
    if (Test-Path -LiteralPath $manifestFile) { "invalidated-full" } else { "bootstrap" }
} elseif ($FullRebuild) { "full" } else { "incremental" }

$inventory = [System.IO.File]::ReadAllText((Join-Path $CachePath "extensions.json")) | ConvertFrom-Json -AsHashtable
$entries = [System.Collections.Generic.List[object]]::new()
foreach ($extension in $inventory) {
    $publisher = $extension.publisher.publisherName
    $name = $extension.extensionName
    $path = Get-ExtensionRelativePath $publisher $name
    if ($cacheable -and -not $trees.ContainsKey($path)) { throw "Listed extension is missing from committed cache: $path" }
    $entries.Add(@{ publisher = $publisher; extension = $name; path = $path; tree = $trees[$path] })
}
$metrics.extensions = $entries.Count
$pending = @{}
$diagnostics = @{}
$emptyExtensions = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$candidate = New-Aggregate
if ($hasBaseline) {
    foreach ($entry in $entries) {
        $summaryFile = Join-Path $summaryRoot "$($entry.path).json"
        $summary = Read-SummaryJson $summaryFile
        if (Test-Summary $summary $entry) {
            $tasks = $summary.tasks
            $diagnostics[$entry.path] = $summary.warnings
            $metrics.summariesReused++
        }
        else {
            $reason = if (-not (Test-Path -LiteralPath $summaryFile)) { "missing" } elseif (-not $summary) {
                "invalid"
            } elseif ($summary.sourceTree -cne $entry.tree) { "inputsChanged" } else { "incompatible" }
            $metrics.invalidations[$reason]++
            Write-Verbose "Rebuilding summary ($reason): $($entry.path)"
            $tasks = Get-ExtensionTasks $entry
            $pending[$entry.path] = $tasks
        }
        if ($tasks.Count -eq 0) { [void]$emptyExtensions.Add($entry.path) }
        Merge-TaskMap $candidate $tasks
    }
}

$comparison = $null
if ($doFull) {
    $aggregate = New-Aggregate
    foreach ($entry in $entries) {
        $tasks = Get-ExtensionTasks $entry
        $pending[$entry.path] = $tasks
        if ($tasks.Count -eq 0) { [void]$emptyExtensions.Add($entry.path) }
        else { [void]$emptyExtensions.Remove($entry.path) }
        Merge-TaskMap $aggregate $tasks
    }
    $result = ConvertTo-CanonicalTasks $aggregate
    if ($hasBaseline) {
        $comparison = Compare-TaskMaps (ConvertTo-CanonicalTasks $candidate) $result
        $differenceCount = $comparison.addedKeys.Count + $comparison.removedKeys.Count + $comparison.changedVersions.Count
        if ($differenceCount) {
            Write-Warning "Full rebuild repaired drift: $($comparison.addedKeys.Count) added keys, $($comparison.removedKeys.Count) removed keys, $($comparison.changedVersions.Count) keys with changed versions. Publishing the full result."
        }
    }
}
else {
    $result = ConvertTo-CanonicalTasks $candidate
}

# Nothing persistent is replaced until both candidate and full parsing have succeeded.
if ($cacheable) {
    $currentCommit = (Invoke-CacheGit $CachePath @("rev-parse", "HEAD")).Trim()
    $dirty = Invoke-CacheGit $CachePath @("status", "--porcelain", "-z", "--untracked-files=all", "--", ".", ":(exclude).summaries")
    if ($currentCommit -cne $sourceCommit -or $dirty) {
        throw "Raw cache changed during generation; refusing to save summaries for a different snapshot."
    }
    foreach ($entry in $entries) {
        if (-not $pending.ContainsKey($entry.path)) { continue }
        Write-CacheJson (Join-Path $summaryRoot "$($entry.path).json") ([ordered]@{
            schemaVersion = $schemaVersion
            generatorFingerprint = $fingerprint
            publisher = $entry.publisher
            extension = $entry.extension
            sourceTree = $entry.tree
            tasks = $pending[$entry.path]
            warnings = [string[]]@($diagnostics[$entry.path])
        })
    }
    $manifest = [ordered]@{
        schemaVersion = $schemaVersion
        generatorFingerprint = $fingerprint
        lastFullSourceCommit = if ($doFull) { $sourceCommit } else { $summaryManifest.lastFullSourceCommit }
    }
    if ($doFull) { Write-CacheJson $manifestFile $manifest }
    if (Test-Path -LiteralPath $summaryRoot) {
        $expected = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $entries) { [void]$expected.Add("$($entry.path).json") }
        foreach ($file in [System.IO.Directory]::EnumerateFiles($summaryRoot, "*.json", [System.IO.SearchOption]::AllDirectories)) {
            $relative = [System.IO.Path]::GetRelativePath($summaryRoot, $file).Replace('\', '/')
            if ($relative -match '^[A-Z0-9_]/[^/]+/[^/]+\.json$' -and -not $expected.Contains($relative)) {
                [System.IO.File]::Delete($file)
            }
        }
    }
}
Write-CacheJson "azure-pipelines-marketplace-tasks.json" $result
$metrics.summariesRebuilt = if ($cacheable) { $pending.Count } else { 0 }
$metrics.noTaskExtensions = $emptyExtensions.Count
$metrics.keys = $result.Count
foreach ($versions in $result.Values) { $metrics.versionPairs += $versions.Count }
$warnings = [ordered]@{}
foreach ($path in ($diagnostics.Keys | Sort-Object)) {
    if ($diagnostics[$path].Count) {
        $warnings[$path] = [string[]]@($diagnostics[$path])
        $metrics.sourceWarnings += $diagnostics[$path].Count
        foreach ($warning in $diagnostics[$path]) { Write-Verbose $warning }
    }
}
if ($metrics.sourceWarnings) {
    Write-Warning "$($metrics.sourceWarnings) raw-cache omissions or invalid task records across $($warnings.Count) extensions. Details are preserved in summaries and the report; use -Verbose to print them. A full rebuild cannot restore missing raw files."
}
$metrics.elapsedSeconds = [math]::Round($clock.Elapsed.TotalSeconds, 3)
$report = [ordered]@{ sourceCommit = $sourceCommit; metrics = $metrics; comparison = $comparison; warnings = $warnings }
if ($ReportPath) { Write-CacheJson $ReportPath $report }
if ($MetricsPath) { Write-CacheJson $MetricsPath $metrics }
$message = "Marketplace $($metrics.mode): $($metrics.extensions) extensions, $($metrics.summariesReused) summaries reused, $($metrics.summariesRebuilt) rebuilt, $($metrics.rawManifestsRead) raw manifests read, $($metrics.keys) keys, $($metrics.versionPairs) versions; $($metrics.elapsedSeconds)s."
Write-Output $message
if ($env:GITHUB_STEP_SUMMARY) {
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "### Marketplace generation`n`n$message`n"
    if ($comparison) {
        Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "Reconciliation: $($comparison.addedKeys.Count) added keys; $($comparison.removedKeys.Count) removed keys; $($comparison.changedVersions.Count) keys with changed versions. Full output is authoritative."
    }
}

if ($env:SKIP_COMMIT -ne "true") {
    git config --local user.email "jesse.houwing@gmail.com"
    git config --local user.name "Jesse Houwing"
    git add azure-pipelines-marketplace-tasks.json
    if ($LASTEXITCODE -ne 0) { throw "Failed to stage generated data" }
    git diff --cached --quiet
    if ($LASTEXITCODE -eq 1) {
        git commit -m "azure-pipelines-marketplace-tasks.json"
        if ($LASTEXITCODE -ne 0) { throw "Failed to commit generated data" }
        git push
        if ($LASTEXITCODE -ne 0) { throw "Failed to push generated data" }
    }
    elseif ($LASTEXITCODE -ne 0) { throw "Failed to inspect generated data changes" }
}
