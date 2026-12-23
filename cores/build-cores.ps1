<#
.SYNOPSIS
  Builds proxy cores (Xray, sing-box) from official sources at the tags pinned in versions.lock.
  Go module checksums are verified against sum.golang.org (GOFLAGS=-mod=readonly, GONOSUMDB unset).
#>
param(
    [string[]]$Only = @(),  # e.g. -Only xray
    [ValidateSet('arm64', 'armv7')]
    [string]$Arch = 'arm64', # armv7: linux/arm GOARM=7 (32-bit Sailfish devices)
    [switch]$Check          # only list stable releases newer than the pinned tags
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$lock = Join-Path $root 'versions.lock'

if ($Check) {
    foreach ($line in Get-Content $lock) {
        if ($line -match '^\s*(#|$)') { continue }
        $name, $repo, $tag, $null = $line.Split('|')
        $stable = git ls-remote --tags --refs $repo | ForEach-Object { ($_ -split '/')[-1] } |
            Where-Object { $_ -match '^v\d+\.\d+\.\d+$' } | Sort-Object { [version]$_.TrimStart('v') }
        if ($LASTEXITCODE) { throw "git ls-remote failed for $name" }
        $newer = @($stable | Where-Object { [version]$_.TrimStart('v') -gt [version]$tag.TrimStart('v') })
        if ($newer.Count) {
            Write-Host ("{0,-9} {1} -> {2}  (newer: {3})" -f $name, $tag, $newer[-1], ($newer -join ', '))
            Write-Host ("          release notes: {0}/releases" -f ($repo -replace '\.git$', ''))
        } else {
            Write-Host ("{0,-9} {1} is the latest stable release" -f $name, $tag)
        }
    }
    return
}
$srcDir = Join-Path $root 'src'
$binDir = Join-Path $root "bin\$Arch"
New-Item -ItemType Directory -Force $srcDir, $binDir | Out-Null

if (-not (Get-Command go -ErrorAction SilentlyContinue)) { throw 'Go not found. Install it: winget install --id GoLang.Go -e' }

$mainPkg = @{ 'xray' = './main'; 'sing-box' = './cmd/sing-box' }
$lines = Get-Content $lock
$updated = $false

for ($i = 0; $i -lt $lines.Count; $i++) {
    $line = $lines[$i]
    if ($line -match '^\s*(#|$)') { continue }
    $name, $repo, $tag, $commit, $tags = $line.Split('|')
    if ($Only.Count -and $Only -notcontains $name) { continue }

    $dir = Join-Path $srcDir $name
    if (-not (Test-Path (Join-Path $dir '.git'))) {
        git clone --quiet --depth 1 --branch $tag $repo $dir
    } else {
        git -C $dir fetch --quiet --depth 1 origin "refs/tags/${tag}:refs/tags/${tag}"
        git -C $dir checkout --quiet --force $tag
    }
    if ($LASTEXITCODE) { throw "git failed for $name" }
    $head = (git -C $dir rev-parse HEAD).Trim()
    if ($commit) {
        if ($head -ne $commit) { throw "$name ${tag}: commit $head does not match pinned $commit" }
    } else {
        Write-Host "$name ${tag}: recording commit $head"
        $lines[$i] = "$name|$repo|$tag|$head|$tags"
        $updated = $true
    }

    $env:GOOS = 'linux'
    if ($Arch -eq 'armv7') { $env:GOARCH = 'arm'; $env:GOARM = '7' } else { $env:GOARCH = 'arm64'; Remove-Item Env:GOARM -ErrorAction SilentlyContinue }
    $env:CGO_ENABLED = '0'
    $env:GOFLAGS = '-mod=readonly'
    $out = Join-Path $binDir $name
    $ldflags = '-s -w -buildid='
    if ($name -eq 'sing-box') {
        # same flags as upstream Makefile: version stamp + release/LDFLAGS
        $ldflags = "-X 'github.com/sagernet/sing-box/constant.Version=$($tag.TrimStart('v'))' " +
            (Get-Content (Join-Path $dir 'release\LDFLAGS') -Raw).Trim() + " $ldflags"
    }
    $goArgs = @('build', '-trimpath', '-ldflags', $ldflags, '-o', $out)
    if ($tags) { $goArgs += @('-tags', $tags) }
    $goArgs += $mainPkg[$name]
    Push-Location $dir
    try {
        go mod verify
        if ($LASTEXITCODE) { throw "go mod verify failed for $name" }
        & go @goArgs
        if ($LASTEXITCODE) { throw "go build failed for $name" }
    } finally { Pop-Location; Remove-Item Env:GOOS, Env:GOARCH, Env:CGO_ENABLED, Env:GOFLAGS -ErrorAction SilentlyContinue; Remove-Item Env:GOARM -ErrorAction SilentlyContinue }
    $hash = (Get-FileHash $out -Algorithm SHA256).Hash.ToLower()
    Write-Host ("{0,-9} {1} -> {2} sha256={3}" -f $name, $tag, $out, $hash)
}

# LF endings, as in the repository
if ($updated) { [IO.File]::WriteAllText($lock, ($lines -join "`n") + "`n") }
