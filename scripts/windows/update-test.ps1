#Requires -Version 5.1
<#
  `nivyx update` from a release with the current layout (v2.4.1 and later)
  to the candidate, on a real Windows machine (CI: windows-latest,
  Administrator, real WinDivert): the old release's own updater downloads
  the candidate from a local mock release server and runs the candidate's
  installer, exactly as a user's `nivyx update` does. The update must
  succeed, keep settings and learned state, and leave the WinDivert driver
  usable (never STOP_PENDING). Uninstalls at the end.

    powershell -ExecutionPolicy Bypass -File update-test.ps1 `
        -OldPackage <dir> -NewPackage <dir> [-NewZip <zip>]

  -OldPackage/-NewPackage: extracted packages (launchers + files\).
  -NewZip: the exact archive that would be published (release workflow);
  without it the candidate folder is zipped here.
#>
param(
    [Parameter(Mandatory = $true)][string]$OldPackage,
    [Parameter(Mandatory = $true)][string]$NewPackage,
    [string]$NewZip
)

$ErrorActionPreference = 'Stop'
$InstDir    = Join-Path $env:ProgramFiles 'Nivyx'
$DataDir    = Join-Path $env:ProgramData 'Nivyx'
$StatusFile = Join-Path $DataDir 'transparent.status'
$LogFile    = Join-Path $DataDir 'nivyx.log'
$Conf       = Join-Path $DataDir 'strategy.conf'
$Decisions  = Join-Path $DataDir 'tp-decisions.conf'
$script:step = 0

function Step($m) { $script:step++; Write-Host "`n=== [$script:step] $m" }
function Pass($m) { Write-Host "PASS: $m" -ForegroundColor Green }
function Die($m) {
    Write-Host "FAIL: $m" -ForegroundColor Red
    if (Test-Path $LogFile) { Get-Content $LogFile -Tail 40 }
    if (Test-Path $StatusFile) { Get-Content $StatusFile }
    & sc.exe query WinDivert
    exit 1
}
function Fetch($url) { return "$(& curl.exe -sS -o NUL -w '%{http_code}' --max-time 20 $url 2>&1)" }
function Version-Of { return ((& (Join-Path $InstDir 'nivyx.cmd') version 2>&1 | Out-String).Trim() -replace '^Nivyx\s+', '') }
function Wait-Ready {
    foreach ($i in 1..60) {
        $w = Get-CimInstance Win32_Service -Filter "Name='nivyx'" -ErrorAction SilentlyContinue
        if ($w -and $w.State -eq 'Running' -and $w.ProcessId -and (Test-Path $StatusFile) -and
            (Select-String -Path $StatusFile -Pattern "^pid: $($w.ProcessId)$" -Quiet) -and
            (Select-String -Path $StatusFile -Pattern '^engine: running' -Quiet)) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

Step 'install the old release'
& powershell -ExecutionPolicy Bypass -File (Join-Path $OldPackage 'files\install.ps1')
if ($LASTEXITCODE -ne 0) { Die "old install.ps1 exited $LASTEXITCODE" }
if (-not (Wait-Ready)) { Die 'old release not ready' }
$old = Version-Of
$c = Fetch 'https://example.com/'
if ($c -notmatch '^[23]\d\d$') { Die "old release HTTPS -> '$c'" }
Pass "old release installed ($old), HTTPS $c"

Step 'user state that must survive'
Add-Content $Conf "`n[domains]`nexample.com = tlsrec"
Restart-Service nivyx
if (-not (Wait-Ready)) { Die 'not ready after restart' }
1..3 | ForEach-Object { Fetch 'https://example.com/' | Out-Null }
$confHash = (Get-FileHash $Conf).Hash
# learned decisions exist only once something needed a bypass
$hadDecisions = Test-Path $Decisions
Pass "manual rule written (learned decisions file: $(if ($hadDecisions) { 'present' } else { 'none yet' }))"

Step 'nivyx update (the old updater) to the candidate from a local release server'
$mock = Join-Path $env:TEMP "nivyx-update-$PID"
New-Item -ItemType Directory -Force -Path $mock | Out-Null
$zip = Join-Path $mock 'nivyx-windows-x86_64.zip'
if ($NewZip) { Copy-Item $NewZip $zip }
else {
    $stage = Join-Path $mock 'stage\nivyx-windows-x86_64'
    Copy-Item $NewPackage $stage -Recurse
    Compress-Archive -Path $stage -DestinationPath $zip -Force
}
$port = 18767
$hash = (Get-FileHash -Algorithm SHA256 $zip).Hash.ToLower()
Set-Content -Encoding ASCII (Join-Path $mock 'SHA256SUMS') "$hash  nivyx-windows-x86_64.zip"
$ver = ((& (Join-Path $NewPackage 'files\nivyx-engine.exe') --version 2>&1 | Out-String).Trim() -replace '^nivyx-engine\s+', '')
if ($ver -eq $old) { Die "the candidate has the same version as the old release ($ver)" }
@{ tag_name = "v$ver"; prerelease = $false; assets = @(
    @{ name = 'nivyx-windows-x86_64.zip'; browser_download_url = "http://127.0.0.1:$port/nivyx-windows-x86_64.zip" },
    @{ name = 'SHA256SUMS'; browser_download_url = "http://127.0.0.1:$port/SHA256SUMS" }) } |
    ConvertTo-Json -Depth 5 | Set-Content -Encoding ASCII (Join-Path $mock 'latest.json')
$httpd = Start-Process -PassThru -WindowStyle Hidden python -ArgumentList '-m', 'http.server', "$port", '--bind', '127.0.0.1' -WorkingDirectory $mock
foreach ($i in 1..20) {
    try { Invoke-WebRequest -Uri "http://127.0.0.1:$port/latest.json" -UseBasicParsing -TimeoutSec 3 | Out-Null; break } catch { Start-Sleep -Seconds 1 }
}
$env:NIVYX_RELEASE_API = "http://127.0.0.1:$port/latest.json"
$out = (& (Join-Path $InstDir 'nivyx.cmd') update 2>&1 | Out-String)
$rc = $LASTEXITCODE
Write-Host $out
Remove-Item Env:\NIVYX_RELEASE_API
Stop-Process -Id $httpd.Id -Force -ErrorAction SilentlyContinue
Remove-Item $mock -Recurse -Force -ErrorAction SilentlyContinue
if ($rc -ne 0 -or $out -notmatch "Nivyx updated to $([regex]::Escape($ver))") { Die "nivyx update did not succeed (exit $rc)" }
Pass "nivyx update $old -> $ver reported success"

Step 'after the update'
if (-not (Wait-Ready)) { Die 'not ready after the update' }
$now = Version-Of
if ($now -ne $ver) { Die "installed version is $now, expected $ver" }
$wd = Get-Service WinDivert -ErrorAction SilentlyContinue
if (-not $wd -or $wd.Status -ne 'Running') { Die "WinDivert driver is $(if ($wd) { $wd.Status } else { 'missing' }) after the update" }
if ((Get-FileHash $Conf).Hash -ne $confHash) { Die 'the manual config was modified by the update' }
if ($hadDecisions -and -not (Test-Path $Decisions)) { Die 'the learned decisions file was lost' }
if (Get-ChildItem $env:ProgramData -Directory -Filter 'nivyx-install-backup-*' -ErrorAction SilentlyContinue) { Die 'an install backup folder was left behind' }
# a changed nivyx.cmd is swapped in a few seconds after `nivyx update`
# exits (cmd.exe was reading the old one)
foreach ($i in 1..20) { if (-not (Test-Path (Join-Path $InstDir 'nivyx.cmd.new'))) { break }; Start-Sleep -Milliseconds 500 }
if (Test-Path (Join-Path $InstDir 'nivyx.cmd.new')) { Die 'nivyx.cmd.new was not swapped in' }
$c = Fetch 'https://example.com/'
if ($c -notmatch '^[23]\d\d$') { Die "HTTPS after the update -> '$c'" }
$out = (& (Join-Path $InstDir 'nivyx.cmd') strategy example.com 2>&1 | Out-String)
if ($out -notmatch 'Manual rule') { Die "the manual rule no longer applies: $out" }
Pass "version $now, WinDivert $($wd.Status), config and state intact, HTTPS $c"

& powershell -ExecutionPolicy Bypass -File (Join-Path $InstDir 'uninstall.ps1') -Purge | Out-Null
Write-Host "`nWINDOWS nivyx update $old -> ${ver}: PASSED" -ForegroundColor Green
