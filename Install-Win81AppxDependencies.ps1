# Requires Windows 8.1 or later and Windows PowerShell 4.0 or later.
[CmdletBinding()]
param(
    [string]$DownloadDirectory = (Join-Path $env:TEMP "Win81AppxDependencies"),
    [switch]$DownloadOnly
)

$ErrorActionPreference = "Stop"
$rootUrl = "https://appxbox.dankassassin368.com/browse/Dependencies/Windows%208.1%20APPX%20Dependencies/"

function Get-SafeRelativePath {
    param(
        [System.Uri]$Uri,
        [System.Uri]$RootUri
    )

    $rootPath = [System.Uri]::UnescapeDataString($RootUri.AbsolutePath)
    $itemPath = [System.Uri]::UnescapeDataString($Uri.AbsolutePath)
    if ($itemPath.StartsWith($rootPath, [System.StringComparison]::OrdinalIgnoreCase)) {
        $itemPath = $itemPath.Substring($rootPath.Length)
    } else {
        $itemPath = $Uri.Segments[-1]
    }

    $itemPath = $itemPath.TrimStart("/")
    $itemPath = $itemPath.Replace("/", "\")
    $itemPath = [System.IO.Path]::GetFileName($itemPath)

    if ([string]::IsNullOrWhiteSpace($itemPath)) {
        throw "Could not determine a filename for $($Uri.AbsoluteUri)"
    }
    return $itemPath
}

function Get-RelativeDirectory {
    param(
        [System.Uri]$Uri,
        [System.Uri]$RootUri
    )

    $rootPath = [System.Uri]::UnescapeDataString($RootUri.AbsolutePath)
    $itemPath = [System.Uri]::UnescapeDataString($Uri.AbsolutePath)
    if ($itemPath.StartsWith($rootPath, [System.StringComparison]::OrdinalIgnoreCase)) {
        $itemPath = $itemPath.Substring($rootPath.Length)
    } else {
        return ""
    }

    $itemPath = $itemPath.TrimEnd("/")
    $parts = $itemPath.Split(@("/"), [System.StringSplitOptions]::RemoveEmptyEntries)
    if ($parts.Count -le 1) {
        return ""
    }
    return ($parts[0..($parts.Count - 2)] -join "\")
}

function Get-OutputPath {
    param(
        [System.Uri]$Uri,
        [System.Uri]$RootUri,
        [string]$BaseDirectory
    )

    $directory = Get-RelativeDirectory -Uri $Uri -RootUri $RootUri
    $filename = Get-SafeRelativePath -Uri $Uri -RootUri $RootUri

    $outputDirectory = $BaseDirectory
    if ($directory) {
        $outputDirectory = Join-Path $BaseDirectory $directory
    }
    New-Item -ItemType Directory -Force -Path $outputDirectory | Out-Null
    return Join-Path $outputDirectory $filename
}

function Convert-HtmlLink {
    param([string]$Value)

    $Value = $Value.Replace("&amp;", "&").Replace("&#32;", " ")
    $Value = [System.Uri]::UnescapeDataString($Value)
    return $Value
}

New-Item -ItemType Directory -Force -Path $DownloadDirectory | Out-Null
$rootUri = [System.Uri]$rootUrl
$queue = New-Object System.Collections.Queue
$visited = New-Object "System.Collections.Generic.HashSet[string]" ([System.StringComparer]::OrdinalIgnoreCase)
$files = New-Object "System.Collections.Generic.List[string]"
$queue.Enqueue($rootUri)

$webClient = New-Object System.Net.WebClient
$webClient.Headers.Add("User-Agent", "Mozilla/5.0 (compatible; Win81AppxInstaller/1.0)")

Write-Host "Scanning dependency directory recursively..."

while ($queue.Count -gt 0) {
    $directoryUri = $queue.Dequeue()
    if (-not $visited.Add($directoryUri.AbsoluteUri)) {
        continue
    }

    try {
        $html = $webClient.DownloadString($directoryUri)
    } catch {
        Write-Warning "Could not read directory: $($directoryUri.AbsoluteUri) - $($_.Exception.Message)"
        continue
    }

    $matches = [regex]::Matches(
        $html,
        '(?i)<a\s+[^>]*?href\s*=\s*(?:[""']([^""']+)[""']|([^\s>]+))[^>]*>',
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    )

    foreach ($match in $matches) {
        $href = if ($match.Groups[1].Success) { $match.Groups[1].Value } else { $match.Groups[2].Value }
        if ([string]::IsNullOrWhiteSpace($href)) {
            continue
        }

        $href = Convert-HtmlLink $href
        if ($href -match '^(?:mailto:|javascript:)') {
            continue
        }
        if ($href -match '^\.\.\/?$') {
            continue
        }

        try {
            $itemUri = New-Object -TypeName System.Uri -ArgumentList $directoryUri, $href
        } catch {
            continue
        }

        if ($itemUri.Host -ne $rootUri.Host) {
            continue
        }
        if (-not $itemUri.AbsolutePath.StartsWith(
            $rootUri.AbsolutePath,
            [System.StringComparison]::OrdinalIgnoreCase
        )) {
            continue
        }

        if ($href.TrimEnd('/').EndsWith("/") -or $itemUri.AbsoluteUri.EndsWith("/")) {
            $queue.Enqueue($itemUri)
        } else {
            $outputPath = Get-OutputPath -Uri $itemUri -RootUri $rootUri -BaseDirectory $DownloadDirectory
            if (-not (Test-Path $outputPath)) {
                try {
                    $webClient.DownloadFile($itemUri, $outputPath)
                    Write-Host "Downloaded $outputPath"
                } catch {
                    Write-Warning "Could not download $($itemUri.AbsoluteUri) - $($_.Exception.Message)"
                }
            }
            if (Test-Path $outputPath) {
                $files.Add([string](Resolve-Path $outputPath).Path)
            }
        }
    }
}

if ($files.Count -eq 0) {
    throw "No files were found or downloaded from $rootUrl"
}

if ($DownloadOnly) {
    Write-Host "Download complete. Files saved under $DownloadDirectory"
    exit 0
}

if (-not (Get-Command Add-AppxPackage -ErrorAction SilentlyContinue)) {
    throw "Add-AppxPackage is not available. This installer must run on Windows 8.1 or later."
}

Write-Host "Installing downloaded certificates..."
foreach ($certificate in $files | Where-Object {
    $_ -match '\.(cer|crt|p7b)$'
}) {
    try {
        $result = & certutil.exe -addstore TrustedPeople $certificate 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Certificate import may have failed: $certificate"
            Write-Warning ($result -join "`r`n")
        } else {
            Write-Host "Imported certificate $certificate"
        }
    } catch {
        Write-Warning "Could not import $certificate - $($_.Exception.Message)"
    }
}

$packageFiles = @($files | Where-Object {
    $_ -match '\.(appx|appxbundle|msix|msixbundle)$'
})

if ($packageFiles.Count -eq 0) {
    Write-Warning "No APPX/MSIX package files were downloaded."
    exit 2
}

Write-Host "Installing $($packageFiles.Count) package(s)..."
$failed = New-Object "System.Collections.Generic.List[string]"

foreach ($packageFile in $packageFiles) {
    $dependencies = @($packageFiles | Where-Object { $_ -ne $packageFile })
    try {
        if ($dependencies.Count -gt 0) {
            Add-AppxPackage -Path $packageFile -DependencyPath $dependencies -ErrorAction Stop
        } else {
            Add-AppxPackage -Path $packageFile -ErrorAction Stop
        }
        Write-Host "Installed $packageFile"
    } catch {
        $failed.Add($packageFile)
        Write-Warning "Could not install $packageFile - $($_.Exception.Message)"
    }
}

if ($failed.Count -gt 0) {
    Write-Warning "$($failed.Count) package(s) could not be installed:"
    $failed | ForEach-Object { Write-Warning $_ }
    exit 1
}
