# Pester 3.4 tests (the version that ships with Windows). Run: Invoke-Pester vmtest\tests
# These need no VM. Hyper-V is replaced by a small fake that keeps VMs and checkpoints in memory, and
# the VM names point at ones that don't exist, so a mistake here can never reach a real test VM.
$root = Split-Path $PSScriptRoot
$env:VMTEST_VM = 'vmtest-pester-no-such-vm'
$env:VMTEST_POOL = '1'
# Run as if outside Claude Code, so locks don't name the session running the tests. The
# 'Claude sessions' tests set these themselves.
Remove-Item Env:\CLAUDE_PID, Env:\CLAUDE_CODE_SESSION_ID -ErrorAction SilentlyContinue
# And as if on this PC, even where VMTEST_HOST is set. 'another PC' sets these itself.
Remove-Item Env:\VMTEST_HOST, Env:\VMTEST_ON_HOST, Env:\VMTEST_REMOTE_HOLDER, Env:\VMTEST_REMOTE_LIVE, Env:\VMTEST_REMOTE_FOLDER,
    Env:\VMTEST_HOST_PATH -ErrorAction SilentlyContinue
# And with vmtest's defaults, whatever the PC running the tests has set.
Remove-Item Env:\VMTEST_STALE_MINUTES, Env:\VMTEST_OPEN_STALE_MINUTES, Env:\VMTEST_RESERVE_GB, Env:\VMTEST_TASK, Env:\VMTEST_HOSTS,
    Env:\VMTEST_REPOS -ErrorAction SilentlyContinue
# A task with a name (-Task), as vmtest.ps1 makes one.
function Resolve-NamedTask([string]$Repo, [string]$Branch, [string]$Name) {
    $env:VMTEST_TASK = $Name
    try { Resolve-Task -Repo $Repo -Branch $Branch } finally { Remove-Item Env:\VMTEST_TASK -ErrorAction SilentlyContinue }
}
$second = "$env:VMTEST_VM-2"
Import-Module (Join-Path $root 'VmTest.psm1') -Force

# ---- the fake Hyper-V --------------------------------------------------------------------------
# $global:Fake.VMs holds each fake VM's state and checkpoints. $global:Fake.Checkpoints, .Calls and
# FakeVM are the first VM's, which is all the one-VM tests look at.
function New-FakeVM([string[]]$Checkpoints = @('Clean'), [string]$State = 'Saved', [string]$CheckpointType = 'Standard', [string]$Notes = '',
    [string]$AutoStart = 'Nothing', [string]$CheckpointAutoStart = '') {
    @{ Checkpoints = [System.Collections.Generic.List[string]]@($Checkpoints); State = $State; CheckpointType = $CheckpointType; AutoStart = $AutoStart
        CheckpointAutoStart = $CheckpointAutoStart
        Calls = New-Object System.Collections.Generic.List[string]; Notes = $Notes }
}
function FakeVM([string]$Name = $env:VMTEST_VM) { $global:Fake.VMs[$Name] }
function Use-FakePool {
    param([Parameter(Mandatory)][hashtable]$VMs, [double]$FreeGB = 64)
    $global:Fake = @{ VMs = $VMs; FreeMemory = [int64]($FreeGB * 1GB); Calls = New-Object System.Collections.Generic.List[string] }
    if ($VMs[$env:VMTEST_VM]) { $global:Fake.Checkpoints = $VMs[$env:VMTEST_VM].Checkpoints; $global:Fake.Calls = $VMs[$env:VMTEST_VM].Calls }
    Mock -ModuleName VmTest Get-VM {
        $names = if ($Name) { $Name } else { $global:Fake.VMs.Keys }
        foreach ($n in $names) {
            $v = $global:Fake.VMs[$n]
            if ($v) { [pscustomobject]@{ Name = $n; State = $v.State; CheckpointType = $v.CheckpointType; AutomaticStartAction = $v.AutoStart; MemoryStartup = 4GB; Notes = $v.Notes; Id = $n } }
        }
    }
    Mock -ModuleName VmTest Get-VMSnapshot {
        $v = $global:Fake.VMs["$VMName"]
        if ($v) { $v.Checkpoints | Where-Object { -not $Name -or $Name -contains $_ } | ForEach-Object { [pscustomobject]@{ Name = $_; Id = "id-$_"; CreationTime = [datetime]'2026-12-01T12:00:00' } } }
    }
    Mock -ModuleName VmTest Checkpoint-VM { $v = $global:Fake.VMs["$Name"]; $v.Calls.Add("checkpoint $SnapshotName"); $v.Checkpoints.Add($SnapshotName) }
    Mock -ModuleName VmTest Rename-VMSnapshot {
        $v = $global:Fake.VMs["$VMName"]; $v.Calls.Add("rename $Name -> $NewName")
        $i = $v.Checkpoints.IndexOf($Name); $v.Checkpoints[$i] = $NewName
    }
    Mock -ModuleName VmTest Remove-VMSnapshot { $v = $global:Fake.VMs["$VMName"]; $v.Calls.Add("remove $Name"); [void]$v.Checkpoints.Remove($Name) }
    # A checkpoint brings back the configuration it was taken with, automatic start included.
    Mock -ModuleName VmTest Restore-VMSnapshot {
        $v = $global:Fake.VMs["$VMName"]; $v.Calls.Add("restore $Name"); $v.State = 'Saved'
        if ($v.CheckpointAutoStart) { $v.AutoStart = $v.CheckpointAutoStart }
    }
    Mock -ModuleName VmTest Stop-VM { $v = $global:Fake.VMs["$Name"]; $v.Calls.Add('turn off'); $v.State = 'Off' }
    Mock -ModuleName VmTest Start-VM { $v = $global:Fake.VMs["$Name"]; $v.Calls.Add('start'); $v.State = 'Running' }
    Mock -ModuleName VmTest Resume-VM { $v = $global:Fake.VMs["$Name"]; $v.Calls.Add('resume'); $v.State = 'Running' }
    Mock -ModuleName VmTest Save-VM { $v = $global:Fake.VMs["$Name"]; $v.Calls.Add('save vm'); $v.State = 'Saved' }
    Mock -ModuleName VmTest Set-VM {
        $v = $global:Fake.VMs["$Name"]
        if ($null -ne $CheckpointType) { $v.Calls.Add("set $CheckpointType"); $v.CheckpointType = "$CheckpointType" }
        if ($null -ne $AutomaticStartAction) {
            if ($global:Fake.AutoStartRefused) { throw 'The operation cannot be performed while the virtual machine is in its current state.' }
            $v.Calls.Add("set autostart $AutomaticStartAction"); $v.AutoStart = "$AutomaticStartAction"
        }
    }
    Mock -ModuleName VmTest Get-HostFreeMemoryBytes { $global:Fake.FreeMemory }
    # Plenty of disk space, unless a test sets Fake.FreeDisk.
    Mock -ModuleName VmTest Get-VmDiskFreeBytes { if ($null -ne $global:Fake.FreeDisk) { [int64]$global:Fake.FreeDisk } else { [int64]100GB } }
    # The guest side: signed in, agent installs fine.
    Mock -ModuleName VmTest Wait-GuestSignedIn {}
    Mock -ModuleName VmTest New-GuestSession { 'session' }
    Mock -ModuleName VmTest Remove-PSSession {}
    Mock -ModuleName VmTest Install-GuestAgent {}
}
function Use-FakeHyperV {
    param([string[]]$Checkpoints = @('Clean'), [string]$State = 'Running', [string]$CheckpointType = 'Standard')
    Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM -Checkpoints $Checkpoints -State $State -CheckpointType $CheckpointType) }
}
# Every call made to any fake VM, as "<vm>: <call>".
function Get-AllCalls { foreach ($k in $global:Fake.VMs.Keys) { foreach ($c in $global:Fake.VMs[$k].Calls) { "${k}: $c" } } }

Describe 'scripts' {
    $files = Get-ChildItem $root -Recurse -Include *.ps1, *.psm1
    foreach ($file in $files) {
        It "$($file.Name) parses" {
            $errors = $null
            [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors) | Out-Null
            @($errors).Count | Should Be 0
        }
        It "$($file.Name) is plain ASCII (Windows PowerShell reads files without a BOM as ANSI)" {
            $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
            @($bytes | Where-Object { $_ -gt 127 }).Count | Should Be 0
        }
    }
    It "the agent's C# compiles (Windows PowerShell 5.1, C# 5)" {
        # Each Add-Type here-string, compiled in a fresh PowerShell so the types don't stay loaded here.
        $agent = Get-Content (Join-Path $root 'guest\agent.ps1') -Raw
        $blocks = [regex]::Matches($agent, "Add-Type(?<refs> -ReferencedAssemblies \w+)? -TypeDefinition @'\r?\n(?<code>.*?)\r?\n'@", 'Singleline')
        $blocks.Count | Should Be 2
        foreach ($b in $blocks) {
            $file = Join-Path $TestDrive "block$([guid]::NewGuid()).cs"
            [System.IO.File]::WriteAllText($file, $b.Groups['code'].Value)
            $refs = if ($b.Groups['refs'].Success) { $b.Groups['refs'].Value } else { '' }
            $out = & powershell.exe -NoProfile -NonInteractive -Command "try { Add-Type$refs -TypeDefinition ([IO.File]::ReadAllText('$file')) -ErrorAction Stop; 'compiled' } catch { `$_.Exception.Message }"
            ($out -join ' ') | Should Be 'compiled'
        }
    }
    It 'the agent refuses to run anywhere but a VM' {
        (Get-Content (Join-Path $root 'guest\agent.ps1') -Raw) | Should Match "Model -ne 'Virtual Machine'"
    }
}

Describe 'checkpoint names' {
    It 'start with a readable repo and branch' {
        ConvertTo-TaskCheckpointName 'QuickMail' 'main' | Should Match '^task QuickMail main [0-9a-f]{6}$'
    }
    It 'keep branches apart that read the same' {
        (ConvertTo-TaskCheckpointName 'r' 'feature/a') | Should Not Be (ConvertTo-TaskCheckpointName 'r' 'feature-a')
    }
    It 'keep long branches apart that share their first 100 characters' {
        $long = 'x' * 120
        (ConvertTo-TaskCheckpointName 'r' "$long-one") | Should Not Be (ConvertTo-TaskCheckpointName 'r' "$long-two")
    }
    It 'stay short enough for the temporary names' {
        ("$(ConvertTo-TaskCheckpointName 'r' ('x' * 300)) (new)").Length -le 100 | Should Be $true
    }
    It 'are the same every time' {
        ConvertTo-TaskCheckpointName 'r' 'b' | Should Be (ConvertTo-TaskCheckpointName 'r' 'b')
    }
    It 'refuse names with nothing usable in them' {
        { ConvertTo-TaskCheckpointName 'r' '///' } | Should Throw
    }
    It "give a named task its own name, and leave an unnamed task's as it was" {
        $plain = ConvertTo-TaskCheckpointName 'r' 'b'
        $named = ConvertTo-TaskCheckpointName 'r' 'b' 'jaws'
        $named | Should Match '^task r b jaws [0-9a-f]{6}$'
        $named | Should Not Be $plain
        (ConvertTo-TaskCheckpointName 'r' 'b' 'nvda') | Should Not Be $named
        ConvertTo-TaskCheckpointName 'r' 'b' '' | Should Be $plain
    }
    It 'keep the name of a named task on a long branch short enough, and the name in it' {
        $n = ConvertTo-TaskCheckpointName 'r' ('x' * 300) 'jaws'
        ("$n (new)").Length -le 100 | Should Be $true
        $n | Should Match ' jaws [0-9a-f]{6}$'
    }
}

Describe 'Resolve-Task' {
    It 'uses the repo and branch it is given' {
        $t = Resolve-Task -Repo 'QuickMail' -Branch 'fix/x'
        $t.Repo | Should Be 'QuickMail'
        $t.Branch | Should Be 'fix/x'
        $t.Checkpoint | Should Be (ConvertTo-TaskCheckpointName 'QuickMail' 'fix/x')
        $t.Legacy | Should Be 'task QuickMail fix-x'
    }
    It 'reads them from a git folder' {
        $branch = git -C $root branch --show-current
        if (-not $branch) { Set-TestInconclusive 'detached HEAD (as in CI)'; return }
        $t = Resolve-Task -Path $root
        $t.Repo | Should Be 'TheWorkBench'
        $t.Branch | Should Be $branch
    }
    It 'says what to do outside a git folder' {
        { Resolve-Task -Path $env:SystemRoot } | Should Throw 'give -Repo and -Branch'
    }
    It 'takes the task name from VMTEST_TASK, with no first-version name to find' {
        $t = Resolve-NamedTask 'QuickMail' 'fix/x' 'jaws-pass'
        $t.Name | Should Be 'jaws-pass'
        $t.Checkpoint | Should Be (ConvertTo-TaskCheckpointName 'QuickMail' 'fix/x' 'jaws-pass')
        $t.Legacy | Should Be ''
        (Resolve-Task -Repo 'QuickMail' -Branch 'fix/x').Name | Should Be ''
    }
    It 'refuses a task name that would make a bad checkpoint name' {
        $env:VMTEST_TASK = 'two words'
        try { { Resolve-Task -Repo 'r' -Branch 'b' } | Should Throw "The task name 'two words' won't do" }
        finally { Remove-Item Env:\VMTEST_TASK }
    }
}

Describe 'the lock' {
    $env:VMTEST_STATE = Join-Path $TestDrive 'state'
    $a = Resolve-Task -Repo 'A' -Branch 'one'
    $b = Resolve-Task -Repo 'B' -Branch 'two'

    It 'starts free' {
        Clear-VmTestLock
        Get-VmTestLock | Should BeNullOrEmpty
    }
    It 'records who holds it' {
        Set-VmTestLock -Task $a
        (Get-VmTestLock).repo | Should Be 'A'
        (Get-VmTestLock).checkpoint | Should Be $a.Checkpoint
    }
    It 'lets the same task take it again' {
        { Set-VmTestLock -Task $a } | Should Not Throw
    }
    It 'refuses another task' {
        { Set-VmTestLock -Task $b } | Should Throw "'vmtest-pester-no-such-vm' is in use by A / one"
        (Get-VmTestLock).repo | Should Be 'A'
    }
    It 'gives way to -Force' {
        Set-VmTestLock -Task $b -Force
        (Get-VmTestLock).repo | Should Be 'B'
    }
    It 'checks the holder' {
        { Assert-LockedBy -Task $b } | Should Not Throw
        { Assert-LockedBy -Task $a } | Should Throw "A / one doesn't hold a test VM"
    }
    It 'can be released' {
        Clear-VmTestLock
        Get-VmTestLock | Should BeNullOrEmpty
        { Assert-LockedBy -Task $a } | Should Throw "Run 'vmtest begin' first"
    }
    It 'says which file to delete when it is damaged' {
        New-Item -ItemType Directory $env:VMTEST_STATE -Force | Out-Null
        Set-Content (Join-Path $env:VMTEST_STATE 'lock.json') '{ not json'
        { Get-VmTestLock } | Should Throw 'is damaged'
        Clear-VmTestLock
    }
    Remove-Item Env:\VMTEST_STATE
}

Describe 'saving a checkpoint' {
    It 'makes the new one before dropping the old one' {
        Use-FakeHyperV -Checkpoints 'Clean', 'task r b'
        InModuleScope VmTest { Save-TestCheckpoint 'task r b' }
        $global:Fake.Checkpoints -contains 'task r b' | Should Be $true
        $global:Fake.Checkpoints.Count | Should Be 2
        ($global:Fake.Calls -join '; ') | Should Be 'checkpoint task r b (new); rename task r b -> task r b (old); rename task r b (new) -> task r b; remove task r b (old)'
    }
    It 'works the first time, with no old one' {
        Use-FakeHyperV -Checkpoints 'Clean'
        InModuleScope VmTest { Save-TestCheckpoint 'task r b' }
        @($global:Fake.Checkpoints) -join ',' | Should Be 'Clean,task r b'
    }
    It 'recovers a save that stopped after making the new one' {
        Use-FakeHyperV -Checkpoints 'Clean', 'task r b (new)'
        InModuleScope VmTest { Repair-TaskCheckpoint 'task r b' }
        @($global:Fake.Checkpoints) -join ',' | Should Be 'Clean,task r b'
    }
    It 'recovers a save that stopped after moving the old one aside' {
        Use-FakeHyperV -Checkpoints 'Clean', 'task r b (old)', 'task r b (new)'
        InModuleScope VmTest { Repair-TaskCheckpoint 'task r b' }
        @($global:Fake.Checkpoints) -join ',' | Should Be 'Clean,task r b'
        $global:Fake.Calls[0] | Should Be 'rename task r b (new) -> task r b'
    }
    It 'never deletes a leftover copy while the real one is missing' {
        Use-FakeHyperV -Checkpoints 'Clean', 'task r b (old)'
        InModuleScope VmTest { Repair-TaskCheckpoint 'task r b' }
        @($global:Fake.Checkpoints) -join ',' | Should Be 'Clean,task r b'
    }
    It "renames a first-version checkpoint to today's name" {
        Use-FakeHyperV -Checkpoints 'Clean', 'task QuickMail main'
        $t = Resolve-Task -Repo 'QuickMail' -Branch 'main'
        $global:PesterTask = $t
        InModuleScope VmTest { Repair-TaskCheckpoint $global:PesterTask.Checkpoint $global:PesterTask.Legacy }
        $global:Fake.Checkpoints -contains $t.Checkpoint | Should Be $true
        $global:Fake.Checkpoints -contains 'task QuickMail main' | Should Be $false
    }
}

Describe 'begin' {
    $env:VMTEST_STATE = Join-Path $TestDrive 'begin'

    It "starts a new task from Clean" {
        Use-FakeHyperV -Checkpoints 'Clean' -State 'Saved'
        Clear-VmTestLock
        Invoke-VmTestBegin -Repo 'r' -Branch 'b' | Should Match 'started from Clean'
        $global:Fake.Calls -contains 'restore Clean' | Should Be $true
        (Get-VmTestLock).repo | Should Be 'r'
    }
    It "restores the task's own checkpoint when it has one" {
        $t = Resolve-Task -Repo 'r' -Branch 'b'
        Use-FakeHyperV -Checkpoints 'Clean', $t.Checkpoint -State 'Saved'
        Clear-VmTestLock
        Invoke-VmTestBegin -Repo 'r' -Branch 'b' | Should Match "this task's checkpoint"
        $global:Fake.Calls -contains "restore $($t.Checkpoint)" | Should Be $true
    }
    foreach ($state in 'Running', 'Saved', 'Paused', 'PausedCritical', 'Off') {
        It "never restores over the task's own VM when it is $state" {
            Use-FakeHyperV -Checkpoints 'Clean' -State $state
            Set-VmTestLock -Task (Resolve-Task -Repo 'r' -Branch 'b') -Force
            Invoke-VmTestBegin -Repo 'r' -Branch 'b' | Out-Null
            @($global:Fake.Calls | Where-Object { $_ -like 'restore*' }).Count | Should Be 0
            (FakeVM).State | Should Be 'Running'
        }
    }
    It 'resumes a VM Hyper-V paused for want of disk space, even with too little memory to start another' {
        Use-FakePool -FreeGB 1 @{ $env:VMTEST_VM = (New-FakeVM -State 'PausedCritical') }
        Set-VmTestLock -Task (Resolve-Task -Repo 'r' -Branch 'b') -Force
        Invoke-VmTestBegin -Repo 'r' -Branch 'b' | Should Match 'the paused VM \(this task already had it\)'
        $global:Fake.Calls -contains 'resume' | Should Be $true
    }
    It 'turns on Standard checkpoints so open programs survive' {
        Use-FakeHyperV -Checkpoints 'Clean' -CheckpointType 'Production'
        Clear-VmTestLock
        Invoke-VmTestBegin -Repo 'r' -Branch 'b' | Out-Null
        $global:Fake.Calls -contains 'set Standard' | Should Be $true
    }
    It 'turns off automatic start, so a host reboot does not wake a parked VM' {
        Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM -Checkpoints 'Clean' -State 'Saved' -AutoStart 'StartIfRunning') }
        Clear-VmTestLock
        Invoke-VmTestBegin -Repo 'r' -Branch 'b' | Out-Null
        $global:Fake.Calls -contains 'set autostart Nothing' | Should Be $true
        (FakeVM).AutoStart | Should Be 'Nothing'
    }
    It 'turns automatic start off again after restoring a checkpoint taken with it on' {
        Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM -Checkpoints 'Clean' -State 'Saved' -CheckpointAutoStart 'StartIfRunning') }
        Clear-VmTestLock
        Invoke-VmTestBegin -Repo 'r' -Branch 'b' | Out-Null
        (FakeVM).AutoStart | Should Be 'Nothing'
        $calls = @($global:Fake.Calls)
        [array]::IndexOf($calls, 'set autostart Nothing') | Should BeGreaterThan ([array]::IndexOf($calls, 'restore Clean'))
    }
    It 'end leaves the freed VM saved with automatic start off, even from an old Clean' {
        Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM -Checkpoints 'Clean' -State 'Running' -CheckpointAutoStart 'StartIfRunning') }
        Set-VmTestLock -Task (Resolve-Task -Repo 'r' -Branch 'b') -Force
        Invoke-VmTestEnd -Repo 'r' -Branch 'b' | Out-Null
        (FakeVM).State | Should Be 'Saved'
        (FakeVM).AutoStart | Should Be 'Nothing'
    }
    It 'save turns automatic start off before taking the checkpoint' {
        Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM -Checkpoints 'Clean' -State 'Running' -AutoStart 'StartIfRunning') }
        $task = Resolve-Task -Repo 'r' -Branch 'b'
        Set-VmTestLock -Task $task -Force
        Invoke-VmTestSave -Repo 'r' -Branch 'b' | Out-Null
        $calls = @($global:Fake.Calls)
        [array]::IndexOf($calls, 'set autostart Nothing') | Should Not Be -1
        [array]::IndexOf($calls, 'set autostart Nothing') | Should BeLessThan ([array]::IndexOf($calls, "checkpoint $($task.Checkpoint) (new)"))
        (FakeVM).State | Should Be 'Saved'
    }
    It 'carries on with a warning when Hyper-V refuses to change automatic start' {
        Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM -Checkpoints 'Clean' -State 'Saved' -AutoStart 'StartIfRunning') }
        $global:Fake.AutoStartRefused = $true
        Clear-VmTestLock
        { Invoke-VmTestBegin -Repo 'r' -Branch 'b' -WarningAction SilentlyContinue | Out-Null } | Should Not Throw
        (FakeVM).State | Should Be 'Running'
    }
    It 'leaves automatic start alone when it is already off' {
        Use-FakeHyperV -Checkpoints 'Clean'
        Clear-VmTestLock
        Invoke-VmTestBegin -Repo 'r' -Branch 'b' | Out-Null
        @($global:Fake.Calls | Where-Object { $_ -like 'set autostart*' }).Count | Should Be 0
    }
    It 'refuses while another task has the VM, and leaves it alone' {
        Use-FakeHyperV -Checkpoints 'Clean'
        Set-VmTestLock -Task (Resolve-Task -Repo 'Other' -Branch 'work') -Force
        { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } | Should Throw 'is in use by Other / work'
        $global:Fake.Calls.Count | Should Be 0
        (Get-VmTestLock).repo | Should Be 'Other'
    }
    It 'says how to build the VM' {
        Mock -ModuleName VmTest Get-VM { $null }
        Clear-VmTestLock
        { Invoke-VmTestBegin -Repo 'r' -Branch 'b' } | Should Throw 'Build one with Hyper-V Manage'
    }
    It 'says how to make Clean, and takes no lock' {
        Use-FakeHyperV -Checkpoints @()
        Clear-VmTestLock
        { Invoke-VmTestBegin -Repo 'r' -Branch 'b' } | Should Throw "Run 'vmtest prepare'"
        Get-VmTestLock | Should BeNullOrEmpty
    }
    Clear-VmTestLock
    Remove-Item Env:\VMTEST_STATE
}

Describe 'save and end' {
    $env:VMTEST_STATE = Join-Path $TestDrive 'saveend'
    $mine = Resolve-Task -Repo 'Mine' -Branch 'x'

    It "save refuses when another task has the VM" {
        Use-FakeHyperV
        Set-VmTestLock -Task (Resolve-Task -Repo 'Other' -Branch 'work') -Force
        { Invoke-VmTestSave -Repo 'Mine' -Branch 'x' } | Should Throw "Mine / x doesn't hold a test VM"
        $global:Fake.Calls.Count | Should Be 0
    }
    It 'save keeps the state, parks the VM and frees it' {
        Use-FakeHyperV
        Set-VmTestLock -Task $mine -Force
        Invoke-VmTestSave -Repo 'Mine' -Branch 'x' | Out-Null
        $global:Fake.Checkpoints -contains $mine.Checkpoint | Should Be $true
        (FakeVM).State | Should Be 'Saved'
        Get-VmTestLock | Should BeNullOrEmpty
    }
    It "end from another task only drops its own checkpoint" {
        Use-FakeHyperV -Checkpoints 'Clean', $mine.Checkpoint
        Set-VmTestLock -Task (Resolve-Task -Repo 'Other' -Branch 'work') -Force
        Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' | Should Match 'held no test VM, so none was reset'
        $global:Fake.Checkpoints -contains $mine.Checkpoint | Should Be $false
        @($global:Fake.Calls | Where-Object { $_ -like 'restore*' }).Count | Should Be 0
        (Get-VmTestLock).repo | Should Be 'Other'
    }
    It 'end by the holder drops its checkpoint, goes back to Clean and frees the VM' {
        Use-FakeHyperV -Checkpoints 'Clean', $mine.Checkpoint
        Set-VmTestLock -Task $mine -Force
        Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' | Should Match "back to 'Clean' and freed it"
        $global:Fake.Checkpoints -contains $mine.Checkpoint | Should Be $false
        $global:Fake.Calls -contains 'restore Clean' | Should Be $true
        Get-VmTestLock | Should BeNullOrEmpty
    }
    Clear-VmTestLock
    Remove-Item Env:\VMTEST_STATE
}

Describe 'low disk space' {
    $env:VMTEST_STATE = Join-Path $TestDrive 'lowdisk'
    $mine = Resolve-Task -Repo 'Mine' -Branch 'x'
    $low = "^Low disk space: this PC has 12\.0 GB free where the test VMs' disks are"

    It 'begin and save still work, and say so after their answer' {
        Use-FakeHyperV; Clear-VmTestLock
        $global:Fake.FreeDisk = 12GB
        $out = @(Invoke-VmTestBegin -Repo 'Mine' -Branch 'x')
        $out.Count | Should Be 2
        $out[0] | Should Match 'is ready for Mine / x'
        $out[1] | Should Match $low
        $out = @(Invoke-VmTestSave -Repo 'Mine' -Branch 'x')
        $out.Count | Should Be 2
        $out[0] | Should Match 'and released it'
        $out[1] | Should Match $low
    }
    foreach ($case in @(@('there is room', 30GB), @('the free space is unknown', -1))) {
        It "say nothing about it when $($case[0])" {
            Use-FakeHyperV; Clear-VmTestLock
            $global:Fake.FreeDisk = $case[1]
            @(Invoke-VmTestBegin -Repo 'Mine' -Branch 'x').Count | Should Be 1
            @(Invoke-VmTestSave -Repo 'Mine' -Branch 'x').Count | Should Be 1
        }
    }
    It 'a begin or save that fails says so in its error' {
        Use-FakeHyperV; Clear-VmTestLock
        $global:Fake.FreeDisk = 12GB
        Set-VmTestLock -Task $mine -Force
        Mock -ModuleName VmTest Checkpoint-VM { throw 'There is not enough space on the disk.' }
        { Invoke-VmTestSave -Repo 'Mine' -Branch 'x' } | Should Throw 'There is not enough space on the disk. Low disk space: this PC has 12.0 GB free'
        (Get-VmTestLock).repo | Should Be 'Mine'
        Mock -ModuleName VmTest Wait-GuestSignedIn { throw 'It never signed in.' }
        { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } | Should Throw 'It never signed in. Low disk space: this PC has 12.0 GB free'
    }
    It 'every VM being busy is still an error that -Wait waits out' {
        Use-FakeHyperV
        $global:Fake.FreeDisk = 12GB
        Set-VmTestLock -Task (Resolve-Task -Repo 'Other' -Branch 'work') -Force
        $e = $null
        try { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } catch { $e = $_.Exception }
        $e.Data['vmtestBusy'] | Should Be $true
        $e.Message | Should Match 'is in use by Other / work.* Low disk space: this PC has 12\.0 GB free'
        InModuleScope VmTest {
            $e = $null
            try { Add-LowDiskNote { $b = New-BusyError 'held'; $b.Data['vmtestSameTask'] = $true; throw $b } } catch { $e = $_.Exception }
            $e.Data['vmtestSameTask'] | Should Be $true
        }
    }
    It 'status says in plain words that Hyper-V paused a VM, and what to do' {
        Use-FakeHyperV -State 'PausedCritical'
        $global:Fake.FreeDisk = 0
        Set-VmTestLock -Task $mine -Force
        $s = (Get-VmTestStatus) -join "`n"
        $s | Should Match "PausedCritical, in use by Mine / x"
        $s | Should Match "Hyper-V paused this VM because it couldn't use its disk, most often because the drive is full \(0\.0 GB free there now\)"
        $s | Should Match "Free up space there.*'vmtest cleanup'"
        $s | Should Match "then 'vmtest begin' from Mine / x resumes it"
        Clear-VmTestLock
        (Get-VmTestStatus) -join "`n" | Should Match "No task holds it, so the next 'vmtest begin' to take it puts it back to a checkpoint"
        Use-FakeHyperV -State 'Paused'
        (Get-VmTestStatus) -join "`n" | Should Not Match 'Hyper-V paused this VM'
    }
    Clear-VmTestLock
    Remove-Item Env:\VMTEST_STATE
}

Describe 'commands inside the VM' {
    $env:VMTEST_STATE = Join-Path $TestDrive 'inside'
    It 'need the task to hold the VM' {
        Use-FakeHyperV
        Clear-VmTestLock
        { Assert-TaskHasVM -Repo 'r' -Branch 'b' } | Should Throw "Run 'vmtest begin' first"
    }
    It 'need the VM to be running' {
        Use-FakeHyperV -State 'Saved'
        Set-VmTestLock -Task (Resolve-Task -Repo 'r' -Branch 'b') -Force
        { Assert-TaskHasVM -Repo 'r' -Branch 'b' } | Should Throw 'is Saved'
    }
    It 'run wants a command line or a script, not both and not neither' {
        { Invoke-VmTestRun } | Should Throw 'needs a command line'
        { Invoke-VmTestRun -Command 'x' -ScriptFile 'y.ps1' } | Should Throw 'not both'
    }
    It 'run keeps -Timeout inside what the agent can wait for' {
        { Invoke-VmTestRun -Command 'x' -Timeout 5400 } | Should Throw 'between 1 and 3600'
    }
    It 'run only takes .cmd, .bat or .ps1 files' {
        $f = Join-Path $TestDrive 'x.txt'; Set-Content $f 'x'
        { Invoke-VmTestRun -ScriptFile $f } | Should Throw '.cmd, .bat or .ps1'
    }
    Clear-VmTestLock
    Remove-Item Env:\VMTEST_STATE
}

Describe "the one rule for destroying a VM's state" {
    # Every command that reverts, remakes, resets or deletes a VM's state asks Get-DestroyVerdict.
    # Each row: who holds the VM, which task and session ask, and the answer without and with -Force.
    $env:VMTEST_STATE = Join-Path $TestDrive 'rule'
    $vmName = $env:VMTEST_VM
    $global:FakeProcs = @{ '1' = '2026-10-22T09:00:00'; '2' = '2026-10-22T10:00:00' }
    Mock -ModuleName VmTest Get-ProcessStartTime { $global:FakeProcs["$Id"] }
    $a = Resolve-NamedTask 'Mine' 'x' 'nvda'
    $b = Resolve-NamedTask 'Mine' 'x' 'jaws'
    function Use-Session($Id) {
        if ($Id) { $env:CLAUDE_PID = "$Id"; $env:CLAUDE_CODE_SESSION_ID = "session-$Id" }
        else { Remove-Item Env:\CLAUDE_PID, Env:\CLAUDE_CODE_SESSION_ID -ErrorAction SilentlyContinue }
    }
    # Holder: 'none' (free), a session id (1 and 2 open, 3 closed), 'terminal' (a lock that doesn't
    # say who), or 'remote' (a session on another PC this one can't check).
    function Set-Holder([string]$Holder, $Task) {
        Clear-VmTestLock -VMName $vmName
        if ($Holder -eq 'none') { return }
        if ($Holder -eq 'remote') {
            New-Item -ItemType Directory $env:VMTEST_STATE -Force | Out-Null
            @{ repo = $Task.Repo; branch = $Task.Branch; task = $Task.Name; checkpoint = $Task.Checkpoint; since = (Get-Date).ToString('s'); v = 3
                pid = 7; started = '2026-10-22T07:00:00'; session = 'session-7'; computer = 'OTHERPC' } | ConvertTo-Json | Set-Content (Join-Path $env:VMTEST_STATE 'lock.json')
            return
        }
        $global:FakeProcs['3'] = '2026-10-22T08:00:00'
        Use-Session $(if ($Holder -eq 'terminal') { $null } else { $Holder })
        Set-VmTestLock -Task $Task -VMName $vmName -Force
        $global:FakeProcs.Remove('3')
    }
    $cases = @(
        # holder, held for, asking session, asking task, allowed without -Force, with -Force, state lost
        @('none', $null, 2, 'a', $true, $true, $false),
        @('2', 'a', 2, 'a', $true, $true, $false),          # its own VM, this session
        @('terminal', 'a', 2, 'a', $true, $true, $false),   # its own VM, a lock that doesn't say who
        @('1', 'a', 2, 'a', $false, $false, $false),        # its own task, another open session
        @('3', 'a', 2, 'a', $true, $true, $true),           # its own task, a session that has closed
        @('2', 'b', 2, 'a', $false, $false, $false),        # this session's sibling job: never
        @('1', 'b', 2, 'a', $false, $false, $false),        # another task, an open session: never
        @('3', 'b', 2, 'a', $false, $true, $true),          # another task, closed: only with -Force
        @('terminal', 'b', 2, 'a', $false, $false, $false), # another task, can't tell: never
        @('remote', 'b', 2, 'a', $false, $false, $false),   # another PC's session it can't check: never
        @('remote', 'a', 2, 'a', $false, $false, $false),   # its own task, from another PC's open session
        @('3', 'b', 2, $null, $false, $true, $true),        # no task asking ('prepare -VM'), closed holder
        @('1', 'b', 2, $null, $false, $false, $false),      # no task asking, open holder
        @('1', 'b', 'terminal', 'a', $false, $false, $false), # the user's terminal, another task's open session
        @('1', 'a', 'terminal', 'a', $true, $true, $false)  # the user's terminal on its own task: as before
    )
    try {
        foreach ($c in $cases) {
            $heldFor = if ($c[1] -eq 'a') { $a } elseif ($c[1] -eq 'b') { $b }
            $asking = if ($c[3] -eq 'a') { $a }
            It ("held by '$($c[0])' for $(if ($c[1]) { $c[1] } else { 'nothing' }), asked by session '$($c[2])' for $(if ($c[3]) { $c[3] } else { 'no task' }): " +
                "$(if ($c[4]) { 'yes' } else { 'no' }) without -Force, $(if ($c[5]) { 'yes' } else { 'no' }) with it") {
                Set-Holder $c[0] $heldFor
                Use-Session $(if ($c[2] -eq 'terminal') { $null } else { $c[2] })
                $global:PesterRule = @{ VM = $vmName; Task = $asking }
                $plain = InModuleScope VmTest { Get-DestroyVerdict -VMName $global:PesterRule.VM -Task $global:PesterRule.Task }
                $forced = InModuleScope VmTest { Get-DestroyVerdict -VMName $global:PesterRule.VM -Task $global:PesterRule.Task -Force }
                $plain.Allowed | Should Be $c[4]
                $forced.Allowed | Should Be $c[5]
                if ($forced.Allowed) { $forced.Lost | Should Be $c[6] }
                if (-not $forced.Allowed) { $forced.Why | Should Match 'even with -Force' }
            }
        }
        It 'tells a session its own sibling job holds the VM, and never tells the user''s terminal that' {
            Set-Holder '2' $b
            Use-Session 2
            $global:PesterRule = @{ VM = $vmName; Task = $a }
            (InModuleScope VmTest { Get-DestroyVerdict -VMName $global:PesterRule.VM -Task $global:PesterRule.Task -Force }).Why | Should Match 'this same Claude session, for another of its jobs'
            Set-Holder '1' $b
            Use-Session $null
            $why = (InModuleScope VmTest { Get-DestroyVerdict -VMName $global:PesterRule.VM -Task $global:PesterRule.Task -Force }).Why
            $why | Should Match 'another Claude session that is still open \(session session-1'
            $why | Should Not Match 'same Claude session'
        }
    } finally {
        Use-Session $null
        Clear-VmTestLock -VMName $vmName
        Remove-Variable -Scope Global FakeProcs, PesterRule -ErrorAction SilentlyContinue
        Remove-Item Env:\VMTEST_STATE
    }
}

Describe 'prepare' {
    $env:VMTEST_STATE = Join-Path $TestDrive 'prepare'
    $poolBefore = $env:VMTEST_POOL
    $env:VMTEST_POOL = '1'
    $global:FakeProcs = @{ '1' = '2026-10-22T09:00:00'; '2' = '2026-10-22T10:00:00' }
    Mock -ModuleName VmTest Get-ProcessStartTime { $global:FakeProcs["$Id"] }
    function Use-Session([int]$Id) { $env:CLAUDE_PID = "$Id"; $env:CLAUDE_CODE_SESSION_ID = "session-$Id" }
    try {
    It "refuses while another task holds the VM, with -Force or without, and touches nothing" {
        Use-FakeHyperV
        Set-VmTestLock -Task (Resolve-Task -Repo 'Other' -Branch 'work') -Force
        { Invoke-VmTestPrepare -VM $env:VMTEST_VM -Repo 'r' -Branch 'b' } | Should Throw 'already has a Clean'
        { Invoke-VmTestPrepare -VM $env:VMTEST_VM -Repo 'r' -Branch 'b' -Force } | Should Throw "so it won't: '$env:VMTEST_VM' is held for Other / work"
        $global:Fake.Calls.Count | Should Be 0
        Clear-VmTestLock
    }
    It "for a named task that holds no VM here, stops instead of remaking the first VM" {
        Use-FakeHyperV
        Clear-VmTestLock
        { Invoke-VmTestPrepare -Repo 'r' -Branch 'b' -Force } | Should Throw 'holds no VM on this PC'
        $global:Fake.Calls.Count | Should Be 0
    }
    It "for the task worked out from the folder, stops too when that task holds no VM" {
        Use-FakeHyperV
        Clear-VmTestLock
        # The test runs inside a git checkout, so the folder names a task.
        { Invoke-VmTestPrepare -Force } | Should Throw 'holds no VM on this PC'
        $global:Fake.Calls.Count | Should Be 0
    }
    It "with -Force and no task at all, wants -VM rather than taking the first VM" {
        Use-FakeHyperV
        Clear-VmTestLock
        Push-Location $TestDrive
        try { { Invoke-VmTestPrepare -Force } | Should Throw 'give -VM' } finally { Pop-Location }
        $global:Fake.Calls.Count | Should Be 0
    }
    It "won't touch a VM outside the pool, whatever -VM says" {
        Use-FakeHyperV
        Clear-VmTestLock
        { Invoke-VmTestPrepare -VM 'SomeOtherVM' -Force } | Should Throw "'SomeOtherVM' isn't one of the pool's test VMs"
        { Invoke-VmTestPrepare -VM 'SomeOtherVM' } | Should Throw "isn't one of the pool's test VMs"
        $global:Fake.Calls.Count | Should Be 0
    }
    It "won't take a VM from another session that is still open, even with -Force" {
        Use-FakeHyperV
        try {
            Use-Session 1
            Set-VmTestLock -Task (Resolve-Task -Repo 'Other' -Branch 'work') -Force
            Use-Session 2
            { Invoke-VmTestPrepare -VM $env:VMTEST_VM -Force } | Should Throw 'another Claude session that is still open'
            $global:Fake.Calls.Count | Should Be 0
            (Get-VmTestLock).repo | Should Be 'Other'
        } finally { Remove-Item Env:\CLAUDE_PID, Env:\CLAUDE_CODE_SESSION_ID -ErrorAction SilentlyContinue; Clear-VmTestLock }
    }
    It "won't remake a VM this same session holds for a sibling named task, even with -Force" {
        Use-FakeHyperV
        try {
            Use-Session 1
            Set-VmTestLock -Task (Resolve-NamedTask 'Mine' 'x' 'jaws') -Force
            $env:VMTEST_TASK = 'nvda'
            try {
                { Invoke-VmTestPrepare -VM $env:VMTEST_VM -Repo 'Mine' -Branch 'x' -Force } | Should Throw 'this same Claude session, for another of its jobs'
            } finally { Remove-Item Env:\VMTEST_TASK }
            { Invoke-VmTestPrepare -VM $env:VMTEST_VM -Repo 'Mine' -Branch 'x' -Force } | Should Throw 'this same Claude session, for another of its jobs'
            $global:Fake.Calls.Count | Should Be 0
            (Get-VmTestLock).task | Should Be 'jaws'
        } finally { Remove-Item Env:\CLAUDE_PID, Env:\CLAUDE_CODE_SESSION_ID -ErrorAction SilentlyContinue; Clear-VmTestLock }
    }
    It "with -VM, refuses a VM other than the one the task holds" {
        Use-FakeHyperV
        $env:VMTEST_POOL = '2'
        try {
            Set-VmTestLock -Task (Resolve-Task -Repo 'Mine' -Branch 'x') -VMName "$env:VMTEST_VM-2" -Force
            { Invoke-VmTestPrepare -VM $env:VMTEST_VM -Repo 'Mine' -Branch 'x' -Force } | Should Throw "holds '$env:VMTEST_VM-2', not '$env:VMTEST_VM'"
            $global:Fake.Calls.Count | Should Be 0
        } finally { Clear-VmTestLock -VMName "$env:VMTEST_VM-2"; $env:VMTEST_POOL = '1' }
    }
    } finally {
        if ($null -eq $poolBefore) { Remove-Item Env:\VMTEST_POOL -ErrorAction SilentlyContinue } else { $env:VMTEST_POOL = $poolBefore }
        Remove-Variable -Scope Global FakeProcs -ErrorAction SilentlyContinue
    }
    It 'refuses to replace Clean without -Force' {
        Use-FakeHyperV
        Clear-VmTestLock
        { Invoke-VmTestPrepare } | Should Throw 'already has a Clean checkpoint'
    }
    Clear-VmTestLock
    Remove-Item Env:\VMTEST_STATE
}

Describe 'the pool' {
    $env:VMTEST_STATE = Join-Path $TestDrive 'pool'
    $first = $env:VMTEST_VM
    $mine = Resolve-Task -Repo 'Mine' -Branch 'x'
    $other = Resolve-Task -Repo 'Other' -Branch 'work'
    $third = Resolve-Task -Repo 'Third' -Branch 'y'
    function Reset-Locks { foreach ($n in $first, $second) { Clear-VmTestLock -VMName $n } }
    # Make a task's lock on a VM look as if it was taken this many minutes ago.
    function Set-HeldSince([string]$VMName, $Task, [int]$MinutesAgo) {
        Set-VmTestLock -Task $Task -VMName $VMName -Force
        $p = Join-Path $env:VMTEST_STATE $(if ($VMName -eq $first) { 'lock.json' } else { "lock-$VMName.json" })
        $l = Get-Content $p -Raw | ConvertFrom-Json
        $l.since = (Get-Date).AddMinutes(-$MinutesAgo).ToString('s')
        $l | ConvertTo-Json | Set-Content $p
    }

    Context 'naming' {
        It 'is the first VM and numbered copies for a count' {
            $env:VMTEST_POOL = '3'
            (Get-PoolNames) -join ',' | Should Be "$first,$first-2,$first-3"
            $env:VMTEST_POOL = '1'
        }
        It 'takes a list of names, the first one first' {
            $env:VMTEST_POOL = 'A, B;C'
            (Get-PoolNames) -join ',' | Should Be 'A,B,C'
            $env:VMTEST_POOL = '1'
        }
        It 'never has fewer than one' {
            $env:VMTEST_POOL = '0'
            (Get-PoolNames) -join ',' | Should Be $first
            $env:VMTEST_POOL = '1'
        }
        foreach ($case in @(@(16, 8, 1), @(24, 8, 2), @(32, 12, 3), @(64, 32, 3), @(64, 4, 1))) {
            It "defaults to $($case[2]) on a PC with $($case[0]) GB and $($case[1]) processors" {
                $global:PesterCase = $case
                Mock -ModuleName VmTest Get-CimInstance { [pscustomobject]@{ TotalPhysicalMemory = $global:PesterCase[0] * 1GB; NumberOfLogicalProcessors = $global:PesterCase[1] } }
                InModuleScope VmTest { Get-DefaultPoolSize } | Should Be $case[2]
            }
        }
        It "keeps the first VM's lock in lock.json, so a task that held it before the pool still holds it" {
            New-Item -ItemType Directory $env:VMTEST_STATE -Force | Out-Null
            @{ repo = 'Mine'; branch = 'x'; checkpoint = $mine.Checkpoint; since = (Get-Date).ToString('s') } | ConvertTo-Json |
                Set-Content (Join-Path $env:VMTEST_STATE 'lock.json')
            $env:VMTEST_POOL = '2'
            Find-TaskVM $mine | Should Be $first
            Clear-VmTestLock -VMName $first
        }
        It 'gives Windows in a copy a name it accepts' {
            InModuleScope VmTest { ConvertTo-ComputerName 'ClaudeTesting-2' } | Should Be 'ClaudeTesting-2'
            (InModuleScope VmTest { ConvertTo-ComputerName 'A very long VM name 2' }).Length -le 15 | Should Be $true
        }
    }

    $env:VMTEST_POOL = '2'
    function Use-TwoVMs([string[]]$FirstCheckpoints = @('Clean'), [string[]]$SecondCheckpoints = @('Clean'), [double]$FreeGB = 64) {
        Use-FakePool -FreeGB $FreeGB @{ $first = (New-FakeVM -Checkpoints $FirstCheckpoints -State 'Running'); $second = (New-FakeVM -Checkpoints $SecondCheckpoints) }
    }

    It 'gives a second task the free VM while the first is in use' {
        Use-TwoVMs; Reset-Locks
        Set-HeldSince $first $other 5
        Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match "'$second' is ready for Mine / x, started from Clean"
        Find-TaskVM $mine | Should Be $second
        (Get-VmTestLock -VMName $first).repo | Should Be 'Other'
        @(Get-AllCalls | Where-Object { $_ -like "${first}:*" }).Count | Should Be 0
    }
    It "prefers the free VM that has this task's checkpoint" {
        Use-TwoVMs -SecondCheckpoints 'Clean', $mine.Checkpoint; Reset-Locks
        Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match "'$second' .* this task's checkpoint"
        (FakeVM $second).Calls -contains "restore $($mine.Checkpoint)" | Should Be $true
    }
    It "starts from Clean elsewhere when its checkpoint's VM is busy, says so, and save drops the older copy" {
        Use-TwoVMs -FirstCheckpoints 'Clean', $mine.Checkpoint; Reset-Locks
        Set-HeldSince $first $other 5
        Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match "checkpoint is on '$first', which is busy, so this started from Clean"
        Invoke-VmTestSave -Repo 'Mine' -Branch 'x' | Out-Null
        (FakeVM $second).Checkpoints -contains $mine.Checkpoint | Should Be $true
        (FakeVM $first).Checkpoints -contains $mine.Checkpoint | Should Be $false
        (Get-VmTestLock -VMName $first).repo | Should Be 'Other'
    }
    It 'says who holds every VM when all are busy, as an error -Wait waits out, and touches nothing' {
        Use-TwoVMs; Reset-Locks
        Set-HeldSince $first $other 5
        Set-HeldSince $second $third 10
        $err = $null
        try { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } catch { $err = $_ }
        $err.Exception.Message | Should Match "'$first' is in use by Other / work"
        $err.Exception.Message | Should Match "'$second' is in use by Third / y .* last used 10 minutes ago"
        $err.Exception.Message | Should Match "If '$second' is still idle at"
        $err.Exception.Data['vmtestBusy'] | Should Be $true
        @(Get-AllCalls).Count | Should Be 0
    }
    It 'saves an idle task for it and takes its VM when none is free' {
        Use-TwoVMs; Reset-Locks
        Set-HeldSince $first $other 5
        Set-HeldSince $second $third 200
        Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match 'Third / y had held it unused for 3 hours 20 minutes, so its state was saved first'
        (FakeVM $second).Checkpoints -contains $third.Checkpoint | Should Be $true
        Find-TaskVM $mine | Should Be $second
        Find-TaskVM $third | Should BeNullOrEmpty
        (Get-VmTestLock -VMName $first).repo | Should Be 'Other'
    }
    It 'counts a recent command, not just when the VM was taken' {
        Reset-Locks
        Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM -State 'Running') }
        Set-HeldSince $first $other 300
        Set-HeldSince $second $third 300
        Assert-TaskHasVM -Repo 'Other' -Branch 'work'
        Assert-TaskHasVM -Repo 'Third' -Branch 'y'
        { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } | Should Throw 'last used under a minute ago'
    }
    It 'ignores a note of use from a task that no longer holds the VM' {
        Use-TwoVMs; Reset-Locks
        Set-HeldSince $second $third 300
        InModuleScope VmTest { Set-TaskActivity -Task (Resolve-Task -Repo 'Gone' -Branch 'z') -VMName "$env:VMTEST_VM-2" }
        InModuleScope VmTest { Test-LockStale (Get-VmTestLock "$env:VMTEST_VM-2") } | Should Be $true
    }
    It 'never takes an idle VM when VMTEST_STALE_MINUTES is 0' {
        Use-TwoVMs; Reset-Locks
        Set-HeldSince $first $other 500
        Set-HeldSince $second $third 500
        $env:VMTEST_STALE_MINUTES = '0'
        try { { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } | Should Throw 'is in use by' }
        finally { Remove-Item Env:\VMTEST_STALE_MINUTES }
    }
    It "takes an idle VM that has this task's checkpoint before a free one without it" {
        Use-TwoVMs -FirstCheckpoints 'Clean', $mine.Checkpoint; Reset-Locks
        Set-HeldSince $first $other 300
        Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match "'$first' .* this task's checkpoint"
        (FakeVM $first).Checkpoints -contains $other.Checkpoint | Should Be $true
    }
    It "won't start a VM without the memory for it, and says so" {
        Use-TwoVMs -FreeGB 5; Reset-Locks
        Set-HeldSince $first $other 5
        $err = $null
        try { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } catch { $err = $_ }
        $err.Exception.Message | Should Match "'$second' is free, but this PC has 5.0 GB of memory free and starting one needs 8.0 GB"
        $err.Exception.Data['vmtestBusy'] | Should Be $true
        @(Get-AllCalls).Count | Should Be 0
    }
    It "with -Force still won't take a VM whose holder can't be shown to have closed" {
        Use-TwoVMs; Reset-Locks
        Set-HeldSince $first $other 5
        Set-HeldSince $second $third 30
        { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' -Force } | Should Throw '-Force only takes a VM from a session that has closed'
        @(Get-AllCalls).Count | Should Be 0
        (Get-VmTestLock -VMName $second).repo | Should Be 'Third'
    }
    It 'gives the VM asked for with -VM, and refuses one that is not in the pool' {
        Use-TwoVMs; Reset-Locks
        Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' -VM $second | Should Match "'$second' is ready"
        Reset-Locks
        { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' -VM 'nope' } | Should Throw "'nope' isn't one of the test VMs"
    }
    It 'skips a VM that has no Clean yet (still being made)' {
        Use-TwoVMs -SecondCheckpoints @(); Reset-Locks
        Set-HeldSince $first $other 5
        { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } | Should Throw "'$first' is in use by Other / work"
    }
    It 'carries on with the VM this task holds, whichever it is' {
        Use-TwoVMs; Reset-Locks
        Set-HeldSince $second $mine 5
        Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match "'$second' .* where this task left it"
        @(Get-AllCalls | Where-Object { $_ -like '*restore*' }).Count | Should Be 0
    }
    It 'waits with -WaitSeconds until a VM is free' {
        Use-TwoVMs; Reset-Locks
        Set-HeldSince $first $other 5
        Set-HeldSince $second $third 5
        Mock -ModuleName VmTest Start-Sleep { Clear-VmTestLock -VMName "$env:VMTEST_VM-2" }
        Mock -ModuleName VmTest Write-Host {}
        Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' -WaitSeconds 60 | Should Match "'$second' is ready"
        Assert-MockCalled -ModuleName VmTest Start-Sleep -Times 1 -Exactly
    }
    It 'commands work on the VM the task holds' {
        Reset-Locks
        Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM -State 'Running') }
        Set-HeldSince $second $mine 5
        Assert-TaskHasVM -Repo 'Mine' -Branch 'x'
        InModuleScope VmTest { Get-VMName } | Should Be $second
    }
    It 'end drops the checkpoint from every VM but resets only the one this task holds' {
        Use-TwoVMs -FirstCheckpoints 'Clean', $mine.Checkpoint -SecondCheckpoints 'Clean', $mine.Checkpoint; Reset-Locks
        Set-HeldSince $first $other 5
        Set-HeldSince $second $mine 5
        Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' | Should Match "Put '$second' back to 'Clean'"
        (FakeVM $first).Checkpoints -contains $mine.Checkpoint | Should Be $false
        (FakeVM $second).Checkpoints -contains $mine.Checkpoint | Should Be $false
        @((FakeVM $first).Calls | Where-Object { $_ -like 'restore*' }).Count | Should Be 0
        (Get-VmTestLock -VMName $first).repo | Should Be 'Other'
        Get-VmTestLock -VMName $second | Should BeNullOrEmpty
    }
    It 'status lists each VM, who holds it, and the ones not made yet' {
        $env:VMTEST_POOL = '3'
        Use-TwoVMs; Reset-Locks
        Set-HeldSince $second $third 300
        $s = (Get-VmTestStatus) -join "`n"
        $s | Should Match "'$first': Running, free"
        $s | Should Match "'$second': Saved, in use by Third / y .* idle long enough"
        $s | Should Match "'$first-3': not made yet"
        $env:VMTEST_POOL = '2'
    }
    It "says when -VM starts from Clean while this task's checkpoint is on another VM" {
        Use-TwoVMs -FirstCheckpoints 'Clean', $mine.Checkpoint; Reset-Locks
        Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' -VM $second | Should Match "checkpoint is on '$first'"
    }
    It "never takes a lock from before the pool for idle, until its task's first command notes a use" {
        Use-TwoVMs; Reset-Locks
        New-Item -ItemType Directory $env:VMTEST_STATE -Force | Out-Null
        @{ repo = 'Other'; branch = 'work'; checkpoint = $other.Checkpoint; since = (Get-Date).AddHours(-5).ToString('s') } | ConvertTo-Json |
            Set-Content (Join-Path $env:VMTEST_STATE 'lock.json')
        InModuleScope VmTest { Test-LockStale (Get-VmTestLock $env:VMTEST_VM) } | Should Be $false
    }
    It "end -VM refuses a VM outside the pool, and -Force won't reset a VM whose holder can't be shown to have closed" {
        Use-TwoVMs; Reset-Locks
        { Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' -VM 'SomeoneElsesVM' -Force } | Should Throw "isn't one of the pool's test VMs"
        Set-HeldSince $second $other 5
        { Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' -VM $second -Force } | Should Throw "can't be shown to have closed"
        @(Get-AllCalls).Count | Should Be 0
        (Get-VmTestLock -VMName $second).repo | Should Be 'Other'
    }
    It 'end -Force without -VM never resets some VM by default' {
        Use-TwoVMs; Reset-Locks
        { Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' -Force } | Should Throw 'Name the VM to reset with -VM'
        @(Get-AllCalls).Count | Should Be 0
    }
    Context 'Claude sessions' {
        # Fake Claude processes: process id -> start time. Process 1, 2 and 4 are open; 3 has closed.
        $global:FakeProcs = @{ '1' = '2026-10-22T09:00:00'; '2' = '2026-10-22T10:00:00'; '4' = '2026-10-22T11:00:00' }
        Mock -ModuleName VmTest Get-ProcessStartTime { $global:FakeProcs["$Id"] }
        function Use-Session([int]$Id) { $env:CLAUDE_PID = "$Id"; $env:CLAUDE_CODE_SESSION_ID = "session-$Id" }
        function Set-HeldBy([int]$Id, [string]$VMName, $Task, [int]$MinutesAgo) {
            $global:FakeProcs['3'] = '2026-10-22T08:00:00'   # open while it takes the lock, closed after
            Use-Session $Id
            Set-HeldSince $VMName $Task $MinutesAgo
            $global:FakeProcs.Remove('3')
        }
        try {

        It 'a lock records the session that took it' {
            Use-TwoVMs; Reset-Locks
            Use-Session 1
            Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Out-Null
            $l = Get-VmTestLock -VMName $first
            $l.pid | Should Be 1
            $l.started | Should Be '2026-10-22T09:00:00'
            $l.session | Should Be 'session-1'
        }
        It "never takes an open session's VM after two hours idle, and says when it would" {
            Use-TwoVMs; Reset-Locks
            Set-HeldBy 1 $first $other 300
            Set-HeldBy 2 $second $third 200
            Use-Session 4
            $err = $null
            try { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } catch { $err = $_ }
            $err.Exception.Data['vmtestBusy'] | Should Be $true
            $err.Exception.Message | Should Match "If '$first' is still idle at"
            @(Get-AllCalls).Count | Should Be 0
        }
        It "takes an open session's VM once it has been idle for VMTEST_OPEN_STALE_MINUTES" {
            Use-TwoVMs; Reset-Locks
            Set-HeldBy 1 $first $other 5
            Set-HeldBy 2 $second $third 500
            Use-Session 4
            Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match 'Third / y had held it unused for 8 hours 20 minutes'
        }
        It 'never takes an open session''s VM when VMTEST_OPEN_STALE_MINUTES is 0' {
            Use-TwoVMs; Reset-Locks
            Set-HeldBy 1 $first $other 5000
            Set-HeldBy 2 $second $third 5000
            $env:VMTEST_OPEN_STALE_MINUTES = '0'
            Use-Session 4
            try { { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } | Should Throw 'is in use by' }
            finally { Remove-Item Env:\VMTEST_OPEN_STALE_MINUTES }
        }
        It "takes a closed session's VM after two hours idle" {
            Use-TwoVMs; Reset-Locks
            Set-HeldBy 1 $first $other 5
            Set-HeldBy 3 $second $third 130
            Use-Session 2
            Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match 'Third / y had held it unused for 2 hours 10 minutes'
        }
        It 'keeps another open session on the same repo and branch out, and touches nothing' {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM -Checkpoints 'Clean', $mine.Checkpoint) }
            Set-HeldBy 1 $first $mine 5
            Use-Session 2
            $err = $null
            try { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } catch { $err = $_ }
            $err.Exception.Message | Should Match 'another Claude session that is still open \(session session-1'
            $err.Exception.Data['vmtestBusy'] | Should Be $true
            { Assert-TaskHasVM -Repo 'Mine' -Branch 'x' } | Should Throw 'another Claude session that is still open'
            { Invoke-VmTestSave -Repo 'Mine' -Branch 'x' } | Should Throw 'another Claude session that is still open'
            { Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' } | Should Throw 'another Claude session that is still open'
            @(Get-AllCalls).Count | Should Be 0
            (FakeVM $second).Checkpoints -contains $mine.Checkpoint | Should Be $true
            (Get-VmTestLock -VMName $first).pid | Should Be 1
        }
        It 'the session holding the VM carries on as before' {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Set-HeldBy 1 $first $mine 5
            Use-Session 1
            { Assert-TaskHasVM -Repo 'Mine' -Branch 'x' } | Should Not Throw
            Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Not Match 'took it over'
        }
        It 'takes over its own task from a session that has closed, without restoring over it' {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Set-HeldBy 3 $first $mine 5
            Use-Session 2
            Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match "'$first' .* took it over from a session that has closed"
            @(Get-AllCalls | Where-Object { $_ -like '*restore*' }).Count | Should Be 0
            (Get-VmTestLock -VMName $first).pid | Should Be 2
            { Assert-TaskHasVM -Repo 'Mine' -Branch 'x' } | Should Not Throw
        }
        It 'takes over its own task from an open session once that has left it idle' {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Set-HeldBy 1 $first $mine 500
            Use-Session 2
            Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match 'took it over from an open session that left it unused for 8 hours 20 minutes'
        }
        It 'lets anyone on the task use a lock that does not say which session holds it' {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Remove-Item Env:\CLAUDE_PID -ErrorAction SilentlyContinue
            Set-HeldSince $first $mine 5
            Use-Session 2
            { Assert-TaskHasVM -Repo 'Mine' -Branch 'x' } | Should Not Throw
        }
        It 'tells a task whose VM was taken while idle what happened, until it begins again' {
            Use-TwoVMs; Reset-Locks
            Set-HeldBy 1 $first $other 5
            Set-HeldBy 3 $second $third 200
            Use-Session 2
            Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Out-Null
            Use-Session 1
            $err = $null
            try { Assert-TaskHasVM -Repo 'Third' -Branch 'y' } catch { $err = $_ }
            $err.Exception.Message | Should Match "Third / y doesn't hold a test VM. '$second' sat unused, so at .* it was saved for this task and given to Mine / x. Nothing was lost."
        }
        It 'tells a task its unsaved state went when -Force took its VM' {
            Use-TwoVMs; Reset-Locks
            Set-HeldBy 1 $first $other 5
            Set-HeldBy 3 $second $third 30
            Use-Session 2
            Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' -Force | Should Match 'taken from Third / y'
            $err = $null
            try { Assert-TaskHasVM -Repo 'Third' -Branch 'y' } catch { $err = $_ }
            $err.Exception.Message | Should Match "Mine / x took '$second' with -Force, so this task's unsaved state there is lost"
        }
        It 'clears the note once the task begins again' {
            Use-TwoVMs; Reset-Locks
            Set-HeldBy 1 $first $other 5
            Set-HeldBy 3 $second $third 200
            Use-Session 2
            Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Out-Null
            Invoke-VmTestSave -Repo 'Mine' -Branch 'x' | Out-Null
            Invoke-VmTestBegin -Repo 'Third' -Branch 'y' | Out-Null
            Invoke-VmTestSave -Repo 'Third' -Branch 'y' | Out-Null
            { Assert-TaskHasVM -Repo 'Third' -Branch 'y' } | Should Throw "Third / y doesn't hold a test VM. Run 'vmtest begin' first"
        }
        It 'tells a session asking about the wrong task which VM it does hold' {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Set-HeldBy 2 $first $mine 5
            Use-Session 2
            $err = $null
            try { Assert-TaskHasVM -Repo 'TheWorkBench' -Branch 'main' } catch { $err = $_ }
            $err.Exception.Message | Should Match "This session holds '$first' for Mine / x. vmtest takes the task from the folder it runs in"
            $err.Exception.Message | Should Match "Don't run 'vmtest begin' here"
            $err.Exception.Message | Should Not Match 'Run .vmtest begin. first'
            Use-Session 1
            $err = $null
            try { Assert-TaskHasVM -Repo 'TheWorkBench' -Branch 'main' } catch { $err = $_ }
            $err.Exception.Message | Should Not Match 'This session holds'
        }
        It 'status says whether the holding session is open' {
            Use-TwoVMs; Reset-Locks
            Set-HeldBy 1 $first $other 5
            Set-HeldBy 3 $second $third 5
            $s = (Get-VmTestStatus) -join "`n"
            $s | Should Match "'$first': Running, in use by Other / work since .* ago, by a Claude session that is open"
            $s | Should Match "'$second': Saved, in use by Third / y since .* ago, by a Claude session that has closed"
        }
        It "end -Force resets another task's VM only once its session has closed, and tells that task" {
            Use-TwoVMs; Reset-Locks
            Set-HeldBy 1 $second $other 5
            Use-Session 2
            { Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' -VM $second -Force } | Should Throw 'another Claude session that is still open'
            @(Get-AllCalls).Count | Should Be 0
            Set-HeldBy 3 $second $other 5
            Use-Session 2
            { Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' -VM $second } | Should Not Throw
            (Get-VmTestLock -VMName $second).repo | Should Be 'Other'
            Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' -VM $second -Force | Should Match 'in use by Other / work, whose unsaved state is lost'
            Use-Session 1
            $err = $null
            try { Assert-TaskHasVM -Repo 'Other' -Branch 'work' } catch { $err = $_ }
            $err.Exception.Message | Should Match "Mine / x took '$second' with -Force"
        }
        It "won't give a session a second VM when it runs begin from the wrong folder" {
            Use-TwoVMs; Reset-Locks
            Set-HeldBy 2 $first $mine 5
            Use-Session 2
            { Invoke-VmTestBegin -Repo 'TheWorkBench' -Branch 'main' } | Should Throw "This session already holds '$first' for Mine / x, and this is TheWorkBench / main"
            @(Get-AllCalls).Count | Should Be 0
            Get-VmTestLock -VMName $second | Should BeNullOrEmpty
        }
        It 'gives one session a second VM for a named task, and each name finds its own VM' {
            Use-TwoVMs; Reset-Locks
            Use-Session 2
            Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Out-Null
            $env:VMTEST_TASK = 'nvda'
            try {
                Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match "'$second' is ready for Mine / x \(task nvda\)"
                (Get-VmTestLock -VMName $second).task | Should Be 'nvda'
                Assert-TaskHasVM -Repo 'Mine' -Branch 'x'
                InModuleScope VmTest { $script:CurrentVM } | Should Be $second
            } finally { Remove-Item Env:\VMTEST_TASK }
            Assert-TaskHasVM -Repo 'Mine' -Branch 'x'
            InModuleScope VmTest { $script:CurrentVM } | Should Be $first
            (Get-VmTestLock -VMName $first).PSObject.Properties['task'] | Should BeNullOrEmpty
        }
        It "lets a session's own unnamed task begin while its subagents hold VMs for named jobs" {
            Use-TwoVMs; Reset-Locks
            Set-HeldBy 2 $second (Resolve-NamedTask 'Mine' 'x' 'nvda') 5
            Use-Session 2
            Invoke-VmTestBegin -Repo 'Other' -Branch 'work' | Should Match "'$first' is ready for Other / work"
        }
        It 'still keeps another session off a named task it holds' {
            Use-TwoVMs; Reset-Locks
            $named = Resolve-NamedTask 'Mine' 'x' 'jaws'
            Set-HeldBy 1 $first $named 5
            Use-Session 2
            $env:VMTEST_TASK = 'jaws'
            try {
                $err = $null
                try { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } catch { $err = $_ }
                $err.Exception.Message | Should Match "held for Mine / x \(task jaws\) by another Claude session that is still open"
                { Assert-TaskHasVM -Repo 'Mine' -Branch 'x' } | Should Throw 'another Claude session that is still open'
            } finally { Remove-Item Env:\VMTEST_TASK }
            Get-VmTestLock -VMName $second | Should BeNullOrEmpty
        }
        It "tells a job that forgot its -Task which VMs the session holds" {
            Use-TwoVMs; Reset-Locks
            $named = Resolve-NamedTask 'Mine' 'x' 'jaws'
            Set-HeldBy 2 $first $named 5
            Use-Session 2
            $err = $null
            try { Assert-TaskHasVM -Repo 'Mine' -Branch 'x' } catch { $err = $_ }
            $err.Exception.Message | Should Match "This session holds '$first' for Mine / x \(task jaws\)"
            $err.Exception.Message | Should Match 'own name with -Task'
        }
        It 'a lock from before sessions is claimed by the session that carries on with it' {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            New-Item -ItemType Directory $env:VMTEST_STATE -Force | Out-Null
            @{ repo = 'Mine'; branch = 'x'; checkpoint = $mine.Checkpoint; since = (Get-Date).AddMinutes(-5).ToString('s'); v = 2 } | ConvertTo-Json |
                Set-Content (Join-Path $env:VMTEST_STATE 'lock.json')
            Use-Session 2
            Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Not Match 'took it over'
            (Get-VmTestLock -VMName $first).pid | Should Be 2
            Use-Session 1
            { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } | Should Throw 'another Claude session that is still open'
        }
        It 'counts a session as closed when its process id now belongs to a newer process' {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Set-HeldBy 1 $first $mine 5
            $global:FakeProcs['1'] = '2026-10-22T12:00:00'
            try { InModuleScope VmTest { Test-HolderOpen (Get-VmTestLock $env:VMTEST_VM) } | Should Be $false }
            finally { $global:FakeProcs['1'] = '2026-10-22T09:00:00' }
        }
        It "counts a session as open when its process exists but its start time can't be read" {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Set-HeldBy 1 $first $mine 5
            $global:FakeProcs['1'] = 'unknown'
            try { InModuleScope VmTest { Test-HolderOpen (Get-VmTestLock $env:VMTEST_VM) } | Should Be $true }
            finally { $global:FakeProcs['1'] = '2026-10-22T09:00:00' }
        }
        It "begin -Force doesn't take its own task's VM from another session that is still open" {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Set-HeldBy 1 $first $mine 5
            Use-Session 2
            { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' -Force } | Should Throw 'another Claude session that is still open'
            @(Get-AllCalls).Count | Should Be 0
            (Get-VmTestLock -VMName $first).pid | Should Be 1
        }
        It "end, with -Force and -VM or without, never resets another open session's VM on this task" {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Set-HeldBy 1 $first $mine 5
            Use-Session 2
            { Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' -Force } | Should Throw 'another Claude session that is still open'
            { Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' -Force -VM $first } | Should Throw 'another Claude session that is still open'
            @(Get-AllCalls).Count | Should Be 0
            (Get-VmTestLock -VMName $first).pid | Should Be 1
        }
        It "end resets its own task's VM from a session that has closed, without -Force" {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Set-HeldBy 3 $first $mine 5
            Use-Session 2
            Invoke-VmTestEnd -Repo 'Mine' -Branch 'x' | Should Match "Put '$first' back to 'Clean'"
            Get-VmTestLock -VMName $first | Should BeNullOrEmpty
        }
        It 'save works from another session once the holder has closed' {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Set-HeldBy 3 $first $mine 5
            Use-Session 2
            Invoke-VmTestSave -Repo 'Mine' -Branch 'x' | Should Match 'and released it'
            Get-VmTestLock -VMName $first | Should BeNullOrEmpty
        }
        It "lets the user's own terminal (outside Claude Code) use a VM an open session holds" {
            Reset-Locks
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM) }
            Set-HeldBy 1 $first $mine 5
            Remove-Item Env:\CLAUDE_PID, Env:\CLAUDE_CODE_SESSION_ID
            { Assert-TaskHasVM -Repo 'Mine' -Branch 'x' } | Should Not Throw
            Invoke-VmTestSave -Repo 'Mine' -Branch 'x' | Should Match 'and released it'
        }
        } finally {
            Remove-Item Env:\CLAUDE_PID, Env:\CLAUDE_CODE_SESSION_ID -ErrorAction SilentlyContinue
            Remove-Variable -Scope Global FakeProcs -ErrorAction SilentlyContinue
        }
    }
    It 'shows the time a VM was taken in a form that reads aloud well' {
        $t = (Get-Date).Date.AddHours(15).AddMinutes(4).ToString('s')
        $global:PesterTime = $t
        InModuleScope VmTest { Format-Since $global:PesterTime } | Should Be (Get-Date $t).ToString('h:mm tt')
    }
    Reset-Locks
    $env:VMTEST_POOL = '1'
    Remove-Item Env:\VMTEST_STATE
}

Describe 'cleanup' {
    $env:VMTEST_STATE = Join-Path $TestDrive 'cleanup'
    $env:VMTEST_POOL = '2'
    $first = $env:VMTEST_VM
    $done = Resolve-Task -Repo 'Proj' -Branch 'merged'
    $open = Resolve-Task -Repo 'Proj' -Branch 'open'
    Mock -ModuleName VmTest Get-VmDiskFreeBytes { [int64]100GB }

    Context 'on the PC with the VMs' {
        function Use-CleanupPool {
            Use-FakePool -FreeGB 64 @{
                $first  = (New-FakeVM -Checkpoints 'Clean', $done.Checkpoint, 'Before the screen reader update' -State 'Saved')
                $second = (New-FakeVM -Checkpoints 'Clean', $open.Checkpoint -State 'Running')
            }
            foreach ($n in $first, $second) { Clear-VmTestLock -VMName $n }
        }
        # Deleting is only for 'cleanup' itself, which sets this on the way.
        $env:VMTEST_ROUTED = '1'
        try {
        It "lists only vmtest's task checkpoints on the pool's VMs, whose they are, and when they were saved" {
            Use-CleanupPool
            InModuleScope VmTest { Set-TaskRecord (Resolve-Task -Repo 'Proj' -Branch 'merged') }
            $l = Get-VmTestCheckpointList
            @($l.items | ForEach-Object { $_.checkpoint }) -join '|' | Should Be "$($done.Checkpoint)|$($open.Checkpoint)"
            $item = @($l.items)[0]
            $item.repo | Should Be 'Proj'
            $item.branch | Should Be 'merged'
            $item.held | Should Be $false
            $item.created | Should Be ([datetime]'2026-12-01T12:00:00').ToUniversalTime().ToString('o')
            $l.freeBytes | Should Be 100GB
        }
        $savedAt = ([datetime]'2026-12-01T12:00:00').ToUniversalTime().ToString('o')
        It 'deletes a finished task checkpoint, and nothing else' {
            Use-CleanupPool
            $r = Remove-VmTestCheckpoints -Json (ConvertTo-Json -Compress @([pscustomobject]@{ vm = $first; checkpoint = $done.Checkpoint; created = $savedAt }))
            $r | Should Match '^Deleted'
            (FakeVM $first).Checkpoints -join '|' | Should Be 'Clean|Before the screen reader update'
            (FakeVM $second).Checkpoints -join '|' | Should Be "Clean|$($open.Checkpoint)"
        }
        It 'leaves a checkpoint saved again after cleanup decided, or one sent with no saved time' {
            Use-CleanupPool
            $later = ([datetime]'2026-12-05T12:00:00').ToUniversalTime().ToString('o')
            $r = @(Remove-VmTestCheckpoints -Json (ConvertTo-Json -Compress @([pscustomobject]@{ vm = $first; checkpoint = $done.Checkpoint; created = $later })))
            $r[0] | Should Match 'saved again after cleanup looked at it'
            $r = @(Remove-VmTestCheckpoints -Json (ConvertTo-Json -Compress @([pscustomobject]@{ vm = $first; checkpoint = $done.Checkpoint })))
            $r[0] | Should Match 'saved again after cleanup looked at it'
            (FakeVM $first).Checkpoints.Count | Should Be 3
        }
        It "won't delete Clean, a checkpoint made by hand, or one on a VM outside the pool" {
            Use-CleanupPool
            $ask = @(
                [pscustomobject]@{ vm = $first; checkpoint = 'Clean' },
                [pscustomobject]@{ vm = $first; checkpoint = 'Before the screen reader update' },
                [pscustomobject]@{ vm = 'SomeOtherVM'; checkpoint = 'task x y 123456' })
            $r = @(Remove-VmTestCheckpoints -Json (ConvertTo-Json -Compress $ask))
            $r[0] | Should Match "vmtest didn't make it"
            $r[1] | Should Match "vmtest didn't make it"
            $r[2] | Should Match "isn't one of the pool's VMs"
            (FakeVM $first).Checkpoints.Count | Should Be 3
        }
        It "won't delete the checkpoint of a task that holds a VM, or one on a running VM" {
            Use-CleanupPool
            Set-VmTestLock -Task $done -VMName $second -Force
            $ask = @([pscustomobject]@{ vm = $first; checkpoint = $done.Checkpoint }, [pscustomobject]@{ vm = $second; checkpoint = $open.Checkpoint })
            $r = @(Remove-VmTestCheckpoints -Json (ConvertTo-Json -Compress $ask))
            $r[0] | Should Match 'its task holds a VM now'
            $r[1] | Should Match 'is running'
            (FakeVM $first).Checkpoints.Count | Should Be 3
            (FakeVM $second).Checkpoints.Count | Should Be 2
            Clear-VmTestLock -VMName $second
        }
        } finally { Remove-Item Env:\VMTEST_ROUTED -ErrorAction SilentlyContinue }
        It "vmtest itself refuses a typed -CleanupList before doing anything" {
            $script = Join-Path $PSScriptRoot '..\vmtest.ps1'
            $text = & powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script cleanup -CleanupList '[]' 2>&1 | Out-String
            $LASTEXITCODE | Should Be 1
            $text | Should Match "-CleanupList is for vmtest's own use"
        }
        It "won't delete from a hand-typed list, which skips deciding what's finished" {
            Use-CleanupPool
            { Remove-VmTestCheckpoints -Json (ConvertTo-Json -Compress @([pscustomobject]@{ vm = $first; checkpoint = $done.Checkpoint })) } |
                Should Throw "is for vmtest's own use"
            (FakeVM $first).Checkpoints.Count | Should Be 3
        }
    }

    Context 'asking gh' {
        # A stand-in gh, first on PATH: prints FAKE_GH_OUT's file, or exits with FAKE_GH_EXIT.
        $bin = Join-Path $TestDrive 'fake-gh'
        New-Item -ItemType Directory $bin -Force | Out-Null
        Set-Content (Join-Path $bin 'gh.cmd') "@echo off`r`necho %*> `"%FAKE_GH_OUT%.args`"`r`nif not `"%FAKE_GH_EXIT%`"==`"0`" exit /b %FAKE_GH_EXIT%`r`ntype `"%FAKE_GH_OUT%`"`r`n" -Encoding ASCII
        $out = Join-Path $TestDrive 'gh-out.json'
        $pathBefore = $env:PATH
        $env:PATH = "$bin;$env:PATH"
        $env:FAKE_GH_OUT = $out
        # Through a global, so no pipeline unrolls an empty list into nothing on the way back.
        function Get-PRs([string]$Branch) {
            $global:PesterGh = @{ Path = $TestDrive; Branch = $Branch }
            InModuleScope VmTest { $global:PesterGh.Result = Get-PullRequests -Path $global:PesterGh.Path -Branch $global:PesterGh.Branch }
            [pscustomobject]@{ None = ($null -eq $global:PesterGh.Result); Items = @($global:PesterGh.Result) }
        }
        try {
            It 'counts nothing as an answer when gh fails' {
                $env:FAKE_GH_EXIT = '1'
                (Get-PRs 'merged').None | Should Be $true
            }
            It "counts nothing as an answer when gh's output isn't the list asked for" {
                $env:FAKE_GH_EXIT = '0'
                Set-Content $out 'not json' -Encoding ASCII
                (Get-PRs 'merged').None | Should Be $true
                # Without the fork field, an answer can't say whose branch it was.
                Set-Content $out '[{"number":1,"state":"MERGED","headRefName":"merged","headRefOid":"a","mergedAt":"2026-12-02T09:00:00Z"}]' -Encoding ASCII
                (Get-PRs 'merged').None | Should Be $true
            }
            It "leaves out a fork's pull request from a branch of the same name" {
                $env:FAKE_GH_EXIT = '0'
                Set-Content $out ('[{"number":1,"state":"MERGED","headRefName":"merged","headRefOid":"a","mergedAt":"2026-12-02T09:00:00Z","isCrossRepository":true,"headRepositoryOwner":{"login":"someone"}},' +
                    '{"number":2,"state":"OPEN","headRefName":"merged","headRefOid":"b","mergedAt":null,"isCrossRepository":false,"headRepositoryOwner":{"login":"owner"}}]') -Encoding ASCII
                $r = Get-PRs 'merged'
                $r.None | Should Be $false
                $r.Items.Count | Should Be 1
                $r.Items[0].number | Should Be 2
                # What it asked: that branch's pull requests, with the field that says whose branch.
                $asked = Get-Content "$out.args" -Raw
                $asked | Should Match 'pr list --head merged --state all'
                $asked | Should Match 'isCrossRepository'
            }
            It 'an empty list is an answer' {
                $env:FAKE_GH_EXIT = '0'
                Set-Content $out '[]' -Encoding ASCII
                $r = Get-PRs 'merged'
                $r.None | Should Be $false
                $r.Items.Count | Should Be 0
            }
        } finally {
            $env:PATH = $pathBefore
            Remove-Item Env:\FAKE_GH_OUT, Env:\FAKE_GH_EXIT -ErrorAction SilentlyContinue
            Remove-Variable -Scope Global PesterGh -ErrorAction SilentlyContinue
        }
    }

    Context 'deciding which tasks are finished' {
        # A real repo and its origin, in the test drive: main, a branch whose pull request merged,
        # an open one, and one with no commits of its own.
        $repos = Join-Path $TestDrive 'repos'
        $origin = Join-Path $TestDrive 'origin.git'
        $proj = Join-Path $repos 'Proj'
        $g = { param($dir) $ErrorActionPreference = 'Continue'; & git -C $dir -c user.name=t -c user.email=t@t -c init.defaultBranch=main @args 2>&1 | Out-Null }
        New-Item -ItemType Directory $repos -Force | Out-Null
        & $g $TestDrive init --bare -b main $origin
        & $g $repos clone $origin Proj
        & $g $proj checkout -b main
        Set-Content (Join-Path $proj 'a.txt') 'a'
        & $g $proj add a.txt; & $g $proj commit -m a; & $g $proj push -u origin main
        & $g $proj remote set-head origin main
        & $g $proj checkout -b merged; Set-Content (Join-Path $proj 'b.txt') 'b'; & $g $proj add b.txt; & $g $proj commit -m b; & $g $proj push -u origin merged
        $mergedTip = (& git -C $proj rev-parse merged)
        & $g $proj checkout main; & $g $proj merge --ff-only merged; & $g $proj push origin main
        & $g $proj checkout -b open; Set-Content (Join-Path $proj 'c.txt') 'c'; & $g $proj add c.txt; & $g $proj commit -m c; & $g $proj push -u origin open
        & $g $proj checkout main
        & $g $proj branch fresh
        $gone = Resolve-Task -Repo 'Proj' -Branch 'gone/feature'
        $fresh = Resolve-Task -Repo 'Proj' -Branch 'fresh'
        $saved = '2026-12-01T12:00:00.0000000Z'
        $item = { param($cp, $repo = '', $branch = '', $created = $saved) [pscustomobject]@{ checkpoint = $cp; repo = $repo; branch = $branch; task = ''; created = $created } }
        # Pester 3.4's InModuleScope takes no arguments, so they go through globals.
        function Get-Verdict($i) {
            $global:PesterItem = $i; $global:PesterRoot = $repos
            InModuleScope VmTest { Get-CheckpointVerdict -Item $global:PesterItem -ReposRoot $global:PesterRoot -NoFetch }
        }
        # What gh says: pull requests by branch ('' for the recent merged list), or $null for no gh.
        function Use-PullRequests([hashtable]$ByBranch) {
            $global:FakePRs = $ByBranch
            Mock -ModuleName VmTest Get-PullRequests {
                if ($null -eq $global:FakePRs) { return $null }
                $k = if ($Branch) { $Branch } else { '' }
                , @($global:FakePRs[$k])
            }
        }
        $pr = { param($n, $state, $branch, $oid, $mergedAt) [pscustomobject]@{ number = $n; state = $state; headRefName = $branch; headRefOid = $oid; mergedAt = $mergedAt } }

        It "finds a branch finished once its pull request merged after the save, with nothing since" {
            Use-PullRequests @{ merged = @(& $pr 7 'MERGED' 'merged' $mergedTip '2026-12-02T09:00:00Z') }
            $v = Get-Verdict (& $item $done.Checkpoint)
            $v.Finished | Should Be $true
            $v.Branch | Should Be 'merged'
            $v.Why | Should Match 'pull request #7 from merged merged after this was saved'
        }
        It 'keeps it when that pull request merged before the save (a reused branch, or work saved after)' {
            Use-PullRequests @{ merged = @(& $pr 7 'MERGED' 'merged' $mergedTip '2026-11-20T09:00:00Z') }
            (Get-Verdict (& $item $done.Checkpoint)).Finished | Should Be $false
        }
        It 'keeps it when the branch has commits the merged pull request did not' {
            Use-PullRequests @{ merged = @(& $pr 7 'MERGED' 'merged' ('0' * 40) '2026-12-02T09:00:00Z') }
            (Get-Verdict (& $item $done.Checkpoint)).Why | Should Match 'has commits since pull request #7 merged'
        }
        It 'keeps it while the branch has an open pull request' {
            Use-PullRequests @{ merged = @((& $pr 7 'MERGED' 'merged' $mergedTip '2026-12-02T09:00:00Z'), (& $pr 9 'OPEN' 'merged' $mergedTip $null)) }
            (Get-Verdict (& $item $done.Checkpoint)).Why | Should Match 'open pull request'
        }
        It 'keeps a branch with no commits of its own, which may hold work not yet committed' {
            Use-PullRequests @{ fresh = @() }
            $v = Get-Verdict (& $item $fresh.Checkpoint)
            $v.Finished | Should Be $false
            $v.Branch | Should Be 'fresh'
        }
        It 'keeps a branch that is on no PC here or origin and never merged: it may live on another PC' {
            Use-PullRequests @{ '' = @(); 'gone/feature' = @() }
            (Get-Verdict (& $item $gone.Checkpoint 'Proj' 'gone/feature')).Finished | Should Be $false
            (Get-Verdict (& $item $gone.Checkpoint)).Finished | Should Be $false
        }
        It 'finds a deleted branch finished once its pull request merged, from its record or the merged list' {
            $p = & $pr 12 'MERGED' 'gone/feature' ('1' * 40) '2026-12-03T09:00:00Z'
            Use-PullRequests @{ '' = @($p); 'gone/feature' = @($p) }
            $v = Get-Verdict (& $item $gone.Checkpoint 'Proj' 'gone/feature')
            $v.Finished | Should Be $true
            $v.Why | Should Match 'branch is deleted'
            $v = Get-Verdict (& $item $gone.Checkpoint)
            $v.Finished | Should Be $true
            $v.Branch | Should Be 'gone/feature'
        }
        It "keeps everything when gh isn't there to ask" {
            Use-PullRequests $null
            (Get-Verdict (& $item $done.Checkpoint)).Why | Should Match "gh isn't there"
        }
        It 'keeps a branch whose only pull request was closed without merging' {
            Use-PullRequests @{ merged = @(& $pr 7 'CLOSED' 'merged' $mergedTip $null) }
            (Get-Verdict (& $item $done.Checkpoint)).Why | Should Match 'no pull request from merged has merged since this was saved'
        }

        It "keeps a named task's checkpoint that has no record, since its name can't say whose it is" {
            Use-PullRequests @{ merged = @(& $pr 7 'MERGED' 'merged' $mergedTip '2026-12-02T09:00:00Z') }
            $named = Resolve-NamedTask 'Proj' 'merged' 'jaws'
            (Get-Verdict (& $item $named.Checkpoint)).Why | Should Match 'no record of whose it is'
        }
        It "keeps main, a repo it can't find, an unreadable name, and one with no saved time" {
            Use-PullRequests @{ main = @(& $pr 1 'MERGED' 'main' 'x' '2026-12-02T09:00:00Z') }
            $m = Resolve-Task -Repo 'Proj' -Branch 'main'
            (Get-Verdict (& $item $m.Checkpoint)).Finished | Should Be $false
            $x = Resolve-Task -Repo 'Elsewhere' -Branch 'b'
            (Get-Verdict (& $item $x.Checkpoint)).Why | Should Match 'no Elsewhere repo'
            (Get-Verdict (& $item 'task Proj old-style')).Finished | Should Be $false
            (Get-Verdict (& $item $done.Checkpoint '' '' '')).Why | Should Match "can't tell when it was saved"
        }
        It 'says what it would delete, and deletes only with -Apply' {
            Use-PullRequests @{ merged = @(& $pr 7 'MERGED' 'merged' $mergedTip '2026-12-02T09:00:00Z'); open = @(& $pr 8 'OPEN' 'open' 'x' $null) }
            Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -Checkpoints 'Clean', $done.Checkpoint, $open.Checkpoint -State 'Saved') }
            Clear-VmTestLock -VMName $first
            $env:VMTEST_REPOS = $repos
            try {
                Mock -ModuleName VmTest Invoke-VmTestAt { Invoke-VmTestLocally -Command $Command -Parameters $Parameters }
                $d = Invoke-VmTestCleanup -Hosts @('local') -NoFetch
                $d.ExitCode | Should Be 0
                $dry = @($d.Output) -join "`n"
                $dry | Should Match "Would delete '$([regex]::Escape($done.Checkpoint))'"
                $dry | Should Match "Keep '$([regex]::Escape($open.Checkpoint))'"
                $dry | Should Match '2 task checkpoints;'
                (FakeVM $first).Checkpoints.Count | Should Be 3
                $w = Invoke-VmTestCleanup -Hosts @('local') -NoFetch -Apply
                $w.ExitCode | Should Be 0
                $wet = @($w.Output) -join "`n"
                $wet | Should Match 'Deleted'
                (FakeVM $first).Checkpoints -join '|' | Should Be "Clean|$($open.Checkpoint)"
            } finally { Remove-Item Env:\VMTEST_REPOS }
        }
        # Two PCs, faked: here has the finished task's old checkpoint; HOSTB is where it holds a VM.
        $global:CleanupDone = $done
        function Use-TwoPCs([switch]$HostBDown) {
            $global:CleanupHostBDown = [bool]$HostBDown
            $global:CleanupCalls = New-Object System.Collections.Generic.List[string]
            Mock -ModuleName VmTest Get-CheckpointVerdict { [pscustomobject]@{ Finished = $true; Why = 'merged'; Repo = 'Proj'; Branch = 'merged'; Task = '' } }
            Mock -ModuleName VmTest Invoke-VmTestAt {
                $global:CleanupCalls.Add("$HostName $(($Parameters.Keys | Sort-Object) -join ',')")
                if ($HostName -eq 'HOSTB') {
                    if ($global:CleanupHostBDown) { return [pscustomobject]@{ Output = @("Couldn't reach HOSTB: it's off."); ExitCode = 1 } }
                    $l = [pscustomobject]@{ computer = 'HOSTB'; freeBytes = 1GB; items = @(); heldCheckpoints = @($global:CleanupDone.Checkpoint) }
                } else {
                    $l = [pscustomobject]@{ computer = 'HERE'; freeBytes = 1GB; heldCheckpoints = @()
                        items = @([pscustomobject]@{ vm = 'V'; vmState = 'Saved'; checkpoint = $global:CleanupDone.Checkpoint; created = '2026-12-01T12:00:00.0000000Z'; repo = 'Proj'; branch = 'merged'; task = ''; held = $false; vmHeldBy = '' }) }
                }
                [pscustomobject]@{ Output = @($l | ConvertTo-Json -Compress -Depth 5); ExitCode = 0 }
            }
        }
        It 'keeps a finished-looking checkpoint whose task holds a VM on another PC' {
            Use-TwoPCs
            $r = Invoke-VmTestCleanup -Hosts @('local', 'HOSTB') -Apply -NoFetch
            $r.ExitCode | Should Be 0
            $out = @($r.Output) -join "`n"
            $out | Should Match 'its task holds a VM now'
            @($global:CleanupCalls | Where-Object { $_ -like '*CleanupList*' }).Count | Should Be 0
        }
        It "deletes nothing anywhere when a PC can't be asked which tasks hold a VM there" {
            Use-TwoPCs -HostBDown
            $r = Invoke-VmTestCleanup -Hosts @('local', 'HOSTB') -Apply -NoFetch
            # A refused -Apply fails, and doesn't suggest running -Apply.
            $r.ExitCode | Should Be 1
            $out = @($r.Output) -join "`n"
            $out | Should Match "Nothing will be deleted: HOSTB couldn't be asked"
            $out | Should Not Match "'vmtest cleanup -Apply' deletes"
            # The routed form passes the failure on as its exit code.
            (Invoke-VmTestRouted -Command 'cleanup' -Parameters @{ Apply = $true; NoFetch = $true } -Hosts @('local', 'HOSTB')).ExitCode | Should Be 1
            # Without -Apply, a PC that can't be listed is reported but isn't a refusal.
            (Invoke-VmTestCleanup -Hosts @('local', 'HOSTB') -NoFetch).ExitCode | Should Be 0
            @($global:CleanupCalls | Where-Object { $_ -like '*CleanupList*' }).Count | Should Be 0
        }
        Remove-Variable -Scope Global CleanupDone, CleanupHostBDown, CleanupCalls -ErrorAction SilentlyContinue
        Remove-Variable -Scope Global FakePRs, PesterItem, PesterRoot -ErrorAction SilentlyContinue
    }
    $env:VMTEST_POOL = '1'
    Remove-Item Env:\VMTEST_STATE
}

Describe 'settings' {
    It 'says what is wrong with a setting that is not a number' {
        $env:VMTEST_STALE_MINUTES = 'two hours'
        try { { Get-VmTestConfig } | Should Throw "VMTEST_STALE_MINUTES is 'two hours'" } finally { Remove-Item Env:\VMTEST_STALE_MINUTES }
    }
    It 'refuses pool names that could reach outside its folders' {
        $env:VMTEST_POOL = 'ClaudeTesting,..\x'
        try { { Get-PoolNames } | Should Throw "isn't a usable VM name" } finally { $env:VMTEST_POOL = '1' }
    }
    It 'counts names that differ only in case once' {
        $env:VMTEST_POOL = 'A,a,B'
        try { (Get-PoolNames) -join ',' | Should Be 'A,B' } finally { $env:VMTEST_POOL = '1' }
    }
}

Describe 'making the pool' {
    $env:VMTEST_STATE = Join-Path $TestDrive 'making'
    It 'has nothing to make for a pool of one' {
        Use-FakeHyperV
        Invoke-VmTestPrepare -Pool | Should Match 'nothing to make'
    }
    It "leaves alone a VM with a pool name that vmtest didn't make" {
        $env:VMTEST_POOL = '2'
        Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM); $second = (New-FakeVM -Notes 'Somebody else') }
        Mock -ModuleName VmTest Remove-VM { throw 'must not be called' }
        Mock -ModuleName VmTest Export-VMSnapshot { throw 'must not be called' }
        (Invoke-VmTestPrepare -Pool -Force) -join ' ' | Should Match "wasn't made by vmtest, so it was left alone"
        { InModuleScope VmTest { Remove-PoolClone "$env:VMTEST_VM-2" } } | Should Throw "wasn't made by vmtest"
        $env:VMTEST_POOL = '1'
    }
    It "doesn't remake a copy a task is using" {
        $env:VMTEST_POOL = '2'
        Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM); $second = (New-FakeVM -Notes 'vmtest pool VM, made from x') }
        Set-VmTestLock -Task (Resolve-Task -Repo 'Other' -Branch 'work') -VMName $second -Force
        Mock -ModuleName VmTest Export-VMSnapshot { throw 'must not be called' }
        (Invoke-VmTestPrepare -Pool -Force) -join ' ' | Should Match "in use by Other / work, so it wasn't remade"
        Clear-VmTestLock -VMName $second
        $env:VMTEST_POOL = '1'
    }
    It "doesn't remake a copy that has a task's saved state, and names it" {
        $env:VMTEST_POOL = '2'
        Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM); $second = (New-FakeVM -Checkpoints 'Clean', 'task AIChat x 123abc' -Notes 'vmtest pool VM, made from x') }
        Mock -ModuleName VmTest Export-VMSnapshot { throw 'must not be called' }
        Mock -ModuleName VmTest Remove-VM { throw 'must not be called' }
        (Invoke-VmTestPrepare -Pool -Force) -join ' ' | Should Match "has saved state for other tasks \(task AIChat x 123abc\), so it wasn't remade"
        $env:VMTEST_POOL = '1'
    }
    It "with -Force, skips a copy already made from the current Clean" {
        $env:VMTEST_POOL = '2'
        Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM); $second = (New-FakeVM -Notes 'vmtest pool VM, made from P''s Clean id-Clean on 1.') }
        Mock -ModuleName VmTest Export-VMSnapshot { throw 'must not be called' }
        (Invoke-VmTestPrepare -Pool -Force) -join ' ' | Should Match 'already made from the current Clean'
        $env:VMTEST_POOL = '1'
    }
    It 'never deletes a copy a task holds' {
        $env:VMTEST_POOL = '2'
        Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM); $second = (New-FakeVM -Notes 'vmtest pool VM') }
        Set-VmTestLock -Task (Resolve-Task -Repo 'Other' -Branch 'work') -VMName $second -Force
        Mock -ModuleName VmTest Remove-VM { throw 'must not be called' }
        { InModuleScope VmTest { Remove-PoolClone "$env:VMTEST_VM-2" } } | Should Throw 'held for Other / work'
        $err = $null
        try { InModuleScope VmTest { Remove-PoolClone "$env:VMTEST_VM-2" } } catch { $err = $_ }
        # It has no -Force to offer, so the refusal doesn't suggest one.
        $err.Exception.Message | Should Not Match '-Force'
        Clear-VmTestLock -VMName $second
        $env:VMTEST_POOL = '1'
    }
    It "never deletes a copy holding a task's saved state, even one saved after prepare -Pool first looked" {
        $env:VMTEST_POOL = '2'
        $t = Resolve-Task -Repo 'Other' -Branch 'work'
        Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM); $second = (New-FakeVM -Checkpoints 'Clean', $t.Checkpoint -Notes 'vmtest pool VM') }
        Clear-VmTestLock -VMName $second
        Mock -ModuleName VmTest Remove-VM { throw 'must not be called' }
        { InModuleScope VmTest { Remove-PoolClone "$env:VMTEST_VM-2" } } | Should Throw 'has saved state'
        (FakeVM $second).Checkpoints -contains $t.Checkpoint | Should Be $true
        $env:VMTEST_POOL = '1'
    }
    It 'marks its refusals, so prepare -Pool can tell them from a real failure' {
        $env:VMTEST_POOL = '2'
        try {
            Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM); $second = (New-FakeVM -Checkpoints 'Clean', 'task Other work 000000' -Notes 'vmtest pool VM') }
            Mock -ModuleName VmTest Remove-VM { throw 'must not be called' }
            $err = $null
            try { InModuleScope VmTest { Remove-PoolClone "$env:VMTEST_VM-2" } } catch { $err = $_ }
            $err.Exception.Data['vmtestKeep'] | Should Be $true
            Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM); $second = (New-FakeVM -Notes 'vmtest pool VM') }
            Set-VmTestLock -Task (Resolve-Task -Repo 'Other' -Branch 'work') -VMName $second -Force
            $err = $null
            try { InModuleScope VmTest { Remove-PoolClone "$env:VMTEST_VM-2" } } catch { $err = $_ }
            $err.Exception.Data['vmtestKeep'] | Should Be $true
        } finally {
            Clear-VmTestLock -VMName $second
            $env:VMTEST_POOL = '1'
        }
    }
    It "fails when deleting a copy fails, rather than call it a change since it first looked" {
        $env:VMTEST_POOL = '2'
        try {
            Use-FakePool @{ $env:VMTEST_VM = (New-FakeVM); $second = (New-FakeVM -Notes 'vmtest pool VM, made from x') }
            Clear-VmTestLock -VMName $second
            # Hyper-V failing partway, as Remove-VM does when a disk is in use.
            Mock -ModuleName VmTest Remove-PoolClone { throw 'The disk is in use by another process.' }
            Mock -ModuleName VmTest Export-VMSnapshot { throw 'must not be called' }
            $err = $null
            $out = $null
            try { $out = Invoke-VmTestPrepare -Pool -Force } catch { $err = $_ }
            Assert-MockCalled -ModuleName VmTest Remove-PoolClone -Times 1 -Exactly -Scope It
            $err | Should Not BeNullOrEmpty
            $err.Exception.Message | Should Match 'The disk is in use'
            "$err $out" | Should Not Match 'changed after this run first looked'
            Assert-MockCalled -ModuleName VmTest Export-VMSnapshot -Times 0 -Exactly -Scope It
        } finally { $env:VMTEST_POOL = '1' }
    }
    It 'uses an earlier copy of the same Clean again, but never a half-made one' {
        $r = Join-Path $TestDrive 'bases'
        $half = Join-Path $r 'base-1'; $done = Join-Path $r 'base-2'; $older = Join-Path $r 'base-3'
        New-Item -ItemType Directory $half, $done, $older -Force | Out-Null
        foreach ($b in $half, $done, $older) { Set-Content (Join-Path $b 'Clean.vhdx') 'x' }
        Set-Content (Join-Path $done 'clean-id.txt') 'id-now'
        Set-Content (Join-Path $older 'clean-id.txt') 'id-before'
        $global:PesterRoot = $r
        InModuleScope VmTest { Find-PoolBase -Root $global:PesterRoot -CleanId 'id-now' } | Should Be $done
        InModuleScope VmTest { Find-PoolBase -Root $global:PesterRoot -CleanId 'id-other' } | Should BeNullOrEmpty
    }
    Context 'cleaning up copies of Clean' {
        $vhdRoot = Join-Path $TestDrive 'vhd'
        $used = Join-Path $vhdRoot 'base-1'; $unused = Join-Path $vhdRoot 'base-2'
        New-Item -ItemType Directory $used, $unused -Force | Out-Null
        Set-Content (Join-Path $used 'p.vhdx') 'x'; Set-Content (Join-Path $unused 'p.vhdx') 'x'
        Mock -ModuleName VmTest Get-VM { [pscustomobject]@{ Name = 'clone' } }
        Mock -ModuleName VmTest Get-VMHardDiskDrive { [pscustomobject]@{ Path = 'C:\x\clone.vhdx' } }
        It "keeps everything when a disk's parent can't be read" {
            Mock -ModuleName VmTest Get-VHD { throw 'no access' }
            $global:PesterRoot = $vhdRoot; InModuleScope VmTest { Remove-UnusedPoolBases $global:PesterRoot }
            Test-Path $unused | Should Be $true
            Test-Path $used | Should Be $true
        }
        It 'deletes only the copy no disk is made from' {
            $global:PesterUsed = Join-Path $used 'p.vhdx'
            Mock -ModuleName VmTest Get-VHD { if ($Path -eq 'C:\x\clone.vhdx') { [pscustomobject]@{ ParentPath = $global:PesterUsed } } else { [pscustomobject]@{ ParentPath = '' } } }
            $global:PesterRoot = $vhdRoot; InModuleScope VmTest { Remove-UnusedPoolBases $global:PesterRoot }
            Test-Path $unused | Should Be $false
            Test-Path $used | Should Be $true
        }
    }
    Remove-Item Env:\VMTEST_STATE
}

Describe 'reading who is signed in' {
    $header = ' USERNAME              SESSIONNAME        ID  STATE   IDLE TIME  LOGON TIME'
    It 'sees the console' {
        $s = InModuleScope VmTest { Get-SignInState -QuserLines @(' USERNAME  SESSIONNAME  ID  STATE', '>vmuser                console             1  Active      none   10/5/2026 7:25 AM') -UserName vmuser }
        $s.State | Should Be 'console'
    }
    It 'sees a disconnected session and its id' {
        $s = InModuleScope VmTest { Get-SignInState -QuserLines @('vmuser                                    2  Disc        5  10/5/2026 9:00 AM') -UserName vmuser }
        $s.State | Should Be 'disconnected'
        $s.Id | Should Be 2
    }
    It 'sees Remote Desktop' {
        $s = InModuleScope VmTest { Get-SignInState -QuserLines @('>vmuser                rdp-tcp#0           2  Active      none   10/5/2026 9:00 AM') -UserName vmuser }
        $s.State | Should Be 'remote'
    }
    It 'sees nobody' {
        (InModuleScope VmTest { Get-SignInState -QuserLines @('No User exists for *') -UserName vmuser }).State | Should Be 'none'
    }
}

Describe 'another PC (VMTEST_HOST)' {
    # No real host: a remote session is faked by running its script blocks here, and copies to and
    # from it are plain copies. The host's vmtest.ps1 itself is replaced by a recorder.
    $env:VMTEST_STATE = Join-Path $TestDrive 'remote'
    $env:VMTEST_HOST_PATH = Join-Path $TestDrive 'host-tool'
    $first = $env:VMTEST_VM
    $mine = Resolve-Task -Repo 'Mine' -Branch 'x'
    $work = Join-Path $TestDrive 'work'
    New-Item -ItemType Directory (Join-Path $work 'build\sub') -Force | Out-Null
    Set-Content (Join-Path $work 'build\app.exe') 'app'
    Set-Content (Join-Path $work 'build\sub\data.txt') 'data'
    New-Item -ItemType File (Join-Path $work 'build\.hidden') -Force | Out-Null
    (Get-Item (Join-Path $work 'build\.hidden') -Force).Attributes = 'Hidden'
    Set-Content (Join-Path $work 'notes.txt') 'notes'
    Set-Content (Join-Path $work 'setup.ps1') 'exit 3'

    function Use-FakeHost([string[]]$Out = @('done'), [int]$Code = 0) {
        $global:HostRuns = New-Object System.Collections.Generic.List[object]
        $global:HostAnswer = @{ out = $Out; code = $Code }
        # A real credential: a plain string would make New-PSSession ask for a password.
        Mock -ModuleName VmTest Get-HostCredential { New-Object System.Management.Automation.PSCredential('user', (New-Object System.Security.SecureString)) }
        Mock -ModuleName VmTest New-PSSession { 'host-session' }
        Mock -ModuleName VmTest Test-HostResolves { $true }
        Mock -ModuleName VmTest Remove-PSSession {}
        Mock -ModuleName VmTest Invoke-OnHost { $a = @($ArgumentList); & $ScriptBlock @a }
        Mock -ModuleName VmTest Copy-ToHost { Copy-Item -Path $Path -Destination $Destination -Recurse:$Recurse -Force }
        Mock -ModuleName VmTest Copy-FromHost { Copy-Item -Path $Path -Destination $Destination -Force }
        # Staging folders go in the test drive, never in the real temp folder.
        Mock -ModuleName VmTest Get-HostStagePath { Join-Path $TestDrive "host-stage\$([guid]::NewGuid())" }
        Mock -ModuleName VmTest Invoke-HostVmTest {
            # What the host would see: its parameters, its environment, and the staged files.
            $staged = @{}
            foreach ($k in 'Target', 'ScriptFile') {
                $v = $Parameters[$k]
                if ($v -and (Test-Path $v)) { $staged[$k] = @(Get-ChildItem $v -Recurse -Force -File | ForEach-Object { $_.Name }) }
            }
            $global:HostRuns.Add([pscustomobject]@{ Parameters = $Parameters; Environment = $Environment; Staged = $staged })
            if ($Parameters.Command -eq 'shot') {
                Set-Content $Parameters.Target 'png'
                return @{ out = @("Saved the VM's screen (1920x1080) to $($Parameters.Target)"); code = 0 }
            }
            $global:HostAnswer
        }
    }

    It 'is off unless VMTEST_HOST is set, and never forwards from the host itself' {
        Test-ForwardToHost | Should Be $false
        $env:VMTEST_HOST = 'HOSTNAME'
        try {
            Test-ForwardToHost | Should Be $true
            $env:VMTEST_ON_HOST = '1'
            Test-ForwardToHost | Should Be $false
        } finally { Remove-Item Env:\VMTEST_HOST, Env:\VMTEST_ON_HOST -ErrorAction SilentlyContinue }
    }
    It 'refuses a host name that could reach outside its folder' {
        { InModuleScope VmTest { Get-HostCredentialPath '..\x' } } | Should Throw "isn't a usable computer name"
    }
    It 'says how to save a sign-in when there is none' {
        $before = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = Join-Path $TestDrive 'appdata'
        try { { InModuleScope VmTest { Get-HostCredential 'HOSTNAME' } } | Should Throw "There's no saved sign-in for HOSTNAME. If VMTEST_HOST or VMTEST_HOSTS names it, clear that or take it out to use other PCs' test VMs instead. To save a sign-in, run this once in your own PowerShell window: powershell" }
        finally { $env:LOCALAPPDATA = $before }
    }
    Context 'what goes to the host' {
        Push-Location $work
        try {
            $plan = { param($c, $p) $global:PlanArgs = @($c, $p); InModuleScope VmTest { Get-ForwardPlan -Command $global:PlanArgs[0] -Parameters $global:PlanArgs[1] -Stage 'C:\stage\1' } }
            It 'deploy copies the folder to the staging folder and names that' {
                $r = & $plan 'deploy' @{ Target = 'build'; Name = 'App' }
                $r.Parameters.Target | Should Be 'C:\stage\1\build'
                $r.Parameters.Name | Should Be 'App'
                $r.Uploads[0].Local | Should Be (Join-Path $work 'build')
                $r.Uploads[0].Folder | Should Be $true
            }
            It 'deploy of one file copies that file' {
                $r = & $plan 'deploy' @{ Target = 'notes.txt' }
                $r.Parameters.Target | Should Be 'C:\stage\1\notes.txt'
                $r.Uploads[0].Folder | Should Be $false
            }
            It 'push copies the file and keeps -Destination, a folder in the VM' {
                $r = & $plan 'push' @{ Target = '.\notes.txt'; Destination = 'C:\inside' }
                $r.Parameters.Target | Should Be 'C:\stage\1\notes.txt'
                $r.Parameters.Destination | Should Be 'C:\inside'
                @($r.Uploads).Count | Should Be 1
            }
            It 'push refuses a folder, as it does here' {
                { & $plan 'push' @{ Target = 'build' } } | Should Throw "isn't a file"
            }
            It 'run -ScriptFile copies the script; a command line goes as it is' {
                $r = & $plan 'run' @{ ScriptFile = 'setup.ps1'; Timeout = 90; Elevated = [switch]$true }
                $r.Parameters.ScriptFile | Should Be 'C:\stage\1\setup.ps1'
                $r.Parameters.Timeout | Should Be 90
                $r.Parameters.Elevated | Should Be $true
                $r.Parameters.Elevated.GetType().Name | Should Be 'Boolean'
                $r = & $plan 'run' @{ Target = 'type C:\x\notes.txt' }
                $r.Parameters.Target | Should Be 'type C:\x\notes.txt'
                @($r.Uploads).Count | Should Be 0
            }
            It 'shot is saved on the host and copied back to the path given here' {
                $r = & $plan 'shot' @{ Target = 'pics\out.png'; FromHost = [switch]$true; VM = 'B' }
                $r.Parameters.Target | Should Be 'C:\stage\1\out.png'
                $r.Download.Local | Should Be (Join-Path $work 'pics\out.png')
                $r.Parameters.FromHost | Should Be $true
                $r.Parameters.VM | Should Be 'B'
            }
            It 'other commands go unchanged, with the command named' {
                $r = & $plan 'keys' @{ Target = '{TAB}'; Window = 'Notepad' }
                $r.Parameters.Command | Should Be 'keys'
                $r.Parameters.Target | Should Be '{TAB}'
                $r.Parameters.Window | Should Be 'Notepad'
                @($r.Uploads).Count | Should Be 0
                $r.Download | Should BeNullOrEmpty
            }
        } finally { Pop-Location }
    }
    Context 'running a command there' {
        Push-Location $work
        $env:VMTEST_HOST = 'HOSTNAME'
        try {
            It 'copies vmtest to the host, then only when it differs' {
                Use-FakeHost
                Invoke-VmTestOnHost -Command 'status' -Parameters @{} | Out-Null
                Test-Path (Join-Path $env:VMTEST_HOST_PATH 'vmtest.ps1') | Should Be $true
                Test-Path (Join-Path $env:VMTEST_HOST_PATH 'guest\agent.ps1') | Should Be $true
                Assert-MockCalled -ModuleName VmTest Copy-ToHost -Times 3 -Exactly -Scope It
                Invoke-VmTestOnHost -Command 'status' -Parameters @{} | Out-Null
                Assert-MockCalled -ModuleName VmTest Copy-ToHost -Times 3 -Exactly -Scope It
                Add-Content (Join-Path $env:VMTEST_HOST_PATH 'guest\agent.ps1') '# changed there'
                Invoke-VmTestOnHost -Command 'status' -Parameters @{} | Out-Null
                Assert-MockCalled -ModuleName VmTest Copy-ToHost -Times 6 -Exactly -Scope It
                Get-Content (Join-Path $env:VMTEST_HOST_PATH 'guest\agent.ps1') -Raw | Should Not Match 'changed there'
            }
            It 'passes the output and exit code back, and names the task from the folder here' {
                Use-FakeHost -Out @('line one', 'Exit code 5') -Code 5
                $branch = git -C $root branch --show-current
                if (-not $branch) { Set-TestInconclusive 'detached HEAD (as in CI)'; return }
                Push-Location $root
                try { $r = Invoke-VmTestOnHost -Command 'run' -Parameters @{ Command = 'run'; Target = 'exit 5' } } finally { Pop-Location }
                $r.Output -join '|' | Should Be 'line one|Exit code 5'
                $r.ExitCode | Should Be 5
                $p = $global:HostRuns[0].Parameters
                $p.Repo | Should Be 'TheWorkBench'
                $p.Branch | Should Be $branch
                $p.Target | Should Be 'exit 5'
            }
            It 'keeps -Repo and -Branch when they are given' {
                Use-FakeHost
                Invoke-VmTestOnHost -Command 'begin' -Parameters @{ Repo = 'Mine'; Branch = 'x' } | Out-Null
                $global:HostRuns[0].Parameters.Repo | Should Be 'Mine'
                $global:HostRuns[0].Parameters.Branch | Should Be 'x'
            }
            It "sends the task's name, from -Task or VMTEST_TASK, and none for an unnamed task" {
                Use-FakeHost
                $env:VMTEST_TASK = 'jaws'
                try { Invoke-VmTestOnHost -Command 'begin' -Parameters @{ Repo = 'Mine'; Branch = 'x' } | Out-Null }
                finally { Remove-Item Env:\VMTEST_TASK }
                $global:HostRuns[0].Parameters.Task | Should Be 'jaws'
                Invoke-VmTestOnHost -Command 'begin' -Parameters @{ Repo = 'Mine'; Branch = 'x'; Task = '' } | Out-Null
                $global:HostRuns[1].Parameters.ContainsKey('Task') | Should Be $false
            }
            It "sends this PC's idle limits, 0 included, and leaves the host's own alone when none is set here" {
                Use-FakeHost
                $env:VMTEST_STALE_MINUTES = '0'; $env:VMTEST_OPEN_STALE_MINUTES = '30'; $env:VMTEST_RESERVE_GB = '9'
                try { Invoke-VmTestOnHost -Command 'begin' -Parameters @{ Repo = 'Mine'; Branch = 'x' } | Out-Null }
                finally { Remove-Item Env:\VMTEST_STALE_MINUTES, Env:\VMTEST_OPEN_STALE_MINUTES, Env:\VMTEST_RESERVE_GB }
                $e = $global:HostRuns[0].Environment
                $e.VMTEST_STALE_MINUTES | Should Be '0'
                $e.VMTEST_OPEN_STALE_MINUTES | Should Be '30'
                # How much memory the host keeps is about the host, so it stays the host's own.
                $e.ContainsKey('VMTEST_RESERVE_GB') | Should Be $false
                Invoke-VmTestOnHost -Command 'begin' -Parameters @{ Repo = 'Mine'; Branch = 'x' } | Out-Null
                $e = $global:HostRuns[1].Environment
                $e.ContainsKey('VMTEST_STALE_MINUTES') | Should Be $false
                $e.ContainsKey('VMTEST_OPEN_STALE_MINUTES') | Should Be $false
            }
            It "a begin sent with VMTEST_STALE_MINUTES=0 leaves another task's idle VM on the host alone" {
                # The host end for real: its environment and its begin, against the fake Hyper-V.
                Use-FakeHost
                Use-FakeHyperV
                Mock -ModuleName VmTest Invoke-HostVmTest {
                    $names = @($Environment.Keys | Where-Object { $_ -like 'VMTEST_*STALE_MINUTES' })
                    $before = @{ VMTEST_STALE_MINUTES = $env:VMTEST_STALE_MINUTES; VMTEST_OPEN_STALE_MINUTES = $env:VMTEST_OPEN_STALE_MINUTES }
                    # A new process on the host has only what was sent.
                    foreach ($k in $before.Keys) { Set-Item "Env:\$k" '' }
                    foreach ($k in $names) { Set-Item "Env:\$k" $Environment[$k] }
                    try { @{ out = @(Invoke-VmTestBegin -Repo $Parameters.Repo -Branch $Parameters.Branch); code = 0 } }
                    catch { @{ out = @($_.Exception.Message); code = 1 } }
                    finally { foreach ($k in $before.Keys) { Set-Item "Env:\$k" "$($before[$k])" } }
                }
                Set-VmTestLock -Task (Resolve-Task -Repo 'Other' -Branch 'work') -Force
                $p = InModuleScope VmTest { Get-LockPath }
                $l = Get-Content $p -Raw | ConvertFrom-Json
                $l.since = (Get-Date).AddHours(-20).ToString('s')
                $l | ConvertTo-Json | Set-Content $p
                $env:VMTEST_STALE_MINUTES = '0'
                try { $r = Invoke-VmTestOnHost -Command 'begin' -Parameters @{ Repo = 'Mine'; Branch = 'x' } } finally { Remove-Item Env:\VMTEST_STALE_MINUTES -ErrorAction SilentlyContinue }
                $r.ExitCode | Should Be 1
                $r.Output -join ' ' | Should Match 'is in use by Other / work'
                $global:Fake.Calls.Count | Should Be 0
                (Get-VmTestLock).repo | Should Be 'Other'
                # Without it, the host's default applies, and the same begin takes the VM.
                $r = Invoke-VmTestOnHost -Command 'begin' -Parameters @{ Repo = 'Mine'; Branch = 'x' }
                $r.ExitCode | Should Be 0
                (Get-VmTestLock).repo | Should Be 'Mine'
                Clear-VmTestLock
            }
            It "tries again to find the host when its name doesn't resolve, but not for long, and never retries a sign-in" {
                Use-FakeHost
                $global:Lookups = 0
                Mock -ModuleName VmTest Start-Sleep {}
                Mock -ModuleName VmTest Test-HostResolves { $global:Lookups++; $global:Lookups -ge 5 }
                Invoke-VmTestOnHost -Command 'status' -Parameters @{} | Out-Null
                $global:Lookups | Should Be 5
                $global:Lookups = 0
                Mock -ModuleName VmTest Test-HostResolves { $global:Lookups++; $false }
                { Invoke-VmTestOnHost -Command 'status' -Parameters @{} } | Should Throw "Couldn't find HOSTNAME on the network"
                $global:Lookups | Should Be 5
                # About 12 seconds each time: four waits of 3 seconds between the five tries.
                Assert-MockCalled -ModuleName VmTest Start-Sleep -Times 8 -Exactly -Scope It -ParameterFilter { $Seconds -eq 3 }
                Assert-MockCalled -ModuleName VmTest New-PSSession -Times 1 -Exactly -Scope It
                # Routed (one PC of several, as status and begin ask): three tries, about 4 seconds,
                # so a PC that's switched off doesn't hold up every command for long.
                $global:Lookups = 0
                { Invoke-VmTestOnHost -Command 'status' -Parameters @{} -ComputerName 'HOSTNAME' -Routed } | Should Throw "Couldn't find HOSTNAME on the network"
                $global:Lookups | Should Be 3
                Assert-MockCalled -ModuleName VmTest Start-Sleep -Times 2 -Exactly -Scope It -ParameterFilter { $Seconds -eq 2 }
                Mock -ModuleName VmTest Test-HostResolves { $true }
                $global:Tries = 0
                Mock -ModuleName VmTest New-PSSession { $global:Tries++; throw 'Access is denied.' }
                { Invoke-VmTestOnHost -Command 'status' -Parameters @{} } | Should Throw 'Access is denied'
                $global:Tries | Should Be 1
                Mock -ModuleName VmTest New-PSSession { 'host-session' }
            }
            It 'with -ComputerName and -Routed, goes to that PC, tells it so, and never passes -HostName on' {
                Use-FakeHost
                Invoke-VmTestOnHost -Command 'begin' -Parameters @{ Repo = 'Mine'; Branch = 'x'; HostName = 'OTHERPC'; FreeOnly = $true } -ComputerName 'OTHERPC' -Routed | Out-Null
                $run = $global:HostRuns[0]
                $run.Parameters.ContainsKey('HostName') | Should Be $false
                $run.Parameters.FreeOnly | Should Be $true
                $run.Environment.VMTEST_ROUTED | Should Be '1'
                Assert-MockCalled -ModuleName VmTest New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter { $ComputerName -eq 'OTHERPC' }
                Invoke-VmTestOnHost -Command 'status' -Parameters @{} | Out-Null
                $global:HostRuns[1].Environment.ContainsKey('VMTEST_ROUTED') | Should Be $false
            }
            It 'deploy stages every file, hidden ones too, and removes the staging folder after' {
                Use-FakeHost
                Invoke-VmTestOnHost -Command 'deploy' -Parameters @{ Target = 'build' } | Out-Null
                $run = $global:HostRuns[0]
                ($run.Staged.Target | Sort-Object) -join ',' | Should Be '.hidden,app.exe,data.txt'
                Split-Path $run.Parameters.Target -Leaf | Should Be 'build'
                Test-Path (Split-Path $run.Parameters.Target) | Should Be $false
            }
            It 'push and run -ScriptFile stage their file' {
                Use-FakeHost
                Invoke-VmTestOnHost -Command 'push' -Parameters @{ Target = 'notes.txt' } | Out-Null
                $global:HostRuns[0].Staged.Target | Should Be 'notes.txt'
                Invoke-VmTestOnHost -Command 'run' -Parameters @{ ScriptFile = 'setup.ps1' } | Out-Null
                $global:HostRuns[1].Staged.ScriptFile | Should Be 'setup.ps1'
                Test-Path $global:HostRuns[1].Parameters.ScriptFile | Should Be $false
            }
            It 'shot copies the picture back and names the path here' {
                Use-FakeHost
                $out = Join-Path $work 'shot.png'
                $r = Invoke-VmTestOnHost -Command 'shot' -Parameters @{ Target = 'shot.png' }
                Get-Content $out | Should Be 'png'
                $r.Output | Should Be "Saved the VM's screen (1920x1080) to $out"
            }
            It 'shot that fails copies nothing back' {
                Use-FakeHost -Out @() -Code 1
                Mock -ModuleName VmTest Invoke-HostVmTest { @{ out = @(); code = 1 } }
                (Invoke-VmTestOnHost -Command 'shot' -Parameters @{ Target = 'none.png' }).ExitCode | Should Be 1
                Test-Path (Join-Path $work 'none.png') | Should Be $false
            }
            It 'tells the host it is the host, and who is asking' {
                Use-FakeHost
                $global:FakeProcs = @{ '41' = '2026-10-22T09:00:00' }
                Mock -ModuleName VmTest Get-ProcessStartTime { $global:FakeProcs["$Id"] }
                $env:CLAUDE_PID = '41'; $env:CLAUDE_CODE_SESSION_ID = 'session-41'
                try { Invoke-VmTestOnHost -Command 'windows' -Parameters @{} | Out-Null }
                finally { Remove-Item Env:\CLAUDE_PID, Env:\CLAUDE_CODE_SESSION_ID }
                $e = $global:HostRuns[0].Environment
                $e.VMTEST_ON_HOST | Should Be '1'
                $e.VMTEST_REMOTE_FOLDER | Should Be $work
                $holder = $e.VMTEST_REMOTE_HOLDER | ConvertFrom-Json
                $holder.pid | Should Be 41
                $holder.started | Should Be '2026-10-22T09:00:00'
                $holder.session | Should Be 'session-41'
                $holder.computer | Should Be $env:COMPUTERNAME
                ($e.VMTEST_REMOTE_LIVE | ConvertFrom-Json).computer | Should Be $env:COMPUTERNAME
            }
            It 'outside Claude Code it sends no holder' {
                Use-FakeHost
                Invoke-VmTestOnHost -Command 'windows' -Parameters @{} | Out-Null
                $global:HostRuns[0].Environment.ContainsKey('VMTEST_REMOTE_HOLDER') | Should Be $false
            }
            It "carries the reason it couldn't name the task, outside a git folder" {
                Use-FakeHost
                Invoke-VmTestOnHost -Command 'status' -Parameters @{} | Out-Null
                $global:HostRuns[0].Parameters.ContainsKey('Repo') | Should Be $false
                $global:HostRuns[0].Environment.VMTEST_REMOTE_TASK_ERROR | Should Match 'Not in a git repository'
            }
            It 'lists every process with its start time, and ? where that can not be read' {
                Mock -ModuleName VmTest Get-Process {
                    [pscustomobject]@{ Id = 11; ProcessName = 'node'; StartTime = [datetime]'2026-10-22T09:00:00' }
                    [pscustomobject]@{ Id = 12; ProcessName = 'claude'; StartTime = [datetime]'2026-10-22T10:00:00' }
                    $denied = [pscustomobject]@{ Id = 13; ProcessName = 'svchost' }
                    $denied | Add-Member -MemberType ScriptProperty -Name StartTime -Value { throw 'Access is denied' }
                    $denied
                }
                $live = InModuleScope VmTest { Get-LiveSessions } | ConvertFrom-Json
                $live.computer | Should Be $env:COMPUTERNAME
                $live.pids | Should Be '11@2026-10-22T09:00:00 12@2026-10-22T10:00:00 13@?'
            }
            It 'sends no list when it is too long for an environment variable, so those sessions count as open' {
                Mock -ModuleName VmTest Get-Process { foreach ($i in 1..2000) { [pscustomobject]@{ Id = 100000 + $i; StartTime = [datetime]'2026-10-22T09:00:00' } } }
                InModuleScope VmTest { Get-LiveSessions } | Should BeNullOrEmpty
                Use-FakeHost
                Invoke-VmTestOnHost -Command 'windows' -Parameters @{} | Out-Null
                $global:HostRuns[0].Environment.ContainsKey('VMTEST_REMOTE_LIVE') | Should Be $false
            }
            It 'deletes the staging folder when a copy to the host fails' {
                Use-FakeHost
                Mock -ModuleName VmTest Sync-HostTool { $false }
                Mock -ModuleName VmTest Copy-ToHost { throw 'connection dropped' }
                $stages = Join-Path $TestDrive 'host-stage'
                $before = @(Get-ChildItem $stages -Directory -ErrorAction SilentlyContinue).Count
                { Invoke-VmTestOnHost -Command 'push' -Parameters @{ Target = 'notes.txt' } } | Should Throw 'connection dropped'
                @(Get-ChildItem $stages -Directory -ErrorAction SilentlyContinue).Count | Should Be $before
                $global:HostRuns.Count | Should Be 0
            }
            It "deletes the staging folder when the host's vmtest fails" {
                Use-FakeHost
                Mock -ModuleName VmTest Sync-HostTool { $false }
                Mock -ModuleName VmTest Invoke-HostVmTest { throw 'the host went away' }
                $stages = Join-Path $TestDrive 'host-stage'
                $before = @(Get-ChildItem $stages -Directory -ErrorAction SilentlyContinue).Count
                { Invoke-VmTestOnHost -Command 'deploy' -Parameters @{ Target = 'build' } } | Should Throw 'the host went away'
                @(Get-ChildItem $stages -Directory -ErrorAction SilentlyContinue).Count | Should Be $before
            }
            It 'clears staging folders a day old that a dropped connection left' {
                Use-FakeHost
                Mock -ModuleName VmTest Sync-HostTool { $false }
                $old = New-Item -ItemType Directory (Join-Path $TestDrive "host-stage\old-$([guid]::NewGuid())") -Force
                $old.LastWriteTime = (Get-Date).AddDays(-2)
                $new = New-Item -ItemType Directory (Join-Path $TestDrive "host-stage\new-$([guid]::NewGuid())") -Force
                try {
                    Invoke-VmTestOnHost -Command 'push' -Parameters @{ Target = 'notes.txt' } | Out-Null
                    Test-Path $old.FullName | Should Be $false
                    Test-Path $new.FullName | Should Be $true
                } finally { Remove-Item $old.FullName, $new.FullName -Recurse -Force -ErrorAction SilentlyContinue }
            }
        } finally {
            Remove-Item Env:\VMTEST_HOST
            Pop-Location
        }
    }
    Context 'sessions on other PCs' {
        $global:FakeProcs = @{ '1' = '2026-10-22T09:00:00' }
        Mock -ModuleName VmTest Get-ProcessStartTime { $global:FakeProcs["$Id"] }
        function Use-Remote([int]$Id, [string]$Computer = 'PC-A', [string]$Started = '2026-10-22T09:00:00') {
            $env:VMTEST_ON_HOST = '1'
            $env:VMTEST_REMOTE_HOLDER = @{ pid = $Id; started = $Started; session = "session-$Id"; computer = $Computer } | ConvertTo-Json -Compress
        }
        function Set-Live([string]$Computer, [hashtable]$Procs) {
            $env:VMTEST_REMOTE_LIVE = [pscustomobject]@{ computer = $Computer; pids = (@($Procs.Keys | ForEach-Object { "$_@$($Procs[$_])" }) -join ' ') } | ConvertTo-Json -Compress
        }
        function Clear-Remote { Remove-Item Env:\VMTEST_ON_HOST, Env:\VMTEST_REMOTE_HOLDER, Env:\VMTEST_REMOTE_LIVE, Env:\VMTEST_REMOTE_TASK_ERROR, Env:\CLAUDE_PID, Env:\CLAUDE_CODE_SESSION_ID -ErrorAction SilentlyContinue }
        function Open-State { InModuleScope VmTest { Test-HolderOpen (Get-VmTestLock $env:VMTEST_VM) } }
        try {
            It 'a lock taken from another PC names that PC' {
                Clear-Remote; Clear-VmTestLock
                Use-Remote 7
                Set-VmTestLock -Task $mine -Force
                $l = Get-VmTestLock
                $l.pid | Should Be 7
                $l.computer | Should Be 'PC-A'
                $l.session | Should Be 'session-7'
            }
            It 'a lock taken here has no computer in it, as before' {
                Clear-Remote; Clear-VmTestLock
                $env:CLAUDE_PID = '1'; $env:CLAUDE_CODE_SESSION_ID = 'session-1'
                Set-VmTestLock -Task $mine -Force
                $p = InModuleScope VmTest { Get-LockPath }
                (Get-Content $p -Raw | ConvertFrom-Json).PSObject.Properties.Name -join ',' | Should Be 'repo,branch,checkpoint,since,v,pid,started,session'
                Open-State | Should Be $true
            }
            It "a session on the asking PC is open while that PC lists it, and closed once it doesn't" {
                Clear-Remote; Clear-VmTestLock
                Use-Remote 7; Set-VmTestLock -Task $mine -Force
                Set-Live 'PC-A' @{ '7' = '2026-10-22T09:00:00' }
                Open-State | Should Be $true
                Set-Live 'PC-A' @{ '8' = '2026-10-22T09:00:00' }
                Open-State | Should Be $false
                Set-Live 'PC-A' @{ '7' = '2026-10-22T12:00:00' }
                Open-State | Should Be $false
                Set-Live 'PC-A' @{ '7' = '?' }
                Open-State | Should Be $true
            }
            It 'a damaged or partial list from the asking PC counts its sessions as open' {
                Clear-Remote; Clear-VmTestLock
                Use-Remote 7; Set-VmTestLock -Task $mine -Force
                foreach ($bad in @('{ not json', '{"pids":"8@2026-10-22T09:00:00"}', '{"computer":"PC-A"}',
                        '{"computer":"PC-A","processes":[{"pid":8,"started":"2026-10-22T09:00:00"}]}')) {
                    $env:VMTEST_REMOTE_LIVE = $bad
                    Open-State | Should Be $true
                }
            }
            It 'a damaged or partial holder stops the command instead of acting as the user' {
                Clear-Remote; Clear-VmTestLock
                Use-FakeHyperV
                Use-Remote 7; Set-VmTestLock -Task $mine -Force
                foreach ($bad in @('{ not json', '{"pid":7,"started":"2026-10-22T09:00:00"}', '{"started":"2026-10-22T09:00:00","computer":"PC-A"}',
                        '{"pid":7,"computer":"PC-A"}', '{"pid":"seven","started":"x","computer":"PC-A"}')) {
                    $env:VMTEST_REMOTE_HOLDER = $bad
                    { Assert-TaskHasVM -Repo 'Mine' -Branch 'x' } | Should Throw "VMTEST_REMOTE_HOLDER doesn't say which Claude session"
                    { Set-VmTestLock -Task $mine -Force } | Should Throw "VMTEST_REMOTE_HOLDER doesn't say"
                }
                (Get-VmTestLock).pid | Should Be 7
            }
            It "on the host, a task is never taken from the host's own folder" {
                Clear-Remote
                $env:VMTEST_ON_HOST = '1'
                { Resolve-Task -Path $root } | Should Throw "didn't name a task"
                $env:VMTEST_REMOTE_TASK_ERROR = 'Not in a git repository; give -Repo and -Branch.'
                { Resolve-Task -Path $root } | Should Throw 'Not in a git repository'
                (Resolve-Task -Repo 'Mine' -Branch 'x').Checkpoint | Should Be $mine.Checkpoint
                Remove-Item Env:\VMTEST_REMOTE_TASK_ERROR
            }
            It "a session on a PC that isn't asking counts as open, and status says why" {
                Clear-Remote; Clear-VmTestLock
                Use-FakeHyperV
                Use-Remote 7; Set-VmTestLock -Task $mine -Force
                Set-Live 'PC-B' @{ '7' = '2026-10-22T09:00:00' }
                Open-State | Should Be $true
                Remove-Item Env:\VMTEST_REMOTE_LIVE
                Open-State | Should Be $true
                Clear-Remote
                Open-State | Should Be $true
                (Get-VmTestStatus) -join "`n" | Should Match "by a Claude session on PC-A, which can't be checked from here, so it counts as open\."
            }
            It 'a session on another PC with the same process id is another session' {
                Clear-Remote; Clear-VmTestLock
                Use-FakeHyperV
                Use-Remote 1; Set-VmTestLock -Task $mine -Force
                Clear-Remote
                $env:CLAUDE_PID = '1'; $env:CLAUDE_CODE_SESSION_ID = 'session-1'
                InModuleScope VmTest { Test-SameHolder (Get-VmTestLock $env:VMTEST_VM) } | Should Be $false
                { Assert-TaskHasVM -Repo 'Mine' -Branch 'x' } | Should Throw 'another Claude session that is still open (session session-1 on PC-A'
                Use-Remote 1 -Computer 'PC-B'
                InModuleScope VmTest { Test-SameHolder (Get-VmTestLock $env:VMTEST_VM) } | Should Be $false
                Use-Remote 1
                InModuleScope VmTest { Test-SameHolder (Get-VmTestLock $env:VMTEST_VM) } | Should Be $true
                { Assert-TaskHasVM -Repo 'Mine' -Branch 'x' } | Should Not Throw
            }
            It "another session on the same PC can take over once that PC says the holder closed" {
                Clear-Remote; Clear-VmTestLock
                Use-FakePool -FreeGB 64 @{ $first = (New-FakeVM -State 'Running') }
                Use-Remote 7; Set-VmTestLock -Task $mine -Force
                Use-Remote 9
                Set-Live 'PC-A' @{ '7' = '2026-10-22T09:00:00'; '9' = '2026-10-22T09:00:00' }
                { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' } | Should Throw 'still open (session session-7 on PC-A,'
                Set-Live 'PC-A' @{ '9' = '2026-10-22T09:00:00' }
                Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match 'took it over from a session that has closed'
                (Get-VmTestLock).pid | Should Be 9
                (Get-VmTestLock).computer | Should Be 'PC-A'
            }
            It 'status on the host names the host' {
                Clear-Remote; Clear-VmTestLock
                Use-FakeHyperV
                $env:VMTEST_ON_HOST = '1'
                (Get-VmTestStatus)[0] | Should Match "^Test VMs on ${env:COMPUTERNAME}: 1 in the pool\. $env:COMPUTERNAME has "
                Clear-Remote
                (Get-VmTestStatus)[0] | Should Match '^Test VMs: 1 in the pool\. This PC has '
            }
        } finally {
            Clear-Remote; Clear-VmTestLock
            Remove-Variable -Scope Global FakeProcs -ErrorAction SilentlyContinue
        }
    }
    Context 'the host end' {
        It "runs the host's vmtest.ps1 with the parameters and environment, and returns its exit code" {
            Mock -ModuleName VmTest Invoke-OnHost { $a = @($ArgumentList); & $ScriptBlock @a }
            $tool = Join-Path $TestDrive 'stub-host'
            New-Item -ItemType Directory $tool -Force | Out-Null
            Set-Content (Join-Path $tool 'vmtest.ps1') 'param([string]$Command, [string]$Target, [switch]$Elevated) "ran $Command [$Target] $Elevated on=$env:VMTEST_ON_HOST"; exit 7'
            try {
                $global:StubTool = $tool
                $r = InModuleScope VmTest {
                    Invoke-HostVmTest -Session 'host-session' -ToolPath $global:StubTool -Parameters @{ Command = 'run'; Target = 'echo "a b"'; Elevated = $true } -Environment @{ VMTEST_ON_HOST = '1' }
                }
                $r.code | Should Be 7
                $r.out | Should Be 'ran run [echo "a b"] True on=1'
            } finally { Remove-Item Env:\VMTEST_ON_HOST -ErrorAction SilentlyContinue }
        }
    }
    Context "'vmtest host'" {
        $before = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = Join-Path $TestDrive 'appdata-host'
        $saved = Join-Path $env:LOCALAPPDATA 'vmtest\hosts\HOSTNAME.xml'
        $cred = New-Object System.Management.Automation.PSCredential('HOSTNAME\you', (ConvertTo-SecureString 'not-a-real-password' -AsPlainText -Force))
        Mock -ModuleName VmTest Test-WSMan {}
        Mock -ModuleName VmTest New-HostSession { 'host-session' }
        Mock -ModuleName VmTest Remove-PSSession {}
        Mock -ModuleName VmTest Sync-HostTool { $true }
        Mock -ModuleName VmTest Get-CurrentNetworks { @('HomeNet|AA-BB') }
        try {
            It "says what the host needs when it doesn't answer, and saves nothing" {
                Mock -ModuleName VmTest Test-WSMan { throw 'The client cannot connect.' }
                { Install-VmTestHost -ComputerName 'HOSTNAME' -Credential $cred } | Should Throw "HOSTNAME doesn't answer PowerShell remoting: The client cannot connect. On HOSTNAME, run 'Enable-PSRemoting -Force'"
                Test-Path $saved | Should Be $false
            }
            # Pester 3.4 keeps a mock an It made for the Its after it, so each one sets Test-WSMan again.
            It "saves nothing when the account can't manage Hyper-V there" {
                Mock -ModuleName VmTest Test-WSMan {}
                Mock -ModuleName VmTest Invoke-OnHost { @{ ok = $false; why = "That account can't manage Hyper-V there: denied. Add it to the Hyper-V Administrators group on that PC, then try again." } }
                { Install-VmTestHost -ComputerName 'HOSTNAME' -Credential $cred } | Should Throw 'Connected to HOSTNAME as HOSTNAME\you, but That account can'
                Test-Path $saved | Should Be $false
                Assert-MockCalled -ModuleName VmTest Sync-HostTool -Times 0 -Exactly -Scope It
            }
            It 'saves the sign-in and the network once the checks pass, and says what that means' {
                Mock -ModuleName VmTest Test-WSMan {}
                Mock -ModuleName VmTest Invoke-OnHost { @{ ok = $true; vms = @('ClaudeTesting'); me = 'HOSTNAME\you'; console = 'HOSTNAME\you' } }
                $out = (Install-VmTestHost -ComputerName 'HOSTNAME' -Credential $cred) -join "`n"
                (Import-Clixml $saved).UserName | Should Be 'HOSTNAME\you'
                InModuleScope VmTest { Get-HostNetworks 'HOSTNAME' } | Should Be 'HomeNet|AA-BB'
                $out | Should Match 'Its VMs: ClaudeTesting\.'
                $out | Should Match "whenever this PC is on 'HomeNet', vmtest uses HOSTNAME's test VMs along with this PC's own"
                $out | Should Match 'setx VMTEST_HOST HOSTNAME'
                $out | Should Not Match 'Note:'
            }
            It '-AddNetwork adds the network this PC is on now, checking the saved sign-in and asking for no password' {
                Mock -ModuleName VmTest Get-CurrentNetworks { @('Office|CC-DD') }
                $out = (Add-VmTestHostNetwork -ComputerName 'HOSTNAME') -join "`n"
                @(InModuleScope VmTest { Get-HostNetworks 'HOSTNAME' }) -join ',' | Should Be 'HomeNet|AA-BB,Office|CC-DD'
                $out | Should Match "on 'HomeNet' or 'Office'"
                Assert-MockCalled -ModuleName VmTest New-HostSession -Times 1 -Exactly -Scope It
                Mock -ModuleName VmTest Get-CurrentNetworks { @() }
                { Add-VmTestHostNetwork -ComputerName 'HOSTNAME' } | Should Throw "can't identify the network this PC is on"
            }
            It "warns when the account isn't the one signed in at the host's screen" {
                Mock -ModuleName VmTest Test-WSMan {}
                Mock -ModuleName VmTest Invoke-OnHost { @{ ok = $true; vms = @(); me = 'HOSTNAME\you'; console = 'HOSTNAME\someone' } }
                (Install-VmTestHost -ComputerName 'HOSTNAME' -Credential $cred) -join "`n" | Should Match 'Note: this signs in to HOSTNAME as HOSTNAME\\you, but HOSTNAME\\someone is signed in'
            }
            It 'gives the whole command line to save a sign-in' {
                Remove-Item $saved -Force
                { InModuleScope VmTest { Get-HostCredential 'HOSTNAME' } } | Should Throw ('powershell -NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $root 'vmtest.ps1') + '" host HOSTNAME')
            }
        } finally { $env:LOCALAPPDATA = $before }
    }
    Context 'vmtest.ps1 with VMTEST_HOST set' {
        # vmtest.ps1 itself, with a stand-in module, in its own PowerShell, as Claude runs it.
        $stub = Join-Path $TestDrive 'stub-client'
        New-Item -ItemType Directory $stub -Force | Out-Null
        Copy-Item (Join-Path $root 'vmtest.ps1') $stub
        Set-Content (Join-Path $stub 'VmTest.psm1') @'
function Get-VmTestHosts { @() }
function Assert-HostNameHere { }
function Test-ForwardToHost { $true }
function Invoke-VmTestOnHost {
    param($Command, $Parameters)
    if ($env:VMTEST_STUB_THROW) { throw 'the host went away' }
    [pscustomobject]@{ Output = @("forwarded $Command [$($Parameters.Target)]"); ExitCode = 7 }
}
'@
        function Invoke-Client { $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $stub 'vmtest.ps1') @args 2>&1; [pscustomobject]@{ Out = ($out -join "`n"); Code = $LASTEXITCODE } }
        It 'prints what the host printed and exits with its exit code' {
            $r = Invoke-Client run 'exit 7'
            $r.Out | Should Be 'forwarded run [exit 7]'
            $r.Code | Should Be 7
        }
        It 'says what failed and exits 1 when forwarding fails' {
            $env:VMTEST_STUB_THROW = '1'
            try { $r = Invoke-Client windows } finally { Remove-Item Env:\VMTEST_STUB_THROW }
            $r.Out | Should Be 'vmtest windows failed: the host went away'
            $r.Code | Should Be 1
        }
        It "never forwards 'host'" {
            $r = Invoke-Client host
            $r.Out | Should Match "'vmtest host' needs the name of the PC"
            $r.Code | Should Be 1
        }
    }
    Remove-Item Env:\VMTEST_STATE, Env:\VMTEST_HOST_PATH
    Remove-Variable -Scope Global HostRuns, HostAnswer, PlanArgs, StubTool -ErrorAction SilentlyContinue
}

Describe 'several PCs (VMTEST_HOSTS)' {
    $env:VMTEST_STATE = Join-Path $TestDrive 'several'
    $first = $env:VMTEST_VM
    $mine = Resolve-Task -Repo 'Mine' -Branch 'x'
    $other = Resolve-Task -Repo 'Other' -Branch 'work'
    $both = @('local', 'HOSTB')

    # A fake world of PCs: what 'where' says on each, and how 'begin' answers there. A PC missing
    # from it can't be reached.
    function New-Where([string]$Holds, [string[]]$CheckpointOn = @(), [object[]]$Session = @(), [switch]$Taken, [int]$Free = 1) {
        [pscustomobject]@{ computer = 'X'; repo = 'Mine'; branch = 'x'; taskError = $null; vms = 3; free = $Free; holds = [string]$Holds
            checkpointOn = @($CheckpointOn); taken = [bool]$Taken; session = @($Session) }
    }
    $global:ReadyBegin = { param($q) @{ code = 0; out = "The test VM 'V' is ready for Mine / x, started from Clean." } }
    $global:BusyBegin = { param($q) @{ code = 1; busy = $true; out = 'vmtest begin failed: every VM here is busy.' } }
    # Busy for a free VM only; with an idle one allowed, it takes that.
    $global:IdleBegin = { param($q) if ($q.FreeOnly) { @{ code = 1; busy = $true; out = 'vmtest begin failed: none free.' } } else { @{ code = 0; out = "The test VM 'V' is ready; Other / work had held it unused, so its state was saved first." } } }
    function Use-World([hashtable]$World) {
        $global:World = $World
        $global:AtCalls = New-Object System.Collections.Generic.List[string]
        Mock -ModuleName VmTest Invoke-VmTestAt {
            $global:AtCalls.Add("$HostName $Command$(if ($Parameters.FreeOnly) { ' free' })")
            $w = $global:World[$HostName]
            if (-not $w -or ($Command -eq 'begin' -and $w.Begin -eq 'off')) { return [pscustomobject]@{ Output = @("Couldn't reach ${HostName}: it's off."); ExitCode = 1; Busy = $false; Unreachable = $true } }
            switch ($Command) {
                'where' { [pscustomobject]@{ Output = @($w.Where | ConvertTo-Json -Compress -Depth 4); ExitCode = 0; Busy = $false } }
                'begin' { $a = & $w.Begin $Parameters; [pscustomobject]@{ Output = @($a.out); ExitCode = $a.code; Busy = [bool]$a.busy; SameTask = [bool]$a.sameTask } }
                default {
                    $code = if ($w.Code) { $w.Code } else { 0 }
                    $out = if ($w.Out) { $w.Out } else { "$Command ran on $HostName" }
                    [pscustomobject]@{ Output = @($out); ExitCode = $code; Busy = $false }
                }
            }
        }
    }
    function Invoke-Routed([string]$Command, [hashtable]$Parameters = @{}) {
        $p = @{ Repo = 'Mine'; Branch = 'x' } + $Parameters
        Invoke-VmTestRouted -Command $Command -Parameters $p -Hosts $both
    }
    function Reset-Placed { Get-ChildItem $env:VMTEST_STATE -Filter 'placed-*' -ErrorAction SilentlyContinue | Remove-Item -Force; Clear-VmTestLock -VMName $first }

    Context 'which PCs' {
        $before = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = Join-Path $TestDrive 'appdata-several'
        $hosts = Join-Path $env:LOCALAPPDATA 'vmtest\hosts'
        New-Item -ItemType Directory $hosts -Force | Out-Null
        Mock -ModuleName VmTest Test-LocalTestVMs { $true }
        Mock -ModuleName VmTest Get-CurrentNetworks { @('HomeNet|AA-BB') }
        try {
            It "is just this PC's own VMs, as before, with no other PC set up" {
                @(Get-VmTestHosts).Count | Should Be 0
            }
            It 'adds a PC set up with vmtest host, while this PC is on a network it was set up on' {
                Set-Content (Join-Path $hosts 'HOSTB.xml') 'sign-in'
                Set-Content (Join-Path $hosts 'HOSTB.json') '{"networks":["HomeNet|AA-BB"]}'
                @(Get-VmTestHosts) -join ',' | Should Be 'local,HOSTB'
            }
            It 'ignores a network recorded by name alone, which could be anyone''s' {
                Set-Content (Join-Path $hosts 'HOSTB.json') '{"networks":["HomeNet"]}'
                Mock -ModuleName VmTest Get-CurrentNetworks { @('HomeNet') }
                @(Get-VmTestHosts).Count | Should Be 0
                Mock -ModuleName VmTest Get-CurrentNetworks { @('HomeNet|AA-BB') }
                Set-Content (Join-Path $hosts 'HOSTB.json') '{"networks":["HomeNet|AA-BB"]}'
            }
            It 'leaves it out on a network with the same name but another router' {
                Mock -ModuleName VmTest Get-CurrentNetworks { @('HomeNet|EE-FF') }
                @(Get-VmTestHosts).Count | Should Be 0
                Mock -ModuleName VmTest Get-CurrentNetworks { @('HomeNet|AA-BB') }
            }
            It 'leaves it out on any other network, and when no network was recorded for it' {
                Mock -ModuleName VmTest Get-CurrentNetworks { @('CoffeeShop') }
                @(Get-VmTestHosts).Count | Should Be 0
                Mock -ModuleName VmTest Get-CurrentNetworks { @('HomeNet|AA-BB') }
                Remove-Item (Join-Path $hosts 'HOSTB.json')
                @(Get-VmTestHosts).Count | Should Be 0
                Set-Content (Join-Path $hosts 'HOSTB.json') '{"networks":["HomeNet|AA-BB"]}'
            }
            It "uses just that PC when this one has no test VMs" {
                Mock -ModuleName VmTest Test-LocalTestVMs { $false }
                @(Get-VmTestHosts) -join ',' | Should Be 'HOSTB'
                Mock -ModuleName VmTest Test-LocalTestVMs { $true }
            }
            It 'VMTEST_HOSTS lists them instead, in order, with local and this PC''s name for this PC' {
                $env:VMTEST_HOSTS = "HOSTC, $env:COMPUTERNAME;HOSTC"
                try { @(Get-VmTestHosts) -join ',' | Should Be 'HOSTC,local' } finally { Remove-Item Env:\VMTEST_HOSTS }
                $env:VMTEST_HOSTS = 'local'
                try { @(Get-VmTestHosts).Count | Should Be 0 } finally { Remove-Item Env:\VMTEST_HOSTS }
                $env:VMTEST_HOSTS = '..\x'
                try { { Get-VmTestHosts } | Should Throw "isn't a usable computer name" } finally { Remove-Item Env:\VMTEST_HOSTS }
            }
            It "-HostName must name the PC a command that isn't spread runs on" {
                Assert-HostNameHere 'local'
                Assert-HostNameHere $env:COMPUTERNAME
                { Assert-HostNameHere 'HOSTB' } | Should Throw "only using this PC ($env:COMPUTERNAME)'s test VMs right now, so it won't run this on 'HOSTB'"
                $env:VMTEST_HOST = 'HOSTB'
                try {
                    Assert-HostNameHere 'HOSTB'
                    { Assert-HostNameHere 'local' } | Should Throw "only using HOSTB's test VMs"
                } finally { Remove-Item Env:\VMTEST_HOST }
            }
            It 'with both VMTEST_HOSTS and VMTEST_HOST set, VMTEST_HOSTS decides' {
                $env:VMTEST_HOST = 'HOSTC'; $env:VMTEST_HOSTS = 'local,HOSTB'
                try {
                    Test-ForwardToHost | Should Be $false
                    @(Get-VmTestHosts) -join ',' | Should Be 'local,HOSTB'
                } finally { Remove-Item Env:\VMTEST_HOST, Env:\VMTEST_HOSTS }
            }
            It 'VMTEST_HOST still means that one PC alone, and the PC a command went to never spreads it again' {
                $env:VMTEST_HOST = 'HOSTB'
                try { @(Get-VmTestHosts).Count | Should Be 0 } finally { Remove-Item Env:\VMTEST_HOST }
                foreach ($v in 'VMTEST_ON_HOST', 'VMTEST_ROUTED') {
                    Set-Item "Env:\$v" '1'
                    try { @(Get-VmTestHosts).Count | Should Be 0 } finally { Remove-Item "Env:\$v" }
                }
            }
        } finally { $env:LOCALAPPDATA = $before }
    }

    Context 'which networks' {
        It 'counts only networks on real adapters or a Hyper-V external switch, not a VPN' {
            Mock -ModuleName VmTest Get-NetAdapter { [pscustomobject]@{ InterfaceIndex = 21 } } -ParameterFilter { $PSBoundParameters.ContainsKey('Physical') }
            Mock -ModuleName VmTest Get-NetAdapter { [pscustomobject]@{ InterfaceIndex = 25 } } -ParameterFilter { "$Name" -eq 'vEthernet (External)' }
            Mock -ModuleName VmTest Get-VMSwitch { [pscustomobject]@{ Name = 'External' } }
            Mock -ModuleName VmTest Get-NetConnectionProfile {
                [pscustomobject]@{ Name = 'Tailscale'; InterfaceIndex = 47 }
                [pscustomobject]@{ Name = 'HomeNet'; InterfaceIndex = 25 }
                [pscustomobject]@{ Name = 'Desk'; InterfaceIndex = 21 }
                [pscustomobject]@{ Name = 'Unidentified network'; InterfaceIndex = 31 }
            }
            Mock -ModuleName VmTest Get-NetRoute { [pscustomobject]@{ NextHop = "10.0.$InterfaceIndex.1" } }
            Mock -ModuleName VmTest Get-NetNeighbor {
                if ($InterfaceIndex -eq 25) { [pscustomobject]@{ LinkLayerAddress = '9c-c9-eb-28-88-46' } }
                elseif ($InterfaceIndex -eq 21) { [pscustomobject]@{ LinkLayerAddress = '00-00-00-00-00-00' } }
            }
            # Desk's router can't be seen, so it can't be told from a copy and doesn't count.
            @(InModuleScope VmTest { Get-CurrentNetworks }) -join ',' | Should Be 'HomeNet|9C-C9-EB-28-88-46'
            InModuleScope VmTest { Format-Network 'HomeNet|9C-C9-EB-28-88-46' } | Should Be "'HomeNet'"
        }
    }

    Context 'begin' {
        It 'takes a free VM on another PC when every VM here is busy, and remembers where' {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where -Free 0); Begin = $global:BusyBegin }; HOSTB = @{ Where = (New-Where); Begin = $global:ReadyBegin } }
            $r = Invoke-Routed 'begin'
            $r.ExitCode | Should Be 0
            $r.Output[0] | Should Be "On HOSTB: The test VM 'V' is ready for Mine / x, started from Clean."
            InModuleScope VmTest { Get-PlacedHost (Resolve-Task -Repo 'Mine' -Branch 'x') } | Should Be 'HOSTB'
        }
        It 'takes a free VM on another PC before saving and taking an idle one here' {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where -Free 0); Begin = $global:IdleBegin }; HOSTB = @{ Where = (New-Where); Begin = $global:ReadyBegin } }
            (Invoke-Routed 'begin').Output[0] | Should Match '^On HOSTB:'
            @($global:AtCalls | Where-Object { $_ -like '* begin*' }) -join '|' | Should Be 'local begin free|HOSTB begin free'
        }
        It 'takes an idle VM only once no PC has a free one' {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where -Free 0); Begin = $global:IdleBegin }; HOSTB = @{ Where = (New-Where -Free 0); Begin = $global:BusyBegin } }
            $r = Invoke-Routed 'begin'
            $r.Output[0] | Should Match "^On this PC \($env:COMPUTERNAME\): The test VM 'V' is ready; Other / work had held it unused"
            @($global:AtCalls | Where-Object { $_ -like '* begin*' }) -join '|' | Should Be 'local begin free|HOSTB begin free|local begin'
            InModuleScope VmTest { Get-PlacedHost (Resolve-Task -Repo 'Mine' -Branch 'x') } | Should Be 'local'
        }
        It "tries the PC with this task's checkpoint first" {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where); Begin = $global:ReadyBegin }; HOSTB = @{ Where = (New-Where -CheckpointOn 'ClaudeTesting-2'); Begin = $global:ReadyBegin } }
            (Invoke-Routed 'begin').Output[0] | Should Match '^On HOSTB:'
        }
        It 'carries on where this task already holds a VM, and nowhere else' {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where); Begin = $global:ReadyBegin }; HOSTB = @{ Where = (New-Where -Holds 'ClaudeTesting'); Begin = $global:ReadyBegin } }
            (Invoke-Routed 'begin').Output[0] | Should Match '^On HOSTB:'
            @($global:AtCalls | Where-Object { $_ -like '* begin*' }) -join '|' | Should Be 'HOSTB begin'
        }
        It 'gives a named task a VM on any PC even when the session holds one for another task' {
            Reset-Placed
            $o = [pscustomobject]@{ vm = 'ClaudeTesting-3'; repo = 'Other'; branch = 'work'; task = '' }
            Use-World @{ local = @{ Where = (New-Where); Begin = $global:ReadyBegin }; HOSTB = @{ Where = (New-Where -Session $o); Begin = $global:ReadyBegin } }
            $env:VMTEST_TASK = 'nvda'
            try { $r = Invoke-Routed 'begin' } finally { Remove-Item Env:\VMTEST_TASK }
            $r.ExitCode | Should Be 0
        }
        It 'refuses a second VM for this session on any PC, as on one, and starts nothing' {
            Reset-Placed
            $o = [pscustomobject]@{ vm = 'ClaudeTesting-3'; repo = 'Other'; branch = 'work' }
            Use-World @{ local = @{ Where = (New-Where); Begin = $global:ReadyBegin }; HOSTB = @{ Where = (New-Where -Session $o); Begin = $global:ReadyBegin } }
            $r = Invoke-Routed 'begin'
            $r.ExitCode | Should Be 1
            $r.Output -join ' ' | Should Match "This session already holds 'ClaudeTesting-3' on HOSTB for Other / work, and this is Mine / x"
            @($global:AtCalls | Where-Object { $_ -like '* begin*' }).Count | Should Be 0
        }
        It 'says what every PC said when none has a VM to give' {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where -Free 0); Begin = $global:BusyBegin }; HOSTB = @{ Where = (New-Where -Free 0); Begin = $global:BusyBegin } }
            $r = Invoke-Routed 'begin'
            $r.ExitCode | Should Be 1
            $r.Output -join '|' | Should Be "vmtest begin failed: no test VM is free on any PC.|On this PC ($env:COMPUTERNAME): every VM here is busy.|On HOSTB: every VM here is busy."
        }
        It "skips a PC that can't be reached, and says so" {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where -Free 0); Begin = $global:BusyBegin } }
            $r = Invoke-Routed 'begin'
            $r.Output -join '|' | Should Match "On this PC \($env:COMPUTERNAME\): every VM here is busy\.\|Couldn't reach HOSTB: it's off\.$"
            Use-World @{ local = @{ Where = (New-Where); Begin = $global:ReadyBegin } }
            (Invoke-Routed 'begin').ExitCode | Should Be 0
        }
        It '-HostName keeps to that PC' {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where); Begin = $global:ReadyBegin }; HOSTB = @{ Where = (New-Where); Begin = $global:ReadyBegin } }
            (Invoke-Routed 'begin' @{ HostName = 'HOSTB' }).Output[0] | Should Match '^On HOSTB:'
            @($global:AtCalls | Where-Object { $_ -like '* begin*' }) -join '|' | Should Be 'HOSTB begin'
            { Invoke-Routed 'begin' @{ HostName = 'NOPE' } } | Should Throw "'NOPE' isn't one of the PCs vmtest uses"
        }
        It "stops, rather than take a second VM elsewhere, when another open session has this task's VM" {
            Reset-Placed
            $global:SameTaskBegin = { param($q) @{ code = 1; busy = $true; sameTask = $true; out = "vmtest begin failed: 'V' is held for Mine / x by another Claude session that is still open" } }
            Use-World @{ local = @{ Where = (New-Where); Begin = $global:SameTaskBegin }; HOSTB = @{ Where = (New-Where); Begin = $global:ReadyBegin } }
            $r = Invoke-Routed 'begin'
            $r.ExitCode | Should Be 1
            $r.Output -join ' ' | Should Match 'stopped there rather than take this task a VM on another PC'
            @($global:AtCalls | Where-Object { $_ -like '* begin*' }) -join '|' | Should Be 'local begin free'
        }
        It 'stops when a begin failed partway and left this task holding the VM there' {
            Reset-Placed
            $global:FailAndHold = { param($q) $global:World.local.Where = (New-Where -Holds 'V'); @{ code = 1; out = 'vmtest begin failed: the VM never signed in.' } }
            Use-World @{ local = @{ Where = (New-Where); Begin = $global:FailAndHold }; HOSTB = @{ Where = (New-Where); Begin = $global:ReadyBegin } }
            $r = Invoke-Routed 'begin'
            $r.ExitCode | Should Be 1
            $r.Output -join ' ' | Should Match 'the VM never signed in'
            @($global:AtCalls | Where-Object { $_ -like '* begin*' }).Count | Should Be 1
        }
        It "moves on from a PC whose begin failed without taking anything, and says it wasn't busy" {
            Reset-Placed
            $global:Broken = { param($q) @{ code = 1; out = "vmtest begin failed: There's no Clean checkpoint." } }
            Use-World @{ local = @{ Where = (New-Where); Begin = $global:Broken }; HOSTB = @{ Where = (New-Where -Free 0); Begin = $global:BusyBegin } }
            $r = Invoke-Routed 'begin'
            $r.Output[0] | Should Be 'vmtest begin failed on every PC:'
            Use-World @{ local = @{ Where = (New-Where); Begin = $global:Broken }; HOSTB = @{ Where = (New-Where); Begin = $global:ReadyBegin } }
            (Invoke-Routed 'begin').Output[0] | Should Match '^On HOSTB:'
        }
        It "says the task's saved checkpoint stayed on the other PC when it starts from Clean elsewhere" {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where -CheckpointOn 'ClaudeTesting' -Free 0); Begin = $global:BusyBegin }; HOSTB = @{ Where = (New-Where); Begin = $global:ReadyBegin } }
            $out = (Invoke-Routed 'begin').Output -join ' '
            $out | Should Match "^On HOSTB: "
            $out | Should Match "This task's saved checkpoint is on this PC \($env:COMPUTERNAME\), which couldn't give it a VM just now, so this started from Clean"
        }
        It 'goes on to the next PC when one answered but then could not be reached for begin' {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where); Begin = $global:ReadyBegin }; HOSTB = @{ Where = (New-Where -CheckpointOn 'ClaudeTesting'); Begin = 'off' } }
            $r = Invoke-Routed 'begin'
            $r.ExitCode | Should Be 0
            $r.Output[0] | Should Match '^On this PC'
            ($r.Output -join ' ') | Should Match "This task's saved checkpoint is on HOSTB, which couldn't give it a VM just now"
        }
        It '-Force is never used to take a VM while another PC may have a free one' {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where -Free 0); Begin = $global:IdleBegin }; HOSTB = @{ Where = (New-Where); Begin = $global:ReadyBegin } }
            (Invoke-Routed 'begin' @{ Force = $true }).Output[0] | Should Match '^On HOSTB:'
            @($global:AtCalls | Where-Object { $_ -like '* begin*' }) -join '|' | Should Be 'local begin free|HOSTB begin free'
        }
        It '-Wait goes round every PC until one frees up' {
            Reset-Placed
            $global:Rounds = 0
            Mock -ModuleName VmTest Start-Sleep { $global:Rounds++; $global:World.HOSTB.Begin = $global:ReadyBegin }
            Mock -ModuleName VmTest Write-Host {}
            Use-World @{ local = @{ Where = (New-Where -Free 0); Begin = $global:BusyBegin }; HOSTB = @{ Where = (New-Where -Free 0); Begin = $global:BusyBegin } }
            $r = Invoke-Routed 'begin' @{ Wait = $true; Timeout = 20 }
            $r.ExitCode | Should Be 0
            $r.Output[0] | Should Match '^On HOSTB:'
            $global:Rounds | Should Be 1
        }
    }

    Context 'the other commands' {
        It "run here when this task holds a VM on this PC, without asking any other PC" {
            Reset-Placed
            Use-FakeHyperV
            Use-World @{ local = @{ Where = (New-Where) }; HOSTB = @{ Where = (New-Where) } }
            Set-VmTestLock -Task $mine -VMName $first -Force
            (Invoke-Routed 'windows').Here | Should Be $true
            $global:AtCalls.Count | Should Be 0
        }
        It 'go straight to the PC the task was placed on' {
            Reset-Placed
            InModuleScope VmTest { Set-PlacedHost -Task (Resolve-Task -Repo 'Mine' -Branch 'x') -HostName 'HOSTB' }
            Use-World @{ local = @{ Where = (New-Where) }; HOSTB = @{ Where = (New-Where -Holds 'ClaudeTesting'); Out = 'Exit code 4'; Code = 4 } }
            $r = Invoke-Routed 'run' @{ Target = 'exit 4' }
            $r.Output -join '' | Should Be 'Exit code 4'
            $r.ExitCode | Should Be 4
            $global:AtCalls -join '|' | Should Be 'HOSTB run'
        }
        It 'ask every PC when there is no note of where, and remember the answer' {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where) }; HOSTB = @{ Where = (New-Where -Holds 'ClaudeTesting') } }
            (Invoke-Routed 'keys' @{ Target = '{TAB}' }).Output | Should Be 'keys ran on HOSTB'
            InModuleScope VmTest { Get-PlacedHost (Resolve-Task -Repo 'Mine' -Branch 'x') } | Should Be 'HOSTB'
        }
        It 'look on the other PCs when the note of where is out of date' {
            Reset-Placed
            InModuleScope VmTest { Set-PlacedHost -Task (Resolve-Task -Repo 'Mine' -Branch 'x') -HostName 'HOSTB' }
            Use-World @{ local = @{ Where = (New-Where) }; HOSTB = @{ Where = (New-Where); Out = "vmtest windows failed: Mine / x doesn't hold a test VM."; Code = 1 }
                HOSTC = @{ Where = (New-Where -Holds 'ClaudeTesting') } }
            $r = Invoke-VmTestRouted -Command 'windows' -Parameters @{ Repo = 'Mine'; Branch = 'x' } -Hosts @('local', 'HOSTB', 'HOSTC')
            $r.Output | Should Be 'windows ran on HOSTC'
        }
        It 'say why there is no VM from this PC when no PC knows the task' {
            Reset-Placed
            Use-World @{ local = @{ Where = (New-Where) }; HOSTB = @{ Where = (New-Where) } }
            (Invoke-Routed 'windows').Here | Should Be $true
        }
        It 'end puts back the VM and removes checkpoints on every PC that has them, then forgets where' {
            Reset-Placed
            InModuleScope VmTest { Set-PlacedHost -Task (Resolve-Task -Repo 'Mine' -Branch 'x') -HostName 'HOSTB' }
            Use-World @{ local = @{ Where = (New-Where -CheckpointOn 'ClaudeTesting-2') }; HOSTB = @{ Where = (New-Where -Holds 'ClaudeTesting') } }
            $r = Invoke-Routed 'end'
            $r.ExitCode | Should Be 0
            # The PC holding the VM goes first, so a refusal there stops the rest.
            $r.Output -join '|' | Should Be "On HOSTB: end ran on HOSTB|On this PC ($env:COMPUTERNAME): end ran on local"
            InModuleScope VmTest { Get-PlacedHost (Resolve-Task -Repo 'Mine' -Branch 'x') } | Should BeNullOrEmpty
        }
        It 'end -Force resets a VM only on the PC holding the task, never on one with just its checkpoint' {
            Reset-Placed
            $global:EndParams = @{}
            Use-World @{ local = @{ Where = (New-Where -CheckpointOn 'ClaudeTesting') }; HOSTB = @{ Where = (New-Where -Holds 'ClaudeTesting') } }
            Mock -ModuleName VmTest Invoke-VmTestAt {
                if ($Command -eq 'end') { $global:EndParams[$HostName] = @{} + $Parameters; return [pscustomobject]@{ Output = @('ended'); ExitCode = 0; Busy = $false } }
                $w = $global:World[$HostName]
                [pscustomobject]@{ Output = @($w.Where | ConvertTo-Json -Compress -Depth 4); ExitCode = 0; Busy = $false }
            }
            (Invoke-Routed 'end' @{ Force = $true }).ExitCode | Should Be 0
            $global:EndParams.HOSTB.Force | Should Be $true
            $global:EndParams.local.ContainsKey('Force') | Should Be $false
            Use-World @{ local = @{ Where = (New-Where -CheckpointOn 'ClaudeTesting') }; HOSTB = @{ Where = (New-Where) } }
            Mock -ModuleName VmTest Invoke-VmTestAt {
                if ($Command -eq 'end') { return [pscustomobject]@{ Output = @('ended'); ExitCode = 0; Busy = $false } }
                [pscustomobject]@{ Output = @($global:World[$HostName].Where | ConvertTo-Json -Compress -Depth 4); ExitCode = 0; Busy = $false }
            }
            (Invoke-Routed 'end' @{ Force = $true }).Output -join ' ' | Should Match "-Force wasn't used: this task holds no VM"
        }
        It "end does nothing anywhere when a PC can't be reached, unless -HostName names the PC" {
            Reset-Placed
            InModuleScope VmTest { Set-PlacedHost -Task (Resolve-Task -Repo 'Mine' -Branch 'x') -HostName 'HOSTB' }
            # HOSTB may hold the task's VM for a session still using it, so this PC's checkpoint stays too.
            Use-World @{ local = @{ Where = (New-Where -CheckpointOn $first) } }
            $r = Invoke-Routed 'end'
            $r.ExitCode | Should Be 1
            @($global:AtCalls | Where-Object { $_ -like '* end' }).Count | Should Be 0
            $r.Output -join '|' | Should Match "vmtest end did nothing: HOSTB couldn't be reached"
            $r.Output -join '|' | Should Match "Couldn't reach HOSTB: it's off\."
            $r.Output -join '|' | Should Match 'give -HostName'
            InModuleScope VmTest { Get-PlacedHost (Resolve-Task -Repo 'Mine' -Branch 'x') } | Should Be 'HOSTB'
            # Named, it ends on that PC only, and still keeps the note of where until HOSTB is reached.
            $r = Invoke-Routed 'end' @{ HostName = 'local' }
            $r.ExitCode | Should Be 0
            @($global:AtCalls | Where-Object { $_ -like '* end' }) -join '|' | Should Be 'local end'
            $r.Output -join '|' | Should Match "Couldn't reach HOSTB: it's off\. Any checkpoint this task has there is still there"
            InModuleScope VmTest { Get-PlacedHost (Resolve-Task -Repo 'Mine' -Branch 'x') } | Should Be 'HOSTB'
        }
        It 'status shows every PC, and still answers when one is away' {
            Use-World @{ local = @{ Where = (New-Where); Out = 'Test VMs on this PC: 3' }; HOSTB = @{ Where = (New-Where); Out = 'Test VMs on HOSTB: 3' } }
            $r = Invoke-VmTestRouted -Command 'status' -Parameters @{} -Hosts $both
            $r.Output -join '|' | Should Be "Test VMs on 2 PCs: this PC ($env:COMPUTERNAME) and HOSTB.||Test VMs on this PC: 3||Test VMs on HOSTB: 3"
            $r.ExitCode | Should Be 0
            Use-World @{ local = @{ Where = (New-Where); Out = 'Test VMs on this PC: 3' } }
            $r = Invoke-VmTestRouted -Command 'status' -Parameters @{} -Hosts $both
            $r.Output[-1] | Should Be "Couldn't reach HOSTB: it's off."
            $r.ExitCode | Should Be 0
        }
        It 'where says which PC and VM the task holds, and where its checkpoints are' {
            Use-World @{ local = @{ Where = (New-Where -CheckpointOn 'ClaudeTesting-2' -Free 2) }; HOSTB = @{ Where = (New-Where -Holds 'ClaudeTesting' -CheckpointOn 'ClaudeTesting' -Free 2) } }
            $out = (Invoke-Routed 'where').Output -join '|'
            $out | Should Be ("Mine / x has a saved checkpoint on 'ClaudeTesting-2' on this PC ($env:COMPUTERNAME).|this PC ($env:COMPUTERNAME) has 2 of its 3 test VMs free.|" +
                "Mine / x holds 'ClaudeTesting' on HOSTB.|HOSTB has 2 of its 3 test VMs free.")
            Use-World @{ local = @{ Where = (New-Where) } }
            (Invoke-Routed 'where').Output[0] | Should Be "Mine / x doesn't hold a test VM on any PC."
        }
        It 'prepare goes to the one other PC when this PC has no test VMs, and asks which when there are several' {
            Use-World @{ HOSTB = @{ Where = (New-Where) }; HOSTC = @{ Where = (New-Where) } }
            Mock -ModuleName VmTest Test-LocalTestVMs { $false }
            (Invoke-VmTestRouted -Command 'prepare' -Parameters @{} -Hosts @('HOSTB')).Output | Should Be 'On HOSTB: prepare ran on HOSTB'
            { Invoke-VmTestRouted -Command 'prepare' -Parameters @{} -Hosts @('HOSTB', 'HOSTC') } | Should Throw 'Say which PC to prepare: -HostName HOSTB or -HostName HOSTC.'
            Mock -ModuleName VmTest Test-LocalTestVMs { $true }
            { Invoke-VmTestRouted -Command 'prepare' -Parameters @{} -Hosts @('HOSTB') } | Should Throw 'Say which PC to prepare: -HostName HOSTB or -HostName local.'
        }
        It 'prepare stays on this PC unless -HostName names another' {
            Use-World @{ local = @{ Where = (New-Where) }; HOSTB = @{ Where = (New-Where) } }
            (Invoke-VmTestRouted -Command 'prepare' -Parameters @{} -Hosts $both).Here | Should Be $true
            (Invoke-VmTestRouted -Command 'prepare' -Parameters @{ HostName = 'HOSTB'; Pool = $true } -Hosts $both).Output | Should Be 'On HOSTB: prepare ran on HOSTB'
        }
        It "prepare for a task goes to the PC where that task holds its VM, not this PC's first VM" {
            Use-World @{ local = @{ Where = (New-Where -Free 1) }; HOSTB = @{ Where = (New-Where -Holds 'ClaudeTesting-3' -Free 0) } }
            (Invoke-VmTestRouted -Command 'prepare' -Parameters @{ Repo = 'Mine'; Branch = 'x'; Force = $true } -Hosts $both).Output | Should Be 'On HOSTB: prepare ran on HOSTB'
            Use-World @{ local = @{ Where = (New-Where -Holds 'ClaudeTesting') }; HOSTB = @{ Where = (New-Where) } }
            (Invoke-VmTestRouted -Command 'prepare' -Parameters @{ Repo = 'Mine'; Branch = 'x'; Force = $true } -Hosts $both).Here | Should Be $true
        }
        It 'prepare for a task that holds no VM anywhere stops, rather than remaking some other VM' {
            Use-World @{ local = @{ Where = (New-Where -Free 1) }; HOSTB = @{ Where = (New-Where -Free 1) } }
            { Invoke-VmTestRouted -Command 'prepare' -Parameters @{ Repo = 'Mine'; Branch = 'x'; Force = $true } -Hosts $both } | Should Throw 'holds no VM on any PC'
            @($global:AtCalls | Where-Object { $_ -like '* prepare' }).Count | Should Be 0
        }
        It 'a bare prepare -Force goes to the PC where the task from this folder holds its VM' {
            Use-World @{ local = @{ Where = (New-Where -Free 1) }; HOSTB = @{ Where = (New-Where -Holds 'ClaudeTesting-3' -Free 0) } }
            # The tests run inside a git checkout, so the folder names a task.
            (Invoke-VmTestRouted -Command 'prepare' -Parameters @{ Force = $true } -Hosts $both).Output | Should Be 'On HOSTB: prepare ran on HOSTB'
            Use-World @{ local = @{ Where = (New-Where -Free 1) }; HOSTB = @{ Where = (New-Where -Free 1) } }
            { Invoke-VmTestRouted -Command 'prepare' -Parameters @{ Force = $true } -Hosts $both } | Should Throw 'holds no VM on any PC'
            # Outside any repo there's no task at all.
            Push-Location $TestDrive
            try { { Invoke-VmTestRouted -Command 'prepare' -Parameters @{ Force = $true } -Hosts $both } | Should Throw 'give -HostName and -VM' }
            finally { Pop-Location }
            @($global:AtCalls | Where-Object { $_ -like '* prepare' }).Count | Should Be 0
        }
        It "end asks the PC holding the task's VM first, and touches no other PC when that one refuses" {
            Use-World @{ local = @{ Where = (New-Where -CheckpointOn 'ClaudeTesting') }; HOSTB = @{ Where = (New-Where -Holds 'ClaudeTesting-3'); Code = 1; Out = "vmtest end failed: held by another Claude session that is still open" } }
            $r = Invoke-Routed 'end'
            $r.ExitCode | Should Be 1
            @($global:AtCalls | Where-Object { $_ -like '* end' }) -join '|' | Should Be 'HOSTB end'
            ($r.Output -join ' ') | Should Match "nothing was done on this PC .*checkpoints there are kept"
            Use-World @{ local = @{ Where = (New-Where -CheckpointOn 'ClaudeTesting') }; HOSTB = @{ Where = (New-Where -Holds 'ClaudeTesting-3') } }
            $r = Invoke-Routed 'end'
            @($global:AtCalls | Where-Object { $_ -like '* end' }) -join '|' | Should Be 'HOSTB end|local end'
        }
        It 'a typed delete list for cleanup never reaches any PC, and -Target is no way round it' {
            Use-World @{ local = @{ Where = (New-Where) }; HOSTB = @{ Where = (New-Where) } }
            $list = '[{"vm":"ClaudeTesting","checkpoint":"task Mine x 000000","created":""}]'
            { Invoke-VmTestRouted -Command 'cleanup' -Parameters @{ CleanupList = $list } -Hosts $both } | Should Throw "is for vmtest's own use"
            { Invoke-VmTestRouted -Command 'cleanup' -Parameters @{ CleanupList = $list; HostName = 'HOSTB' } -Hosts $both } | Should Throw "is for vmtest's own use"
            # The old way in: -Target with -Apply is now just a cleanup, which decides for itself.
            Invoke-VmTestRouted -Command 'cleanup' -Parameters @{ Apply = $true; Target = $list; HostName = 'HOSTB' } -Hosts $both | Out-Null
            Assert-MockCalled -ModuleName VmTest Invoke-VmTestAt -ParameterFilter { $Parameters.ContainsKey('CleanupList') -or $Parameters.ContainsKey('Target') } -Times 0 -Exactly -Scope It
        }
    }

    Context 'on each PC' {
        $env:VMTEST_POOL = '2'
        try {
            function Set-Idle([string]$VMName, $Task, [int]$MinutesAgo) {
                Set-VmTestLock -Task $Task -VMName $VMName -Force
                $p = Join-Path $env:VMTEST_STATE $(if ($VMName -eq $first) { 'lock.json' } else { "lock-$VMName.json" })
                $l = Get-Content $p -Raw | ConvertFrom-Json
                $l.since = (Get-Date).AddMinutes(-$MinutesAgo).ToString('s')
                $l | ConvertTo-Json | Set-Content $p
            }
            function Use-IdleAndBusy {
                foreach ($n in $first, $second) { Clear-VmTestLock -VMName $n }
                Use-FakePool @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM -State 'Running') }
                Set-Idle $first $other 300
                Set-Idle $second (Resolve-Task -Repo 'Third' -Branch 'y') 5
            }
            It 'begin turns automatic start off on the pool VMs it does not hand out, and leaves them saved' {
                foreach ($n in $first, $second) { Clear-VmTestLock -VMName $n }
                Use-FakePool @{ $first = (New-FakeVM -State 'Saved'); $second = (New-FakeVM -State 'Saved' -AutoStart 'StartIfRunning') }
                Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' -VM $first | Out-Null
                $global:Fake.VMs[$second].AutoStart | Should Be 'Nothing'
                $global:Fake.VMs[$second].State | Should Be 'Saved'
                foreach ($n in $first, $second) { Clear-VmTestLock -VMName $n }
            }
            It "with -FreeOnly, begin doesn't save and take an idle VM, and says it's busy" {
                Use-IdleAndBusy
                $err = $null
                try { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' -FreeOnly } catch { $err = $_ }
                $err.Exception.Data['vmtestBusy'] | Should Be $true
                @(Get-AllCalls).Count | Should Be 0
                Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' | Should Match 'Other / work had held it unused'
            }
            It 'with -FreeOnly, begin still takes the idle VM holding this task''s checkpoint, but never uses -Force' {
                Use-IdleAndBusy
                $global:Fake.VMs[$first].Checkpoints.Add($mine.Checkpoint)
                Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' -FreeOnly | Should Match 'Other / work had held it unused'
                Use-IdleAndBusy
                Set-Idle $first $other 5
                $err = $null
                try { Invoke-VmTestBegin -Repo 'Mine' -Branch 'x' -FreeOnly -Force } catch { $err = $_ }
                $err.Exception.Data['vmtestBusy'] | Should Be $true
            }
            It "marks another open session's hold on this same task, so a begin across PCs waits for it" {
                $env:CLAUDE_PID = "$PID"; $env:CLAUDE_CODE_SESSION_ID = 'me'
                try {
                    $lock = [pscustomobject]@{ vm = 'V'; pid = 999999; started = '2026-01-01T00:00:00'; session = 'other'; since = (Get-Date).ToString('s'); checkpoint = $mine.Checkpoint }
                    Mock -ModuleName VmTest Test-HolderOpen { $true }
                    $err = $null
                    $global:SameLock = $lock; $global:SameTask = $mine
                    try { InModuleScope VmTest { Assert-NotOtherSession $global:SameLock $global:SameTask } } catch { $err = $_ }
                    $err.Exception.Data['vmtestSameTask'] | Should Be $true
                    $err.Exception.Data['vmtestBusy'] | Should Be $true
                } finally { Remove-Item Env:\CLAUDE_PID, Env:\CLAUDE_CODE_SESSION_ID }
            }
            It 'the gate lets one command at a time in, and gives up with a busy error once its wait is over' {
                $gate = Join-Path $env:VMTEST_STATE 'vmtest-test.gate'
                $held = [System.IO.File]::Open($gate, 'OpenOrCreate', 'ReadWrite', 'None')
                try {
                    $err = $null
                    try { InModuleScope VmTest { Use-VmTestMutex -MutexName 'Local\vmtest-test' -WaitMinutes 0 -BusyMessage 'gate busy' { 'ran' } } } catch { $err = $_ }
                    $err.Exception.Message | Should Be 'gate busy'
                    $err.Exception.Data['vmtestBusy'] | Should Be $true
                } finally { $held.Dispose() }
                InModuleScope VmTest { Use-VmTestMutex -MutexName 'Local\vmtest-test' { Use-VmTestMutex -MutexName 'Local\vmtest-test' -WaitMinutes 0 { 'nested ran' } } } | Should Be 'nested ran'
                # Let go afterwards, even after a failure inside.
                try { InModuleScope VmTest { Use-VmTestMutex -MutexName 'Local\vmtest-test' { throw 'inside' } } } catch { }
                InModuleScope VmTest { Use-VmTestMutex -MutexName 'Local\vmtest-test' -WaitMinutes 0 { 'free again' } } | Should Be 'free again'
                # A folder it can't use is an error at once, not ten minutes of 'busy'.
                $before = $env:VMTEST_STATE
                $env:VMTEST_STATE = Join-Path $TestDrive 'a-file'
                Set-Content $env:VMTEST_STATE 'not a folder'
                $err = $null
                try { InModuleScope VmTest { Use-VmTestMutex -MutexName 'Local\vmtest-test' -WaitMinutes 1 { 'ran' } } } catch { $err = $_ }
                $env:VMTEST_STATE = $before
                $err.Exception.Data['vmtestBusy'] | Should BeNullOrEmpty
            }
            It 'begin here, for a command spread across PCs, reports busy without throwing, and leaves VMTEST_ROUTED as it was' {
                Use-IdleAndBusy
                $r = InModuleScope VmTest { Invoke-VmTestLocally -Command 'begin' -Parameters @{ Repo = 'Mine'; Branch = 'x'; FreeOnly = $true } }
                $r.ExitCode | Should Be 1
                $r.Busy | Should Be $true
                $r.Output[0] | Should Match '^vmtest begin failed: '
                $env:VMTEST_ROUTED | Should BeNullOrEmpty
            }
            It 'where reports the VM this task holds, its checkpoints, and the free VMs' {
                foreach ($n in $first, $second) { Clear-VmTestLock -VMName $n }
                Use-FakePool @{ $first = (New-FakeVM -State 'Running'); $second = (New-FakeVM -Checkpoints 'Clean', $mine.Checkpoint) }
                Set-VmTestLock -Task $mine -VMName $first -Force
                $w = Get-VmTestWhere -Repo 'Mine' -Branch 'x'
                $w.holds | Should Be $first
                @($w.checkpointOn) -join ',' | Should Be $second
                $w.free | Should Be 1
                $w.vms | Should Be 2
                (Format-Where -Where $w -Label 'this PC') -join '|' | Should Be "Mine / x holds '$first' on this PC.|Mine / x has a saved checkpoint on '$second' on this PC.|this PC has 1 of its 2 test VMs free."
                (Get-VmTestWhere -Repo 'Other' -Branch 'work').holds | Should BeNullOrEmpty
            }
        } finally { $env:VMTEST_POOL = '1' }
    }

    Context 'vmtest.ps1' {
        $stub = Join-Path $TestDrive 'stub-routed'
        New-Item -ItemType Directory $stub -Force | Out-Null
        Copy-Item (Join-Path $root 'vmtest.ps1') $stub
        Set-Content (Join-Path $stub 'VmTest.psm1') @'
function Get-VmTestHosts { if ($env:VMTEST_STUB_HOSTS) { @('local', 'HOSTB') } else { @() } }
function Test-ForwardToHost { $false }
function Invoke-VmTestRouted {
    param($Command, $Parameters)
    if ($env:VMTEST_STUB_HERE) { return [pscustomobject]@{ Here = $true } }
    [pscustomobject]@{ Here = $false; Output = @("routed $Command [$($Parameters.HostName)]"); ExitCode = 3 }
}
function Get-VmTestStatus { 'status here' }
function Assert-HostNameHere { param($HostName) if ($HostName -and $HostName -ne 'local') { throw "won't run this on '$HostName'" } }
function Invoke-VmTestBegin {
    param($Repo, $Branch, $VM, [switch]$Force, [switch]$FreeOnly, $WaitSeconds)
    $e = New-Object System.InvalidOperationException "every VM is busy (free only: $FreeOnly)"
    $e.Data['vmtestBusy'] = $true
    throw $e
}
'@
        function Invoke-Client { $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $stub 'vmtest.ps1') @args 2>&1; [pscustomobject]@{ Out = ($out -join "`n"); Code = $LASTEXITCODE } }
        It 'sends the command where the PCs say, with its output and exit code' {
            $env:VMTEST_STUB_HOSTS = '1'
            try { $r = Invoke-Client status -HostName HOSTB } finally { Remove-Item Env:\VMTEST_STUB_HOSTS }
            $r.Out | Should Be 'routed status [HOSTB]'
            $r.Code | Should Be 3
        }
        It 'runs it here when that is this PC' {
            $env:VMTEST_STUB_HOSTS = '1'; $env:VMTEST_STUB_HERE = '1'
            try { $r = Invoke-Client status } finally { Remove-Item Env:\VMTEST_STUB_HOSTS, Env:\VMTEST_STUB_HERE }
            $r.Out | Should Be 'status here'
            $r.Code | Should Be 0
        }
        It '-HostName naming another PC fails, rather than being ignored, when vmtest is only using this PC' {
            $r = Invoke-Client status -HostName HOSTB
            $r.Out | Should Be "vmtest status failed: won't run this on 'HOSTB'"
            $r.Code | Should Be 1
            (Invoke-Client status -HostName local).Out | Should Be 'status here'
        }
        It "says 'every VM is busy' with exit code 75 only to a command spread across PCs" {
            $env:VMTEST_ROUTED = '1'
            try { $r = Invoke-Client begin -Repo r -Branch b -FreeOnly } finally { Remove-Item Env:\VMTEST_ROUTED }
            $r.Out | Should Be 'vmtest begin failed: every VM is busy (free only: True)'
            $r.Code | Should Be 75
            $r = Invoke-Client begin -Repo r -Branch b
            $r.Out | Should Be 'vmtest begin failed: every VM is busy (free only: False)'
            $r.Code | Should Be 1
        }
    }
    Remove-Item Env:\VMTEST_STATE
    Remove-Variable -Scope Global World, AtCalls, Rounds, ReadyBegin, BusyBegin, IdleBegin, SameTaskBegin, FailAndHold, Broken, EndParams, Lookups, Tries, SameLock, SameTask -ErrorAction SilentlyContinue
}

Remove-Item Env:\VMTEST_VM
Remove-Item Env:\VMTEST_POOL
