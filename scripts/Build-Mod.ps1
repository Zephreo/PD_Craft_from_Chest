[CmdletBinding()]
param(
    [string] $OutputDirectory = [IO.Path]::GetTempPath()
)

$ErrorActionPreference = 'Stop'
$modDirectory = Split-Path -Parent $PSScriptRoot
$manifest = Get-Content -Raw -LiteralPath (Join-Path $modDirectory 'info.json') | ConvertFrom-Json
$release = Get-Content -Raw -LiteralPath (Join-Path $modDirectory 'release.json') | ConvertFrom-Json
if ($manifest.name -notmatch '\A[A-Za-z0-9_-]{4,49}\z') {
    throw 'info.json must have a valid Mod Portal ID.'
}
if ($manifest.version -notmatch '\A[0-9]+\.[0-9]+\.[0-9]+\z') {
    throw 'info.json must have a numeric three-part version.'
}
if ($release.files -isnot [array] -or 'info.json' -cnotin $release.files) {
    throw 'release.json must have a files array that includes info.json.'
}

$archiveName = '{0}_{1}' -f $manifest.name, $manifest.version
$packageFiles = @(
    foreach ($entry in $release.files) {
        if ($entry -isnot [string]) {
            throw 'Every release.json files entry must be a relative path.'
        }

        $packagePath = $modDirectory
        foreach ($segment in $entry.Replace('\', '/').Split('/')) {
            if ([string]::IsNullOrWhiteSpace($segment) -or $segment -in @('.', '..') -or
                    $segment -match '[:\x00]' -or $segment.TrimEnd(' ', '.') -cne $segment) {
                throw "Invalid package path: $entry"
            }
            $packagePath = Join-Path $packagePath $segment
            $item = Get-Item -LiteralPath $packagePath
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Package paths cannot use links: $entry"
            }
        }

        if ($item.PSIsContainer) {
            Get-ChildItem -LiteralPath $item.FullName -File -Recurse | Sort-Object FullName
        } else {
            $item
        }
    }
)

$destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
$null = [IO.Directory]::CreateDirectory($destination)
$archivePath = Join-Path $destination "$archiveName.zip"
$temporaryPath = Join-Path $destination ([IO.Path]::GetRandomFileName())
try {
    $archive = [IO.Compression.ZipFile]::Open($temporaryPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        $archivedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($file in $packageFiles) {
            $relativePath = [IO.Path]::GetRelativePath($modDirectory, $file.FullName).Replace('\', '/')
            if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Package paths cannot use links: $relativePath"
            }
            if (-not $archivedPaths.Add($relativePath)) {
                throw "Duplicate package path: $relativePath"
            }
            $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $archive, $file.FullName, "$archiveName/$relativePath"
            )
        }
    } finally {
        $archive.Dispose()
    }

    [IO.File]::Move($temporaryPath, $archivePath, $true)
    $archivePath
} finally {
    [IO.File]::Delete($temporaryPath)
}
