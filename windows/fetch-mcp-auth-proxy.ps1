#Requires -Version 5.1
<#
  Fetch sigbit/mcp-auth-proxy. The binary is NOT committed (57 MB); this script
  is the reproducible way to get it back on any machine.

  Why the default is a pinned tag instead of "latest":

    1. This binary is the OAuth gate standing in front of a public endpoint that
       can run commands on this box. An unattended upgrade would change that gate
       while nobody is watching, and start-all.ps1 might then fail at boot (or
       come up with different auth behaviour) exactly when you are not there.
    2. A pinned tag is the only way to do an integrity check. With "latest" the
       expected size is whatever the server just served, so the check would only
       prove the download was not truncated -- not that it is the build you
       reviewed.
    3. This stack is documented so a second machine can be rebuilt identically.
       Two machines silently on different versions of the auth layer is a bad
       property to discover during an incident.

  So: pin by default, but make drift visible.

    -Check      show installed version and whether a newer release exists (no writes)
    -Latest     resolve the newest non-prerelease tag, then download it
    -Version X  download a specific tag

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File C:\mcp\fetch-mcp-auth-proxy.ps1 -Check
    powershell -NoProfile -ExecutionPolicy Bypass -File C:\mcp\fetch-mcp-auth-proxy.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File C:\mcp\fetch-mcp-auth-proxy.ps1 -Latest

  Notes:
    - The binary has no --version flag (it reports "unknown flag: --version"), so
      the installed tag is tracked in a sidecar JSON file written next to the exe.
    - Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less files as
      ANSI, and non-ASCII comments have broken parsing before.
#>
param(
    # Pinned by default on purpose; see the header. Bump it deliberately.
    [string]$Version = 'v2.11.1',
    [switch]$Latest,
    [switch]$Check,
    [string]$OutFile = '',
    [string]$Repo    = 'sigbit/mcp-auth-proxy'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
if (-not $OutFile) { $OutFile = Join-Path $PSScriptRoot 'mcp-auth-proxy.exe' }

$arch = switch ($env:PROCESSOR_ARCHITECTURE) {
    'AMD64' { 'amd64' }
    'ARM64' { 'arm64' }
    default { throw "unsupported arch: $($env:PROCESSOR_ARCHITECTURE)" }
}
$asset    = "mcp-auth-proxy-windows-$arch.exe"
$sidecar  = "$OutFile.version.json"
$apiBase  = "https://api.github.com/repos/$Repo"

function Invoke-GitHub([string]$Url) {
    $headers = @{
        'Accept'     = 'application/vnd.github+json'
        'User-Agent' = 'win-mcp-stack-fetch'
    }
    return Invoke-RestMethod -Uri $Url -Headers $headers -TimeoutSec 60 -UseBasicParsing
}

function Get-LatestTag {
    $rel = Invoke-GitHub "$apiBase/releases/latest"
    if (-not $rel.tag_name) { throw 'could not resolve latest release tag' }
    return $rel.tag_name
}

# Returns the published asset size for a tag, or $null when the API does not
# expose it (older releases shipped no assets).
function Get-AssetSize([string]$Tag) {
    $rel = Invoke-GitHub "$apiBase/releases/tags/$Tag"
    $hit = $rel.assets | Where-Object { $_.name -eq $asset } | Select-Object -First 1
    if ($hit) { return [int]$hit.size }
    return $null
}

function Get-InstalledInfo {
    $info = [ordered]@{
        Path      = $OutFile
        Exists    = (Test-Path $OutFile)
        Size      = $null
        Sha256    = $null
        Tag       = $null
        TagSource = 'unknown (no sidecar; run with -Latest or -Version to refresh)'
    }
    if ($info.Exists) {
        $item = Get-Item $OutFile
        $info.Size   = $item.Length
        $info.Sha256 = (Get-FileHash -Algorithm SHA256 -Path $OutFile).Hash
        if (Test-Path $sidecar) {
            try {
                $sc = Get-Content $sidecar -Raw | ConvertFrom-Json
                $info.Tag = $sc.tag
                $info.TagSource = 'sidecar'
                if ($sc.size -and [int]$sc.size -ne $info.Size) {
                    $info.TagSource = "sidecar says $($sc.tag) but size differs (file replaced out-of-band?)"
                }
            }
            catch { $info.TagSource = 'sidecar unreadable' }
        }
    }
    return $info
}

# ---------------------------------------------------------------- check mode
if ($Check) {
    $installed = Get-InstalledInfo
    $latestTag = Get-LatestTag
    $latestSize = Get-AssetSize $latestTag

    Write-Host "repo      : $Repo"
    Write-Host "arch      : $arch ($asset)"
    Write-Host "installed : $($installed.Path)"
    Write-Host "            exists   = $($installed.Exists)"
    Write-Host "            tag      = $($installed.Tag) [source: $($installed.TagSource)]"
    Write-Host "            size     = $($installed.Size)"
    Write-Host "            sha256   = $($installed.Sha256)"
    Write-Host "latest    : $latestTag (size $latestSize)"

    $isLatest = $installed.Tag -eq $latestTag -or ($installed.Size -and $latestSize -and $installed.Size -eq $latestSize)
    if ($isLatest) {
        Write-Host 'verdict   : up to date'
        exit 0
    }
    Write-Host 'verdict   : NEWER RELEASE AVAILABLE'
    Write-Host "            to upgrade:  -Latest   (or -Version $latestTag)"
    Write-Host '            then:        start-all.ps1 -Restart  and re-run the self-checks'
    exit 2
}

# ---------------------------------------------------------------- resolve tag
$target = $Version
if ($Latest) { $target = Get-LatestTag }
if (-not $target) { throw 'no version resolved' }

$url = "https://github.com/$Repo/releases/download/$target/$asset"
Write-Host "resolving $target / $asset"

$expected = Get-AssetSize $target
if (-not $expected) {
    Write-Warning "release $target exposes no asset size; integrity check limited to size-after-download only"
}

# Known-good sizes we verified ourselves. Cross-check only; the API value wins.
$known = @{
    'v2.11.1/amd64' = 57149440
    'v2.11.1/arm64' = 53011968
}
$knownKey = "$target/$arch"
if ($known.ContainsKey($knownKey) -and $expected -and $known[$knownKey] -ne $expected) {
    Write-Warning "API size ($expected) disagrees with the size we verified for $knownKey ($($known[$knownKey]))"
}

# ---------------------------------------------------------------- download
Write-Host "downloading $url"
$tmp = "$OutFile.download"
if (Test-Path $tmp) { Remove-Item $tmp -Force }
Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 600

$size = (Get-Item $tmp).Length
Write-Host "downloaded $size bytes"
if ($size -lt 10MB) {
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    throw "download looks wrong: $size bytes"
}
if ($expected -and $size -ne $expected) {
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    throw "size mismatch: got $size, expected $expected for $target/$arch"
}

$sha = (Get-FileHash -Algorithm SHA256 -Path $tmp).Hash
Write-Host "sha256 $sha"

# The running stack holds the old exe open; Move-Item would fail. Say so clearly.
try {
    Move-Item -Path $tmp -Destination $OutFile -Force
}
catch {
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    throw "cannot replace $OutFile (in use?). Run: stop-stack.ps1  then retry."
}

[ordered]@{
    tag        = $target
    asset      = $asset
    size       = $size
    sha256     = $sha
    repo       = $Repo
    downloaded = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    source     = $url
} | ConvertTo-Json -Depth 4 | Set-Content -Path $sidecar -Encoding ASCII

Write-Host "installed -> $OutFile"
Write-Host "sidecar   -> $sidecar"

# ---------------------------------------------------------------- smoke test
$help = & $OutFile --help 2>&1 | Out-String
if ($help -notmatch 'Usage:') {
    throw "smoke test failed: --help did not print usage"
}
Write-Host 'smoke test: --help printed usage'
Write-Host "done. now run:  powershell -NoProfile -ExecutionPolicy Bypass -File C:\mcp\start-all.ps1 -Restart"
