$ErrorActionPreference = "Stop"
$metadata = Get-Content "build/source-metadata.json" -Raw | ConvertFrom-Json
New-Item -ItemType Directory -Force -Path "build/source" | Out-Null

$sourceName = "Morphe-Corresponding-Source-$($metadata.morphe.tag).zip"
$destination = Join-Path "build/source" $sourceName
Invoke-WebRequest -Uri $metadata.morphe.sourceUrl -OutFile $destination

if ((Get-Item $destination).Length -lt 1024) {
    Remove-Item $destination -Force -ErrorAction SilentlyContinue
    throw "The upstream Corresponding Source archive is unexpectedly small."
}

$metadata.morphe | Add-Member -NotePropertyName sourceArchiveName -NotePropertyValue $sourceName -Force
$metadata.morphe | Add-Member -NotePropertyName sourceArchiveSha256 -NotePropertyValue ((Get-FileHash $destination -Algorithm SHA256).Hash.ToLowerInvariant()) -Force
$metadata.morphe | Add-Member -NotePropertyName sourceArchiveSizeBytes -NotePropertyValue ([long](Get-Item $destination).Length) -Force

$json = $metadata | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText("build/source-metadata.json", $json, [System.Text.UTF8Encoding]::new($false))
Write-Host "Fetched Corresponding Source $sourceName"
