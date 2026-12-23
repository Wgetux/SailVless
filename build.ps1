<#
.SYNOPSIS
  Build SailVless.
    .\build.ps1 [-Arch arm64]            Go daemon/helper -> out\bin\<arch> (arm64 or armv7)
    .\build.ps1 -Arch arm64 -Cores       also (re)build xray + sing-box for that arch (cores\versions.lock)
    .\build.ps1 -Test                    run go tests on the host first
    .\build.ps1 -Arch arm64 -Rpm         also build the RPM with sfdk (Sailfish SDK) -> out\rpm
#>
param(
    [ValidateSet('arm64', 'armv7', 'all')]
    [string]$Arch = 'arm64',               # arm64: OnePlus 6T etc.; armv7: older 32-bit Sailfish devices; all: both
    [switch]$Cores,
    [switch]$Test,
    [switch]$Rpm,
    # 32-bit Sailfish targets use the "-armv7hl" toolchain suffix (mersdk target names)
    [string]$Target = $(if ($Arch -eq 'armv7') { 'SailfishOS-5.1.0.11-armv7hl' } else { 'SailfishOS-5.1.0.11-aarch64' })
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

if ($Arch -eq 'all') {
    # build every arch sequentially; each run is a normal single-arch build.
    # splat the original bound parameters minus -Arch so flags carry over verbatim.
    $params = @{}
    foreach ($k in $PSBoundParameters.Keys) {
        if ($k -eq 'Arch') { continue }
        # drop -Target when it is just the default: each sub-build computes its own
        if ($k -eq 'Target' -and $PSBoundParameters[$k] -eq 'SailfishOS-5.1.0.11-aarch64') { continue }
        $params[$k] = $PSBoundParameters[$k]
    }
    foreach ($a in 'arm64', 'armv7') {
        Write-Host "`n===== Arch: $a ====="
        & $PSCommandPath -Arch $a @params
        if ($LASTEXITCODE) { throw "build failed for $a" }
    }
    return
}
$outBin = Join-Path $root "out\bin\$Arch"
New-Item -ItemType Directory -Force $outBin | Out-Null

if (-not (Get-Command go -ErrorAction SilentlyContinue)) { throw 'Go not found. Install it: winget install --id GoLang.Go -e' }

if ($Cores) { & (Join-Path $root 'cores\build-cores.ps1') -Arch $Arch }

$daemon = Join-Path $root 'daemon'
if (Test-Path (Join-Path $daemon 'go.mod')) {
    Push-Location $daemon
    try {
        if ($Test) {
            go test ./...
            if ($LASTEXITCODE) { throw 'go test failed' }
        }
        $env:GOOS = 'linux'; $env:GOARCH = $(if ($Arch -eq 'armv7') { 'arm' } else { 'arm64' })
        if ($Arch -eq 'armv7') { $env:GOARM = '7' } else { Remove-Item Env:GOARM -ErrorAction SilentlyContinue }
        $env:CGO_ENABLED = '0'
        foreach ($cmd in Get-ChildItem -Directory (Join-Path $daemon 'cmd')) {
            go build -trimpath -ldflags '-s -w' -o (Join-Path $outBin $cmd.Name) "./cmd/$($cmd.Name)"
            if ($LASTEXITCODE) { throw "go build failed: $($cmd.Name)" }
            Write-Host "built $($cmd.Name) ($Arch)"
        }
    } finally {
        Pop-Location
        Remove-Item Env:GOOS, Env:GOARCH, Env:GOARM, Env:CGO_ENABLED -ErrorAction SilentlyContinue
    }
}

foreach ($c in 'xray', 'sing-box') {
    $p = Join-Path $root "cores\bin\$Arch\$c"
    if (Test-Path $p) { Copy-Item $p $outBin -Force }
}

if ($Rpm) {
    if (-not (Get-Command sfdk -ErrorAction SilentlyContinue) -and (Test-Path 'C:\SailfishOS\bin\sfdk.exe')) {
        $env:Path += ';C:\SailfishOS\bin'
    }
    if (-not (Get-Command sfdk -ErrorAction SilentlyContinue)) { throw 'sfdk not found. Install Sailfish SDK 3.13.5 (Docker build engine).' }
    foreach ($b in 'sailvlessd', 'sailvless-tun-helper', 'sailvless-awg', 'xray', 'sing-box') {
        if (-not (Test-Path (Join-Path $outBin $b))) { throw "out\bin\$Arch\$b missing (run .\build.ps1 -Cores -Arch $Arch once)" }
    }
    & (Join-Path $root 'ui\translations\gen-ts.ps1')

    # The SDK build engine only sees its workspace (the user profile), so the
    # sources are mirrored there and built in place.
    $shadow = Join-Path $env:USERPROFILE ".sailvless-build-$Arch"
    foreach ($d in 'rpm', 'ui', 'systemd', 'dbus', 'connman', 'licenses') {
        robocopy (Join-Path $root $d) (Join-Path $shadow $d) /MIR /NFL /NDL /NJH /NJS /NP /XD .qmake.stash | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "robocopy $d failed" }
    }
    robocopy $outBin (Join-Path $shadow 'bin') /MIR /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw 'robocopy bin failed' }
    Remove-Item -Recurse -Force (Join-Path $shadow 'RPMS') -ErrorAction SilentlyContinue

    Push-Location $shadow
    try {
        $log = sfdk -c "target=$Target" build 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
        $log | Select-Object -Last 5 | ForEach-Object { Write-Host $_ }
        if ($code) { $log | Select-Object -Last 40 | ForEach-Object { Write-Host $_ }; throw 'sfdk build failed' }
        # lupdate parses every QML file during the build: treat its syntax errors as fatal
        $qmlErrors = $log | Where-Object { $_ -match '\.(qml|js):\d+:\d+: error' }
        if ($qmlErrors) { $qmlErrors | ForEach-Object { Write-Host $_ }; throw 'QML syntax errors' }
    } finally { Pop-Location }

    $outRpm = Join-Path $root 'out\rpm'
    New-Item -ItemType Directory -Force $outRpm | Out-Null
    Get-ChildItem (Join-Path $shadow 'RPMS') -Filter *.rpm | ForEach-Object {
        Copy-Item $_.FullName $outRpm -Force
        Write-Host "rpm: $(Join-Path $outRpm $_.Name)"
    }
}
