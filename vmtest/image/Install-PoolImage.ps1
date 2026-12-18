# Runs INSIDE a test VM, elevated, to make the image every pool VM starts from: what a Windows
# app's tests and screen reader checks need, ready before the first 'begin'. Safe to run again:
# each step checks what is already there. See vmtest's README, "What's in Clean", for the steps
# around it (begin a throwaway task, push this and the installers, run it, restart, prepare -Force).
#
#   vmtest push Install-PoolImage.ps1
#   vmtest push <nvda installer>; vmtest push <jaws installer>      (optional; checked below)
#   vmtest run "powershell -NoProfile -ExecutionPolicy Bypass -File C:\vmtest\files\Install-PoolImage.ps1 -NvdaInstaller C:\vmtest\files\nvda_2026.2.exe -JawsInstaller C:\vmtest\files\<jaws>.exe" -Elevated -Timeout 3600
#
# It writes what it did, step by step, and C:\vmtest\image.txt, the record of what the image holds.
param(
    [string]$NvdaInstaller,
    # NVDA 2026.2, as audio-demo's setup-rig pins it.
    [string]$NvdaSha256 = 'f3f8d29974a88d687b3c4809be192219ec579c5bdabcda5aaf53635288bca824',
    [string]$JawsInstaller,
    # Python versions to install, the first one on PATH as 'python'; the others through 'py -3.x'.
    [string[]]$Python = @('3.12', '3.13', '3.14'),
    [string]$User = 'vmuser',
    # Only turn Windows Update back on, for refreshing Clean with updates; running this again
    # without it turns it off again.
    [switch]$AllowUpdates
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$log = New-Object System.Collections.Generic.List[string]
function Step([string]$Text) { $log.Add($Text); Write-Output $Text }
# Only a missing registry key is made: New-Item -Force on one that exists replaces it, values and all.
function New-Key([string]$Path) { if (-not (Test-Path $Path)) { New-Item $Path -Force | Out-Null } }

if ($AllowUpdates) {
    Remove-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' NoAutoUpdate, NoAutoRebootWithLoggedOnUsers, AUOptions -ErrorAction SilentlyContinue
    Remove-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' SetDisableUXWUAccess -ErrorAction SilentlyContinue
    Remove-ItemProperty 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings' PauseFeatureUpdatesStartTime, PauseQualityUpdatesStartTime, PauseUpdatesStartTime,
        PauseFeatureUpdatesEndTime, PauseQualityUpdatesEndTime, PauseUpdatesExpiryTime -ErrorAction SilentlyContinue
    Set-Service wuauserv -StartupType Manual
    Start-Service wuauserv
    'Windows Update is back on. Run this script again without -AllowUpdates when the updates are in.'
    return
}

# winget as the signed-in user's copy, which an elevated run as that user can use.
$winget = (Get-Command winget -ErrorAction SilentlyContinue).Source
if (-not $winget) { throw 'winget is not available in this VM.' }
# winget's own downloader rather than Delivery Optimization, which cancelled a download partway
# (E_ABORT) in the VM. Kept for the user too, so tests that use winget behave the same.
$settings = "C:\Users\$User\AppData\Local\Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\LocalState\settings.json"
if (Test-Path (Split-Path $settings)) {
    $json = if (Test-Path $settings) { try { Get-Content $settings -Raw | ConvertFrom-Json } catch { $null } }
    if (-not $json) { $json = [pscustomobject]@{} }
    $json | Add-Member -NotePropertyName network -NotePropertyValue ([pscustomobject]@{ downloader = 'wininet' }) -Force
    $json | ConvertTo-Json -Depth 5 | Set-Content $settings -Encoding UTF8
}
function Install-Package([string]$Id, [string[]]$Extra = @()) {
    $ErrorActionPreference = 'Continue'
    for ($try = 1; $try -le 3; $try++) {
        $out = & $winget install --id $Id -e --silent --accept-source-agreements --accept-package-agreements --disable-interactivity @Extra 2>&1 | Out-String
        $code = $LASTEXITCODE
        # 0 installed; -1978335189 (0x8A15002B) and -1978335135 (0x8A150061): already installed, nothing newer.
        if ($code -in 0, -1978335189, -1978335135) { break }
        Start-Sleep -Seconds 10
    }
    if ($code -notin 0, -1978335189, -1978335135) { throw "winget install $Id failed with $code after 3 tries`n$out" }
    Step "${Id}: $(if ($code -eq 0) { 'installed' } else { 'already there' })$(if ($try -gt 1) { " (on try $try)" })"
}

# 1. Long paths, for repos with deep folders (and git, below).
Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' LongPathsEnabled 1 -Type DWord
Step 'Long paths: on'

# 2. Git, with long paths.
Install-Package 'Git.Git' @('--scope', 'machine')
$git = "$env:ProgramFiles\Git\cmd\git.exe"
if (-not (Test-Path $git)) { throw "Git installed, but $git isn't there." }
& $git config --system core.longpaths true
Step "git: $((& $git --version) -join ' '), core.longpaths true"

# 3. Runtimes: the Visual C++ runtime (wxPython, PyQt and other native packages need it), WebView2
#    (JAWS's Speech History and apps' formatted views), and the .NET desktop runtime.
Install-Package 'Microsoft.VCRedist.2015+.x64'
Install-Package 'Microsoft.EdgeWebView2Runtime'
Install-Package 'Microsoft.DotNet.DesktopRuntime.10'

# 4. Python, for every user, from python.org; the first version on PATH.
$first = $true
foreach ($v in $Python) {
    $dir = "$env:ProgramFiles\Python$($v -replace '\.', '')"
    if (Test-Path "$dir\python.exe") { Step "Python ${v}: already there"; $first = $false; continue }
    $path = if ($first) { 1 } else { 0 }
    # InstallAllUsers makes it per-machine, in Program Files\PythonNNN. No quoted TargetDir: Windows
    # PowerShell splits an argument with quotes inside it, and winget took the pieces as search terms.
    Install-Package "Python.Python.$v" @('--architecture', 'x64', '--override',
        "/quiet InstallAllUsers=1 PrependPath=$path Include_launcher=1 InstallLauncherAllUsers=1 Include_test=0")
    if (-not (Test-Path "$dir\python.exe")) { throw "Python $v installed, but $dir\python.exe isn't there." }
    $first = $false
}
# The Store's 'python' stand-ins open the Store instead of running Python.
foreach ($a in 'python.exe', 'python3.exe') {
    $p = "C:\Users\$User\AppData\Local\Microsoft\WindowsApps\$a"
    if (Test-Path $p) { Remove-Item $p -Force }
}
Step "Python: $($Python -join ', ') for all users; $($Python[0]) on PATH; the Store's python aliases removed"

# 5. NVDA, installed but not running or starting at sign-in.
if ($NvdaInstaller) {
    $hash = (Get-FileHash $NvdaInstaller -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($hash -ne $NvdaSha256) { throw "$NvdaInstaller's SHA-256 is $hash, not the pinned $NvdaSha256." }
    $sig = Get-AuthenticodeSignature $NvdaInstaller
    $cn = if ($sig.SignerCertificate) { $sig.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) }
    if ($sig.Status -ne 'Valid' -or $cn -ne 'NV Access Limited') { throw "$NvdaInstaller isn't validly signed by NV Access ($($sig.Status), '$cn')." }
    if (-not (Test-Path "${env:ProgramFiles(x86)}\NVDA\nvda.exe") -and -not (Test-Path "$env:ProgramFiles\NVDA\nvda.exe")) {
        $p = Start-Process $NvdaInstaller -ArgumentList '--install-silent' -PassThru
        if (-not $p.WaitForExit(600000)) { throw 'The NVDA installer did not finish within 10 minutes.' }
    }
    Get-Process nvda* -ErrorAction SilentlyContinue | Stop-Process -Force
    $nvda = @("$env:ProgramFiles\NVDA\nvda.exe", "${env:ProgramFiles(x86)}\NVDA\nvda.exe" | Where-Object { Test-Path $_ })[0]
    if (-not $nvda) { throw 'NVDA did not install.' }
    Step "NVDA: $((Get-Item $nvda).VersionInfo.ProductVersion) at $nvda"
}

# 6. JAWS, installed without a licence: it runs 40 minutes at a time, then needs a restart.
if ($JawsInstaller) {
    $sig = Get-AuthenticodeSignature $JawsInstaller
    $cn = if ($sig.SignerCertificate) { $sig.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) }
    if ($sig.Status -ne 'Valid' -or $cn -notlike 'Freedom Scientific*') { throw "$JawsInstaller isn't validly signed by Freedom Scientific ($($sig.Status), '$cn')." }
    $have = @(Get-ChildItem 'C:\Program Files\Freedom Scientific\JAWS\*\jfw.exe' -ErrorAction SilentlyContinue)
    if (-not $have) {
        $p = Start-Process $JawsInstaller -ArgumentList '/type silent' -PassThru
        if (-not $p.WaitForExit(2700000)) { throw 'The JAWS installer did not finish within 45 minutes.' }
        Step "JAWS installer exit code: $($p.ExitCode)"
        $have = @(Get-ChildItem 'C:\Program Files\Freedom Scientific\JAWS\*\jfw.exe' -ErrorAction SilentlyContinue)
    }
    if (-not $have) { throw 'JAWS did not install.' }
    Get-Process jfw, fsSynth*, FSLauncher* -ErrorAction SilentlyContinue | Stop-Process -Force
    $ver = Split-Path (Split-Path $have[-1].FullName) -Leaf
    # Its first-run dialogs off, typing echoed as words, for the test user.
    $dir = "C:\Users\$User\AppData\Roaming\Freedom Scientific\JAWS\$ver\Settings\enu"
    New-Item -ItemType Directory -Force $dir | Out-Null
    $jcf = "[options]`r`nSkipDemoDialog=1`r`nTypingEcho=2`r`n[OutputModes]`r`nTUTOR=0|0|0|Tutor Messages`r`nACCESS_KEY=0|0|0|Access Keys`r`nSMART_HELP=0|0|0|Smart Help`r`nHELP_BALLOON=0|0|0|Help Balloons`r`nAPP_START=0|0|0|Application Start Messages`r`n"
    if (-not (Test-Path "$dir\DEFAULT.JCF")) { [IO.File]::WriteAllText("$dir\DEFAULT.JCF", $jcf, [Text.Encoding]::GetEncoding(1252)) }
    & icacls.exe "C:\Users\$User\AppData\Roaming\Freedom Scientific" /grant "${User}:(OI)(CI)F" /T /Q | Out-Null
    Step "JAWS: $ver ($((Get-Item $have[-1].FullName).VersionInfo.ProductVersion)), unlicensed (40-minute mode), DEFAULT.JCF seeded"
}

# 7. Nothing that takes the foreground by itself: notification toasts off and OneDrive not started
#    at sign-in (its 'Turn on Windows Backup' toast held the foreground invisibly).
$sid = (New-Object Security.Principal.NTAccount($User)).Translate([Security.Principal.SecurityIdentifier]).Value
$root = if (Test-Path "Registry::HKEY_USERS\$sid") { "Registry::HKEY_USERS\$sid" } else { $null }
if ($root) {
    $pn = "$root\Software\Microsoft\Windows\CurrentVersion\PushNotifications"
    New-Key $pn
    Set-ItemProperty $pn ToastEnabled 0 -Type DWord
    Remove-ItemProperty "$root\Software\Microsoft\Windows\CurrentVersion\Run" OneDrive -ErrorAction SilentlyContinue
    Step 'Toasts off and OneDrive not started at sign-in, for the test user'
} else { Step "The test user's settings aren't loaded (not signed in?), so toasts and OneDrive were left as they are." }
Get-Process OneDrive, OneDriveSetup -ErrorAction SilentlyContinue | Stop-Process -Force
New-Key 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive'
Set-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive' DisableFileSyncNGSC 1 -Type DWord
Step 'OneDrive: sync turned off by policy'

# 8. Windows Update can't download or restart by itself: a restart mid-run lost a test pass. The
#    image is refreshed on purpose instead (README, "Keeping Clean up to date"). Last, so it
#    can't get in the way of the downloads above.
$au = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
New-Key $au
Set-ItemProperty $au NoAutoUpdate 1 -Type DWord
Set-ItemProperty $au NoAutoRebootWithLoggedOnUsers 1 -Type DWord
Set-ItemProperty $au AUOptions 2 -Type DWord    # notify before downloading
$wu = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
Set-ItemProperty $wu SetDisableUXWUAccess 1 -Type DWord
# Pause as well, for as long as Windows takes it, in case the policy is ever lifted.
$ux = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
New-Key $ux
$until = (Get-Date).ToUniversalTime().AddYears(5).ToString('yyyy-MM-ddTHH:mm:ssZ')
$now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
foreach ($k in 'PauseFeatureUpdatesStartTime', 'PauseQualityUpdatesStartTime', 'PauseUpdatesStartTime') { Set-ItemProperty $ux $k $now }
foreach ($k in 'PauseFeatureUpdatesEndTime', 'PauseQualityUpdatesEndTime', 'PauseUpdatesExpiryTime') { Set-ItemProperty $ux $k $until }
# The service itself is left alone: Windows Update Medic sets it back to Manual at the next start,
# and stopping it took minutes. The policy and the pause are what hold.
# The Store updates apps (and can restart them) on its own too.
$store = 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore'
New-Key $store
Set-ItemProperty $store AutoDownload 2 -Type DWord
Step 'Windows Update: no automatic download or restart (policy), paused for 5 years; Store auto-update off'

# The installers aren't needed once they've run.
foreach ($f in @($NvdaInstaller, $JawsInstaller) | Where-Object { $_ -and $_ -like 'C:\vmtest\files\*' }) { Remove-Item $f -Force -ErrorAction SilentlyContinue }

# The record of what this image holds.
$record = @("vmtest pool image, made $(Get-Date -Format 'yyyy-MM-dd HH:mm') on $env:COMPUTERNAME",
    "Windows $((Get-CimInstance Win32_OperatingSystem).Version) $env:PROCESSOR_ARCHITECTURE") + $log
New-Item -ItemType Directory -Force C:\vmtest | Out-Null
$record | Set-Content C:\vmtest\image.txt -Encoding UTF8
Step 'Done. Restart the VM before taking Clean (JAWS asks for one).'
