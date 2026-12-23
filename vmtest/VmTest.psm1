# vmtest: lets Claude test Windows apps inside a Hyper-V VM instead of on the host, so the host's
# focus, keyboard and screen reader are never touched. Host side; the guest side is guest\agent.ps1.
#
# Everything here works without elevation for a member of the Hyper-V Administrators group.
# The VM talks over PowerShell Direct (Invoke-Command -VMName), so it needs no network and opens no window.
#
# The test VMs are a pool: the first one (ClaudeTesting) and copies of it made from its Clean
# checkpoint. Each task holds at most one VM, and each VM has its own lock.

$ErrorActionPreference = 'Stop'

$script:GuestRoot = 'C:\vmtest'
$script:AgentTask = 'vmtest-agent'             # runs as the signed-in user, without admin rights
$script:AdminAgentTask = 'vmtest-agent-admin'  # the same, with admin rights, for -Elevated
$script:CleanCheckpoint = 'Clean'
$script:MaxRunSeconds = 3600                   # the agent's scheduled task allows 65 minutes
$script:CloneNote = 'vmtest pool VM'           # starts the Notes of every VM 'prepare -Pool' makes
$script:CurrentVM = $null                      # the VM this command is working on
$script:LowDiskBytes = 30GB                    # less free than this where the VMs' disks are gets a warning

function Get-VmTestConfig {
    [pscustomobject]@{
        VMName       = if ($env:VMTEST_VM) { $env:VMTEST_VM } else { 'ClaudeTesting' }
        UserName     = if ($env:VMTEST_USER) { $env:VMTEST_USER } else { 'vmuser' }
        # The test VM's own throwaway account, the default the VM script creates. Not a real password.
        Password     = if ($env:VMTEST_PASSWORD) { $env:VMTEST_PASSWORD } else { 'vmadmin' }
        StateDir     = if ($env:VMTEST_STATE) { $env:VMTEST_STATE } else { Join-Path $env:LOCALAPPDATA 'vmtest' }
        # A task idle this long is saved and its VM handed on when every VM is busy. 0 turns that off.
        StaleMinutes = ConvertTo-Setting 'VMTEST_STALE_MINUTES' 120
        # The same, for a task whose Claude session is still open: it may be busy with other work,
        # so it keeps its VM longer. 0 means never.
        OpenStaleMinutes = ConvertTo-Setting 'VMTEST_OPEN_STALE_MINUTES' 480
        # Memory this PC keeps for itself: a VM isn't started unless this much would be left over.
        ReserveGB    = ConvertTo-Setting 'VMTEST_RESERVE_GB' 4
    }
}

# A number from an environment variable, with a clear message when it isn't one.
function ConvertTo-Setting([string]$Name, [double]$Default) {
    $text = [Environment]::GetEnvironmentVariable($Name)
    if (-not $text) { return $Default }
    $value = 0.0
    if (-not [double]::TryParse($text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$value) -or $value -lt 0) {
        throw "$Name is '$text'; it has to be a number, 0 or more."
    }
    $value
}

function Get-GuestCredential {
    $c = Get-VmTestConfig
    New-Object System.Management.Automation.PSCredential($c.UserName, (ConvertTo-SecureString $c.Password -AsPlainText -Force))
}

# ---- the pool ----------------------------------------------------------------------------------

# How many test VMs this PC can run side by side: one per 5 GB of memory beyond 12 GB for the PC
# itself, one per 4 logical processors, three at most, and always at least one.
function Get-DefaultPoolSize {
    $cs = Get-CimInstance Win32_ComputerSystem
    $byMemory = [math]::Floor(($cs.TotalPhysicalMemory / 1GB - 12) / 5)
    $byCores = [math]::Floor($cs.NumberOfLogicalProcessors / 4)
    [int][math]::Max(1, [math]::Min(3, [math]::Min($byMemory, $byCores)))
}

# The pool's VM names, the first VM first. VMTEST_POOL is a count (the first VM, then copies named
# <first>-2, <first>-3...) or a list of names; unset, the count comes from this PC's memory and cores.
function Get-PoolNames {
    $pool = $env:VMTEST_POOL
    if ($pool -and $pool -notmatch '^\s*\d+\s*$') {
        $names = @()
        foreach ($n in @($pool -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
            # Names become folder and file names, so keep them plain.
            if ($n -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or $n -like 'base-*') {
                throw "VMTEST_POOL has '$n', which isn't a usable VM name. Use letters, digits, . _ and -, and don't start it with 'base-'."
            }
            if ($names -notcontains $n) { $names += $n }   # -notcontains ignores case, as Hyper-V does
        }
        if (-not $names) { throw "VMTEST_POOL is '$pool', which names no VMs. Use a count, such as 3, or a list of names." }
        return $names
    }
    $first = (Get-VmTestConfig).VMName
    $count = if ($pool) { [int]$pool } else { Get-DefaultPoolSize }
    $names = @($first)
    for ($i = 2; $i -le $count; $i++) { $names += "$first-$i" }
    $names
}

# The VM the others are copied from, where Clean is kept up to date.
function Get-PrimaryName { @(Get-PoolNames)[0] }

# The VM this command works on: the one its task holds, or the first VM.
function Get-VMName { if ($script:CurrentVM) { $script:CurrentVM } else { Get-PrimaryName } }

# Run a script block against another VM, then go back to the one before.
function Use-TestVM {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Script)
    $before = $script:CurrentVM
    $script:CurrentVM = $Name
    try { & $Script } finally { $script:CurrentVM = $before }
}

# The pool's VMs that exist and have a Clean checkpoint, in pool order. One still being made has no
# Clean yet, so it isn't handed out.
function Get-PoolVMs {
    foreach ($name in Get-PoolNames) {
        $vm = Get-VM -Name $name -ErrorAction SilentlyContinue
        if (-not $vm) { continue }
        Use-TestVM $name { Repair-TaskCheckpoint $script:CleanCheckpoint }
        if (Use-TestVM $name { Test-Checkpoint $script:CleanCheckpoint }) { $vm }
    }
}

function Get-HostFreeMemoryBytes { [int64](Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB }

# Whether this PC has the memory to start a VM and still keep its reserve. A running VM already has it.
function Test-RoomToStart {
    param([Parameter(Mandatory)]$VM)
    if ("$($VM.State)" -in 'Running', 'Paused', 'PausedCritical') { return $true }
    (Get-HostFreeMemoryBytes) -ge ($VM.MemoryStartup + (Get-VmTestConfig).ReserveGB * 1GB)
}

function Format-GB([double]$Bytes) { '{0:N1} GB' -f ($Bytes / 1GB) }

function Format-Duration([TimeSpan]$Span) {
    $minutes = [int][math]::Floor($Span.TotalMinutes)
    if ($minutes -lt 1) { return 'under a minute' }
    if ($minutes -lt 60) { return "$minutes minute$(if ($minutes -ne 1) { 's' })" }
    $hours = [math]::Floor($minutes / 60)
    $rest = $minutes % 60
    "$hours hour$(if ($hours -ne 1) { 's' })" + $(if ($rest) { " $rest minute$(if ($rest -ne 1) { 's' })" } else { '' })
}

# A lock's time, read aloud easily: "3:34 PM" today, "Oct 9 3:34 PM" another day.
function Format-Since([string]$Since) {
    $t = [datetime]::Parse($Since)
    if ($t.Date -eq (Get-Date).Date) { $t.ToString('h:mm tt') } else { $t.ToString('MMM d h:mm tt') }
}

# An error 'begin -Wait' waits out: every VM is busy, or there's no memory to start a free one.
function New-BusyError([string]$Message) {
    $e = New-Object System.InvalidOperationException $Message
    $e.Data['vmtestBusy'] = $true
    $e
}

# ---- task names and checkpoints ----------------------------------------------------------------

function Get-ShortHash([string]$Text) {
    $sha = [System.Security.Cryptography.SHA1]::Create()
    try { -join ($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))[0..2] | ForEach-Object { $_.ToString('x2') }) }
    finally { $sha.Dispose() }
}

# The checkpoint a task's VM state is kept in. The readable part loses characters Hyper-V names
# shouldn't have, so a short hash of the exact repo and branch keeps 'feature/a' and 'feature-a' apart.
# A named task (-Task, for jobs run side by side) adds its name to both, so each has its own
# checkpoint and VM; an unnamed task keeps the name it always had.
function ConvertTo-TaskCheckpointName {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Branch, [string]$Name)
    $readable = ConvertTo-LegacyCheckpointName $Repo $Branch
    if ($Name) {
        if ($readable.Length -gt 80 - $Name.Length - 1) { $readable = $readable.Substring(0, 80 - $Name.Length - 1) }
        $readable = "$readable $Name"
    }
    if ($readable.Length -gt 80) { $readable = $readable.Substring(0, 80) }
    $key = if ($Name) { "$Repo`n$Branch`n$Name" } else { "$Repo`n$Branch" }
    "$readable $(Get-ShortHash $key)"
}

# A task's name, from -Task (vmtest.ps1 puts it in VMTEST_TASK) or VMTEST_TASK itself. Empty for
# the usual task, which is just the repo and branch.
function Get-TaskName {
    $n = "$env:VMTEST_TASK".Trim()
    if (-not $n) { return '' }
    if ($n -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,29}$') {
        throw "The task name '$n' won't do. Use up to 30 letters, digits, . _ and -, starting with a letter or digit."
    }
    $n
}

# How messages name a task, or the task a lock is for: 'repo / branch', and its name if it has one.
function Format-Task {
    param([Parameter(Mandatory)]$Task)
    $p = $Task.PSObject.Properties
    # Property names don't care about case, so a lock's 'task' and a task's 'Name' are both found.
    $name = if ($p['Name']) { $Task.Name } elseif ($p['task']) { $Task.task } else { '' }
    "$($Task.repo) / $($Task.branch)" + $(if ($name) { " (task $name)" } else { '' })
}

# The name the first version used, without the hash. Kept so its checkpoints are found and renamed.
function ConvertTo-LegacyCheckpointName {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Branch)
    $clean = { param($s) ($s -replace '[^A-Za-z0-9._-]+', '-').Trim('-') }
    $repoPart = & $clean $Repo
    $branchPart = & $clean $Branch
    if (-not $repoPart -or -not $branchPart) { throw "Can't make a checkpoint name from repo '$Repo' and branch '$Branch'." }
    $name = "task $repoPart $branchPart"
    if ($name.Length -gt 100) { $name = $name.Substring(0, 100) }
    $name
}

# Git's answer, or nothing if git fails. Its error text goes nowhere: under 'Stop', Windows PowerShell
# would otherwise turn git's stderr into an error even with 2>$null.
function Invoke-GitQuietly {
    $ErrorActionPreference = 'Continue'
    $out = & git @args 2>$null
    if ($LASTEXITCODE -eq 0) { $out }
}

# The repo and branch of the folder Claude is working in, when they weren't given.
function Resolve-Task {
    param([string]$Repo, [string]$Branch, [string]$Path = (Get-Location).Path)
    if ((-not $Repo -or -not $Branch) -and $env:VMTEST_ON_HOST) {
        # A command from another PC names its task there. The host's own folder is some other
        # repo, or none, so never guess from it; say why the other PC couldn't tell.
        if ($env:VMTEST_REMOTE_TASK_ERROR) { throw $env:VMTEST_REMOTE_TASK_ERROR }
        throw "The PC this command came from didn't name a task; give -Repo and -Branch."
    }
    if (-not $Repo -or -not $Branch) {
        $top = Invoke-GitQuietly -C $Path rev-parse --show-toplevel
        if (-not $Repo) {
            if (-not $top) { throw "Not in a git repository; give -Repo and -Branch." }
            # A worktree's folder is named after the branch, so use the main checkout's folder name.
            $common = Invoke-GitQuietly -C $Path rev-parse --path-format=absolute --git-common-dir
            $Repo = if ($common -and (Split-Path $common -Leaf) -eq '.git') { Split-Path (Split-Path $common) -Leaf } else { Split-Path $top -Leaf }
        }
        if (-not $Branch) {
            $Branch = Invoke-GitQuietly -C $Path branch --show-current
            if (-not $Branch) { throw "Can't tell the current branch (detached HEAD?); give -Branch." }
        }
    }
    $name = Get-TaskName
    [pscustomobject]@{
        Repo       = $Repo
        Branch     = $Branch
        Name       = $name
        Checkpoint = ConvertTo-TaskCheckpointName $Repo $Branch $name
        # The first version's names never had a task name, so a named task has none to find.
        Legacy     = if ($name) { '' } else { ConvertTo-LegacyCheckpointName $Repo $Branch }
    }
}

# ---- the locks: one task per VM ----------------------------------------------------------------

# VMTEST_VM (ClaudeTesting) keeps the name the lock had when there was only one VM, so a task that
# held it then still holds it.
function Get-LockPath {
    param([string]$VMName = (Get-VMName))
    $dir = (Get-VmTestConfig).StateDir
    if ($VMName -eq (Get-VmTestConfig).VMName) { Join-Path $dir 'lock.json' }
    else { Join-Path $dir "lock-$($VMName -replace '[^A-Za-z0-9._-]', '_').json" }
}

function Get-ActivityPath {
    param([string]$VMName = (Get-VMName))
    Join-Path (Get-VmTestConfig).StateDir "activity-$($VMName -replace '[^A-Za-z0-9._-]', '_').json"
}

function Get-VmTestLock {
    param([string]$VMName = (Get-VMName))
    $p = Get-LockPath $VMName
    if (-not (Test-Path $p)) { return }
    try { $lock = Get-Content $p -Raw | ConvertFrom-Json }
    catch { throw "The lock file $p is damaged. If no task is using '$VMName', delete that file." }
    $lock | Add-Member -NotePropertyName vm -NotePropertyValue $VMName -Force
    $lock
}

function Write-StateFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Content)
    $dir = Split-Path $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    # Write a temporary file and rename it, so a crash never leaves half a file.
    $temp = "$Path.$PID.tmp"
    $Content | ConvertTo-Json | Set-Content $temp -Encoding UTF8
    Move-Item $temp $Path -Force
}

function Set-VmTestLock {
    param([Parameter(Mandatory)]$Task, [string]$VMName = (Get-VMName), [switch]$Force)
    $held = Get-VmTestLock $VMName
    if ($held -and $held.checkpoint -ne $Task.Checkpoint -and -not $Force) {
        throw ("'$VMName' is in use by $(Format-Task $held) since $(Format-Since $held.since). " +
            "That task should run 'vmtest save' or 'vmtest end' first. Use -Force only if that task is abandoned; its unsaved VM state is lost.")
    }
    $lock = [ordered]@{ repo = $Task.Repo; branch = $Task.Branch; checkpoint = $Task.Checkpoint; since = (Get-Date).ToString('s'); v = 3 }
    # Only a named task says so, so an unnamed task's lock looks exactly as it always has.
    if ($Task.Name) { $lock.task = $Task.Name }
    Set-TaskRecord $Task
    $me = Get-CurrentHolder
    if ($me) { $lock.pid = $me.pid; $lock.started = $me.started; $lock.session = $me.session }
    # Only a session on another PC (see VMTEST_HOST) is named by computer, so a lock taken here
    # looks exactly as it always has.
    if ($me -and $me.computer) { $lock.computer = $me.computer }
    Write-StateFile (Get-LockPath $VMName) ([pscustomobject]$lock)
}

# ---- which Claude session holds a lock ---------------------------------------------------------

# Claude Code runs every command with its own process id (CLAUDE_PID) and session id. A lock keeps
# them, so vmtest can tell whether the session holding a VM is still open, and keep other sessions
# off it, even ones on the same repo and branch, which are the same task. The process's start time
# goes with its id, so a new process that reuses the id isn't taken for the old one.
function Get-ProcessStartTime([int]$Id) {
    $p = Get-Process -Id $Id -ErrorAction SilentlyContinue
    # A process whose start time this one can't read (one running elevated, say) still exists.
    if ($p) { try { $p.StartTime.ToString('s') } catch { 'unknown' } }
}

# The Claude session running this command, or nothing outside Claude Code. A command forwarded from
# another PC (VMTEST_HOST) comes from a session there; its process ids mean nothing on this PC, so
# that PC sends who it is in VMTEST_REMOTE_HOLDER, and the holder carries the computer's name.
function Get-CurrentHolder {
    if ($env:VMTEST_REMOTE_HOLDER) {
        # Damaged or partial, it would make this command look like the user's own terminal, which
        # may use any VM. So it stops here instead.
        $r = $null
        try { $r = $env:VMTEST_REMOTE_HOLDER | ConvertFrom-Json } catch { }
        $id = 0
        if (-not $r -or -not [int]::TryParse("$($r.pid)", [ref]$id) -or $id -le 0 -or -not $r.started -or -not $r.computer) {
            throw "VMTEST_REMOTE_HOLDER doesn't say which Claude session on which PC this command comes from, so vmtest won't act on it."
        }
        return [pscustomobject]@{ pid = [int]$r.pid; started = "$($r.started)"; session = "$($r.session)"; computer = "$($r.computer)" }
    }
    $id = 0
    if (-not [int]::TryParse("$env:CLAUDE_PID", [ref]$id) -or $id -le 0) { return }
    $started = Get-ProcessStartTime $id
    if (-not $started) { return }
    [pscustomobject]@{ pid = $id; started = $started; session = "$env:CLAUDE_CODE_SESSION_ID" }
}

# The processes open on the PC this command came from (VMTEST_REMOTE_LIVE): its name, and each
# process id with its start time, '?' where that couldn't be read. Nothing when there's no list or
# it's damaged; then that PC's sessions can't be checked, and count as open.
function Get-RemoteLive {
    if (-not $env:VMTEST_REMOTE_LIVE) { return }
    try { $live = $env:VMTEST_REMOTE_LIVE | ConvertFrom-Json } catch { return }
    if (-not $live.computer -or -not ($live.pids -is [string])) { return }
    $pids = @{}
    foreach ($entry in ($live.pids -split ' ')) {
        $at = $entry.IndexOf('@')
        $id = 0
        if ($at -gt 0 -and [int]::TryParse($entry.Substring(0, $at), [ref]$id)) { $pids[$id] = $entry.Substring($at + 1) }
    }
    [pscustomobject]@{ computer = "$($live.computer)"; pids = $pids }
}

# Whether the session holding a lock is still open: $true, $false, or $null when the lock doesn't
# say (it was taken outside Claude Code, or by an older vmtest).
function Test-HolderOpen {
    param([Parameter(Mandatory)]$Lock)
    if (-not $Lock.pid -or -not $Lock.started) { return $null }
    if ($Lock.computer) {
        # A session on another PC. That PC sends the processes it has open (VMTEST_REMOTE_LIVE)
        # with each command, so a command from there can tell. From anywhere else there's no way to
        # check, so it counts as open: never take a VM from a session that may still be using it.
        # The idle limits still free it in the end.
        # A process whose start time that PC couldn't read still exists, so it counts as open.
        $live = Get-RemoteLive
        if (-not $live -or $live.computer -ne "$($Lock.computer)") { return $true }
        if (-not $live.pids.ContainsKey([int]$Lock.pid)) { return $false }
        $started = $live.pids[[int]$Lock.pid]
        return [bool]($started -eq '?' -or $started -eq $Lock.started)
    }
    $started = Get-ProcessStartTime ([int]$Lock.pid)
    $started -eq 'unknown' -or $started -eq $Lock.started
}

# Whether this command comes from the session holding the lock. A lock that doesn't say who holds
# it belongs to anyone running its task, as before. So does every lock, to a command run outside
# Claude Code: that's the user at their own terminal. Sessions on different PCs are never the same,
# even with the same process id.
function Test-SameHolder {
    param([Parameter(Mandatory)]$Lock)
    if (-not $Lock.pid) { return $true }
    $me = Get-CurrentHolder
    if (-not $me) { return $true }
    [bool]($me.pid -eq [int]$Lock.pid -and $me.started -eq $Lock.started -and "$($me.computer)" -eq "$($Lock.computer)")
}

# Whether the lock's session is on another PC, and whether a command from here can check it.
function Get-HolderPlace {
    param([Parameter(Mandatory)]$Lock)
    if (-not $Lock.computer) { return '' }
    $live = Get-RemoteLive
    if ($live -and $live.computer -eq "$($Lock.computer)") { " on $($Lock.computer)" }
    else { " on $($Lock.computer), which can't be checked from here, so it counts as open" }
}

# The folder the command was run from: on the PC that forwarded it, when it came from another PC.
function Get-CallerFolder { if ($env:VMTEST_REMOTE_FOLDER) { $env:VMTEST_REMOTE_FOLDER } else { (Get-Location).Path } }

# How messages name the PC the VMs run on: 'this PC', or its name when the command came from another PC.
function Get-PCLabel { if ($env:VMTEST_ON_HOST) { $env:COMPUTERNAME } else { 'this PC' } }

# The locks this Claude session holds, under any task.
function Get-SessionLocks {
    if (-not (Get-CurrentHolder)) { return }
    foreach ($n in Get-PoolNames) {
        $l = Get-VmTestLock $n
        if ($l -and $l.pid -and (Test-SameHolder $l)) { $l }
    }
}

# For a lock this task holds: refuse when another Claude session that is still open holds it.
function Assert-NotOtherSession {
    param([Parameter(Mandatory)]$Lock, [Parameter(Mandatory)]$Task)
    if ((Test-SameHolder $Lock) -or -not (Test-HolderOpen $Lock)) { return }
    $last = Format-Duration ((Get-Date) - (Get-LastActivity $Lock))
    $e = New-BusyError ("'$($Lock.vm)' is held for $(Format-Task $Task) by another Claude session that is still open " +
            "(session $($Lock.session)$(Get-HolderPlace $Lock), last used $last ago). Sessions on the same task would share one VM " +
            "and undo each other's work. Work on another branch or worktree, give a job meant to run alongside its own name with -Task, wait with 'vmtest begin -Wait', or ask the user.")
    # A 'begin' across PCs must not take this task a second VM on another PC.
    $e.Data['vmtestSameTask'] = $true
    throw $e
}

# ---- who may destroy what a VM holds ------------------------------------------------------------
#
# The one rule for every command that reverts, remakes, resets or deletes a VM's state: 'begin
# -Force' taking a held VM, 'end', 'prepare', and 'prepare -Pool' remaking a copy. Before it was
# one rule, each command had its own idea of what -Force overrode, and each gap remade a VM that
# another job was using. In order:
#   1. No task holds the VM: yes.
#   2. The acting task holds it, from this session (or from the user's own terminal, or a lock that
#      doesn't say who): yes. It's this task's own work.
#   3. The holder's session is open, or may be (it can't be checked, as for a session on another PC
#      or a lock that doesn't say who): no, whatever the task and whatever the session, with -Force
#      or without. That includes this session's other named tasks: a session running jobs side by
#      side is doing several pieces of work, and the same session no longer means the same work.
#   4. The holder's session has closed, and it's the acting task's own VM: yes. The work is this
#      task's, and the session that had it is gone; 'begin' carries on from such a VM too.
#   5. The holder's session has closed, and it's another task's VM: only with -Force. That task's
#      unsaved state is lost, and it gets a note saying so.
# How long a VM sat idle doesn't count here. 'begin' saves an idle VM's state for its task before
# taking it, which destroys nothing; that's Test-LockStale's rule, not this one.
function Get-DestroyVerdict {
    # -NoForce: the caller has no -Force to offer, so a refusal doesn't suggest one.
    param([Parameter(Mandatory)][string]$VMName, $Task, [switch]$Force, [switch]$NoForce)
    $lock = Get-VmTestLock $VMName
    $answer = { param($ok, $lost, $why) [pscustomobject]@{ Allowed = [bool]$ok; Lock = $lock; Lost = [bool]$lost; Why = $why } }
    if (-not $lock) { return & $answer $true $false '' }
    $sameTask = [bool]($Task -and $lock.checkpoint -eq $Task.Checkpoint)
    $sameHolder = Test-SameHolder $lock
    if ($sameTask -and $sameHolder) { return & $answer $true $false '' }
    $open = Test-HolderOpen $lock
    if ($open -ne $false) {
        # From the user's own terminal every lock counts as "the same holder", so only a Claude
        # session hears that the holder is itself.
        $whose = if ($sameHolder -and $lock.pid -and (Get-CurrentHolder)) { "this same Claude session, for another of its jobs" }
        elseif ($null -eq $open) { "a session that can't be shown to have closed" }
        else { "another Claude session that is still open (session $($lock.session)$(Get-HolderPlace $lock))" }
        return & $answer $false $false ("'$VMName' is held for $(Format-Task $lock) by $whose. " +
            "Nothing takes a VM from a session that may still be using it$(if (-not $NoForce) { ', even with -Force' }). That task should run 'vmtest save' or 'vmtest end' first.")
    }
    if ($sameTask) { return & $answer $true $true '' }
    if (-not $Force) {
        $how = if ($NoForce) { "This never takes a VM a task holds; that task can 'vmtest end' it, or 'vmtest begin' and 'vmtest save' to keep it." }
        else { "-Force takes it anyway, and that task's unsaved state on it is lost." }
        return & $answer $false $false "'$VMName' is held for $(Format-Task $lock) by a session that has closed. $how"
    }
    & $answer $true $true ''
}

# The same, as a refusal: throws with the reason, else returns the verdict (its Lock and Lost say
# whose unsaved state the caller is about to lose, for a note).
function Assert-MayDestroy {
    param([Parameter(Mandatory)][string]$VMName, $Task, [switch]$Force, [switch]$NoForce, [Parameter(Mandatory)][string]$Action)
    $v = Get-DestroyVerdict -VMName $VMName -Task $Task -Force:$Force -NoForce:$NoForce
    if (-not $v.Allowed) { throw (New-KeepException "$Action, so it won't: $($v.Why)") }
    $v
}

# A deliberate refusal to destroy something, marked so a caller that carries on past refusals
# (prepare -Pool) can tell it from a real failure, which it must not swallow.
function New-KeepException {
    param([Parameter(Mandatory)][string]$Message)
    $e = [System.InvalidOperationException]::new($Message)
    $e.Data['vmtestKeep'] = $true
    $e
}

# ---- what each task's checkpoint is for --------------------------------------------------------

# A checkpoint's name is shortened from the repo and branch, so it can't be read back into them.
# Every task that takes a VM leaves a record saying whose its checkpoint is, so 'vmtest cleanup' can
# ask git whether that work is finished. Kept until the checkpoint is gone.
function Get-TaskRecordPath {
    param([Parameter(Mandatory)][string]$Checkpoint)
    Join-Path (Get-VmTestConfig).StateDir "task-$(Get-ShortHash $Checkpoint).json"
}

function Set-TaskRecord {
    param([Parameter(Mandatory)]$Task)
    try {
        Write-StateFile (Get-TaskRecordPath $Task.Checkpoint) ([pscustomobject]@{
                checkpoint = $Task.Checkpoint; repo = $Task.Repo; branch = $Task.Branch; task = "$($Task.Name)"; at = (Get-Date).ToString('s') })
    } catch { }   # never fail a command over a note
}

function Get-TaskRecord {
    param([Parameter(Mandatory)][string]$Checkpoint)
    $p = Get-TaskRecordPath $Checkpoint
    if (-not (Test-Path $p)) { return }
    try { $r = Get-Content $p -Raw | ConvertFrom-Json } catch { return }
    if ($r.checkpoint -eq $Checkpoint) { $r }
}

function Clear-TaskRecord {
    param([Parameter(Mandatory)][string]$Checkpoint)
    $p = Get-TaskRecordPath $Checkpoint
    if (Test-Path $p) { Remove-Item $p -Force }
}

# ---- notes left for a task whose VM was taken --------------------------------------------------

function Get-TakenPath {
    param([Parameter(Mandatory)][string]$Checkpoint)
    Join-Path (Get-VmTestConfig).StateDir "taken-$(Get-ShortHash $Checkpoint).json"
}

# Note that a task's VM went to another task, so its next command can say what happened.
function Set-TakenNote {
    param([Parameter(Mandatory)]$Lock, [Parameter(Mandatory)]$By, [Parameter(Mandatory)][string]$How)
    try {
        Write-StateFile (Get-TakenPath $Lock.checkpoint) ([pscustomobject]@{
                checkpoint = $Lock.checkpoint; vm = $Lock.vm; repo = $By.Repo; branch = $By.Branch; task = "$($By.Name)"; at = (Get-Date).ToString('s'); how = $How })
    } catch { }   # never fail a command over a note
}

function Get-TakenNote {
    param([Parameter(Mandatory)]$Task)
    $p = Get-TakenPath $Task.Checkpoint
    if (-not (Test-Path $p)) { return }
    try { $n = Get-Content $p -Raw | ConvertFrom-Json } catch { return }
    if ($n.checkpoint -eq $Task.Checkpoint) { $n }
}

function Clear-TakenNote {
    param([Parameter(Mandatory)]$Task)
    $p = Get-TakenPath $Task.Checkpoint
    if (Test-Path $p) { Remove-Item $p -Force }
}

function Clear-VmTestLock {
    param([string]$VMName = (Get-VMName))
    foreach ($p in @((Get-LockPath $VMName), (Get-ActivityPath $VMName))) {
        if (Test-Path $p) { Remove-Item $p -Force }
    }
}

# Note that the task holding a VM just used it, so it isn't taken for idle. Written without the
# mutex, so commands never wait for a 'begin'; a note from a task that no longer holds the VM is ignored.
function Set-TaskActivity {
    param([Parameter(Mandatory)]$Task, [string]$VMName = (Get-VMName))
    try { Write-StateFile (Get-ActivityPath $VMName) ([pscustomobject]@{ checkpoint = $Task.Checkpoint; at = (Get-Date).ToString('s') }) }
    catch { }   # never fail a command over a note
}

# When the task holding a VM last used it: its last command, or when it took the VM.
function Get-LastActivity {
    param([Parameter(Mandatory)]$Lock)
    $last = [datetime]::Parse($Lock.since)
    $p = Get-ActivityPath $Lock.vm
    if (Test-Path $p) {
        try {
            $a = Get-Content $p -Raw | ConvertFrom-Json
            if ($a.checkpoint -eq $Lock.checkpoint -and [datetime]::Parse($a.at) -gt $last) { $last = [datetime]::Parse($a.at) }
        } catch { }
    }
    $last
}

# When a held VM becomes idle enough to be saved for its task and handed on, or nothing for never.
function Get-StaleTime {
    param([Parameter(Mandatory)]$Lock)
    # A lock from before the pool has no record of use, so it never looks idle until its task's
    # first command under this version notes one.
    if (-not $Lock.v -and (Get-LastActivity $Lock) -eq [datetime]::Parse($Lock.since)) { return }
    $config = Get-VmTestConfig
    if ($config.StaleMinutes -le 0) { return }
    # A task whose session is still open may be busy elsewhere for a while, so it gets longer.
    $minutes = if (Test-HolderOpen $Lock) { $config.OpenStaleMinutes } else { $config.StaleMinutes }
    if ($minutes -gt 0) { (Get-LastActivity $Lock).AddMinutes($minutes) }
}

function Test-LockStale {
    param([Parameter(Mandatory)]$Lock)
    $at = Get-StaleTime $Lock
    [bool]($at -and (Get-Date) -ge $at)
}

# The pool VM this task holds, or nothing.
function Find-TaskVM {
    param([Parameter(Mandatory)]$Task)
    foreach ($name in Get-PoolNames) {
        $held = Get-VmTestLock $name
        if ($held -and $held.checkpoint -eq $Task.Checkpoint) { return $name }
    }
}

# This task must hold a VM, for this session. From here on the command works on that VM.
function Assert-LockedBy {
    param([Parameter(Mandatory)]$Task)
    $name = Find-TaskVM $Task
    if (-not $name) { throw (Get-NoVMMessage $Task) }
    Assert-NotOtherSession (Get-VmTestLock $name) $Task
    $script:CurrentVM = $name
    $name
}

# Why 'begin' won't give an unnamed task a second VM for this session. -Place names the PC of the
# one it holds, when that's another PC.
function Get-SecondVMMessage {
    param([Parameter(Mandatory)]$Other, [Parameter(Mandatory)]$Task, [string]$Place, [string]$Folder = (Get-CallerFolder))
    "This session already holds '$($Other.vm)'$Place for $(Format-Task $Other), and this is $(Format-Task $Task). " +
        "vmtest takes the task from the folder it runs in ($Folder), so run it from that repo's folder. " +
        "To test a second task instead, 'vmtest save' (or 'vmtest end') the first one from its folder first. " +
        "For work meant to run alongside it, on its own VM, give each job its own name with -Task on every command, as in 'vmtest begin -Task <name>'."
}

# Why this task holds no VM, and what to do, so a session never just finds its VM gone.
function Get-NoVMMessage {
    param([Parameter(Mandatory)]$Task)
    $lines = @("$(Format-Task $Task) doesn't hold a test VM.")
    $taken = Get-TakenNote $Task
    if ($taken) {
        $lines += switch ($taken.how) {
            'idle' { "'$($taken.vm)' sat unused, so at $(Format-Since $taken.at) it was saved for this task and given to $(Format-Task $taken). Nothing was lost." }
            'reset' { "At $(Format-Since $taken.at), another session on this task ran 'vmtest end -Force' and put '$($taken.vm)' back to Clean, so this task's unsaved state there is lost." }
            'prepare' { "At $(Format-Since $taken.at), 'vmtest prepare -Force' remade Clean on '$($taken.vm)', so this task's unsaved state there is lost." }
            default { "At $(Format-Since $taken.at), $(Format-Task $taken) took '$($taken.vm)' with -Force, so this task's unsaved state there is lost." }
        }
    }
    # The task comes from the folder vmtest runs in. A session whose shell went back to another
    # folder asks about the wrong task; say which VMs this session does hold.
    $elsewhere = @(Get-SessionLocks)
    foreach ($l in $elsewhere) {
        $lines += "This session holds '$($l.vm)' for $(Format-Task $l). vmtest takes the task from the folder it runs in ($(Get-CallerFolder)) and -Task; run it from that repo's folder, or pass -Repo and -Branch, and the same -Task."
    }
    $lines += if (@($elsewhere | Where-Object { -not $_.task }) -and -not $Task.Name) { "Don't run 'vmtest begin' here: that would take a second VM. Work meant to run alongside the other gets its own name with -Task." }
    else {
        "Run 'vmtest begin$(if ($Task.Name) { " -Task $($Task.Name)" })' first; it carries on from this task's last save, including one made for it after it sat idle."
        # Only named jobs hold VMs here: if this command belongs to one of them, it forgot its name.
        if ($elsewhere -and -not $Task.Name) { "If this is one of the jobs above, give it the same -Task; work meant to run alongside them gets its own name with -Task." }
    }
    $lines -join ' '
}

# Commands that change a VM or a lock run one at a time across every vmtest on this PC, so two
# sessions can't both see a VM as free and both take it. It's a file held open with no sharing,
# next to the locks, rather than a named mutex: a 'Local\' mutex belongs to one Windows session, and
# commands from other PCs run in a different one from the user's own, so they'd never wait for each
# other. Windows lets the file go when the process ends, however it ends.
$script:HeldGates = @{}
function Use-VmTestMutex {
    param([Parameter(Mandatory)][scriptblock]$Script, [string]$MutexName = 'Local\vmtest-lock', [int]$WaitMinutes = 10,
        [string]$BusyMessage = "Another vmtest command has been changing the test VMs for $WaitMinutes minutes. Try again later.")
    $gate = ($MutexName -replace '^.*\\', '') -replace '[^A-Za-z0-9._-]', '_'
    # Already held by this command further up: go ahead, as a mutex would.
    if ($script:HeldGates[$gate]) { return & $Script }
    $dir = (Get-VmTestConfig).StateDir
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $path = Join-Path $dir "$gate.gate"
    $deadline = (Get-Date).AddMinutes($WaitMinutes)
    $stream = $null
    while (-not $stream) {
        try { $stream = [System.IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch {
            # Only another vmtest holding it is worth waiting for (sharing or lock violation); a bad
            # folder or no access is an error now, not a busy PC.
            $ex = $_.Exception
            while ($ex.InnerException) { $ex = $ex.InnerException }
            if (-not ($ex -is [System.IO.IOException]) -or ($ex.HResult -band 0xFFFF) -notin 32, 33) {
                throw "vmtest can't use its lock file $($path): $($ex.Message)"
            }
            if ((Get-Date) -ge $deadline) { throw (New-BusyError $BusyMessage) }
            Start-Sleep -Milliseconds 250
        }
    }
    $script:HeldGates[$gate] = $true
    try { & $Script } finally { $script:HeldGates.Remove($gate); $stream.Dispose() }
}

# For commands that work inside the VM: this task must hold one, and it must be running.
function Assert-TaskHasVM {
    param([string]$Repo, [string]$Branch)
    $task = Resolve-Task -Repo $Repo -Branch $Branch
    $name = Assert-LockedBy $task
    $vm = Get-TestVM
    if ($vm.State -ne 'Running') { throw "The test VM '$name' is $($vm.State). Run 'vmtest begin' again." }
    Set-TaskActivity $task
}

# ---- the VM ------------------------------------------------------------------------------------

function Get-TestVM {
    param([string]$Name = (Get-VMName))
    $vm = Get-VM -Name $Name -ErrorAction SilentlyContinue
    if (-not $vm) {
        if ($Name -eq (Get-PrimaryName)) { throw "There's no VM named '$Name'. Build one with Hyper-V Manage, then run 'vmtest prepare'." }
        throw "There's no VM named '$Name'. 'vmtest prepare -Pool' makes the pool's VMs."
    }
    $vm
}

function Get-CheckpointNames {
    @(Get-VMSnapshot -VMName (Get-VMName) -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
}

function Test-Checkpoint([string]$Name) { (Get-CheckpointNames) -contains $Name }

function Wait-Checkpoint([string]$Name, [int]$Seconds = 20) {
    # Get-VMSnapshot can take a moment to list a checkpoint that was just made or renamed.
    $deadline = (Get-Date).AddSeconds($Seconds)
    while (-not (Test-Checkpoint $Name)) {
        if ((Get-Date) -gt $deadline) { throw "Hyper-V didn't list the checkpoint '$Name' within $Seconds seconds." }
        Start-Sleep -Milliseconds 500
    }
}

function Rename-TestCheckpoint([string]$Name, [string]$NewName) {
    Rename-VMSnapshot -VMName (Get-VMName) -Name $Name -NewName $NewName
    Wait-Checkpoint $NewName
}

function Remove-TestCheckpoint([string]$Name) {
    if (Test-Checkpoint $Name) { Remove-VMSnapshot -VMName (Get-VMName) -Name $Name -Confirm:$false }
}

# Finish a save that was cut short, so a task's state is never left under a name 'begin' won't look
# for: a missing checkpoint is recovered from its '(new)' copy, then '(old)', then the name the first
# version of vmtest used. Leftover copies go only once the real one exists.
function Repair-TaskCheckpoint {
    param([Parameter(Mandatory)][string]$Name, [string]$Legacy)
    $names = Get-CheckpointNames
    if ($names -notcontains $Name) {
        foreach ($candidate in @("$Name (new)", "$Name (old)", $Legacy)) {
            if ($candidate -and $names -contains $candidate) { Rename-TestCheckpoint $candidate $Name; break }
        }
    }
    if (Test-Checkpoint $Name) {
        Remove-TestCheckpoint "$Name (new)"
        Remove-TestCheckpoint "$Name (old)"
    }
}

# Take a checkpoint of the VM as it is now under this name, replacing any older one. Every step
# leaves a state Repair-TaskCheckpoint can finish: the new checkpoint is made first, the old one is
# moved aside, the new one takes the name, and only then is the old one deleted.
function Save-TestCheckpoint {
    param([Parameter(Mandatory)][string]$Name)
    Repair-TaskCheckpoint $Name
    Remove-TestCheckpoint "$Name (new)"
    Checkpoint-VM -Name (Get-VMName) -SnapshotName "$Name (new)"
    Wait-Checkpoint "$Name (new)"
    if (Test-Checkpoint $Name) { Rename-TestCheckpoint $Name "$Name (old)" }
    Rename-TestCheckpoint "$Name (new)" $Name
    Remove-TestCheckpoint "$Name (old)"
}

# Keep a task's state on the VM it holds, park the VM and free it. A copy of the task's state on
# another VM is older, so it goes.
function Save-TaskState {
    param([Parameter(Mandatory)][string]$Checkpoint, [Parameter(Mandatory)][string]$VMName)
    Use-TestVM $VMName {
        Set-TestVMSettings
        Save-TestCheckpoint $Checkpoint
        $vm = Get-TestVM
        if ($vm.State -eq 'Running') { Save-VM -Name $vm.Name }
    }
    foreach ($other in Get-PoolNames) {
        if ($other -eq $VMName -or -not (Get-VM -Name $other -ErrorAction SilentlyContinue)) { continue }
        Use-TestVM $other { Repair-TaskCheckpoint $Checkpoint; Remove-TestCheckpoint $Checkpoint }
    }
    Clear-VmTestLock $VMName
}

function Assert-CleanCheckpoint {
    Repair-TaskCheckpoint $script:CleanCheckpoint
    if (-not (Test-Checkpoint $script:CleanCheckpoint)) {
        throw "The test VM '$(Get-VMName)' has no '$script:CleanCheckpoint' checkpoint. Run 'vmtest prepare' once to make it."
    }
}

# Put the VM back to a checkpoint. The VM's current state is thrown away, which is the point:
# callers hold the lock, and anything worth keeping was saved by 'vmtest save'.
function Restore-TestCheckpoint {
    param([Parameter(Mandatory)][string]$Name)
    $vm = Get-TestVM
    if (-not (Test-Checkpoint $Name)) { throw "The test VM '$($vm.Name)' has no checkpoint named '$Name'." }
    if ($vm.State -ne 'Off' -and $vm.State -ne 'Saved') { Stop-VM -Name $vm.Name -TurnOff -Force }
    Restore-VMSnapshot -VMName $vm.Name -Name $Name -Confirm:$false
    Set-TestVMSettings
}

# The settings every test VM needs, applied whenever vmtest takes or makes one:
# - Standard checkpoints keep the running VM's memory, so a task comes back with its apps still open.
#   New VMs use Production checkpoints, which save a shut-down VM instead.
# - No automatic start. vmtest parks a free VM by saving it, and Hyper-V's default start action,
#   StartIfRunning, counts a saved VM as running: a host reboot woke every free VM in the pool, and
#   they sat there using memory with nobody holding them.
# A checkpoint stores the VM's configuration, so restoring one made before this setting existed
# turns automatic start back on: Restore-TestCheckpoint applies these settings again afterwards.
function Set-TestVMSettings {
    $vm = Get-TestVM
    if ($vm.CheckpointType -ne 'Standard') { Set-VM -Name $vm.Name -CheckpointType Standard }
    Disable-AutoStart $vm
}

# A safety net, not a precondition: if Hyper-V refuses the change (a VM caught mid-transition),
# say so and carry on rather than failing begin, save or end.
function Disable-AutoStart {
    param($VM = (Get-TestVM))
    if ("$($VM.AutomaticStartAction)" -eq 'Nothing') { return }
    try { Set-VM -Name $VM.Name -AutomaticStartAction Nothing -ErrorAction Stop }
    catch { Write-Warning "Couldn't turn off automatic start on '$($VM.Name)', so a restart of this PC may wake it: $($_.Exception.Message)" }
}

function New-GuestSession {
    param([int]$TimeoutSec = 180)
    $name = Get-VMName
    $cred = Get-GuestCredential
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        try { return New-PSSession -VMName $name -Credential $cred -ErrorAction Stop }
        catch {
            $message = $_.Exception.Message
            if ($message -match 'credential|user name or password|logon failure|access is denied') {
                throw "Windows in '$name' refused the test account '$((Get-VmTestConfig).UserName)': $message"
            }
            $state = (Get-VM -Name $name -ErrorAction SilentlyContinue).State
            if ($state -and $state -ne 'Running') { throw "The test VM '$name' is $state. Run 'vmtest begin'." }
            if ((Get-Date) -gt $deadline) { throw "Couldn't reach Windows inside '$name' over PowerShell Direct: $message" }
            Start-Sleep -Seconds 5
        }
    }
}

# Wait until the test account is signed in on the VM's own screen, because apps can only be seen and
# driven there. A Remote Desktop visit takes that session away; once it has disconnected, the session
# is moved back to the screen.
function Wait-GuestSignedIn {
    param([int]$TimeoutSec = 180)
    $user = (Get-VmTestConfig).UserName
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $session = New-GuestSession -TimeoutSec $TimeoutSec
    try {
        while ($true) {
            $lines = Invoke-Command -Session $session -ScriptBlock { quser 2>&1 | ForEach-Object { [string]$_ } }
            $state = Get-SignInState -QuserLines $lines -UserName $user
            switch ($state.State) {
                'console' { return }
                'disconnected' {
                    Invoke-Command -Session $session -ArgumentList $state.Id -ScriptBlock { param($id) tscon.exe $id /dest:console 2>&1 | Out-Null }
                }
                'remote' {
                    throw "'$user' is signed in to the test VM '$(Get-VMName)' over Remote Desktop, which takes its screen away from vmtest. Disconnect Remote Desktop, then try again."
                }
            }
            if ((Get-Date) -gt $deadline) {
                throw "'$user' isn't signed in on the screen of the test VM '$(Get-VMName)'. Automatic sign-in may be off; run 'vmtest prepare'."
            }
            Start-Sleep -Seconds 5
        }
    } finally { Remove-PSSession $session }
}

# Reads quser's table: is the user on the console, in a disconnected session, or in a Remote Desktop one?
function Get-SignInState {
    param([string[]]$QuserLines, [Parameter(Mandatory)][string]$UserName)
    foreach ($line in $QuserLines) {
        if ($line -match "^\W*$([regex]::Escape($UserName))\s+(?:(\S+)\s+)?(\d+)\s+(Active|Disc)\b") {
            $sessionName = $Matches[1]
            $state = if ($Matches[3] -eq 'Disc') { 'disconnected' } elseif ($sessionName -eq 'console') { 'console' } else { 'remote' }
            return [pscustomobject]@{ State = $state; Id = [int]$Matches[2] }
        }
    }
    [pscustomobject]@{ State = 'none'; Id = $null }
}

function Install-GuestAgent {
    param([Parameter(Mandatory)]$Session)
    $user = (Get-VmTestConfig).UserName
    Invoke-Command -Session $Session -ArgumentList $script:GuestRoot, $user -ScriptBlock {
        param($root, $user)
        New-Item $root -ItemType Directory -Force | Out-Null
        # The agent usually runs without admin rights, so the user needs to write here.
        icacls.exe $root /grant "${user}:(OI)(CI)M" /Q | Out-Null
    }
    Copy-Item (Join-Path $PSScriptRoot 'guest\agent.ps1') -Destination $script:GuestRoot -ToSession $Session -Force
    Invoke-Command -Session $Session -ArgumentList $script:GuestRoot, $user, $script:AgentTask, $script:AdminAgentTask -ScriptBlock {
        param($root, $user, $taskName, $adminTaskName)
        # conhost --headless runs PowerShell with no console window, so the agent never takes focus
        # from the app it is testing.
        $action = New-ScheduledTaskAction -Execute 'conhost.exe' `
            -Argument "--headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $root\agent.ps1"
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 65) -MultipleInstances IgnoreNew `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        foreach ($t in @(@($taskName, 'Limited'), @($adminTaskName, 'Highest'))) {
            $principal = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$user" -LogonType Interactive -RunLevel $t[1]
            Register-ScheduledTask -TaskName $t[0] -Action $action -Principal $principal -Settings $settings -Force | Out-Null
        }
    }
}

# Send one request to the agent in the VM and return its answer. -Elevated uses the agent that runs
# with admin rights; programs it starts are elevated too.
function Invoke-GuestAgent {
    param([Parameter(Mandatory)][hashtable]$Request, [int]$TimeoutSec = 60, [switch]$Elevated)
    $Request.id = [guid]::NewGuid().ToString()
    $json = $Request | ConvertTo-Json -Depth 5 -Compress
    $taskName = if ($Elevated) { $script:AdminAgentTask } else { $script:AgentTask }
    $session = New-GuestSession -TimeoutSec 30
    try {
        $answer = Invoke-Command -Session $session -ArgumentList $json, $Request.id, $TimeoutSec, $script:GuestRoot, $taskName, @($script:AgentTask, $script:AdminAgentTask) -ScriptBlock {
            param($json, $id, $timeout, $root, $taskName, $allTasks)
            if (-not (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) {
                throw "The vmtest agent isn't installed in the VM. Run 'vmtest begin'."
            }
            # A still-running agent would make Task Scheduler ignore the new start, so stop it first.
            $note = $null
            foreach ($t in $allTasks) {
                if ((Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue).State -eq 'Running') {
                    Start-Sleep -Seconds 3
                    if ((Get-ScheduledTask -TaskName $t).State -eq 'Running') {
                        Stop-ScheduledTask -TaskName $t
                        $note = 'The agent was still busy with an earlier request, which was stopped.'
                    }
                }
            }
            $responsePath = Join-Path $root 'response.json'
            Remove-Item $responsePath -Force -ErrorAction SilentlyContinue
            Set-Content (Join-Path $root 'request.json') $json -Encoding UTF8
            Start-ScheduledTask -TaskName $taskName
            $deadline = (Get-Date).AddSeconds($timeout)
            while ((Get-Date) -lt $deadline) {
                $text = $null
                try { $text = [System.IO.File]::ReadAllText($responsePath) } catch {}
                if ($text -and $text.Contains($id)) { return @{ text = $text; note = $note } }
                Start-Sleep -Milliseconds 250
            }
            Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            throw "The agent in the VM didn't answer within $timeout seconds, so it was stopped. The request may have left a dialog or a stuck program open in the VM."
        }
    } finally { Remove-PSSession $session }
    $response = $answer.text | ConvertFrom-Json
    if (-not $response.ok) { throw "In the test VM: $($response.error)" }
    if ($answer.note) {
        $warning = (@($answer.note, $response.warning) | Where-Object { $_ }) -join ' '
        $response | Add-Member -NotePropertyName warning -NotePropertyValue $warning -Force
    }
    $response
}

# Make Windows in the current VM ready for vmtest: sign the test account in automatically, keep the
# screen on, restart, install the agent. -ComputerName also renames Windows, so copies of the first
# VM don't share its name on the network.
function Initialize-TestVM {
    param([string]$ComputerName)
    $c = Get-VmTestConfig
    $session = New-GuestSession -TimeoutSec 300
    try {
        Invoke-Command -Session $session -ArgumentList $c.UserName, $c.Password, $ComputerName -ScriptBlock {
            param($user, $password, $newName)
            $domain = $env:COMPUTERNAME
            if ($newName -and $newName -ne $env:COMPUTERNAME) {
                Rename-Computer -NewName $newName -Force -WarningAction SilentlyContinue
                $domain = $newName
            }
            $winlogon = 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
            # Passwordless sign-in (the default on new Windows 11 installs) blocks automatic sign-in.
            reg add 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device' /v DevicePasswordLessBuildVersion /t REG_DWORD /d 0 /f | Out-Null
            reg add $winlogon /v AutoAdminLogon /t REG_SZ /d 1 /f | Out-Null
            reg add $winlogon /v DefaultUserName /t REG_SZ /d $user /f | Out-Null
            reg add $winlogon /v DefaultPassword /t REG_SZ /d $password /f | Out-Null
            reg add $winlogon /v DefaultDomainName /t REG_SZ /d $domain /f | Out-Null
            reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Personalization' /v NoLockScreen /t REG_DWORD /d 1 /f | Out-Null
            powercfg /change monitor-timeout-ac 0
            powercfg /change standby-timeout-ac 0
            # Restart from inside Windows: a hard reset from the host can lose registry changes
            # that haven't been written to disk yet.
            shutdown /r /t 5 /f
        }
    } finally { Remove-PSSession $session }
    Start-Sleep -Seconds 30
    Wait-GuestSignedIn -TimeoutSec 300
    $session = New-GuestSession
    try { Install-GuestAgent -Session $session } finally { Remove-PSSession $session }
    Start-Sleep -Seconds 20   # let the desktop settle before it is captured
}

# ---- commands ----------------------------------------------------------------------------------

function Invoke-VmTestPrepare {
    # One time, on a freshly built VM: sign the test account in automatically, keep the screen on,
    # install the agent, and take the Clean checkpoint every task starts from. Also used to refresh
    # Clean: run it with -Force while the VM is held by a throwaway task (see README). It works on
    # the VM this task holds, -VM, or the first VM. -Pool makes the pool's other VMs instead.
    param([string]$Repo, [string]$Branch, [string]$VM, [switch]$Pool, [switch]$Force)
    $script:CurrentVM = $null
    if ($Pool) { return Invoke-VmTestPreparePool -Force:$Force }
    Use-VmTestMutex {
        # Which VM: -VM (one of the pool's), else the one this task holds. A task, whether named
        # with -Repo, -Branch or -Task or worked out from the folder, never sends -Force to another
        # VM: that fallback once remade another session's VM as Clean. Only a first-time 'prepare'
        # (no -Force, so it stops anyway if the VM has a Clean) gets the first VM by default.
        $named = [bool]($Repo -or $Branch -or (Get-TaskName))
        $task = $null
        if ($named) { $task = Resolve-Task -Repo $Repo -Branch $Branch } else { try { $task = Resolve-Task } catch {} }
        if ($VM -and @(Get-PoolNames) -notcontains $VM) {
            throw "'$VM' isn't one of the pool's test VMs ($((Get-PoolNames) -join ', ')), so prepare won't touch it."
        }
        $holds = if ($task) { Find-TaskVM $task }
        if ($VM -and $holds -and $holds -ne $VM) { throw "$(Format-Task $task) holds '$holds', not '$VM'." }
        $name = if ($VM) { $VM } elseif ($holds) { $holds }
        elseif ($task -and $Force) {
            throw "$(Format-Task $task) holds no VM on $(Get-PCLabel), so there's nothing of its to prepare. 'vmtest begin' it first, or name the VM with -VM."
        } elseif ($Force) {
            throw "'prepare -Force' remakes a VM's Clean, so it has to say which: give -VM, or run it for the task that holds the VM."
        } else { Get-PrimaryName }
        $script:CurrentVM = $name
        $vm = Get-TestVM
        if ((Test-Checkpoint $script:CleanCheckpoint) -and -not $Force) {
            throw "'$name' already has a Clean checkpoint. Use -Force to replace it."
        }
        $v = Assert-MayDestroy -VMName $name -Task $task -Force:$Force -Action "'prepare' restarts '$name' and makes its state the new Clean"
        if ($v.Lost -and -not ($task -and $v.Lock.checkpoint -eq $task.Checkpoint)) { Set-TakenNote -Lock $v.Lock -By ([pscustomobject]@{ Repo = 'vmtest prepare'; Branch = '-Force' }) -How 'prepare' }
        Set-TestVMSettings
        if ($vm.State -ne 'Running') { Start-VM -Name $vm.Name }
        Initialize-TestVM
        Save-TestCheckpoint $script:CleanCheckpoint
        Save-VM -Name $vm.Name
        Clear-VmTestLock
        $more = if ($name -eq (Get-PrimaryName) -and @(Get-PoolNames).Count -gt 1) { " To bring the pool's other VMs up to this Clean, run 'vmtest prepare -Pool -Force'." } else { '' }
        "Prepared '$name': it signs in by itself, has the agent installed, and is saved as the '$script:CleanCheckpoint' checkpoint. The VM is free.$more"
    }
}

# Windows' name for a pool VM: letters, digits and hyphens, 15 characters at most.
function ConvertTo-ComputerName([string]$VMName) {
    $n = ($VMName -replace '[^A-Za-z0-9-]', '').Trim('-')
    if ($n.Length -gt 15) { $n = "vmtest-$(Get-ShortHash $VMName)" }
    $n
}

# The copy of Clean an earlier 'prepare -Pool' made from this same checkpoint, if one is complete.
function Find-PoolBase {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$CleanId)
    foreach ($b in @(Get-ChildItem $Root -Directory -Filter 'base-*' -ErrorAction SilentlyContinue)) {
        $idFile = Join-Path $b.FullName 'clean-id.txt'
        if ((Test-Path $idFile) -and (Get-Content $idFile -Raw).Trim() -eq $CleanId -and (Test-Path (Join-Path $b.FullName 'Clean.vhdx'))) {
            return $b.FullName
        }
    }
}

# Turn an export of Clean into a base the pool's VMs are made from. The export is saved with Clean's
# memory, and Hyper-V won't change the disk of a saved VM, even before it's imported. So Clean's disk
# moves aside to be the shared read-only parent, and a differencing disk on it takes its place:
# importing then copies only that small disk. clean-id.txt, written last, marks the base complete.
function New-PoolBase {
    param([Parameter(Mandatory)][string]$Base, [Parameter(Mandatory)][string]$CleanId)
    $vmcx = @(Get-ChildItem $Base -Recurse -Filter *.vmcx)
    $disks = @(Get-ChildItem $Base -Recurse -Include *.vhdx, *.avhdx)
    if ($vmcx.Count -ne 1 -or $disks.Count -ne 1) {
        throw "The copy of Clean in $Base should have one settings file and one disk; it has $($vmcx.Count) and $($disks.Count). vmtest only copies a VM with one disk."
    }
    $exported = $disks[0].FullName
    $parent = Join-Path $Base 'Clean.vhdx'
    Move-Item $exported $parent
    New-VHD -Path $exported -ParentPath $parent -Differencing | Out-Null
    try { Set-ItemProperty $parent -Name IsReadOnly -Value $true } catch { }   # many VMs read it; none may write it
    Set-Content (Join-Path $Base 'clean-id.txt') $CleanId
}

# Make the pool's other VMs from the first VM's Clean checkpoint. They share one read-only copy of
# that disk and each writes only its own changes (a differencing disk), so they cost little space
# and start out identical. -Force remakes the ones no task holds, for after Clean was refreshed.
function Invoke-VmTestPreparePool {
    param([switch]$Force)
    $primary = Get-PrimaryName
    $names = @(Get-PoolNames | Select-Object -Skip 1)
    if (-not $names) {
        return "The pool is just '$primary', so there's nothing to make. Set VMTEST_POOL to a count or a list of names for more."
    }
    Use-VmTestMutex -MutexName 'Local\vmtest-pool' -WaitMinutes 0 -BusyMessage "Another 'vmtest prepare -Pool' is already making VMs." {
        Use-TestVM $primary { Get-TestVM | Out-Null; Assert-CleanCheckpoint }
        $cleanId = "$((Get-VMSnapshot -VMName $primary -Name $script:CleanCheckpoint).Id)"
        $cleanNote = "Clean $cleanId"
        $notes = @()
        $todo = @()
        foreach ($n in $names) {
            $existing = Get-VM -Name $n -ErrorAction SilentlyContinue
            if (-not $existing) { $todo += $n; continue }
            $ours = "$($existing.Notes)".StartsWith($script:CloneNote)
            $checkpoints = @(Use-TestVM $n { Get-CheckpointNames })
            $complete = $checkpoints -contains $script:CleanCheckpoint
            $saved = @($checkpoints | Where-Object { $_ -ne $script:CleanCheckpoint })
            if (-not $ours) {
                $notes += "'$n' already exists and wasn't made by vmtest, so it was left alone."
                if (-not $complete) { $notes += "It has no Clean checkpoint, so it isn't used until 'vmtest prepare -VM $n' gives it one." }
            } elseif ($complete -and "$($existing.Notes)".Contains($cleanNote)) {
                $notes += "'$n' is already made from the current Clean."
            } elseif ($complete -and -not $Force) {
                $notes += "'$n' is made from an older Clean. 'vmtest prepare -Pool -Force' remakes it."
            } elseif (Get-VmTestLock $n) {
                $notes += "'$n' is in use by $(Format-Task (Get-VmTestLock $n)), so it wasn't remade."
            } elseif ($saved) {
                # Remaking it would delete these, and they're often a task's only saved state.
                $notes += ("'$n' has saved state for other tasks ($($saved -join ', ')), so it wasn't remade. " +
                    "Each of those tasks can run 'vmtest end' if its work is merged, or 'vmtest begin' then 'vmtest save' to keep it; then run this again.")
            } else { $todo += $n }
        }
        if (-not $todo) { return $notes }

        $root = Join-Path (Get-VMHost).VirtualHardDiskPath 'vmtest'
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        # Under the main lock: check again that no task took a VM being remade, and delete those
        # VMs, so no 'begin' can hand one out from here on. Then copy Clean out, so no 'begin',
        # 'save' or 'end' changes the first VM's checkpoints under the copy. Commands inside a VM
        # don't wait for any of this.
        $plan = Use-VmTestMutex -WaitMinutes 30 -BusyMessage "'vmtest prepare -Pool' waited 30 minutes for other vmtest commands to finish. Try again later." {
            $go = @()
            $later = @()
            foreach ($n in $todo) {
                $held = Get-VmTestLock $n
                if ($held) { $later += "'$n' was taken by $(Format-Task $held) meanwhile, so it wasn't remade."; continue }
                # Only a deliberate refusal (held, or has saved state) means it changed since the first
                # look; anything else, such as Remove-VM failing, is a real failure and stops the run.
                try { Remove-PoolClone $n }
                catch {
                    if (-not $_.Exception.Data['vmtestKeep']) { throw }
                    $later += "$($_.Exception.Message) It changed after this run first looked, so it wasn't remade."; continue
                }
                $go += $n
            }
            $base = $null
            if ($go) {
                # A copy of this same Clean, from an earlier run, is used again rather than copied twice.
                $base = Find-PoolBase -Root $root -CleanId $cleanId
                if (-not $base) {
                    $base = Join-Path $root "base-$stamp"
                    Export-VMSnapshot -VMName $primary -Name $script:CleanCheckpoint -Path $base
                    New-PoolBase -Base $base -CleanId $cleanId
                }
            }
            @{ Go = $go; Later = $later; Base = $base }
        }
        $notes += $plan.Later
        if (-not $plan.Go) { return $notes }
        $vmcx = Get-ChildItem $plan.Base -Recurse -Filter *.vmcx | Select-Object -First 1

        $made = @()
        foreach ($n in $plan.Go) {
            try {
                New-PoolClone -Name $n -Primary $primary -Vmcx $vmcx.FullName -Dir (Join-Path $root $n) -Notes "$script:CloneNote, made from $primary's $cleanNote on $stamp. 'vmtest prepare -Pool -Force' remakes it."
            } catch {
                # Leave nothing running. The half-made VM has no Clean, so it's never handed out,
                # and the next 'prepare -Pool' remakes it.
                $half = Get-VM -Name $n -ErrorAction SilentlyContinue
                if ($half -and $half.State -ne 'Off') { Stop-VM -VM $half -TurnOff -Force }
                $done = if ($made) { " Made before it: $($made -join ', ')." } else { '' }
                throw "Making '$n' failed: $($_.Exception.Message)$done Run 'vmtest prepare -Pool' again to finish."
            }
            $made += $n
        }
        Remove-UnusedPoolBases $root
        @("Made $($made -join ', ') from $primary's Clean checkpoint. They're free; 'vmtest begin' hands out whichever is free.") + $notes
    }
}

# Import one pool VM from a base, start it, give Windows its own name, and take its Clean.
function New-PoolClone {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Primary, [Parameter(Mandatory)][string]$Vmcx,
        [Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Notes)
    # Named before it's registered, so there's never a second VM with the first one's name.
    $report = Compare-VM -Path $Vmcx -Copy -GenerateNewId -VirtualMachinePath $Dir -SnapshotFilePath $Dir -SmartPagingFilePath $Dir -VhdDestinationPath $Dir
    if ($report.Incompatibilities) {
        throw "Hyper-V can't copy '$Primary' as '$Name': $(($report.Incompatibilities | ForEach-Object { $_.Message }) -join ' ')"
    }
    $report.VM | Rename-VM -NewName $Name
    $report.VM | Set-VM -Notes $Notes
    $vm = Import-VM -CompatibilityReport $report
    # Start Windows fresh from the disk rather than from the first VM's memory, so the copy
    # gets its own network address before it ever runs.
    if ($vm.State -eq 'Saved') { Remove-VMSavedState -VM $vm }
    Set-UniqueMacAddress $vm
    Use-TestVM $Name {
        Set-TestVMSettings
        if (-not (Test-RoomToStart (Get-TestVM))) {
            throw "$(Get-PCLabel) has $(Format-GB (Get-HostFreeMemoryBytes)) of memory free, not enough to start it and keep $((Get-VmTestConfig).ReserveGB) GB for the PC."
        }
        Start-VM -Name $Name
        Initialize-TestVM -ComputerName (ConvertTo-ComputerName $Name)
        # A 'begin' repairs Clean on every pool VM, so the checkpoint is taken under the main lock.
        Use-VmTestMutex { Save-TestCheckpoint $script:CleanCheckpoint; Save-VM -Name $Name }
    }
}

# A copy with the same network address as another VM would fight it for the network.
function Set-UniqueMacAddress {
    param([Parameter(Mandatory)]$VM)
    $others = @(Get-VM | Where-Object { $_.Id -ne $VM.Id } | Get-VMNetworkAdapter | ForEach-Object { $_.MacAddress })
    foreach ($a in @(Get-VMNetworkAdapter -VM $VM)) {
        if ($a.MacAddress -ne '000000000000' -and $others -contains $a.MacAddress) {
            $mac = '00155D' + (-join (1..3 | ForEach-Object { '{0:X2}' -f (Get-Random -Maximum 256) }))
            Set-VMNetworkAdapter -VMNetworkAdapter $a -StaticMacAddress $mac
        }
    }
}

# Delete a VM 'prepare -Pool' made, with its disk and checkpoints. Never one it didn't make.
function Remove-PoolClone {
    param([Parameter(Mandatory)][string]$Name)
    $vm = Get-VM -Name $Name -ErrorAction SilentlyContinue
    $dir = Join-Path (Join-Path (Get-VMHost).VirtualHardDiskPath 'vmtest') $Name
    # No task deletes a pool copy and there's no -Force here, so any task holding it keeps it.
    Assert-MayDestroy -VMName $Name -NoForce -Action "Remaking the pool copy '$Name' deletes it" | Out-Null
    if ($vm) {
        if (-not "$($vm.Notes)".StartsWith($script:CloneNote)) { throw "'$Name' wasn't made by vmtest, so it won't be deleted." }
        # Deleting the VM deletes every checkpoint on it, and a task's checkpoint is often its only
        # saved state. Checked here, where the deleting happens, under the main lock: a task can
        # begin and save on a copy between 'prepare -Pool' planning and doing.
        $saved = @(Use-TestVM $Name { Get-CheckpointNames } | Where-Object { $_ -ne $script:CleanCheckpoint })
        if ($saved) { throw (New-KeepException "'$Name' has saved state ($($saved -join ', ')), so it won't be deleted.") }
        if ($vm.State -ne 'Off') { Stop-VM -VM $vm -TurnOff -Force }
        Remove-VM -VM $vm -Force
    }
    if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
    Clear-VmTestLock $Name
}

# A copy of Clean no VM's disk is made from any more takes up space for nothing. If any disk's
# parents can't be read, nothing is deleted: a VM whose parent disk is gone can't start.
function Remove-UnusedPoolBases {
    param([Parameter(Mandatory)][string]$Root)
    $inUse = @()
    foreach ($drive in @(Get-VM | Get-VMHardDiskDrive)) {
        $p = $drive.Path
        while ($p) {
            $inUse += $p
            try { $p = (Get-VHD -Path $p).ParentPath } catch { return }
        }
    }
    foreach ($b in @(Get-ChildItem $Root -Directory -Filter 'base-*' -ErrorAction SilentlyContinue)) {
        $used = $inUse | Where-Object { $_ -like "$($b.FullName)\*" }
        if (-not $used) {
            Get-ChildItem $b.FullName -Recurse -File | ForEach-Object { $_.IsReadOnly = $false }
            Remove-Item $b.FullName -Recurse -Force
        }
    }
}

# Which VM 'begin' gives a task that doesn't hold one, in order of preference.
function Select-VMForTask {
    param([Parameter(Mandatory)]$Task, [Parameter(Mandatory)][object[]]$Candidates, [Parameter(Mandatory)][object[]]$Pool,
        [Parameter(Mandatory)][hashtable]$Locks, [switch]$Force, [switch]$FreeOnly)
    # Which VMs have this task's checkpoint, across the whole pool, so -VM still notices one elsewhere.
    $hasMine = @{}
    foreach ($v in $Pool) { $hasMine[$v.Name] = [bool](Use-TestVM $v.Name { Test-Checkpoint $Task.Checkpoint }) }
    $free = @($Candidates | Where-Object { -not $Locks[$_.Name] })
    $held = @($Candidates | Where-Object { $Locks[$_.Name] } | Sort-Object { Get-LastActivity $Locks[$_.Name] })
    $stale = @($held | Where-Object { Test-LockStale $Locks[$_.Name] })
    $roomy = @($free | Where-Object { Test-RoomToStart $_ })

    # 1. A free VM with this task's checkpoint. 2. The idle-held VM with it. 3. Any free VM, from
    # Clean. 4. The VM that has been idle longest. 5. With -Force, the longest-idle VM even so.
    $pick = @($roomy | Where-Object { $hasMine[$_.Name] })[0]
    if ($pick) { return @{ VM = $pick } }
    # -FreeOnly (from a 'begin' across several PCs) takes a free VM, or the idle one with this task's
    # checkpoint, which has its state: a free VM on another PC comes before saving and taking any
    # other idle VM here, or taking one with -Force.
    $pick = @($stale | Where-Object { $hasMine[$_.Name] })[0]
    if ($pick) { return @{ VM = $pick; Stale = $Locks[$pick.Name] } }
    $pick = $roomy[0]
    if ($pick) {
        $elsewhere = @($Pool | Where-Object { $hasMine[$_.Name] })[0]
        return @{ VM = $pick; Elsewhere = $elsewhere }
    }
    if ($stale -and -not $FreeOnly) { return @{ VM = $stale[0]; Stale = $Locks[$stale[0].Name] } }
    # -Force restores over another task's VM, losing its unsaved state: only where the one rule
    # allows that (Get-DestroyVerdict), which is never from a session that may still be open.
    if ($Force -and -not $FreeOnly) {
        $pick = @($held | Where-Object { (Get-DestroyVerdict -VMName $_.Name -Task $Task -Force).Allowed })[0]
        if ($pick) { return @{ VM = $pick; Forced = $Locks[$pick.Name] } }
    }

    # Nothing to give: say why, and when that changes.
    $lines = @()
    if ($free) {
        $lines += ("$(($free | ForEach-Object { "'$($_.Name)'" }) -join ' and ') $(if ($free.Count -eq 1) { 'is' } else { 'are' }) free, " +
            "but $(Get-PCLabel) has $(Format-GB (Get-HostFreeMemoryBytes)) of memory free and starting one needs " +
            "$(Format-GB ($free[0].MemoryStartup + (Get-VmTestConfig).ReserveGB * 1GB)), its own memory and the PC's reserve.")
    }
    foreach ($v in $held) {
        $l = $Locks[$v.Name]
        $lines += "'$($v.Name)' is in use by $(Format-Task $l) since $(Format-Since $l.since), last used $(Format-Duration ((Get-Date) - (Get-LastActivity $l))) ago."
    }
    # The VM that becomes idle enough to take soonest, if any ever does (see Get-StaleTime).
    $first = @($held | ForEach-Object { [pscustomobject]@{ Name = $_.Name; At = Get-StaleTime $Locks[$_.Name] } } |
            Where-Object { $_.At } | Sort-Object At)[0]
    if ($first) {
        $lines += "If '$($first.Name)' is still idle at $(Format-Since $first.At.ToString('s')), the next 'vmtest begin' saves it for its task and takes it."
    }
    if ($Force -and $held) { $lines += "-Force only takes a VM from a session that has closed, and each of these may still be in use." }
    $lines += "Wait with 'vmtest begin -Wait', or ask the user."
    throw (New-BusyError ($lines -join ' '))
}

function Invoke-VmTestBegin {
    # -VM asks for one VM in particular. -WaitSeconds keeps trying while every VM is busy.
    param([string]$Repo, [string]$Branch, [string]$VM, [switch]$Force, [int]$WaitSeconds = 0, [switch]$FreeOnly)
    $task = Resolve-Task -Repo $Repo -Branch $Branch
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    $said = $false
    while ($true) {
        try { return Add-LowDiskNote { Start-TaskOnVM -Task $task -VM $VM -Force:$Force -FreeOnly:$FreeOnly } }
        catch {
            if (-not $_.Exception.Data['vmtestBusy'] -or (Get-Date) -ge $deadline) { throw }
            if (-not $said) { Write-Host "Waiting: $($_.Exception.Message)"; $said = $true }
            Write-Host "Still waiting; trying again in 30 seconds."
            Start-Sleep -Seconds 30
        }
    }
}

function Start-TaskOnVM {
    param([Parameter(Mandatory)]$Task, [string]$VM, [switch]$Force, [switch]$FreeOnly)
    $script:CurrentVM = $null
    Use-VmTestMutex {
        $pool = @(Get-PoolVMs)
        if (-not $pool) {
            Use-TestVM (Get-PrimaryName) { Get-TestVM | Out-Null; Assert-CleanCheckpoint }
        }
        if ($VM -and @($pool | ForEach-Object Name) -notcontains $VM) {
            throw "'$VM' isn't one of the test VMs ready to use: $(($pool | ForEach-Object { "'$($_.Name)'" }) -join ', ')."
        }
        # Every VM in the pool, not just the one handed out: a free VM nobody takes would otherwise
        # keep waking whenever the PC restarts.
        foreach ($v in $pool) { Disable-AutoStart $v }
        $locks = @{}
        foreach ($v in $pool) { $locks[$v.Name] = Get-VmTestLock $v.Name }
        foreach ($v in $pool) { Use-TestVM $v.Name { Repair-TaskCheckpoint $Task.Checkpoint $Task.Legacy } }
        $mine = @($pool | Where-Object { $locks[$_.Name] -and $locks[$_.Name].checkpoint -eq $Task.Checkpoint })[0]
        # A session holding a VM for another task has most likely run this from the wrong folder,
        # unless this task has a name: a session running jobs side by side (subagents, say) names
        # each one with -Task, and each gets its own VM.
        # Only an unnamed lock counts: VMs the session holds for named jobs (its subagents') are
        # meant to run alongside, so the session's own unnamed task may still take one.
        $other = @(Get-SessionLocks | Where-Object { $_.checkpoint -ne $Task.Checkpoint -and -not $_.task })[0]
        # -Force doesn't change this: it only ever means "a closed session's VM may be lost".
        if (-not $mine -and $other -and -not $Task.Name) {
            throw (Get-SecondVMMessage -Other $other -Task $Task)
        }
        if ($mine -and $VM -and $mine.Name -ne $VM) {
            throw "$(Format-Task $Task) already has '$($mine.Name)'. Run 'vmtest save' first, then 'vmtest begin -VM $VM'."
        }

        $note = ''
        if ($mine) {
            # This task already has the VM: carry on from wherever it is, never restore over it.
            # Another open session on the same task keeps it unless it has left it idle (nothing is
            # lost: this carries on from where it is). -Force doesn't take it from an open session.
            $held = $locks[$mine.Name]
            $takeOver = -not (Test-SameHolder $held)
            $stale = Test-LockStale $held
            if ($takeOver -and -not $stale) { Assert-NotOtherSession $held $Task }
            $script:CurrentVM = $mine.Name
            if (-not (Test-RoomToStart $mine)) {
                throw (New-BusyError "This task has '$($mine.Name)', but $(Get-PCLabel) has $(Format-GB (Get-HostFreeMemoryBytes)) of memory free, not enough to start it.")
            }
            if ($takeOver) {
                $why = if (-not (Test-HolderOpen $held)) { 'a session that has closed' }
                else { "an open session that left it unused for $(Format-Duration ((Get-Date) - (Get-LastActivity $held)))" }
                $note = " This session took it over from $why."
                Set-VmTestLock -Task $Task
            } elseif (-not $held.pid -and (Get-CurrentHolder)) {
                # A lock from before vmtest knew sessions: this session claims it, so it's kept safe from here on.
                Set-VmTestLock -Task $Task
            }
            Clear-TakenNote $Task
            Set-TestVMSettings
            switch ($mine.State) {
                'Running' { $from = 'the running VM (this task already had it)' }
                # PausedCritical: Hyper-V paused it when the drive filled up. Its programs are still open.
                { "$_" -in 'Paused', 'PausedCritical' } { Resume-VM -Name $mine.Name; $from = 'the paused VM (this task already had it)' }
                'Saved' { Start-VM -Name $mine.Name; $from = 'where this task left it (the VM had been saved)' }
                default { Start-VM -Name $mine.Name; $from = "a fresh start: the VM was $($mine.State), so its disk is as this task left it but open programs are gone" }
            }
        } else {
            $candidates = if ($VM) { @($pool | Where-Object Name -eq $VM) } else { $pool }
            $choice = Select-VMForTask -Task $Task -Candidates $candidates -Pool $pool -Locks $locks -Force:$Force -FreeOnly:$FreeOnly
            $target = $choice.VM
            if ($choice.Stale) {
                $s = $choice.Stale
                $note = " $(Format-Task $s) had held it unused for $(Format-Duration ((Get-Date) - (Get-LastActivity $s))), so its state was saved first; 'vmtest begin$(if ($s.task) { " -Task $($s.task)" })' there carries on from it."
                Save-TaskState -Checkpoint $s.checkpoint -VMName $target.Name
                Set-TakenNote -Lock $s -By $Task -How 'idle'
            } elseif ($choice.Forced) {
                Set-TakenNote -Lock $choice.Forced -By $Task -How 'force'
                $note = " It was taken from $(Format-Task $choice.Forced) with -Force; that task's unsaved state is lost."
            } elseif ($choice.Elsewhere) {
                $note = " This task's checkpoint is on '$($choice.Elsewhere.Name)', which is busy, so this started from Clean. Saving here replaces that checkpoint."
            }
            $script:CurrentVM = $target.Name
            Set-VmTestLock -Task $Task -Force
            Clear-TakenNote $Task
            $own = Test-Checkpoint $Task.Checkpoint
            $from = if ($own) { "this task's checkpoint '$($Task.Checkpoint)'" } else { $script:CleanCheckpoint }
            Restore-TestCheckpoint $(if ($own) { $Task.Checkpoint } else { $script:CleanCheckpoint })
            Start-VM -Name $target.Name
        }
        Wait-GuestSignedIn
        $session = New-GuestSession
        try { Install-GuestAgent -Session $session } finally { Remove-PSSession $session }
        Set-TaskActivity $Task
        "The test VM '$(Get-VMName)' is ready for $(Format-Task $Task), started from $from.$note"
    }
}

function Invoke-VmTestDeploy {
    # Copy a build folder (or one file) into the VM, replacing what an earlier deploy put there.
    param([Parameter(Mandatory)][string]$Path, [string]$Name)
    $source = (Resolve-Path $Path).Path
    if (-not $Name) { $Name = Split-Path $source -Leaf }
    if ($Name -notmatch '^[A-Za-z0-9._-]+$') { throw "Use a simple folder name for -Name (letters, digits, . _ -), not '$Name'." }
    $target = "$script:GuestRoot\apps\$Name"
    $session = New-GuestSession
    try {
        Invoke-Command -Session $session -ArgumentList $target -ScriptBlock {
            param($target)
            if (Test-Path $target) { Remove-Item $target -Recurse -Force }
            New-Item $target -ItemType Directory -Force | Out-Null
        }
        if (Test-Path $source -PathType Container) {
            # Each item, hidden ones included ('*' alone skips hidden files).
            Get-ChildItem $source -Force | ForEach-Object { Copy-Item $_.FullName -Destination $target -ToSession $session -Recurse -Force }
        } else {
            Copy-Item $source -Destination $target -ToSession $session -Force
        }
        $count = Invoke-Command -Session $session -ArgumentList $target -ScriptBlock { param($t) @(Get-ChildItem $t -Recurse -File -Force).Count }
    } finally { Remove-PSSession $session }
    "Copied $count file(s) to $target in the test VM."
}

function Invoke-VmTestPush {
    # Copy one file from this PC into the VM. -Destination is a folder in the VM (default C:\vmtest\files).
    param([Parameter(Mandatory)][string]$Path, [string]$Destination = "$script:GuestRoot\files")
    $source = (Resolve-Path $Path).Path
    if (-not (Test-Path $source -PathType Leaf)) { throw "'$Path' isn't a file. Use 'vmtest deploy' for a folder." }
    $session = New-GuestSession
    try {
        Invoke-Command -Session $session -ArgumentList $Destination -ScriptBlock { param($d) New-Item $d -ItemType Directory -Force | Out-Null }
        Copy-Item $source -Destination $Destination -ToSession $session -Force
    } finally { Remove-PSSession $session }
    "Copied $(Split-Path $source -Leaf) to $Destination\$(Split-Path $source -Leaf) in the test VM."
}

function Invoke-VmTestRun {
    # Run a command line, or a .cmd/.bat/.ps1 file from this PC, inside the VM as the signed-in user.
    # The command goes into a script file in the VM rather than onto a command line, so its quotes
    # don't matter. It still follows batch-file rules: % has to be written %%.
    param([string]$Command, [string]$ScriptFile, [int]$Timeout = 600, [switch]$Elevated)
    if ($Command -and $ScriptFile) { throw "Give a command line or -ScriptFile, not both." }
    if (-not $Command -and -not $ScriptFile) { throw "'vmtest run' needs a command line or -ScriptFile." }
    if ($Timeout -lt 1 -or $Timeout -gt $script:MaxRunSeconds) { throw "-Timeout has to be between 1 and $script:MaxRunSeconds seconds." }
    $source = $null
    if ($ScriptFile) {
        $source = (Resolve-Path $ScriptFile).Path
        $ext = [System.IO.Path]::GetExtension($source).ToLower()
        if ($ext -notin '.cmd', '.bat', '.ps1') { throw "-ScriptFile has to be a .cmd, .bat or .ps1 file." }
    }
    $session = New-GuestSession
    try {
        $dir = "$script:GuestRoot\scripts"
        Invoke-Command -Session $session -ArgumentList $dir -ScriptBlock { param($d) New-Item $d -ItemType Directory -Force | Out-Null }
        if ($source) {
            $target = "$dir\script$ext"
            Copy-Item $source -Destination $target -ToSession $session -Force
        } else {
            $target = "$dir\command.cmd"
            Invoke-Command -Session $session -ArgumentList $target, $Command -ScriptBlock {
                param($t, $c)
                [System.IO.File]::WriteAllText($t, "@echo off`r`n$c`r`n", (New-Object System.Text.UTF8Encoding($false)))
            }
        }
    } finally { Remove-PSSession $session }
    Invoke-GuestAgent @{ op = 'run'; script = $target; timeout = $Timeout } -TimeoutSec ($Timeout + 30) -Elevated:$Elevated
}

function Invoke-VmTestShot {
    # A picture of the VM's screen. By default the agent takes it inside the VM at full size; -FromHost
    # asks Hyper-V instead, which works even when nobody is signed in, up to 1024x768.
    param([Parameter(Mandatory)][string]$Out, [switch]$FromHost)
    # Relative to PowerShell's current folder, not .NET's.
    $Out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out)
    if ($FromHost) {
        Save-HostScreenshot -Out $Out
        return "Saved the screen of '$(Get-VMName)', from Hyper-V, to $Out"
    }
    $r = Invoke-GuestAgent @{ op = 'shot' }
    $session = New-GuestSession
    try { Copy-Item "$script:GuestRoot\shot.png" -Destination $Out -FromSession $session -Force } finally { Remove-PSSession $session }
    "Saved the VM's screen ($($r.result)) to $Out"
}

# Which VM 'shot -FromHost' looks at: -VM, the one this task holds, or the first VM. Looking needs no lock.
function Select-VMToLookAt {
    param([string]$Repo, [string]$Branch, [string]$VM)
    $script:CurrentVM = if ($VM) { $VM } else {
        $task = $null
        try { $task = Resolve-Task -Repo $Repo -Branch $Branch } catch {}
        if ($task) { Find-TaskVM $task }
    }
}

function Save-HostScreenshot {
    param([Parameter(Mandatory)][string]$Out, [int]$Width = 1024, [int]$Height = 768)
    Add-Type -AssemblyName System.Drawing
    $ns = 'root\virtualization\v2'
    $name = Get-VMName
    $system = Get-CimInstance -Namespace $ns -ClassName Msvm_ComputerSystem -Filter "ElementName='$($name -replace "'", "''")'"
    if (-not $system) { throw "Hyper-V doesn't know a VM named '$name'." }
    $settings = Get-CimAssociatedInstance -InputObject $system -ResultClassName Msvm_VirtualSystemSettingData |
        Where-Object VirtualSystemType -eq 'Microsoft:Hyper-V:System:Realized'
    $service = Get-CimInstance -Namespace $ns -ClassName Msvm_VirtualSystemManagementService
    $r = Invoke-CimMethod -InputObject $service -MethodName GetVirtualSystemThumbnailImage -Arguments @{
        TargetSystem = $settings; WidthPixels = [uint16]$Width; HeightPixels = [uint16]$Height }
    if ($r.ReturnValue -ne 0) { throw "Hyper-V couldn't take a picture of the screen of '$name' (code $($r.ReturnValue)). Is it running?" }
    # Hyper-V returns raw 16-bit RGB565 pixels.
    $bmp = New-Object System.Drawing.Bitmap($Width, $Height, [System.Drawing.Imaging.PixelFormat]::Format16bppRgb565)
    try {
        $data = $bmp.LockBits((New-Object System.Drawing.Rectangle(0, 0, $Width, $Height)), 'WriteOnly', $bmp.PixelFormat)
        $bytes = [byte[]]$r.ImageData
        [System.Runtime.InteropServices.Marshal]::Copy($bytes, 0, $data.Scan0, [Math]::Min($bytes.Length, $data.Stride * $Height))
        $bmp.UnlockBits($data)
        $bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
    } finally { $bmp.Dispose() }
}

function Invoke-VmTestSave {
    # Keep this task's VM state (open apps and all) as its checkpoint, park the VM, and free it for other tasks.
    param([string]$Repo, [string]$Branch)
    $script:CurrentVM = $null
    $task = Resolve-Task -Repo $Repo -Branch $Branch
    Add-LowDiskNote {
        Use-VmTestMutex {
            $name = Assert-LockedBy $task
            Save-TaskState -Checkpoint $task.Checkpoint -VMName $name
            "Saved the test VM '$name' as '$($task.Checkpoint)' and released it. 'vmtest begin$(if ($task.Name) { " -Task $($task.Name)" })' on this branch picks up from here."
        }
    }
}

function Invoke-VmTestEnd {
    # The task is merged: drop its checkpoints, and put the VM it holds back to Clean. -Force with
    # -VM resets that VM when another task holds it, but only one whose session has closed.
    param([string]$Repo, [string]$Branch, [string]$VM, [switch]$Force)
    $script:CurrentVM = $null
    $task = Resolve-Task -Repo $Repo -Branch $Branch
    Use-VmTestMutex {
        $had = @(Get-PoolNames | Where-Object { Get-VM -Name $_ -ErrorAction SilentlyContinue } | Where-Object {
                Use-TestVM $_ { Repair-TaskCheckpoint $task.Checkpoint $task.Legacy; Test-Checkpoint $task.Checkpoint } })
        $mine = Find-TaskVM $task
        if ($VM -and @(Get-PoolNames) -notcontains $VM) { throw "'$VM' isn't one of the pool's test VMs: $((Get-PoolNames) -join ', ')." }
        if ($VM -and $mine -and $VM -ne $mine) { throw "This task holds '$mine', not '$VM'. Run 'vmtest end' without -VM." }
        # The VM to put back: the one this task holds, or with -Force the one -VM names. Never a
        # VM by default: -Force alone once meant the first VM, whoever had it.
        $reset = if ($mine) { $mine } elseif ($Force -and $VM) { $VM }
        elseif ($Force) { throw "This task holds no VM here, so -Force has nothing of its own to reset. Name the VM to reset with -VM." }
        # Asked before anything is deleted; the one rule decides whose VM this may reset.
        $verdict = if ($reset) { Assert-MayDestroy -VMName $reset -Task $task -Force:$Force -Action "'end' puts '$reset' back to Clean" }
        foreach ($name in $had) { if ($name -ne $reset) { Use-TestVM $name { Remove-TestCheckpoint $task.Checkpoint } } }
        $what = if ($had) { "Removed '$($task.Checkpoint)' from $(($had | ForEach-Object { "'$_'" }) -join ' and ')." } else { 'There was no checkpoint for this task.' }
        if (-not $reset) { Clear-TakenNote $task; Clear-TaskRecord $task.Checkpoint; return "$what This task held no test VM, so none was reset." }
        $script:CurrentVM = $reset
        Assert-CleanCheckpoint
        Remove-TestCheckpoint $task.Checkpoint
        Restore-TestCheckpoint $script:CleanCheckpoint
        Clear-VmTestLock
        Clear-TakenNote $task
        # Its checkpoints here are gone, so the record of whose they were goes too.
        Clear-TaskRecord $task.Checkpoint
        # Another task's state lost gets a note for that task. This task's own VM, from a session
        # that closed, needs none: this task is the one ending.
        $lost = ''
        if ($verdict.Lost -and $verdict.Lock.checkpoint -ne $task.Checkpoint) {
            Set-TakenNote -Lock $verdict.Lock -By $task -How 'force'
            $lost = " It was in use by $(Format-Task $verdict.Lock), whose unsaved state is lost."
        }
        "$what Put '$reset' back to '$script:CleanCheckpoint' and freed it.$lost"
    }
}

function Get-VmTestStatus {
    $script:CurrentVM = $null
    $names = @(Get-PoolNames)
    $lines = @(if ($env:VMTEST_ROUTED -and -not $env:VMTEST_ON_HOST) { "Test VMs on this PC ($env:COMPUTERNAME): $($names.Count) in the pool. It has $(Format-GB (Get-HostFreeMemoryBytes)) of memory free." }
        elseif ($env:VMTEST_ON_HOST) { "Test VMs on ${env:COMPUTERNAME}: $($names.Count) in the pool. $env:COMPUTERNAME has $(Format-GB (Get-HostFreeMemoryBytes)) of memory free." }
        else { "Test VMs: $($names.Count) in the pool. This PC has $(Format-GB (Get-HostFreeMemoryBytes)) of memory free." })
    $any = $false
    foreach ($name in $names) {
        $vm = Get-VM -Name $name -ErrorAction SilentlyContinue
        if (-not $vm) {
            $lines += if ($name -eq (Get-PrimaryName)) { "'$name': doesn't exist. Build it with Hyper-V Manage, then run 'vmtest prepare'." }
            else { "'$name': not made yet. 'vmtest prepare -Pool' makes it from $(Get-PrimaryName)'s Clean." }
            continue
        }
        $any = $true
        $held = Get-VmTestLock $name
        $who = if ($held) {
            $idle = (Get-Date) - (Get-LastActivity $held)
            $open = Test-HolderOpen $held
            $place = Get-HolderPlace $held
            $session = if ($place -like '*counts as open') { ", by a Claude session$place" }
            elseif ($open) { ", by a Claude session$place that is open" } elseif ($open -eq $false) { ", by a Claude session$place that has closed" } else { '' }
            "in use by $(Format-Task $held) since $(Format-Since $held.since), last used $(Format-Duration $idle) ago$session" +
                $(if (Test-LockStale $held) { '; idle long enough that the next begin with no free VM saves it and takes it' } else { '' })
        } else { 'free' }
        $checkpoints = Use-TestVM $name { Get-CheckpointNames }
        if ($checkpoints -notcontains $script:CleanCheckpoint) { $who += "; no Clean checkpoint yet, so it isn't handed out" }
        $lines += "'$name': $($vm.State), $who."
        if ("$($vm.State)" -eq 'PausedCritical') {
            $free = Get-VmDiskFreeBytes
            $lines += "  Hyper-V paused this VM because it couldn't use its disk, most often because the drive is full" +
                "$(if ($free -ge 0) { " ($(Format-GB $free) free there now)" }). Free up space there: 'vmtest cleanup' lists the checkpoints of finished tasks. " +
                $(if ($held) { "Its programs are still open, so don't turn it off; then 'vmtest begin' from $(Format-Task $held) resumes it." }
                else { "No task holds it, so the next 'vmtest begin' to take it puts it back to a checkpoint." })
        }
        $lines += "  Checkpoints: " + $(if ($checkpoints) { $checkpoints -join ', ' } else { 'none' })
    }
    if (-not $any) { Get-TestVM -Name (Get-PrimaryName) | Out-Null }
    $lines
}

# ---- test VMs on another PC (VMTEST_HOST) ------------------------------------------------------
#
# A PC without Hyper-V (an Arm laptop, say) can use the test VMs of another PC on the network. With
# VMTEST_HOST set, each command goes to that PC over PowerShell remoting and runs the copy of vmtest
# kept there, which drives its VMs over PowerShell Direct as usual. The locks, checkpoints and pool
# are that PC's own, so several PCs share one host safely. VMTEST_ON_HOST marks the copy running
# there, so it never forwards again.

# Whether this command goes to another PC. Unset, everything runs here exactly as before.
# VMTEST_HOSTS, when it's set too, decides instead (see Get-VmTestHosts).
function Test-ForwardToHost { [bool]($env:VMTEST_HOST -and -not $env:VMTEST_HOSTS -and -not $env:VMTEST_ON_HOST -and -not $env:VMTEST_ROUTED) }

# The host's name, kept plain because it becomes a file name.
# -HostName on a command that isn't spread across PCs: it must mean the PC the command runs on,
# never be dropped, or the command would act on another PC's VMs than the one named.
function Assert-HostNameHere([string]$HostName) {
    if (-not $HostName) { return }
    if ((Test-LocalName $HostName) -and -not (Test-ForwardToHost)) { return }
    if ((Test-ForwardToHost) -and $HostName -eq $env:VMTEST_HOST) { return }
    $using = if (Test-ForwardToHost) { $env:VMTEST_HOST } else { "this PC ($env:COMPUTERNAME)" }
    throw ("vmtest is only using $using's test VMs right now, so it won't run this on '$HostName'. To add a PC set up with 'vmtest host', " +
        "run 'vmtest host $HostName -AddNetwork' on its network, or list the PCs in VMTEST_HOSTS.")
}

function Assert-HostName([string]$ComputerName) {
    if ($ComputerName -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$') {
        throw "'$ComputerName' isn't a usable computer name. Use the host's name, such as HOSTNAME, with letters, digits, . and - only."
    }
    $ComputerName
}

# Where vmtest is kept on the host. It's vmtest's own copy: it's replaced whenever this PC's differs.
function Get-HostToolPath { if ($env:VMTEST_HOST_PATH) { $env:VMTEST_HOST_PATH } else { 'C:\vmtest-tool' } }

# The saved sign-in for a host. Export-Clixml protects the password with DPAPI, so only this
# Windows account on this PC can read it.
function Get-HostCredentialPath([string]$ComputerName) {
    Join-Path (Join-Path $env:LOCALAPPDATA 'vmtest\hosts') "$(Assert-HostName $ComputerName).xml"
}

# The whole command line for 'vmtest host', to type into a PowerShell window.
function Get-HostSetupCommand([string]$ComputerName) {
    "powershell -NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $PSScriptRoot 'vmtest.ps1')`" host $ComputerName"
}

function Get-HostCredential([string]$ComputerName) {
    $path = Get-HostCredentialPath $ComputerName
    if (-not (Test-Path $path)) {
        throw ("There's no saved sign-in for $ComputerName. If VMTEST_HOST or VMTEST_HOSTS names it, clear that or take it out to use other PCs' test VMs instead. " +
            "To save a sign-in, run this once in your own PowerShell window: $(Get-HostSetupCommand $ComputerName)")
    }
    try { Import-Clixml $path }
    catch {
        throw ("The saved sign-in for $ComputerName in $path can't be read; it only works for the Windows account that saved it. " +
            "To save it again, run this in your own PowerShell window: $(Get-HostSetupCommand $ComputerName)")
    }
}

# Every step that reaches the host goes through these, so the tests can stand in for the host.
function Invoke-OnHost {
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
    Invoke-Command -Session $Session -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList
}
function Copy-ToHost {
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Destination, [switch]$Recurse)
    Copy-Item $Path -Destination $Destination -ToSession $Session -Recurse:$Recurse -Force
}
# A new staging folder's path on the host, in that account's temp folder. Its parent holds every
# staging folder, so leftovers can be found there.
function Get-HostStagePath {
    param([Parameter(Mandatory)]$Session)
    Invoke-OnHost -Session $Session -ScriptBlock { Join-Path $env:TEMP "vmtest-stage\$([guid]::NewGuid())" }
}
function Copy-FromHost {
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Destination)
    Copy-Item $Path -Destination $Destination -FromSession $Session -Force
}

function Test-HostResolves([string]$ComputerName) {
    try { [bool]@([System.Net.Dns]::GetHostAddresses($ComputerName)).Count } catch { $false }
}

function New-HostSession {
    param([Parameter(Mandatory)][string]$ComputerName, $Credential, [switch]$Patient)
    if (-not $Credential) { $Credential = Get-HostCredential $ComputerName }
    # A host that's off or away shouldn't hold up a command that could use another PC's VMs.
    $option = New-PSSessionOption -OpenTimeout 15000
    # A host found by multicast name (HOSTNAME.local) sometimes isn't found on the first try, so
    # finding its address gets three tries, about 4 seconds, before connecting. That's for a
    # command asking which PCs answer (status, begin, where, end across the pool), where a PC
    # that's switched off would otherwise hold up every one. A command sent to the one PC it has
    # to use (-Patient: VMTEST_HOST) gets five tries over about 12 seconds: with three, a UI probe
    # making dozens of runs against a host that was there all along failed on one of them nearly
    # every time (AIChat #706).
    $tries, $wait = if ($Patient) { 5, 3 } else { 3, 2 }
    for ($try = 1; -not (Test-HostResolves $ComputerName); $try++) {
        if ($try -ge $tries) { throw "Couldn't find $ComputerName on the network: its name doesn't resolve to an address. Is it on, and on this network?" }
        Start-Sleep -Seconds $wait
    }
    try { $session = New-PSSession -ComputerName $ComputerName -Credential $Credential -SessionOption $option -ErrorAction Stop }
    catch { throw "Couldn't connect to $ComputerName over PowerShell remoting: $($_.Exception.Message) 'Using VMs on another PC' in vmtest's README says what it needs." }
    # vmtest's scripts aren't signed, and a copied file may be marked as from another computer.
    Invoke-OnHost -Session $session -ScriptBlock { try { Set-ExecutionPolicy -Scope Process Bypass -Force } catch { } }
    $session
}

# A fingerprint of the files that make vmtest run: vmtest.ps1, VmTest.psm1 and the guest folder.
# The same function runs on the host to fingerprint its copy, so it uses nothing else from here.
function Get-VmTestToolHash {
    param([Parameter(Mandatory)][string]$Root)
    if (-not (Test-Path (Join-Path $Root 'vmtest.ps1'))) { return '' }
    $Root = (Resolve-Path $Root).Path.TrimEnd('\')
    $files = @(@('vmtest.ps1', 'VmTest.psm1') | ForEach-Object { Join-Path $Root $_ } | Where-Object { Test-Path $_ })
    if (Test-Path (Join-Path $Root 'guest')) { $files += @(Get-ChildItem (Join-Path $Root 'guest') -Recurse -File -Force | ForEach-Object { $_.FullName }) }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $parts = foreach ($f in $files) {
            $f.Substring($Root.Length).ToLowerInvariant() + ' ' + [BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($f)))
        }
        [BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes((@($parts | Sort-Object) -join "`n"))))
    } finally { $sha.Dispose() }
}

# Make the host's copy of vmtest the same as this one, so both ends always agree on the lock format
# and the agent. Returns whether anything was copied.
function Sync-HostTool {
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$Path)
    $mine = Get-VmTestToolHash $PSScriptRoot
    $theirs = Invoke-OnHost -Session $Session -ScriptBlock ${function:Get-VmTestToolHash} -ArgumentList $Path
    if ($mine -eq $theirs) { return $false }
    Invoke-OnHost -Session $Session -ArgumentList $Path -ScriptBlock {
        param($p)
        New-Item $p -ItemType Directory -Force | Out-Null
        # A file the agent no longer has shouldn't linger there.
        $g = Join-Path $p 'guest'
        if (Test-Path $g) { Remove-Item $g -Recurse -Force }
    }
    foreach ($f in @('vmtest.ps1', 'VmTest.psm1')) { Copy-ToHost $Session (Join-Path $PSScriptRoot $f) $Path }
    Copy-ToHost $Session (Join-Path $PSScriptRoot 'guest') $Path -Recurse
    Invoke-OnHost -Session $Session -ArgumentList $Path -ScriptBlock { param($p) Get-ChildItem $p -Recurse -File | Unblock-File }
    $true
}

# How a command's parameters change on the way to the host. Files named on this PC (deploy's
# folder or file, push's file, run's -ScriptFile) are copied to a staging folder there first, and
# the command gets the copy; shot's picture is saved there, then copied back. Switches go as plain
# true or false, which survive the trip.
function Get-ForwardPlan {
    param([Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][hashtable]$Parameters, [Parameter(Mandatory)][string]$Stage)
    $p = @{}
    foreach ($k in $Parameters.Keys) {
        $v = $Parameters[$k]
        $p[$k] = if ($v -is [System.Management.Automation.SwitchParameter]) { $v.IsPresent } else { $v }
    }
    $p.Command = $Command
    $uploads = @()
    $download = $null
    $local = { param($path) $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path) }
    $stageFor = { param($path) "$Stage\$(Split-Path $path -Leaf)" }
    switch ($Command) {
        'deploy' {
            if ($p.Target) {
                $source = (Resolve-Path $p.Target).Path
                $uploads += [pscustomobject]@{ Local = $source; Remote = (& $stageFor $source); Folder = (Test-Path $source -PathType Container) }
                $p.Target = & $stageFor $source
            }
        }
        'push' {
            if ($p.Target) {
                $source = (Resolve-Path $p.Target).Path
                if (-not (Test-Path $source -PathType Leaf)) { throw "'$($p.Target)' isn't a file. Use 'vmtest deploy' for a folder." }
                $uploads += [pscustomobject]@{ Local = $source; Remote = (& $stageFor $source); Folder = $false }
                $p.Target = & $stageFor $source
            }
        }
        'run' {
            if ($p.ScriptFile) {
                $source = (Resolve-Path $p.ScriptFile).Path
                $uploads += [pscustomobject]@{ Local = $source; Remote = (& $stageFor $source); Folder = $false }
                $p.ScriptFile = & $stageFor $source
            }
        }
        'shot' {
            if ($p.Target) {
                $out = & $local $p.Target
                $download = [pscustomobject]@{ Remote = (& $stageFor $out); Local = $out }
                $p.Target = & $stageFor $out
            }
        }
    }
    [pscustomobject]@{ Parameters = $p; Uploads = $uploads; Download = $download }
}

# Every process open on this PC, so the host can tell which of this PC's sessions holding its VMs
# are still open, by process id and start time as on one PC. A Claude session's process can have
# any name, so none are left out. Kept compact ('<id>@<start>', '?' for a start time this account
# can't read) to fit in an environment variable; in the rare case it doesn't fit, nothing is sent,
# and this PC's sessions count as open.
function Get-LiveSessions {
    $pids = @(Get-Process | ForEach-Object { "$($_.Id)@$(try { $_.StartTime.ToString('s') } catch { '?' })" }) -join ' '
    $json = [pscustomobject]@{ computer = $env:COMPUTERNAME; pids = $pids } | ConvertTo-Json -Compress
    if ($json.Length -le 30000) { $json }
}

# What the host's vmtest needs to know about this end: that it's on the host, who is asking, which
# of this PC's sessions are open, the folder the command was run from (for messages), and the idle
# limits set here. Those say whether this command may take another task's idle VM, so they belong to
# the one asking: left out, a 'begin' with VMTEST_STALE_MINUTES=0 took idle VMs on the host by the
# host's own limits. Settings about the host itself (its pool, the memory it keeps) stay its own.
function Get-ForwardEnvironment {
    param([string]$TaskError, [switch]$Routed)
    $e = @{ VMTEST_ON_HOST = '1'; VMTEST_REMOTE_FOLDER = (Get-Location).Path }
    # From a command spread across several PCs: the host says 'every VM is busy' with exit code 75.
    if ($Routed) { $e.VMTEST_ROUTED = '1' }
    if ($TaskError) { $e.VMTEST_REMOTE_TASK_ERROR = $TaskError }
    foreach ($name in 'VMTEST_STALE_MINUTES', 'VMTEST_OPEN_STALE_MINUTES') {
        $value = [Environment]::GetEnvironmentVariable($name)
        if ($value) { $e[$name] = $value }
    }
    $me = Get-CurrentHolder
    if ($me) {
        $e.VMTEST_REMOTE_HOLDER = [pscustomobject]@{ pid = $me.pid; started = $me.started; session = $me.session; computer = $env:COMPUTERNAME } | ConvertTo-Json -Compress
    }
    $live = Get-LiveSessions
    if ($live) { $e.VMTEST_REMOTE_LIVE = $live }
    $e
}

# Run the host's vmtest.ps1 in the session, as this PC would have run its own. What it writes with
# Write-Host (errors, waiting) shows here as it happens; its output and exit code come back.
function Invoke-HostVmTest {
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$ToolPath, [Parameter(Mandatory)][hashtable]$Parameters,
        [Parameter(Mandatory)][hashtable]$Environment)
    Invoke-OnHost -Session $Session -ArgumentList $ToolPath, $Parameters, $Environment -ScriptBlock {
        param($tool, $params, $environment)
        foreach ($k in $environment.Keys) { Set-Item "Env:\$k" $environment[$k] }
        $global:LASTEXITCODE = 0
        $out = & (Join-Path $tool 'vmtest.ps1') @params
        @{ out = @($out | ForEach-Object { "$_" }); code = $LASTEXITCODE }
    }
}

# Run a command on another PC (the one VMTEST_HOST names, unless -ComputerName says), with the same
# parameters, and return its output and exit code. The task (repo and branch) comes from the folder
# here, since the host can't see it.
function Invoke-VmTestOnHost {
    param([Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][hashtable]$Parameters, [string]$ComputerName = $env:VMTEST_HOST,
        [switch]$Routed)
    $computer = Assert-HostName $ComputerName
    $params = @{} + $Parameters
    # Which PC to use is decided here; the host only ever uses its own VMs.
    $params.Remove('HostName')
    # Commands that need no task (status, prepare -Pool) still work outside a git folder, so a
    # failure here goes along to the host, which gives it to any command that needs the task.
    $task = $null
    $taskError = $null
    try { $task = Resolve-Task -Repo $params.Repo -Branch $params.Branch } catch { $taskError = $_.Exception.Message }
    if ($task) {
        $params.Repo = $task.Repo; $params.Branch = $task.Branch
        # The task's name goes along too, whether it came from -Task or VMTEST_TASK here.
        if ($task.Name) { $params.Task = $task.Name } else { $params.Remove('Task') }
    }
    # Routed: one of several PCs vmtest is choosing among, so a quick no is better. Otherwise
    # it's VMTEST_HOST, the only PC this command can use, so it waits longer for its name.
    $session = New-HostSession -ComputerName $computer -Patient:(-not $Routed)
    try {
        $tool = Get-HostToolPath
        Sync-HostTool -Session $session -Path $tool | Out-Null
        $stage = Get-HostStagePath -Session $session
        $plan = Get-ForwardPlan -Command $Command -Parameters $params -Stage $stage
        try {
            if ($plan.Uploads -or $plan.Download) {
                Invoke-OnHost -Session $session -ArgumentList $stage -ScriptBlock {
                    param($s)
                    # A dropped connection can leave a staging folder behind; clear any a day old.
                    Get-ChildItem (Split-Path $s) -Directory -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } |
                        ForEach-Object { Remove-Item $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
                    New-Item $s -ItemType Directory -Force | Out-Null
                }
            }
            foreach ($u in $plan.Uploads) {
                if ($u.Folder) {
                    Invoke-OnHost -Session $session -ArgumentList $u.Remote -ScriptBlock { param($d) New-Item $d -ItemType Directory -Force | Out-Null }
                    # Each item, hidden ones included, as deploy does into the VM.
                    Get-ChildItem $u.Local -Force | ForEach-Object { Copy-ToHost $session $_.FullName $u.Remote -Recurse }
                } else {
                    Copy-ToHost $session $u.Local $u.Remote
                }
            }
            $r = Invoke-HostVmTest -Session $session -ToolPath $tool -Parameters $plan.Parameters -Environment (Get-ForwardEnvironment -TaskError $taskError -Routed:$Routed)
            $code = [int]$r.code
            $out = @($r.out)
            if ($plan.Download -and $code -eq 0) {
                Copy-FromHost $session $plan.Download.Remote $plan.Download.Local
                $out = @($out | ForEach-Object { "$_".Replace($plan.Download.Remote, $plan.Download.Local) })
            }
        } finally {
            try { Invoke-OnHost -Session $session -ArgumentList $stage -ScriptBlock { param($s) if (Test-Path $s) { Remove-Item $s -Recurse -Force } } } catch { }
        }
    } finally { Remove-PSSession $session }
    [pscustomobject]@{ Output = $out; ExitCode = $code }
}

# 'vmtest host': check that a PC can host the test VMs for this one, save the sign-in for it, and
# put vmtest there. Nothing changes here until VMTEST_HOST is set.
function Install-VmTestHost {
    param([Parameter(Mandatory)][string]$ComputerName, [Parameter(Mandatory)][pscredential]$Credential)
    $path = Get-HostCredentialPath $ComputerName
    $networks = @(Get-CurrentNetworks)
    try { Test-WSMan -ComputerName $ComputerName -ErrorAction Stop | Out-Null }
    catch {
        throw ("$ComputerName doesn't answer PowerShell remoting: $($_.Exception.Message) On $ComputerName, run 'Enable-PSRemoting -Force' " +
            "from an administrator PowerShell, and check that its network is Private. See 'Using VMs on another PC' in vmtest's README.")
    }
    $session = New-HostSession -ComputerName $ComputerName -Credential $Credential
    try {
        $hv = Invoke-OnHost -Session $session -ScriptBlock {
            if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) { return @{ ok = $false; why = "Hyper-V isn't turned on there." } }
            # Who is signed in at its screen, to compare with this account (see the README).
            $console = "$((Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName)"
            try { @{ ok = $true; vms = @(Get-VM -ErrorAction Stop | ForEach-Object { $_.Name }); me = "$env:USERDOMAIN\$env:USERNAME"; console = $console } }
            catch { @{ ok = $false; why = "That account can't manage Hyper-V there: $($_.Exception.Message) Add it to the Hyper-V Administrators group on that PC, then try again." } }
        }
        if (-not $hv.ok) { throw "Connected to $ComputerName as $($Credential.UserName), but $($hv.why)" }
        New-Item (Split-Path $path) -ItemType Directory -Force | Out-Null
        $Credential | Export-Clixml $path
        Add-HostNetworks -ComputerName $ComputerName -Networks $networks
        $tool = Get-HostToolPath
        $copied = Sync-HostTool -Session $session -Path $tool
    } finally { Remove-PSSession $session }
    $vms = @($hv.vms)
    "Connected to $ComputerName as $($Credential.UserName), which can manage Hyper-V there."
    "Saved the sign-in to $path. Only your Windows account on this PC can read it."
    if ($copied) { "Copied vmtest to $tool on $ComputerName." } else { "vmtest on $ComputerName ($tool) is already the same as this one." }
    if ($vms) { "Its VMs: $($vms -join ', ')." } else { "It has no VMs yet. Build one named ClaudeTesting there, then run 'vmtest prepare' from here once VMTEST_HOST is set." }
    # Locks are kept per Windows account, so another account's vmtest on the host wouldn't see them.
    if ($hv.console -and $hv.me -and $hv.console -ne $hv.me) {
        "Note: this signs in to $ComputerName as $($hv.me), but $($hv.console) is signed in at its screen. Use the same account the host's own vmtest uses, or the two won't see each other's locks."
    }
    Format-HostUseNote -ComputerName $ComputerName -Networks $networks
}

# 'vmtest host <name> -AddNetwork': use a host that already has a saved sign-in on the network this
# PC is on now, as well as the ones it was saved on. No password: it checks the saved sign-in works.
function Add-VmTestHostNetwork {
    param([Parameter(Mandatory)][string]$ComputerName)
    $networks = @(Get-CurrentNetworks)
    if (-not $networks) { throw "vmtest can't identify the network this PC is on (it needs a network adapter with a router it can see), so there's nothing to add." }
    $session = New-HostSession -ComputerName $ComputerName
    Remove-PSSession $session
    Add-HostNetworks -ComputerName $ComputerName -Networks $networks
    "Connected to $ComputerName with the saved sign-in."
    Format-HostUseNote -ComputerName $ComputerName -Networks $networks
}

function Format-HostUseNote {
    param([Parameter(Mandatory)][string]$ComputerName, [string[]]$Networks)
    $known = @(Get-HostNetworks $ComputerName)
    if ($env:VMTEST_HOSTS -or $env:VMTEST_HOST) {
        "VMTEST_$(if ($env:VMTEST_HOSTS) { 'HOSTS' } else { 'HOST' }) is set, so it decides which PCs' test VMs vmtest uses, not the networks. Clear it to use $ComputerName's along with this PC's own on its networks."
    } elseif ($known) {
        "From now on, whenever this PC is on $(@($known | ForEach-Object { Format-Network $_ } | Sort-Object -Unique) -join ' or '), vmtest uses $ComputerName's test VMs along with this PC's own: " +
            "'begin' takes a free VM on either, and 'status' shows both. Nothing needs restarting."
    } else {
        "vmtest couldn't identify the network this PC is on (its name and its router's address), so it won't use $ComputerName on its own. Run 'vmtest host $ComputerName -AddNetwork' once it's on the network the two share."
    }
    "To use only $ComputerName's VMs, run: setx VMTEST_HOST $ComputerName. To choose the PCs yourself, set VMTEST_HOSTS (see vmtest's README)."
}

# ---- several PCs' test VMs (VMTEST_HOSTS) ------------------------------------------------------
#
# vmtest uses the test VMs of every PC it can: this PC's own (when it has Hyper-V and the first VM),
# and those of each PC set up with 'vmtest host', while this PC is on a network that host was set
# up on. VMTEST_HOSTS lists the PCs instead ('local' for this one), and VMTEST_HOST still means
# that PC's VMs only. 'begin' takes a free VM on any of them; every other command goes to the PC
# whose VM the task holds. Each PC keeps its own locks and checkpoints, as before.

# The networks this PC is connected to now, by name: through its own network adapters only, or a
# Hyper-V external switch, which shares one. A VPN such as Tailscale, or Hyper-V's internal Default
# Switch, is connected wherever the PC is, so it would say nothing about where the PC is.
#
# A network is known by its name together with its router's hardware address ('ORBI42|9C-C9-...').
# Anyone can give a Wi-Fi network the same name as yours; matching the router too is much harder.
function Get-CurrentNetworks {
    $real = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | ForEach-Object { [int]$_.InterfaceIndex })
    if (Get-Command Get-VMSwitch -ErrorAction SilentlyContinue) {
        foreach ($sw in @(Get-VMSwitch -SwitchType External -ErrorAction SilentlyContinue)) {
            $real += @(Get-NetAdapter -Name "vEthernet ($($sw.Name))" -ErrorAction SilentlyContinue | ForEach-Object { [int]$_.InterfaceIndex })
        }
    }
    @(foreach ($net in @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.Name -and $real -contains [int]$_.InterfaceIndex })) {
            $i = [int]$net.InterfaceIndex
            # Sorted, so a network with two routers is always known by the same one.
            $gateways = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceIndex $i -ErrorAction SilentlyContinue | ForEach-Object { "$($_.NextHop)" } | Sort-Object -Unique)
            $mac = Get-RouterAddress -Gateways $gateways -InterfaceIndex $i
            if (-not $mac -and $gateways) {
                # Just after waking, the router's address may not be known yet; one ping finds it.
                Test-Connection -ComputerName $gateways[0] -Count 1 -Quiet -ErrorAction SilentlyContinue | Out-Null
                $mac = Get-RouterAddress -Gateways $gateways -InterfaceIndex $i
            }
            # Without the router's address, it can't be told apart from a copy, so it doesn't count.
            if ($mac) { "$($net.Name)|$($mac.ToUpperInvariant())" }
        }) | Sort-Object -Unique
}

function Get-RouterAddress {
    param([string[]]$Gateways, [int]$InterfaceIndex)
    @($(foreach ($g in $Gateways) { Get-NetNeighbor -IPAddress $g -InterfaceIndex $InterfaceIndex -ErrorAction SilentlyContinue | ForEach-Object { "$($_.LinkLayerAddress)" } }) |
            Where-Object { $_ -and $_ -notmatch '^(00-)+00$' })[0]
}

# A network as people say it: its name.
function Format-Network([string]$Network) { "'$(($Network -split '\|')[0])'" }

function Get-HostNetworksPath([string]$ComputerName) {
    Join-Path (Join-Path $env:LOCALAPPDATA 'vmtest\hosts') "$(Assert-HostName $ComputerName).json"
}

# The networks a host was set up on. Outside a domain, a sign-in goes to whatever PC answers to the
# host's name, so a host is only used without being named in VMTEST_HOSTS on a network it's known on.
function Get-HostNetworks([string]$ComputerName) {
    $p = Get-HostNetworksPath $ComputerName
    if (-not (Test-Path $p)) { return @() }
    # One without its router's address (from an earlier vmtest) can't be told from a copy, so it's dropped.
    try { @((Get-Content $p -Raw | ConvertFrom-Json).networks | ForEach-Object { "$_" } | Where-Object { $_ -match '^.+\|.+$' }) } catch { @() }
}

function Add-HostNetworks {
    param([Parameter(Mandatory)][string]$ComputerName, [string[]]$Networks)
    $all = @(@(Get-HostNetworks $ComputerName) + @($Networks) | Where-Object { $_ } | Sort-Object -Unique)
    Write-StateFile (Get-HostNetworksPath $ComputerName) ([pscustomobject]@{ networks = $all })
}

# Whether this PC can run test VMs itself: Hyper-V, and the pool's first VM.
function Test-LocalTestVMs {
    if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) { return $false }
    try { [bool](Get-VM -Name (Get-PrimaryName) -ErrorAction SilentlyContinue) } catch { $false }
}

# The PCs this one has saved a sign-in for, with 'vmtest host'.
function Get-SavedHosts {
    $dir = Join-Path $env:LOCALAPPDATA 'vmtest\hosts'
    if (-not (Test-Path $dir)) { return @() }
    @(Get-ChildItem $dir -Filter '*.xml' -File | ForEach-Object { $_.BaseName } | Where-Object { $_ -match '^[A-Za-z0-9][A-Za-z0-9.-]*$' } | Sort-Object)
}

function Test-LocalName([string]$Name) { $Name -in @('local', '.', 'localhost', $env:COMPUTERNAME) }

# The PCs whose VMs this command can use, in order of preference: 'local' for this PC, or a
# computer name. Empty when there's nothing to spread: on the host end of a forwarded command,
# with VMTEST_HOST (one other PC, as before), or when this PC's own VMs are all there is.
function Get-VmTestHosts {
    if ($env:VMTEST_ON_HOST -or $env:VMTEST_ROUTED) { return @() }
    if ($env:VMTEST_HOSTS) {
        $list = @()
        foreach ($n in @($env:VMTEST_HOSTS -split '[,; ]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
            $n = if (Test-LocalName $n) { 'local' } else { Assert-HostName $n }
            if ($list -notcontains $n) { $list += $n }
        }
        if (-not $list) { throw "VMTEST_HOSTS is '$env:VMTEST_HOSTS', which names no PCs. Use 'local' for this PC and computer names for others, such as local,HOSTNAME." }
        if ($list.Count -eq 1 -and $list[0] -eq 'local') { return @() }
        return $list
    }
    if ($env:VMTEST_HOST) { return @() }
    $list = @()
    if (Test-LocalTestVMs) { $list += 'local' }
    $here = @(Get-CurrentNetworks)
    foreach ($h in Get-SavedHosts) {
        if (Test-LocalName $h) { continue }
        if (@(Get-HostNetworks $h | Where-Object { $here -contains $_ })) { $list += $h }
    }
    # Just this PC's own VMs: nothing to spread, so everything runs here exactly as before.
    if ($list.Count -eq 1 -and $list[0] -eq 'local') { return @() }
    $list
}

function Format-HostLabel([string]$HostName) { if ($HostName -eq 'local') { "this PC ($env:COMPUTERNAME)" } else { $HostName } }

# Which PC each task's VM was last placed on, so its commands go straight there.
function Get-PlacedPath([string]$Checkpoint) { Join-Path (Get-VmTestConfig).StateDir "placed-$(Get-ShortHash $Checkpoint).json" }

function Get-PlacedHost {
    param([Parameter(Mandatory)]$Task)
    $p = Get-PlacedPath $Task.Checkpoint
    if (-not (Test-Path $p)) { return }
    try { $r = Get-Content $p -Raw | ConvertFrom-Json } catch { return }
    if ($r.checkpoint -eq $Task.Checkpoint) { "$($r.host)" }
}

function Set-PlacedHost {
    param([Parameter(Mandatory)]$Task, [Parameter(Mandatory)][string]$HostName)
    try { Write-StateFile (Get-PlacedPath $Task.Checkpoint) ([pscustomobject]@{ checkpoint = $Task.Checkpoint; repo = $Task.Repo; branch = $Task.Branch; host = $HostName }) }
    catch { }   # only a shortcut; never fail a command over it
}

function Clear-PlacedHost {
    param([Parameter(Mandatory)]$Task)
    $p = Get-PlacedPath $Task.Checkpoint
    if (Test-Path $p) { Remove-Item $p -Force }
}

# 'vmtest where': where this task stands on this PC. With -Json it's for a 'begin', 'end' or another
# command on the PC that asked, deciding where to go.
function Get-VmTestWhere {
    param([string]$Repo, [string]$Branch)
    $script:CurrentVM = $null
    $task = $null
    $taskError = $null
    try { $task = Resolve-Task -Repo $Repo -Branch $Branch } catch { $taskError = $_.Exception.Message }
    $existing = @(Get-PoolNames | Where-Object { Get-VM -Name $_ -ErrorAction SilentlyContinue })
    $free = @($existing | Where-Object { -not (Get-VmTestLock $_) })
    $holds = $null
    $checkpointOn = @()
    $taken = $null
    if ($task) {
        $holds = Find-TaskVM $task
        $checkpointOn = @($existing | Where-Object { $n = $_; Use-TestVM $n { (Test-Checkpoint $task.Checkpoint) -or (Test-Checkpoint $task.Legacy) } })
        $taken = Get-TakenNote $task
    }
    $others = @(Get-SessionLocks | Where-Object { -not $task -or $_.checkpoint -ne $task.Checkpoint } |
            ForEach-Object { [pscustomobject]@{ vm = $_.vm; repo = $_.repo; branch = $_.branch; task = "$($_.task)" } })
    # Strings, never 'nothing': in Windows PowerShell, a function's empty result turns into {} in JSON.
    [pscustomobject]@{
        computer = $env:COMPUTERNAME; repo = [string]$(if ($task) { $task.Repo }); branch = [string]$(if ($task) { $task.Branch }); task = [string]$(if ($task) { $task.Name }); taskError = [string]$taskError
        vms = $existing.Count; free = $free.Count; holds = [string]$holds; checkpointOn = @($checkpointOn | ForEach-Object { "$_" }); taken = [bool]$taken; session = $others
    }
}

# What 'where' says about one PC, for a person.
function Format-Where {
    param([Parameter(Mandatory)]$Where, [Parameter(Mandatory)][string]$Label)
    if ($Where.taskError) { return "${Label}: $($Where.taskError)" }
    $task = Format-Task $Where
    $lines = @()
    if ($Where.holds) { $lines += "$task holds '$($Where.holds)' on $Label." }
    $saved = @($Where.checkpointOn | Where-Object { $_ -ne $Where.holds })
    if ($saved) { $lines += "$task has a saved checkpoint on $(($saved | ForEach-Object { "'$_'" }) -join ' and ') on $Label." }
    foreach ($o in @($Where.session)) { $lines += "This session holds '$($o.vm)' on $Label for $(Format-Task $o)." }
    $lines += "$Label has $($Where.free) of its $($Where.vms) test VMs free."
    $lines
}

# 'begin', 'end', 'status' and 'where' on this PC, for a command spread across PCs: their output,
# exit code, and whether a failure was only that every VM is busy.
function Invoke-VmTestLocally {
    param([Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][hashtable]$Parameters)
    $p = $Parameters
    $before = $env:VMTEST_ROUTED
    $env:VMTEST_ROUTED = '1'
    try {
        $out = switch ($Command) {
            'begin' { Invoke-VmTestBegin -Repo $p.Repo -Branch $p.Branch -VM $p.VM -Force:([bool]$p.Force) -FreeOnly:([bool]$p.FreeOnly) }
            'end' { Invoke-VmTestEnd -Repo $p.Repo -Branch $p.Branch -VM $p.VM -Force:([bool]$p.Force) }
            'status' { Get-VmTestStatus }
            'cleanup' {
                if ($p.Json) { Get-VmTestCheckpointList | ConvertTo-Json -Compress -Depth 5 }
                elseif ($p.CleanupList) { Remove-VmTestCheckpoints -Json $p.CleanupList }
                else { throw "vmtest can't run 'cleanup' this way." }
            }
            'where' { Get-VmTestWhere -Repo $p.Repo -Branch $p.Branch | ConvertTo-Json -Compress -Depth 4 }
            default { throw "vmtest can't run '$Command' this way." }
        }
        [pscustomobject]@{ Output = @($out | ForEach-Object { "$_" }); ExitCode = 0; Busy = $false }
    } catch {
        [pscustomobject]@{ Output = @("vmtest $Command failed: $($_.Exception.Message)"); ExitCode = 1; Busy = [bool]$_.Exception.Data['vmtestBusy']
            SameTask = [bool]$_.Exception.Data['vmtestSameTask'] }
    } finally { $env:VMTEST_ROUTED = $before }
}

# The same, on any PC. One that can't be reached comes back as a failure, not an error.
function Invoke-VmTestAt {
    param([Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][hashtable]$Parameters)
    if ($HostName -eq 'local') { return Invoke-VmTestLocally -Command $Command -Parameters $Parameters }
    try {
        $r = Invoke-VmTestOnHost -Command $Command -Parameters $Parameters -ComputerName $HostName -Routed
        # 75: every VM is busy; 76: another open session has this same task's VM there.
        [pscustomobject]@{ Output = @($r.Output); ExitCode = [int]$r.ExitCode; Busy = ([int]$r.ExitCode -in 75, 76); SameTask = ([int]$r.ExitCode -eq 76) }
    } catch {
        # Never connected (nothing ran there), as opposed to a connection lost partway through.
        $never = $_.Exception.Message -like "Couldn't connect to *" -or $_.Exception.Message -like "Couldn't find *"
        [pscustomobject]@{ Output = @("Couldn't reach ${HostName}: $($_.Exception.Message)"); ExitCode = 1; Busy = $false; Unreachable = $never }
    }
}

# What 'where' says on each PC, as objects. A PC that can't be reached, or answers with something
# else, has a Note instead.
function Get-WhereEverywhere {
    param([Parameter(Mandatory)][string[]]$Hosts, [Parameter(Mandatory)]$Task)
    foreach ($h in $Hosts) {
        $r = Invoke-VmTestAt -HostName $h -Command 'where' -Parameters @{ Repo = $Task.Repo; Branch = $Task.Branch; Json = $true }
        $json = @($r.Output | Where-Object { "$_".TrimStart().StartsWith('{') })[-1]
        $w = $null
        if ($r.ExitCode -eq 0 -and $json) { try { $w = $json | ConvertFrom-Json } catch { } }
        [pscustomobject]@{ Host = $h; Where = $w; Note = $(if (-not $w) { (@($r.Output) -join ' ') }) }
    }
}

function Add-HostLabel {
    param([Parameter(Mandatory)][string]$HostName, [object[]]$Lines)
    $first = $true
    foreach ($l in @($Lines)) {
        if ($first) { "On $(Format-HostLabel $HostName): $l"; $first = $false } else { "$l" }
    }
}

# Which PC a command's -HostName means.
function Resolve-HostName {
    param([string]$HostName, [Parameter(Mandatory)][string[]]$Hosts)
    if (-not $HostName) { return }
    $h = if (Test-LocalName $HostName) { 'local' } else { Assert-HostName $HostName }
    $match = @($Hosts | Where-Object { $_ -eq $h })[0]
    if (-not $match) { throw "'$HostName' isn't one of the PCs vmtest uses: $(($Hosts | ForEach-Object { Format-HostLabel $_ }) -join ', ')." }
    $match
}

# Decide where a command goes when vmtest can use several PCs. Returns Here = $true when it should
# run on this PC's VMs as usual, or else the output and exit code from wherever it ran.
function Invoke-VmTestRouted {
    param([Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][hashtable]$Parameters, [string[]]$Hosts = @(Get-VmTestHosts))
    $p = @{}
    foreach ($k in $Parameters.Keys) {
        $v = $Parameters[$k]
        $p[$k] = if ($v -is [System.Management.Automation.SwitchParameter]) { $v.IsPresent } else { $v }
    }
    $p.Remove('Command')
    # A delete list is cleanup's own, sent straight to the PC with the VMs (Invoke-VmTestCleanup);
    # one that arrives here was typed, and is never passed on.
    if ($p.ContainsKey('CleanupList')) { throw "-CleanupList is for vmtest's own use. Run 'vmtest cleanup', then 'vmtest cleanup -Apply'." }
    $chosen = Resolve-HostName -HostName $p.HostName -Hosts $Hosts
    $p.Remove('HostName')
    $here = [pscustomobject]@{ Here = $true }
    $done = { param($o, $c) [pscustomobject]@{ Here = $false; Output = @($o); ExitCode = [int]$c } }

    if ($Command -eq 'cleanup' -and -not $p.Json) {
        $shown = @(if ($chosen) { $chosen } else { $Hosts })
        $c = Invoke-VmTestCleanup -Hosts $shown -Apply:([bool]$p.Apply) -NoFetch:([bool]$p.NoFetch)
        return & $done $c.Output $c.ExitCode
    }
    if ($Command -eq 'status') {
        $shown = @(if ($chosen) { $chosen } else { $Hosts })
        $out = @("Test VMs on $($shown.Count) PC$(if ($shown.Count -ne 1) { 's' }): $(($shown | ForEach-Object { Format-HostLabel $_ }) -join ' and ').")
        $any = $false
        foreach ($h in $shown) {
            $r = Invoke-VmTestAt -HostName $h -Command 'status' -Parameters @{}
            if ($r.ExitCode -eq 0) { $any = $true }
            $out += ''
            $out += $r.Output
        }
        return & $done $out $(if ($any) { 0 } else { 1 })
    }
    # Setting up a PC's VMs: this PC's, or the one -HostName names.
    if ($Command -eq 'prepare') {
        # Prepare works on the VM a task holds, on whichever PC that is. The task may be named
        # (-Repo, -Branch, -Task) or come from the folder; either way it never falls back to some
        # PC's first VM, which once remade another session's VM as Clean. A 'prepare -Force' for no
        # task has to say both where and which.
        if (-not $chosen -and -not $p.Pool) {
            $named = [bool]($p.Repo -or $p.Branch -or (Get-TaskName))
            $task = $null
            if ($named) { $task = Resolve-Task -Repo $p.Repo -Branch $p.Branch } else { try { $task = Resolve-Task } catch {} }
            if ($task) { $chosen = Find-TaskHost -Task $task -Hosts $Hosts -HoldersOnly }
            if ($chosen) { $p.Repo = $task.Repo; $p.Branch = $task.Branch }
            elseif ($task -and $p.Force) {
                throw "$(Format-Task $task) holds no VM on any PC, so there's nothing of its to prepare. 'vmtest begin' it first, or name the PC with -HostName and the VM with -VM."
            } elseif ($p.Force) {
                throw "'prepare -Force' remakes a VM's Clean, so it has to say which: give -HostName and -VM, or run it for the task that holds the VM."
            }
        }
        # With -HostName, that PC's own prepare makes the same checks: the task from here (sent
        # along) says which VM, else -VM must.
        if (-not $chosen -and $Hosts -notcontains 'local') {
            if ($Hosts.Count -ne 1 -or (Test-LocalTestVMs)) {
                throw "Say which PC to prepare: -HostName $(@(@($Hosts) + @(if (Test-LocalTestVMs) { 'local' })) -join ' or -HostName ')."
            }
            $chosen = $Hosts[0]
        }
        if (-not $chosen -or $chosen -eq 'local') { return $here }
        $r = Invoke-VmTestAt -HostName $chosen -Command 'prepare' -Parameters $p
        return & $done @(Add-HostLabel -HostName $chosen -Lines $r.Output) $r.ExitCode
    }

    $task = Resolve-Task -Repo $p.Repo -Branch $p.Branch
    $p.Repo = $task.Repo
    $p.Branch = $task.Branch
    switch ($Command) {
        'begin' { return Invoke-RoutedBegin -Task $task -Parameters $p -Hosts $Hosts -Chosen $chosen }
        'end' { return Invoke-RoutedEnd -Task $task -Parameters $p -Hosts $Hosts -Chosen $chosen }
        'where' {
            $all = @(Get-WhereEverywhere -Hosts @(if ($chosen) { $chosen } else { $Hosts }) -Task $task)
            if ($p.Json) { return & $done @($all | ConvertTo-Json -Compress -Depth 5) 0 }
            $out = @()
            if (-not @($all | Where-Object { $_.Where -and $_.Where.holds })) { $out += "$(Format-Task $task) doesn't hold a test VM on any PC." }
            foreach ($w in $all) { $out += if ($w.Where) { Format-Where -Where $w.Where -Label (Format-HostLabel $w.Host) } else { $w.Note } }
            return & $done $out 0
        }
    }

    # Every other command works on the VM the task holds: on this PC when it holds one here (the
    # quick case: no network), else where it was placed, else wherever another PC says it is.
    $target = $chosen
    if (-not $target -and $Hosts -contains 'local' -and (Find-TaskVM $task)) { $target = 'local' }
    $placed = Get-PlacedHost $task
    if (-not $target -and $placed -and $Hosts -contains $placed -and $placed -ne 'local') { $target = $placed }
    $looked = $false
    if (-not $target) {
        $target = Find-TaskHost -Task $task -Hosts $Hosts -Placed $placed
        $looked = $true
    }
    if ($target -eq 'local') { return $here }
    $r = Invoke-VmTestAt -HostName $target -Command $Command -Parameters $p
    # The note of where it was placed may be out of date; look on the other PCs before giving up.
    if (-not $looked -and -not $chosen -and $r.ExitCode -ne 0 -and (@($r.Output) -join ' ') -match "doesn't hold a test VM") {
        $found = Find-TaskHost -Task $task -Hosts @($Hosts | Where-Object { $_ -ne $target -and $_ -ne 'local' }) -HoldersOnly
        if ($found) { $r = Invoke-VmTestAt -HostName $found -Command $Command -Parameters $p }
    }
    & $done $r.Output $r.ExitCode
}

# The PC a task's VM is on, from what each PC says: the one holding it. Failing that (unless
# -HoldersOnly), the one with a note that its VM was taken, or where it was placed, or one with its
# checkpoint, or the first PC, so the message about why it has no VM comes from the right place.
function Find-TaskHost {
    param([Parameter(Mandatory)]$Task, [string[]]$Hosts, [string]$Placed, [switch]$HoldersOnly)
    if (-not $Hosts) { return }
    $all = @(Get-WhereEverywhere -Hosts $Hosts -Task $Task)
    $holder = @($all | Where-Object { $_.Where -and $_.Where.holds })[0]
    if ($holder) { Set-PlacedHost -Task $Task -HostName $holder.Host; return $holder.Host }
    if ($HoldersOnly) { return }
    $taken = @($all | Where-Object { $_.Where -and $_.Where.taken })[0]
    if ($taken) { return $taken.Host }
    if ($Placed -and $Hosts -contains $Placed) { return $Placed }
    $saved = @($all | Where-Object { $_.Where -and @($_.Where.checkpointOn).Count })[0]
    if ($saved) { return $saved.Host }
    $Hosts[0]
}

# 'begin' across PCs. Where the task holds a VM, it carries on there. Otherwise it takes a free VM,
# first on PCs with the task's checkpoint, then on the rest; only then an idle one to save and take.
# -Wait keeps going round every PC until one frees up.
function Invoke-RoutedBegin {
    param([Parameter(Mandatory)]$Task, [Parameter(Mandatory)][hashtable]$Parameters, [Parameter(Mandatory)][string[]]$Hosts, [string]$Chosen)
    $p = @{} + $Parameters
    $wait = [bool]$p.Wait
    $timeout = if ($p.Timeout) { [int]$p.Timeout } else { 600 }
    $p.Remove('Wait')
    $p.Remove('Timeout')
    $deadline = (Get-Date).AddSeconds($timeout)
    $said = $false
    while ($true) {
        $r = Start-RoutedBegin -Task $Task -Parameters $p -Hosts $Hosts -Chosen $Chosen
        if (-not $r.Busy -or -not $wait -or (Get-Date) -ge $deadline) {
            return [pscustomobject]@{ Here = $false; Output = @($r.Output); ExitCode = $r.ExitCode }
        }
        if (-not $said) { Write-Host "Waiting, because $((@($r.Output) -join ' ') -replace '^vmtest begin failed: ', '')"; $said = $true }
        Write-Host 'Still waiting; trying every PC again in 30 seconds.'
        Start-Sleep -Seconds 30
    }
}

function Start-RoutedBegin {
    param([Parameter(Mandatory)]$Task, [Parameter(Mandatory)][hashtable]$Parameters, [Parameter(Mandatory)][string[]]$Hosts, [string]$Chosen)
    $p = $Parameters
    $fail = { param($busy, $lines) [pscustomobject]@{ Busy = [bool]$busy; ExitCode = 1; Output = @($lines) } }
    $all = @(Get-WhereEverywhere -Hosts $Hosts -Task $Task)
    $reachable = @($all | Where-Object { $_.Where })
    $unreachable = @($all | Where-Object { -not $_.Where } | ForEach-Object { $_.Note })
    $holder = @($reachable | Where-Object { $_.Where.holds })[0]
    # One VM per unnamed task, across every PC: a session holding one for another task has most
    # likely run this from the wrong folder. A named task (-Task) is work meant to run alongside.
    if (-not $holder -and -not $Task.Name) {
        foreach ($w in $reachable) {
            # As on one PC, only a VM held for an unnamed task makes this a second one.
            $o = @($w.Where.session | Where-Object { $_ -and -not $_.task })[0]
            if ($o) {
                return & $fail $false ("vmtest begin failed: " + (Get-SecondVMMessage -Other $o -Task $Task -Place " on $(Format-HostLabel $w.Host)" -Folder (Get-Location).Path))
            }
        }
    }
    if ($holder -and $Chosen -and $holder.Host -ne $Chosen) {
        return & $fail $false "vmtest begin failed: $(Format-Task $Task) already has '$($holder.Where.holds)' on $(Format-HostLabel $holder.Host). Run 'vmtest save' first, then 'vmtest begin -HostName $Chosen'."
    }
    $tries = @()
    $withMine = @()
    if ($holder) { $tries += [pscustomobject]@{ Host = $holder.Host; FreeOnly = $false } }
    else {
        # -VM names a VM on one PC: the one -HostName names, else where the task was placed, else the first.
        $placed = Get-PlacedHost $Task
        $only = if ($Chosen) { $Chosen } elseif ($p.VM) { if ($placed -and $Hosts -contains $placed) { $placed } else { $Hosts[0] } }
        $withMine = @($reachable | Where-Object { @($_.Where.checkpointOn).Count })
        $order = @(@($withMine) + @($reachable | Where-Object { -not @($_.Where.checkpointOn).Count }) | ForEach-Object { $_.Host } |
                Where-Object { -not $only -or $_ -eq $only })
        if (-not $order) {
            $why = if ($only) { @($all | Where-Object { $_.Host -eq $only } | ForEach-Object { $_.Note }) } else { $unreachable }
            return & $fail $false (@("vmtest begin failed: no PC with test VMs could be reached.") + $why)
        }
        # First a free VM anywhere, then (on a second round) an idle one to save and take.
        $twoRounds = $order.Count -gt 1
        foreach ($h in $order) { $tries += [pscustomobject]@{ Host = $h; FreeOnly = $twoRounds } }
        if ($twoRounds) { foreach ($h in $order) { $tries += [pscustomobject]@{ Host = $h; FreeOnly = $false } } }
    }
    $failures = [ordered]@{}
    $allBusy = $true
    $stop = $false
    foreach ($t in $tries) {
        $q = @{} + $p
        if ($t.FreeOnly) { $q.FreeOnly = $true }
        $r = Invoke-VmTestAt -HostName $t.Host -Command 'begin' -Parameters $q
        if ($r.ExitCode -eq 0) {
            Set-PlacedHost -Task $Task -HostName $t.Host
            $out = @(Add-HostLabel -HostName $t.Host -Lines $r.Output)
            # A checkpoint can't move between PCs, so say where this task's saved state stayed.
            $left = @($withMine | Where-Object { $_.Host -ne $t.Host -and @($tries | ForEach-Object { $_.Host }) -contains $_.Host })
            if ($left -and -not @($withMine | Where-Object { $_.Host -eq $t.Host })) {
                $out += "This task's saved checkpoint is on $(Format-HostLabel $left[0].Host), which couldn't give it a VM just now, so this started from Clean. " +
                    "Saving here makes a new checkpoint on $(Format-HostLabel $t.Host); the one on $(Format-HostLabel $left[0].Host) stays until 'vmtest end'."
            }
            return [pscustomobject]@{ Busy = $false; ExitCode = 0; Output = $out }
        }
        if (-not $r.Busy) { $allBusy = $false }
        # The second round's answer is the fuller one; it replaces the first's.
        $failures[$t.Host] = @($r.Output | ForEach-Object { "$_" -replace '^vmtest begin failed: ', '' })
        # Another open session has this same task's VM there: a VM on another PC would make two
        # VMs for one task. Wait for that one instead.
        if ($r.SameTask) { $stop = $true; break }
        # A PC that couldn't be reached at all took nothing: go on to the next.
        if ($r.Unreachable) { continue }
        if (-not $r.Busy) {
            # A begin that failed partway may have taken the VM there; never take this task a second.
            $after = @(Get-WhereEverywhere -Hosts @($t.Host) -Task $Task)[0]
            if (-not $after.Where -or $after.Where.holds) { $stop = $true; break }
        }
        if ($holder) { break }
    }
    $out = @(if ($stop) { "vmtest begin failed, and stopped there rather than take this task a VM on another PC as well:" }
        elseif ($allBusy -and -not $holder) { "vmtest begin failed: no test VM is free on any PC." }
        else { "vmtest begin failed on every PC:" })
    foreach ($h in $failures.Keys) { $out += @(Add-HostLabel -HostName $h -Lines $failures[$h]) }
    $out += $unreachable
    & $fail $allBusy $out
}

# 'end' across PCs: put back the VM the task holds and remove its checkpoints, on every PC that has either.
function Invoke-RoutedEnd {
    param([Parameter(Mandatory)]$Task, [Parameter(Mandatory)][hashtable]$Parameters, [Parameter(Mandatory)][string[]]$Hosts, [string]$Chosen)
    $all = @(Get-WhereEverywhere -Hosts $Hosts -Task $Task)
    # A PC that can't be reached may be the one holding the task's VM, for a session still using
    # it. Then the task isn't ending, and the checkpoints elsewhere may be that session's saved
    # state, so nothing is deleted anywhere, the same as cleanup. -HostName says which PC is meant.
    $missed = @($all | Where-Object { -not $_.Where })
    if ($missed -and -not $Chosen) {
        $out = @("vmtest end did nothing: $(($missed | ForEach-Object { Format-HostLabel $_.Host }) -join ' and ') couldn't be reached, and it may hold this task's VM for a session still using it, so no PC's checkpoints for this task were deleted.")
        $out += @($missed | ForEach-Object { $_.Note })
        $out += "Run 'vmtest end' again once every PC can be reached, or give -HostName to end it on one PC only."
        return [pscustomobject]@{ Here = $false; Output = $out; ExitCode = 1 }
    }
    $targets = @($all | Where-Object { $_.Where -and ($_.Where.holds -or @($_.Where.checkpointOn).Count) } | ForEach-Object { $_.Host })
    if ($Parameters.VM -or $Chosen) {
        # -VM names a VM on one PC: the one -HostName names, else where the task is.
        $placed = Get-PlacedHost $Task
        $holderHost = @($all | Where-Object { $_.Where -and $_.Where.holds } | ForEach-Object { $_.Host })[0]
        $only = if ($Chosen) { $Chosen } elseif ($holderHost) { $holderHost } elseif ($placed -and $Hosts -contains $placed) { $placed } else { $Hosts[0] }
        $targets = @($only)
    }
    if (-not $targets) {
        $first = @($all | Where-Object { $_.Where } | ForEach-Object { $_.Host })[0]
        $targets = @(if ($first) { $first } else { $Hosts[0] })
    }
    # -Force (and -VM) reset a VM, so they go only to the PC holding the task's VM, or the one named.
    $forceHost = if ($Parameters.VM -or $Chosen) { $targets[0] } else { @($all | Where-Object { $_.Where -and $_.Where.holds } | ForEach-Object { $_.Host })[0] }
    $out = @()
    $code = 0
    # The PC holding the task's VM goes first, since that's where the rule may refuse (another
    # session still using it). If it refuses, the task isn't ending, so no other PC deletes its
    # checkpoints either: they may be that session's saved state.
    $holderHost = @($all | Where-Object { $_.Where -and $_.Where.holds } | ForEach-Object { $_.Host })[0]
    $first = if ($forceHost) { $forceHost } else { $holderHost }
    $ordered = @(@($targets | Where-Object { $_ -eq $first }) + @($targets | Where-Object { $_ -ne $first }))
    foreach ($h in $ordered) {
        $q = @{} + $Parameters
        if ($h -ne $forceHost) { $q.Remove('Force'); $q.Remove('VM') }
        $r = Invoke-VmTestAt -HostName $h -Command 'end' -Parameters $q
        $out += @(Add-HostLabel -HostName $h -Lines $r.Output)
        if ($r.ExitCode -ne 0) {
            $code = $r.ExitCode
            if ($h -eq $first) {
                $rest = @($ordered | Where-Object { $_ -ne $h })
                if ($rest) { $out += "So nothing was done on $(($rest | ForEach-Object { Format-HostLabel $_ }) -join ' or '): this task's checkpoints there are kept." }
                break
            }
        }
    }
    if ($Parameters.Force -and -not $forceHost) {
        $out += "-Force wasn't used: this task holds no VM, so it didn't say which PC's VM to reset. Name it with -HostName (and -VM)."
    }
    $missed = @($all | Where-Object { -not $_.Where })
    $out += @($missed | ForEach-Object { "$($_.Note) Any checkpoint this task has there is still there; run 'vmtest end' again once it can be reached." })
    if ($code -eq 0 -and -not $missed) { Clear-PlacedHost $Task }
    [pscustomobject]@{ Here = $false; Output = $out; ExitCode = $code }
}

# ---- cleanup: checkpoints of finished tasks ----------------------------------------------------
#
# A task's checkpoint stays on its VM until the task runs 'vmtest end', and a task whose branch
# merged without an 'end' leaves tens of GB behind. 'vmtest cleanup' finds them: on each PC with
# VMs it lists the pool VMs' task checkpoints, here it asks git (and gh, if it's there) whether each
# one's branch is finished, and with -Apply it deletes those on the PC that has them. It only ever
# looks at checkpoints vmtest made ('task ...') on the pool's VMs: never Clean, never a checkpoint
# made by hand, never a VM outside the pool.

# This PC's part, for 'cleanup -Json': every task checkpoint on the pool's VMs, whose it is if a
# record says, and whether a task holds it now. Plus the free space where the VMs' disks are.
function Get-VmTestCheckpointList {
    $script:CurrentVM = $null
    $items = @()
    $locks = @{}
    foreach ($n in Get-PoolNames) { $l = Get-VmTestLock $n; if ($l) { $locks[$n] = $l } }
    $heldCheckpoints = @($locks.Values | ForEach-Object { $_.checkpoint })
    foreach ($n in Get-PoolNames) {
        $vm = Get-VM -Name $n -ErrorAction SilentlyContinue
        if (-not $vm) { continue }
        foreach ($cp in @(Get-VMSnapshot -VMName $n -ErrorAction SilentlyContinue)) {
            $c = "$($cp.Name)"
            if ($c -notlike 'task *') { continue }
            $r = Get-TaskRecord $c
            # When it was last saved, as UTC, to set against when a pull request merged.
            $created = if ($cp.CreationTime) { ([datetime]$cp.CreationTime).ToUniversalTime().ToString('o') } else { '' }
            $items += [pscustomobject]@{
                vm = $n; vmState = "$($vm.State)"; checkpoint = $c; created = $created
                repo = [string]$(if ($r) { $r.repo }); branch = [string]$(if ($r) { $r.branch }); task = [string]$(if ($r) { $r.task })
                held = [bool]($heldCheckpoints -contains $c)
                vmHeldBy = [string]$(if ($locks[$n]) { Format-Task $locks[$n] })
            }
        }
    }
    # Every checkpoint a task here holds a VM for, so cleanup on another PC keeps that task's older
    # checkpoints too.
    [pscustomobject]@{ computer = $env:COMPUTERNAME; freeBytes = [int64](Get-VmDiskFreeBytes); items = @($items); heldCheckpoints = @($heldCheckpoints) }
}

# -1 when it can't be measured.
function Get-VmDiskFreeBytes {
    try {
        $path = (Get-VMHost).VirtualHardDiskPath
        $drive = Get-PSDrive -Name $path.Substring(0, 1) -PSProvider FileSystem
        [int64]$drive.Free
    } catch { [int64]-1 }
}

# A warning when the drive with the VMs' disks is nearly full, or nothing. Once it's full, Hyper-V
# pauses every running VM on it, in the middle of whatever each task was testing.
function Get-LowDiskNote {
    $free = Get-VmDiskFreeBytes
    if ($free -lt 0 -or $free -ge $script:LowDiskBytes) { return }
    "Low disk space: $(Get-PCLabel) has $(Format-GB $free) free where the test VMs' disks are. If it runs out, Hyper-V pauses every running VM there. " +
        "Tell the user. 'vmtest end' frees a merged task's space, and 'vmtest cleanup' lists the checkpoints of other finished tasks."
}

# Run a 'begin' or 'save', with that warning after its answer. When it fails, the warning goes in the
# error, since a full drive may be why. The error keeps its marks: -Wait and the exit codes use them.
function Add-LowDiskNote {
    param([Parameter(Mandatory)][scriptblock]$Script)
    try { & $Script }
    catch {
        $note = Get-LowDiskNote
        if (-not $note) { throw }
        $e = New-Object System.InvalidOperationException("$($_.Exception.Message) $note", $_.Exception)
        foreach ($k in $_.Exception.Data.Keys) { $e.Data[$k] = $_.Exception.Data[$k] }
        throw $e
    }
    Get-LowDiskNote
}

# This PC's part, for 'cleanup -CleanupList <json>' (sent only by cleanup -Apply): delete the
# checkpoints named, each only if it is still a task checkpoint on a pool VM, saved at the same
# time as when cleanup decided, no task holds it, and its VM isn't running (deleting a checkpoint
# merges its disk, which would slow a test in progress; the next cleanup gets it).
# It checks only this PC's locks: whether a task holds a VM on another PC was decided when cleanup
# listed every PC, so a task that begins elsewhere after that isn't seen here (see Invoke-VmTestCleanup).
function Remove-VmTestCheckpoints {
    param([Parameter(Mandatory)][string]$Json)
    $script:CurrentVM = $null
    # Only 'cleanup' itself sends this, after deciding which are finished; typed by hand it would
    # skip that decision.
    if (-not $env:VMTEST_ON_HOST -and -not $env:VMTEST_ROUTED) {
        throw "-CleanupList is for vmtest's own use. Run 'vmtest cleanup', then 'vmtest cleanup -Apply'."
    }
    # Windows PowerShell's ConvertFrom-Json hands back an array as one object; the pipe unrolls it.
    $wanted = @($Json | ConvertFrom-Json | ForEach-Object { $_ })
    Use-VmTestMutex {
        $pool = @(Get-PoolNames)
        $held = @($pool | ForEach-Object { Get-VmTestLock $_ } | Where-Object { $_ } | ForEach-Object { $_.checkpoint })
        foreach ($w in $wanted) {
            $label = "'$($w.checkpoint)' on '$($w.vm)'"
            if ($pool -notcontains $w.vm) { "Left $label alone: '$($w.vm)' isn't one of the pool's VMs."; continue }
            if ("$($w.checkpoint)" -notlike 'task *') { "Left $label alone: vmtest didn't make it."; continue }
            if ($held -contains $w.checkpoint) { "Left $label alone: its task holds a VM now."; continue }
            $vm = Get-VM -Name $w.vm -ErrorAction SilentlyContinue
            if (-not $vm) { "Left $label alone: there's no such VM."; continue }
            if ("$($vm.State)" -eq 'Running') { "Left $label for now: '$($w.vm)' is running, and deleting a checkpoint merges its disk under the test. Run cleanup again later."; continue }
            $now = @(Get-VMSnapshot -VMName $w.vm -ErrorAction SilentlyContinue | Where-Object { "$($_.Name)" -eq "$($w.checkpoint)" })
            if (-not $now) { "$label was already gone."; Clear-TaskRecord $w.checkpoint; continue }
            # The decision was about the checkpoint as it was then. Saved again since (a 'save' replaces
            # it with a new one of the same name), it may hold new work, so it waits for the next cleanup.
            $then = [datetime]::MinValue
            $sameTime = $now.Count -eq 1 -and $now[0].CreationTime -and $w.created -and
                ($(if ($w.created -is [datetime]) { $then = $w.created; $true } else { [datetime]::TryParse("$($w.created)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$then) })) -and
                ([datetime]$now[0].CreationTime).ToUniversalTime().Ticks -eq $then.ToUniversalTime().Ticks
            if (-not $sameTime) {
                "Left $label alone: it was saved again after cleanup looked at it. Run cleanup again."; continue
            }
            Use-TestVM $w.vm { Remove-TestCheckpoint $w.checkpoint }
            Clear-TaskRecord $w.checkpoint
            $t = Get-TakenPath $w.checkpoint
            if (Test-Path $t) { Remove-Item $t -Force }
            "Deleted $label."
        }
    }
}

# Where the repos live, to ask git about a task's branch: VMTEST_REPOS, else the folder the current
# repo's main checkout is in.
function Get-ReposRoot {
    if ($env:VMTEST_REPOS) { return $env:VMTEST_REPOS }
    $common = Invoke-GitQuietly rev-parse --path-format=absolute --git-common-dir
    if ($common -and (Split-Path $common -Leaf) -eq '.git') { return Split-Path (Split-Path $common) }
    $top = Invoke-GitQuietly rev-parse --show-toplevel
    if ($top) { return Split-Path $top }
}

# Every branch name a repo knows, local and on origin (after one fetch that drops deleted ones),
# and each one's tip.
function Get-RepoBranches {
    param([Parameter(Mandatory)][string]$Path, [switch]$NoFetch)
    if (-not $NoFetch) { Invoke-GitQuietly -C $Path fetch --prune --quiet origin | Out-Null }
    $tips = @{}
    foreach ($line in @(Invoke-GitQuietly -C $Path for-each-ref --format='%(objectname) %(refname)' refs/heads refs/remotes/origin)) {
        $sha, $ref = "$line" -split ' ', 2
        $name = $ref -replace '^refs/heads/', '' -replace '^refs/remotes/origin/', ''
        if (-not $name -or $name -eq 'HEAD') { continue }
        if (-not $tips[$name]) { $tips[$name] = @() }
        $tips[$name] += $sha
    }
    $default = "$(Invoke-GitQuietly -C $Path symbolic-ref --short refs/remotes/origin/HEAD)" -replace '^origin/', ''
    if (-not $default) { $default = if ($tips['main']) { 'main' } elseif ($tips['master']) { 'master' } else { '' } }
    [pscustomobject]@{ Tips = $tips; Default = $default }
}

# Pull requests from GitHub, through gh in the repo's folder: those from one branch, or (no
# -Branch) the most recent merged ones. Nothing when gh isn't there or can't answer, so nothing
# counts as finished then.
function Get-PullRequests {
    param([Parameter(Mandatory)][string]$Path, [string]$Branch)
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { return $null }
    $ErrorActionPreference = 'Continue'
    $fields = 'number,state,headRefName,headRefOid,mergedAt,isCrossRepository,headRepositoryOwner'
    Push-Location $Path
    try {
        $global:LASTEXITCODE = 0
        $text = if ($Branch) { & gh pr list --head $Branch --state all --limit 50 --json $fields 2>$null }
        else { & gh pr list --state merged --limit 300 --json $fields 2>$null }
        if ($LASTEXITCODE -ne 0) { return $null }
        $all = @(($text -join "`n") | ConvertFrom-Json | ForEach-Object { $_ })
        # Every answer says whether it came from a fork; one that doesn't isn't the answer asked for.
        if (@($all | Where-Object { $null -eq $_.PSObject.Properties['isCrossRepository'] })) { return $null }
        # Only pull requests from this repo's own branches: a fork's branch can have the same name,
        # and its merge says nothing about the branch here.
        # An empty list is an answer; $null is none.
        , @($all | Where-Object { -not $_.isCrossRepository })
    } catch { $null } finally { Pop-Location }
}

# Whether one task checkpoint's work is finished, and why. Only with plain evidence: a pull request
# from its branch merged after the checkpoint was last saved, none still open, and the branch (if
# it's still anywhere) with nothing beyond what merged. A branch that's merely gone or merely
# contains no new commits proves nothing: it may live on another PC, or hold work not yet
# committed. Anything short of that is kept, with the reason.
function Get-CheckpointVerdict {
    param([Parameter(Mandatory)]$Item, [string]$ReposRoot, [hashtable]$Cache = @{}, [switch]$NoFetch)
    $repo = $Item.repo
    $branch = $Item.branch
    $keep = { param($why) [pscustomobject]@{ Finished = $false; Why = $why; Repo = $repo; Branch = $branch; Task = $Item.task } }
    $done = { param($why) [pscustomobject]@{ Finished = $true; Why = $why; Repo = $repo; Branch = $branch; Task = $Item.task } }
    if (-not $repo) {
        # No record (made before vmtest kept them). Only an unnamed task's name, 'task <repo>
        # <branch> <hash>', can be read back; a named task's can't.
        $parts = "$($Item.checkpoint)" -split ' '
        if ($parts.Count -eq 4 -and $parts[-1] -match '^[0-9a-f]{6}$') { $repo = $parts[1] }
        else { return & $keep "there's no record of whose it is, and its name can't say" }
    }
    $saved = [datetime]::MinValue
    if (-not $Item.created -or -not [datetime]::TryParse("$($Item.created)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$saved)) {
        return & $keep "it can't tell when it was saved"
    }
    if (-not $ReposRoot) { return & $keep "it can't tell where the repos are; set VMTEST_REPOS" }
    $path = Join-Path $ReposRoot $repo
    if (-not (Test-Path (Join-Path $path '.git'))) { return & $keep "there's no $repo repo in $ReposRoot to ask" }
    if (-not $Cache[$path]) { $Cache[$path] = Get-RepoBranches -Path $path -NoFetch:$NoFetch }
    $b = $Cache[$path]
    if (-not $branch) {
        # Which branch makes this name: one here or on origin, else one a merged pull request came from.
        $branch = @($b.Tips.Keys | Where-Object { (ConvertTo-TaskCheckpointName $repo $_) -eq $Item.checkpoint })[0]
        if (-not $branch) {
            $key = "merged:$path"
            if (-not $Cache.ContainsKey($key)) { $Cache[$key] = Get-PullRequests -Path $path }
            if ($null -eq $Cache[$key]) { return & $keep "its branch isn't here or on origin, and gh isn't there to look for it" }
            $branch = @($Cache[$key] | ForEach-Object { $_.headRefName } | Where-Object { $_ -and (ConvertTo-TaskCheckpointName $repo $_) -eq $Item.checkpoint })[0]
            if (-not $branch) { return & $keep "no branch of $repo here, on origin, or in its recent pull requests makes this name" }
        }
    }
    if ($b.Default -and $branch -eq $b.Default) { return & $keep "it's on $branch, which never finishes" }
    $prs = Get-PullRequests -Path $path -Branch $branch
    if ($null -eq $prs) { return & $keep "gh isn't there to say whether $branch merged" }
    if (@($prs | Where-Object { $_.state -eq 'OPEN' })) { return & $keep "$branch has an open pull request" }
    $merged = @($prs | Where-Object { $_.state -eq 'MERGED' -and $_.mergedAt -and ([datetime]$_.mergedAt).ToUniversalTime() -gt $saved.ToUniversalTime() } |
            Sort-Object { [datetime]$_.mergedAt } -Descending)
    if (-not $merged) { return & $keep "no pull request from $branch has merged since this was saved" }
    $tips = @($b.Tips[$branch])
    $pr = $merged[0]
    if ($tips) {
        $ahead = @($tips | Where-Object { $_ -ne $pr.headRefOid })
        if ($ahead) { return & $keep "$branch has commits since pull request #$($pr.number) merged" }
        return & $done "pull request #$($pr.number) from $branch merged after this was saved, and the branch has nothing since"
    }
    & $done "pull request #$($pr.number) from $branch merged after this was saved, and the branch is deleted"
}

# 'vmtest cleanup [-Apply]': across every PC vmtest uses. Without -Apply it only says what it would do.
# Returns the lines to show and the exit code: 1 when -Apply was asked for and refused.
#
# There's a window between listing and deleting: "held anywhere" is worked out from the lists, and
# when the delete list reaches a PC, that PC checks only its own locks again
# (Remove-VmTestCheckpoints). A task that begins on another PC in between can lose an older
# checkpoint of its own on this one. Its newest save is on the VM it now holds, and a checkpoint
# saved again since the listing is kept, so what's lost is at most a stale copy.
function Invoke-VmTestCleanup {
    param([string[]]$Hosts = @('local'), [switch]$Apply, [switch]$NoFetch)
    $root = Get-ReposRoot
    $cache = @{}
    $out = @()
    # Every PC's list first: a task holding a VM on one PC keeps its older checkpoints on the
    # others too. A PC that can't be listed may be where some task is working, so then nothing is
    # deleted anywhere.
    $lists = [ordered]@{}
    $failed = @{}
    foreach ($h in $Hosts) {
        $r = Invoke-VmTestAt -HostName $h -Command 'cleanup' -Parameters @{ Json = $true }
        $json = @($r.Output | Where-Object { "$_".TrimStart().StartsWith('{') })[-1]
        $list = $null
        if ($r.ExitCode -eq 0 -and $json) { try { $list = $json | ConvertFrom-Json } catch { } }
        if ($list) { $lists[$h] = $list } else { $failed[$h] = @($r.Output) -join ' ' }
    }
    $refused = $false
    $heldAnywhere = @($lists.Values | ForEach-Object { @($_.heldCheckpoints) + @($_.items | Where-Object { $_.held } | ForEach-Object { $_.checkpoint }) } | Where-Object { $_ })
    if ($Apply -and $failed.Count) {
        $out += "Nothing will be deleted: $(($failed.Keys | ForEach-Object { Format-HostLabel $_ }) -join ' and ') couldn't be asked which tasks hold a VM there. Run it again when every PC can be reached."
        $Apply = $false
        $refused = $true
    }
    foreach ($h in $Hosts) {
        $label = Format-HostLabel $h
        if ($failed.ContainsKey($h)) { $out += "On ${label}: couldn't list its checkpoints. $($failed[$h])"; continue }
        $list = $lists[$h]
        $count = @($list.items).Count
        $free = if ([int64]$list.freeBytes -ge 0) { "$(Format-GB $list.freeBytes) free where the VMs' disks are" } else { "free space unknown" }
        $out += "On ${label}: $count task checkpoint$(if ($count -ne 1) { 's' }); $free."
        $go = @()
        foreach ($i in @($list.items)) {
            $v = Get-CheckpointVerdict -Item $i -ReposRoot $root -Cache $cache -NoFetch:$NoFetch
            $who = if ($v.Branch) { Format-Task ([pscustomobject]@{ repo = $v.Repo; branch = $v.Branch; task = $v.Task }) } elseif ($v.Repo) { $v.Repo } else { 'unknown' }
            if ($i.held -or $heldAnywhere -contains $i.checkpoint) { $out += "  Keep '$($i.checkpoint)' on '$($i.vm)' ($who): its task holds a VM now."; continue }
            if (-not $v.Finished) { $out += "  Keep '$($i.checkpoint)' on '$($i.vm)' ($who): $($v.Why)."; continue }
            $out += "  $(if ($Apply) { 'Delete' } else { 'Would delete' }) '$($i.checkpoint)' on '$($i.vm)' ($who): $($v.Why)."
            # When it was saved goes along: one saved again since this decision isn't deleted.
            $go += [pscustomobject]@{ vm = $i.vm; checkpoint = $i.checkpoint; created = $i.created }
        }
        if ($Apply -and $go) {
            $d = Invoke-VmTestAt -HostName $h -Command 'cleanup' -Parameters @{ CleanupList = (ConvertTo-Json @($go) -Compress) }
            $out += @($d.Output | ForEach-Object { "  $_" })
            $after = Invoke-VmTestAt -HostName $h -Command 'cleanup' -Parameters @{ Json = $true }
            $j = @($after.Output | Where-Object { "$_".TrimStart().StartsWith('{') })[-1]
            if ($j) { try { $out += "  Now $(Format-GB ($j | ConvertFrom-Json).freeBytes) free there." } catch { } }
        }
    }
    if ($refused) { $out += "Nothing was deleted." }
    elseif (-not $Apply) { $out += "Nothing was deleted. 'vmtest cleanup -Apply' deletes the ones marked 'Would delete'." }
    [pscustomobject]@{ Output = @($out); ExitCode = [int]$refused }
}

Export-ModuleMember -Function Get-VmTestConfig, Get-PoolNames, ConvertTo-TaskCheckpointName, Resolve-Task, Get-VmTestLock,
    Set-VmTestLock, Clear-VmTestLock, Assert-LockedBy, Assert-TaskHasVM, Find-TaskVM, Invoke-GuestAgent, Invoke-VmTestPrepare,
    Invoke-VmTestBegin, Invoke-VmTestDeploy, Invoke-VmTestPush, Invoke-VmTestRun, Invoke-VmTestShot, Select-VMToLookAt,
    Invoke-VmTestSave, Invoke-VmTestEnd, Get-VmTestStatus, Test-ForwardToHost, Invoke-VmTestOnHost, Install-VmTestHost,
    Add-VmTestHostNetwork, Get-VmTestHosts, Invoke-VmTestRouted, Get-VmTestWhere, Format-Where, Assert-HostNameHere,
    Invoke-VmTestCleanup, Get-VmTestCheckpointList, Remove-VmTestCheckpoints, Format-Task
