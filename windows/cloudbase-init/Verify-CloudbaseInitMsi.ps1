# Copyright 2026 ABLECLOUD. Apache-2.0.
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$MsiPath)

$ErrorActionPreference = "Stop"
$checksumPath = "$MsiPath.sha256"
if (-not (Test-Path -LiteralPath $MsiPath -PathType Leaf)) {
    throw "Cloudbase-Init MSI file not found: $MsiPath"
}
if (-not (Test-Path -LiteralPath $checksumPath -PathType Leaf)) {
    throw "Cloudbase-Init MSI checksum file not found: $checksumPath"
}
$expectedHash = ([string](Get-Content -LiteralPath $checksumPath -Raw)).Trim()
if ($expectedHash -notmatch '\A[0-9a-f]{64}\z') {
    throw "Invalid Cloudbase-Init MSI checksum file: $checksumPath"
}

$stream = [System.IO.File]::OpenRead($MsiPath)
try {
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $actualHash = [BitConverter]::ToString($sha256.ComputeHash($stream)).Replace("-", "").ToLowerInvariant()
    } finally {
        $sha256.Dispose()
    }
} finally {
    $stream.Dispose()
}

if ($actualHash -ne $expectedHash) {
    throw "Cloudbase-Init MSI SHA-256 mismatch: $MsiPath (expected $expectedHash, got $actualHash)"
}
$actualHash
