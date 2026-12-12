[CmdletBinding()]
param(
    [string] $OutputDirectory = [IO.Path]::GetTempPath()
)

$ErrorActionPreference = 'Stop'
$modDirectory = Split-Path -Parent $PSScriptRoot
$manifestPath = Join-Path $modDirectory 'info.json'
$manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
$sourceId = $manifest.name
$releaseId = 'zephreo_craft_from_chest'

if ($manifest.version -notmatch '\A[0-9]+\.[0-9]+\.[0-9]+\z') {
    throw 'info.json must have a numeric three-part version.'
}

$manifest.name = $releaseId
$manifest.title = "$($manifest.title) (Factorio $($manifest.factorio_version) fork)"
$archiveName = '{0}_{1}' -f $releaseId, $manifest.version
$packageFiles = @(
    Get-Item -LiteralPath $manifestPath
    foreach ($name in @('control.lua', 'data.lua', 'changelog.txt', 'README.md', 'thumbnail.png', 'LICENSE')) {
        Get-Item -LiteralPath (Join-Path $modDirectory $name)
    }
    foreach ($folder in @('graphics', 'locale')) {
        Get-ChildItem -LiteralPath (Join-Path $modDirectory $folder) -File -Recurse
    }
)

$buffer = [IO.MemoryStream]::new()
try {
    $archive = [IO.Compression.ZipArchive]::new($buffer, [IO.Compression.ZipArchiveMode]::Create, $true)
    try {
        foreach ($file in $packageFiles) {
            $relativePath = [IO.Path]::GetRelativePath($modDirectory, $file.FullName).Replace('\', '/')
            $entryPath = "$archiveName/$relativePath"
            if ($relativePath -eq 'info.json') {
                $contents = ($manifest | ConvertTo-Json -Depth 10) + [Environment]::NewLine
            } elseif ($file.Extension -eq '.lua') {
                $contents = [IO.File]::ReadAllText($file.FullName).Replace(
                    ('__{0}__/' -f $sourceId),
                    ('__{0}__/' -f $releaseId)
                )
            } else {
                $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $file.FullName, $entryPath)
                continue
            }

            $writer = [IO.StreamWriter]::new($archive.CreateEntry($entryPath).Open())
            try {
                $writer.Write($contents)
            } finally {
                $writer.Dispose()
            }
        }
    } finally {
        $archive.Dispose()
    }

    $destination = [IO.Directory]::CreateDirectory($OutputDirectory).FullName
    $archivePath = Join-Path $destination "$archiveName.zip"
    [IO.File]::WriteAllBytes($archivePath, $buffer.ToArray())
    $archivePath
} finally {
    $buffer.Dispose()
}
