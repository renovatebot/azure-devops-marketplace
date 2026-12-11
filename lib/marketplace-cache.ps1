function Assert-CacheName {
    param ([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name) -or $Name -in @(".", "..") -or $Name -match '[\\/:\x00-\x1f]') {
        throw "Invalid cache path component: '$Name'"
    }
}

function Get-PublisherShard {
    param ([string]$Publisher)
    Assert-CacheName $Publisher
    $initial = $Publisher.Substring(0, 1)
    if ($initial -cmatch '^[A-Za-z0-9]$') { return $initial.ToUpperInvariant() }
    return "_"
}

function Get-ExtensionRelativePath {
    param ([string]$Publisher, [string]$Extension)
    Assert-CacheName $Extension
    return "$(Get-PublisherShard $Publisher)/$Publisher/$Extension"
}

function Assert-CacheLayout {
    param ([string]$CachePath)
    $CachePath = (Resolve-Path -LiteralPath $CachePath).ProviderPath
    $marker = Join-Path $CachePath "cache-layout.json"
    if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) {
        throw "Cache layout is not initialized. Run Initialize-MarketplaceCache.ps1 -CachePath '$CachePath' first."
    }
    $layout = [System.IO.File]::ReadAllText($marker) | ConvertFrom-Json -AsHashtable
    if ($layout.version -ne 1 -or $layout.sharding -ne "publisher-initial") {
        throw "Unsupported cache layout in $marker"
    }
}

function Invoke-CacheGit {
    param (
        [string]$CachePath,
        [string[]]$Arguments,
        [string]$InputText,
        [string]$IndexPath
    )
    $start = [System.Diagnostics.ProcessStartInfo]::new("git")
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.RedirectStandardInput = $true
    $start.StandardInputEncoding = [System.Text.UTF8Encoding]::new($false)
    $start.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $start.ArgumentList.Add("-C")
    $start.ArgumentList.Add($CachePath)
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    if ($IndexPath) { $start.Environment["GIT_INDEX_FILE"] = $IndexPath }
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        $output = $process.StandardOutput.ReadToEndAsync()
        $errorOutput = $process.StandardError.ReadToEndAsync()
        if ($InputText) { $process.StandardInput.Write($InputText) }
        $process.StandardInput.Close()
        $process.WaitForExit()
        $text = $output.GetAwaiter().GetResult()
        $errorText = $errorOutput.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) {
            throw "git $($Arguments -join ' ') failed ($($process.ExitCode)): $errorText"
        }
        return $text
    }
    finally {
        $process.Dispose()
    }
}

function Assert-CacheRepository {
    param ([string]$CachePath)
    $root = (Invoke-CacheGit $CachePath @("rev-parse", "--show-toplevel")).Trim()
    if ([System.IO.Path]::GetFullPath($root).TrimEnd('\', '/') -ne
        (Resolve-Path -LiteralPath $CachePath).ProviderPath.TrimEnd('\', '/')) {
        throw "Cache path must be the root of its own Git checkout: $CachePath"
    }
}

function Write-CacheJson {
    param ([string]$Path, $Value)
    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($fullPath))
    $temporary = "$fullPath.$([guid]::NewGuid()).tmp"
    try {
        $json = ConvertTo-Json -InputObject $Value -Depth 100
        [System.IO.File]::WriteAllText($temporary, $json + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::Move($temporary, $fullPath, $true)
    }
    finally {
        if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
    }
}
