$ErrorActionPreference = "Stop"
. "$PSScriptRoot/../lib/marketplace-cache.ps1"
$generator = Join-Path $PSScriptRoot "../02-generate-renovate-data-marketplace.ps1"
$initializer = Join-Path $PSScriptRoot "../Initialize-MarketplaceCache.ps1"
$root = Join-Path ([System.IO.Path]::GetTempPath()) "marketplace-summaries-$([guid]::NewGuid())"
$cache = Join-Path $root "cache with spaces"
$output = Join-Path $root "output"
$previousSkip = $env:SKIP_COMMIT

function Assert-True {
    param ([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Commit-Fixture {
    Invoke-CacheGit $cache @("add", "-A") | Out-Null
    Invoke-CacheGit $cache @("-c", "commit.gpgsign=false", "-c", "user.name=Cache test", "-c", "user.email=test@example.invalid",
        "commit", "--quiet", "-m", "Fixture change") | Out-Null
}

function Run-Generator {
    param ([switch]$Full)
    & $generator -CachePath $cache -FullRebuild:$Full -ReportPath (Join-Path $output "report.json") | Out-Null
    return ([IO.File]::ReadAllText((Join-Path $output "report.json")) | ConvertFrom-Json -AsHashtable)
}

try {
    New-Item -ItemType Directory -Path $cache, $output -Force | Out-Null
    Invoke-CacheGit $cache @("init", "--quiet") | Out-Null
    Invoke-CacheGit $cache @("config", "core.autocrlf", "false") | Out-Null
    Assert-True ((Get-PublisherShard "$([char]0x017F)publisher") -eq "_") "Non-ASCII initial did not use the reserved shard"
    $inventory = @()
    foreach ($publisher in @("a", "Aardvark", "0publisher", "-other")) {
        $inventory += @{ publisher = @{ publisherName = $publisher }; extensionName = "one" }
        $ext = Join-Path $cache "$publisher/one"
        $versions = @()
        if ($publisher -in @("a", "Aardvark")) {
            $versions = @(@{ version = "1.0.0"; flags = 1 })
            $major = if ($publisher -eq "a") { 1 } else { 2 }
            Write-CacheJson (Join-Path $ext "1.0.0/task/nested/task.json") @{
                name = "Shared"; id = "shared-id"; version = @{ Major = $major; Minor = 0; Patch = 0 }
            }
            $contributions = @(@{ type = "ms.vss-distributed-task.task"; id = "contrib"; properties = @{ name = "task" } })
            if ($publisher -eq "a") {
                $contributions += @{ type = "ms.vss-distributed-task.task"; id = "missing"; properties = @{ name = "absent-task" } }
                Write-CacheJson (Join-Path $ext "1.0.0/task/nested/legacy/task.json") @{}
            }
            Write-CacheJson (Join-Path $ext "1.0.0/extension.vsomanifest") @{ contributions = $contributions }
        }
        Write-CacheJson (Join-Path $ext "extension.json") @{ versions = $versions }
        [IO.File]::WriteAllBytes((Join-Path $ext "line-endings.bin"), [byte[]](65,13,10,66,10))
    }
    Write-CacheJson (Join-Path $cache "extensions.json") $inventory
    Commit-Fixture
    $before = (Invoke-CacheGit $cache @("rev-parse", "HEAD:a")).Trim()
    & $initializer -CachePath $cache | Out-Null
    Commit-Fixture
    Assert-True ((Invoke-CacheGit $cache @("rev-parse", "HEAD:A/a")).Trim() -ceq $before) "Migration changed publisher tree"
    Assert-True (Test-Path -LiteralPath (Join-Path $cache "_/-other/one")) "Fallback shard missing"
    Assert-True (Test-Path -LiteralPath (Join-Path $cache "0/0publisher/one")) "Digit shard missing"
    & $initializer -CachePath $cache | Out-Null
    Assert-True (-not (Invoke-CacheGit $cache @("status", "--porcelain"))) "Second migration changed files"

    $env:SKIP_COMMIT = "true"
    Push-Location $output
    try {
        $report = Run-Generator
        Assert-True ($report.metrics.mode -eq "bootstrap" -and $report.metrics.summariesRebuilt -eq 4) "Bootstrap coverage incorrect"
        $original = [IO.File]::ReadAllText((Join-Path $output "azure-pipelines-marketplace-tasks.json"))
        $data = $original | ConvertFrom-Json -AsHashtable
        Assert-True (($data.shared -join ",") -eq "1.0.0,2.0.0") "Shared task versions were not unioned"
        Assert-True ($data."aardvark.one.contrib.shared-id" -contains "2.0.0") "Qualified ID missing"
        Assert-True ($data[""] -contains "0.0.0" -and $data["a.one.contrib."] -contains "0.0.0") "Legacy empty task keys were dropped"
        $report = Run-Generator
        Assert-True ($report.metrics.rawManifestsRead -eq 0 -and $report.metrics.summariesReused -eq 4) "Unchanged build reread raw manifests"
        Assert-True ([IO.File]::ReadAllText((Join-Path $output "azure-pipelines-marketplace-tasks.json")) -ceq $original) "Incremental output changed"
        Commit-Fixture
        Remove-Item -LiteralPath (Join-Path $output "azure-pipelines-marketplace-tasks.json")
        $report = Run-Generator
        Assert-True ([IO.File]::ReadAllText((Join-Path $output "azure-pipelines-marketplace-tasks.json")) -ceq $original) "Committed summaries did not recover missing published output"
        Assert-True (-not (Invoke-CacheGit $cache @("status", "--porcelain"))) "Unchanged summaries were rewritten"
        Assert-True ($report.metrics.noTaskExtensions -eq 2) "Empty summaries were not reused"
        Assert-True ($report.metrics.sourceWarnings -eq 3) "Cached raw-data diagnostics disappeared"

        $summaryPath = Join-Path $cache ".summaries/A/a/one.json"
        foreach ($field in @("publisher", "sourceTree", "generatorFingerprint")) {
            $summary = [IO.File]::ReadAllText($summaryPath) | ConvertFrom-Json -AsHashtable
            $summary[$field] = "wrong"
            Write-CacheJson $summaryPath $summary
            $report = Run-Generator
            Assert-True ($report.metrics.rawExtensionsRead -eq 1) "Invalid $field did not rebuild one summary"
        }
        $manifestPath = Join-Path $cache ".summaries/manifest.json"
        $manifest = [IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json -AsHashtable
        $manifest.generatorFingerprint = "previous-generator"
        Write-CacheJson $manifestPath $manifest
        $report = Run-Generator
        Assert-True ($report.metrics.mode -eq "invalidated-full" -and $report.metrics.rawExtensionsRead -eq 4) "Generator change did not invalidate all summaries"

        $summary = [IO.File]::ReadAllText($summaryPath) | ConvertFrom-Json -AsHashtable
        $summary.tasks."a.one.contrib.shared" = @("9.9.9")
        Write-CacheJson $summaryPath $summary
        $report = Run-Generator -Full
        Assert-True ($report.comparison.changedVersions.Contains("a.one.contrib.shared")) "Full rebuild did not detect summary drift"
        Assert-True ([IO.File]::ReadAllText((Join-Path $output "azure-pipelines-marketplace-tasks.json")) -ceq $original) "Full rebuild did not repair drift"

        Remove-Item -LiteralPath $summaryPath
        $report = Run-Generator
        Assert-True ($report.metrics.rawExtensionsRead -eq 1) "Missing summary rebuilt unrelated extensions"
        [IO.File]::WriteAllText($summaryPath, "{invalid")
        $report = Run-Generator
        Assert-True ($report.metrics.rawExtensionsRead -eq 1) "Malformed summary was not rebuilt"

        $taskFile = Join-Path $cache "A/a/one/1.0.0/task/nested/task.json"
        $task = [IO.File]::ReadAllText($taskFile) | ConvertFrom-Json -AsHashtable
        $task.version.Major = 3
        Write-CacheJson $taskFile $task
        $beforeSummary = [IO.File]::ReadAllText($summaryPath)
        $report = Run-Generator
        Assert-True ($report.metrics.mode -eq "uncached-full") "Dirty raw files were treated as a committed snapshot"
        Assert-True ([IO.File]::ReadAllText($summaryPath) -ceq $beforeSummary) "Dirty raw build saved a misleading summary"
        Commit-Fixture
        $report = Run-Generator
        Assert-True ($report.metrics.rawExtensionsRead -eq 1) "Changed input did not invalidate one summary"
        $data = [IO.File]::ReadAllText((Join-Path $output "azure-pipelines-marketplace-tasks.json")) | ConvertFrom-Json -AsHashtable
        Assert-True (($data.shared -join ",") -eq "2.0.0,3.0.0") "Stale task version survived replacement"

        $inventory = @($inventory | Where-Object { $_.publisher.publisherName -cne "a" })
        Write-CacheJson (Join-Path $cache "extensions.json") $inventory
        Commit-Fixture
        $report = Run-Generator
        $data = [IO.File]::ReadAllText((Join-Path $output "azure-pipelines-marketplace-tasks.json")) | ConvertFrom-Json -AsHashtable
        Assert-True (($data.shared -join ",") -eq "2.0.0") "Inventory removal lost the other contributor"
        Assert-True (-not (Test-Path -LiteralPath $summaryPath)) "Obsolete summary not pruned"

        $safeOutput = [IO.File]::ReadAllText((Join-Path $output "azure-pipelines-marketplace-tasks.json"))
        $badTask = Join-Path $cache "A/Aardvark/one/1.0.0/task/nested/task.json"
        [IO.File]::WriteAllText($badTask, "{invalid")
        Commit-Fixture
        $failed = $false
        try { Run-Generator -Full | Out-Null } catch { $failed = $true }
        Assert-True $failed "Malformed raw JSON did not fail"
        Assert-True ([IO.File]::ReadAllText((Join-Path $output "azure-pipelines-marketplace-tasks.json")) -ceq $safeOutput) "Failed build replaced published output"

        $layoutPath = Join-Path $cache "cache-layout.json"
        Write-CacheJson $layoutPath @{ version = 99; sharding = "publisher-initial" }
        $failed = $false
        try { & $initializer -CachePath $cache | Out-Null } catch { $failed = $true }
        Assert-True $failed "Unsupported layout version was accepted"
    }
    finally { Pop-Location }
    Write-Output "Marketplace summary and migration tests passed."
}
finally {
    $env:SKIP_COMMIT = $previousSkip
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
