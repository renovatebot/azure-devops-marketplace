[CmdletBinding()]
param (
    [Parameter(Mandatory)]
    [string]$CachePath
)

$ErrorActionPreference = "Stop"
. "$PSScriptRoot/lib/marketplace-cache.ps1"
$CachePath = (Resolve-Path -LiteralPath $CachePath).ProviderPath
Assert-CacheRepository $CachePath

if (Test-Path -LiteralPath (Join-Path $CachePath "cache-layout.json")) {
    Assert-CacheLayout $CachePath
    $folders = Get-ChildItem -LiteralPath $CachePath -Directory -Force |
        Where-Object Name -notin @(".git", ".summaries")
    foreach ($folder in $folders) {
        if ($folder.Name -cnotmatch '^[A-Z0-9_]$') { throw "Unexpected cache root directory: $($folder.Name)" }
        foreach ($publisher in (Get-ChildItem -LiteralPath $folder.FullName -Directory)) {
            if ((Get-PublisherShard $publisher.Name) -cne $folder.Name) {
                throw "Publisher is in the wrong shard: $($publisher.FullName)"
            }
        }
    }
    Write-Output "Cache layout already initialized."
    return
}

$status = Invoke-CacheGit $CachePath @("status", "--porcelain", "--untracked-files=all")
if ($status) { throw "Cache migration requires a clean checkout." }
if (-not (Test-Path -LiteralPath (Join-Path $CachePath "extensions.json"))) {
    throw "Legacy cache is missing extensions.json."
}

$publishers = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
foreach ($entry in (Invoke-CacheGit $CachePath @("ls-tree", "-d", "-z", "HEAD")).Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
    if ($entry -notmatch '^040000 tree ([0-9a-f]+)\t(.+)$') { throw "Unexpected Git tree entry: $entry" }
    $name = $Matches[2]
    Assert-CacheName $name
    if ($name.StartsWith(".")) { throw "Unexpected legacy cache directory: $name" }
    $publishers.Add($name, $Matches[1])
}

$entries = Invoke-CacheGit $CachePath @("ls-files", "--stage", "-z")
$newEntries = [System.Text.StringBuilder]::new()
foreach ($entry in $entries.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
    if ($entry -notmatch '^([0-9]+) ([0-9a-f]+) 0\t(.+)$') { throw "Unexpected index entry: $entry" }
    $mode, $objectId, $path = $Matches[1], $Matches[2], $Matches[3]
    if ($path.Contains("/")) {
        $publisher = $path.Split("/")[0]
        if (-not $publishers.ContainsKey($publisher)) { throw "Unknown publisher in index: $path" }
        $path = "$(Get-PublisherShard $publisher)/$path"
    }
    [void]$newEntries.Append("$mode $objectId`t$path$([char]0)")
}

$staging = Join-Path $CachePath ".layout-migration"
if (Test-Path -LiteralPath $staging) { throw "Migration staging directory already exists: $staging" }
[void][System.IO.Directory]::CreateDirectory($staging)
foreach ($publisher in $publishers.Keys) {
    [System.IO.Directory]::Move((Join-Path $CachePath $publisher), (Join-Path $staging $publisher))
}
foreach ($publisher in $publishers.Keys) {
    $shard = Join-Path $CachePath (Get-PublisherShard $publisher)
    [void][System.IO.Directory]::CreateDirectory($shard)
    [System.IO.Directory]::Move((Join-Path $staging $publisher), (Join-Path $shard $publisher))
}
[System.IO.Directory]::Delete($staging)

$index = Join-Path ([System.IO.Path]::GetTempPath()) "marketplace-index-$([guid]::NewGuid())"
try {
    Invoke-CacheGit $CachePath @("read-tree", "--empty") -IndexPath $index | Out-Null
    Invoke-CacheGit $CachePath @("update-index", "-z", "--index-info") -InputText $newEntries.ToString() -IndexPath $index | Out-Null
    $tree = (Invoke-CacheGit $CachePath @("write-tree") -IndexPath $index).Trim()
    $verified = 0
    foreach ($shard in ($publishers.Keys | ForEach-Object { Get-PublisherShard $_ } | Sort-Object -Unique)) {
        foreach ($entry in (Invoke-CacheGit $CachePath @("ls-tree", "-d", "-z", "${tree}:$shard")).Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
            if ($entry -notmatch '^040000 tree ([0-9a-f]+)\t(.+)$' -or $publishers[$Matches[2]] -cne $Matches[1]) {
                throw "Migration changed a publisher subtree: $entry"
            }
            $verified++
        }
    }
    if ($verified -ne $publishers.Count) { throw "Migration publisher count mismatch." }
    Invoke-CacheGit $CachePath @("read-tree", $tree) | Out-Null
    Write-CacheJson (Join-Path $CachePath "cache-layout.json") ([ordered]@{ version = 1; sharding = "publisher-initial" })
    Invoke-CacheGit $CachePath @("add", "--", "cache-layout.json") | Out-Null
    Write-Output "Migrated $verified publisher folders; all publisher tree IDs preserved. Commit the cache before generation."
}
finally {
    if ([System.IO.File]::Exists($index)) { [System.IO.File]::Delete($index) }
}
