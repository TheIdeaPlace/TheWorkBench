# vmtest

Claude tests Windows apps inside a Hyper-V VM instead of on your PC. Nothing opens on your
desktop, focus never moves, no keys go to your apps, and JAWS stays quiet.

It's made of two parts:

- **On your PC:** `vmtest.ps1` and `VmTest.psm1`. They talk to the VM over PowerShell Direct, which
  needs no network and opens no window.
- **Inside the VM:** `guest\agent.ps1`. It runs in the signed-in user's session, started by a
  scheduled task. It drives apps through UI Automation (and MSAA where that falls short), types,
  takes screenshots and runs command lines, and sends the answers back as files.
  - It only ever runs inside a virtual machine. On a real PC it refuses to start.

## One-time setup

1. Turn on Hyper-V (Windows 11 Pro, Enterprise or Education), then restart. Either use Turn Windows
   features on or off (`appwiz.cpl`, then check Hyper-V), or run this from an administrator PowerShell:
   `Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All`.
2. Add your account to the **Hyper-V Administrators** group from an administrator PowerShell, then
   sign out of Windows and back in:
   `Add-LocalGroupMember -Group "Hyper-V Administrators" -Member "$env:USERDOMAIN\$env:USERNAME"`.
   After that, none of this needs elevation.
3. Build a VM named **ClaudeTesting** with Hyper-V Manage, using the defaults (account `vmuser`).
   - Put it on a switch that has a working connection. **External Wi-Fi** is the usual choice.
   - A checkpoint remembers which switch the VM was on, so re-take Clean if you change it.
4. Run `vmtest prepare` once. It:
   - turns on automatic sign-in and turns off Windows' passwordless-only setting, which blocks automatic sign-in;
   - keeps the screen on;
   - switches the VM to Standard checkpoints, so a task comes back with its programs still open;
   - turns off the VM's automatic start, since Hyper-V counts a saved (free) VM as running and would
     wake the whole pool whenever the PC restarts. `begin` turns it off on every VM in the pool, and
     every checkpoint restore turns it off again, since a checkpoint brings back the setting it was
     taken with;
   - installs the agent;
   - saves the VM as the **Clean** checkpoint.

5. Run `vmtest prepare -Pool` to make the rest of the pool (see "Several VMs" below). It's optional;
   without it, vmtest uses ClaudeTesting alone.

Settings can be changed with environment variables:

| Variable | What it sets | Default |
|---|---|---|
| `VMTEST_VM` | The first VM, the one the others are copied from | `ClaudeTesting` |
| `VMTEST_POOL` | How many VMs (`3`), or their names (`ClaudeTesting,TestB`), the first one first | From this PC's memory and processors, 1 to 3 |
| `VMTEST_STALE_MINUTES` | How long a task can leave its VM unused before another task's `begin` may save it and take it; `0` for never | `120` |
| `VMTEST_OPEN_STALE_MINUTES` | The same, while the Claude session holding the VM is still open; `0` for never | `480` |
| `VMTEST_RESERVE_GB` | Memory kept for this PC: a VM isn't started unless this much would still be free | `4` |
| `VMTEST_USER`, `VMTEST_PASSWORD` | The VM's test account | `vmuser`, `vmadmin` |
| `VMTEST_STATE` | The folder for the locks | `%LOCALAPPDATA%\vmtest` |
| `VMTEST_HOSTS` | The PCs whose test VMs to use, in order: `local` for this PC, and computer names (`local,HOSTNAME`) | This PC's own, plus each PC set up with `vmtest host` while on its network |
| `VMTEST_HOST` | One other PC whose test VMs to use instead of this PC's (see "Using VMs on another PC") | Unset |
| `VMTEST_HOST_PATH` | Where vmtest keeps its copy of itself on that PC | `C:\vmtest-tool` |

## Getting Claude sessions to use it

Four pieces make every Claude session test Windows apps here without being told each time:

1. **Tell Claude where vmtest is.** Set `VMTEST_HOME` to this folder once, then restart Claude Code:
   `setx VMTEST_HOME "C:\path\to\TheWorkBench\vmtest"`
2. **The skill.** `skill\SKILL.md` teaches a session when and how to use vmtest. Install it for all projects:
   `Copy-Item "$env:VMTEST_HOME\skill" -Destination "$HOME\.claude\skills\vmtest" -Recurse`
   Or, for one project only, copy it to that repo's `.claude\skills\vmtest` folder instead. Claude
   loads it whenever a task involves opening, driving or installing a Windows app. It has nothing
   specific to one person in it. If you want your own rules in it (your screen reader, your apps,
   who to report to), keep your own copy and add them there.
3. **A rule in `~/.claude/CLAUDE.md`,** with your other testing instructions, so it isn't optional:
   "Test Windows desktop apps (anything that opens a window, sends keys, or installs) in the test VM
   with the vmtest skill, never on this PC."
4. **A permission rule,** so vmtest runs without a prompt each time. In `~/.claude/settings.json`,
   under `permissions.allow`, allow the vmtest command the skill runs. For example:
   `"PowerShell(powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"$env:VMTEST_HOME\\vmtest.ps1\":*)"`

## Using it

Run it from the repo you're working in, so the task is named after that repo and branch:

```
powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$env:VMTEST_HOME\vmtest.ps1" <command>
```

Every command takes `-Task <name>` too (or reads `VMTEST_TASK`). It names a task within the repo
and branch, for jobs that run side by side: each named task holds its own VM. See "Rules worth knowing".

| Command | What it does |
|---|---|
| `begin [-VM name] [-Wait]` | Takes a VM for this repo and branch. If this task already has one, carries on from wherever it is, even if the VM was saved or turned off in the meantime. Otherwise it takes a free VM and restores the task's checkpoint, or Clean the first time. `-Wait` keeps trying for up to `-Timeout` seconds (default 600) when every VM is busy. |
| `deploy <path> [-Name n]` | Copies a build folder or file to `C:\vmtest\apps\<name>` in the VM. |
| `push <file> [-Destination dir]` | Copies one file into the VM. The default destination is `C:\vmtest\files`. |
| `run "<cmd>" [-Timeout s]` | Runs a command line as the signed-in user, and returns the output and exit code. The default timeout is 600 seconds, and the most is 3600. See the rules below. |
| `run -ScriptFile <file>` | Copies a `.cmd`, `.bat` or `.ps1` from this PC into the VM and runs it the same way. |
| `launch <exe> [-Arguments "..."]` | Starts a program. Reports its window and where focus is. |
| `windows`, `focused` | Lists the open windows, with dialogs indented under their owner and any open menu's items, or shows what has keyboard focus. |
| `tree [-Window w] [-Depth n]` | Shows the accessibility tree: names, AutomationIds, values, states, help text. |
| `invoke`, `setvalue`, `focus <control>` | Act on a control, found by AutomationId or name. `id:<id>` matches only an AutomationId, which is also how to pass a negative one (`id:-31984`); `name:<name>` matches only a name. |
| `keys "{TAB}"`, `type "text"` | Send keys (SendKeys syntax, so `+` means Shift) or plain text. Each one reports where focus ended up. |
| `close [-Window w]` | Closes a window, then reports whether it really went. |
| `shot <file.png> [-FromHost]` | Takes a picture of the VM's screen. |
| `save` | Checkpoints this task, parks the VM and frees it for other tasks. |
| `end [-Force -VM name]` | Use after the work is merged. Deletes the task's checkpoints from every VM, and puts the VM it holds back to Clean. `-Force -VM name` resets that VM when another task holds it, but only once that task's session has closed (see "Who may destroy a VM's state"). |
| `cleanup [-Apply] [-NoFetch]` | Lists every task checkpoint on the pool's VMs, on every PC vmtest uses, and whether its task is finished. Finished means `gh` reports a pull request from the task's own branch (not a fork's) merged after the checkpoint was saved, none still open, and nothing on the branch since. A branch that's merely deleted or merged by git doesn't count. It asks the repos under `VMTEST_REPOS`, or beside the one it runs from, after a `git fetch --prune` (`-NoFetch` skips that). `-Apply` deletes the finished ones. See "Cleaning up checkpoints". |
| `status` | Lists each VM, on every PC vmtest uses: its state, who has it and since when, when they last used it, and its checkpoints. |
| `where [-Json]` | Says which PC and VM this task holds, where its saved checkpoints are, and how many VMs each PC has free. |
| `prepare -Pool [-Force]` | Makes the pool's other VMs from the first VM's Clean. `-Force` remakes the ones made from an older Clean, except any a task is using or has saved state on. |
| `host <computer>` | Sets up the test VMs on another PC for this one: checks it, saves your sign-in for it, and copies vmtest there. See "Using VMs on another PC". |
| `host <computer> -AddNetwork` | Uses that PC's VMs on the network this PC is on now, too. |

### Rules worth knowing

- **Test suites count.** A suite in which any test builds a GUI window (wx, WinForms, WPF, Qt...), even briefly, even if it's called a unit test, runs in the VM. Only builds and tests that never create a window stay on your PC. The skill has a recipe for running a repo's tests in the VM: install the runtime with winget, copy the repo in with `git archive`, install dependencies the way CI does, run the tests.
- **One task per VM.** Each VM has its own lock, and a task holds at most one VM. Every command that works inside a VM uses the one its task holds.
  - A task is a repo and branch, and a name if it's given one with `-Task` (or `VMTEST_TASK`).
    Named tasks are for jobs that run side by side, such as one session's subagents: each has its
    own VM and checkpoint, and is saved and ended on its own. An unnamed task's checkpoint keeps the
    name it always had. A name is up to 30 letters, digits, `.`, `_` and `-`.
  - `begin` takes a free VM. If every VM is busy, it says who holds each one and when they last used it.
  - A task that has left its VM unused for `VMTEST_STALE_MINUTES` (two hours) is saved for it, not thrown away, and its VM goes to the waiting task. Its next `begin` carries on from that save.
  - While the Claude session holding the VM is still open, that wait is `VMTEST_OPEN_STALE_MINUTES` (eight hours) instead, since the session may just be busy with other work.
  - To wait for a free VM without ever taking an idle one, set `VMTEST_STALE_MINUTES` to `0` for that
    `begin -Wait`. It counts on every PC vmtest uses.
  - `-Force` takes a VM another task holds only once that task's session has closed, and anything
    it hadn't saved is lost. It never takes a VM from a session that may still be open.
  - Commands that change a VM wait for each other, so two sessions can't take the same one.
- **One session per task.** A lock records the Claude session that took it (from `CLAUDE_PID` and
  `CLAUDE_CODE_SESSION_ID`, which Claude Code sets). A task is a repo and branch, so two sessions on
  the same branch would otherwise share one VM and undo each other's work.
  - While that session is open, another session on the same task can't use, save or end the VM.
    Its `begin` says so, as an error `-Wait` waits out.
  - Once the session has closed, or left the VM idle as long as above, the next session's `begin`
    takes the VM over where it is.
  - A lock taken by an older vmtest belongs to anyone running its task, until a session's `begin` claims it.
  - Commands run outside Claude Code (you, at your own terminal) aren't kept out.
  - A session that already holds a VM can't `begin` a second unnamed task: that's nearly always
    vmtest run from the wrong folder. `save` the first task to move on to another. A
    named task can: that's how one session holds several VMs at once. A session's subagents share
    its session, so each takes its VM under its own `-Task` name. Another session still can't take
    any of them.
- **Who may destroy a VM's state.** Every command that reverts, remakes, resets or deletes what a
  VM holds (`begin -Force` taking a held VM, `end`, `prepare`, `prepare -Pool` remaking a copy)
  follows one rule:
  1. A free VM: yes.
  2. The VM this task holds, from this session, from your own terminal, or under a lock that
     doesn't say which session took it (an older vmtest's): yes.
  3. A VM whose holding session is open, or may be (one on another PC that can't be checked, or a
     lock that doesn't say who): never, with `-Force` or without. That includes the same session's
     other named tasks: a session's subagents each do their own work.
  4. This task's own VM, from a session that has closed: yes.
  5. Another task's VM, from a session that has closed: only with `-Force`, and that task is told
     its unsaved state was lost.

  An idle VM that `begin` saves for its task before taking it loses nothing, so that's not this
  rule; the idle limits above decide it.
- **A VM never just vanishes.** When a task's VM went to another task, its next command says which,
  when, and whether anything was lost. When a session runs vmtest from the wrong folder (so it asks
  about the wrong task), the message names the VM and task the session does hold.
- **Admin rights.** Programs run without admin rights by default, the way a normal user would run them.
  - Add `-Elevated` to `run`, `launch` or the UI commands for per-machine installs, or to drive the
    window of a program running as administrator.
  - Windows silently ignores input sent from a normal program to an elevated one. When that would
    happen, vmtest refuses and says to use `-Elevated`, rather than reporting success that didn't happen.
- **Keys are never sent blind.** `keys` and `type` only send when the target window really is in front and focus is inside it.
- **Long commands.** A command that doesn't answer is stopped, with a message saying so. The next request then starts cleanly.
- **What `run` needs to know:**
  - A command line follows batch-file rules: write a literal `%` as `%%`.
  - One cmd line is limited to 8,191 characters. Use `-ScriptFile` for anything longer.
  - Anything a `run` starts may end along with it, so use `launch` for programs that should keep running.
  - Each run writes its output to a file of its own. A program a run's script starts with
    `Start-Process` and leaves running inherits that file's handle; with one shared output file,
    as before, every later run failed until it stopped. Such a program now does no harm, but its
    output goes nowhere. For a windowless helper, start it through WMI (`Invoke-CimMethod
    Win32_Process Create` with `conhost.exe --headless ...`), which gives it no handles of the run's.
  - A command stops anything the VM's agent is still doing, so don't send a VM a second command
    while a long `run` is going there.
  - A `.ps1` runs with progress records turned off. Its exit code is its own `exit N`, otherwise
    that of the last program it ran, and 1 if it throws.
  - `vmtest run` itself exits with that code.
- **Text that starts with `-`.** Pass it as `-Target "-5"`; otherwise PowerShell takes it as a parameter name. For a control id that starts with `-`, write `id:-31984`.
- **The VM is disposable.** Install, break or reconfigure anything in it; `end` throws it all away. It is on your network, though.
- **Menus and dialogs.** A classic menu opened with `keys` stays open for more `keys`. `tree`, `windows` and focus reports show its items through MSAA, with the highlighted one marked. Owned dialogs appear under their owner in `windows`, and `-Window "<title>"` finds them.
- **Programs that relaunch themselves** (PyInstaller one-file builds, for example) are followed: `launch` reports the window of the child process the launcher starts.
- **Modal and modeless windows.** While a modal dialog has disabled its owner, keys aimed at the owner go to the dialog, as a person's would. A modeless window in front doesn't count; vmtest brings the target forward.
- **Something else in front.** When vmtest can't bring the target forward (Windows protects notification toasts, for example), it refuses and names the window that's in front, so you can deal with it first.
- **Typing.** `type` sends each character as its real key (with Shift as needed), and falls back to Unicode only for characters the keyboard layout lacks. Windows 11 Notepad can still mangle fast input, so check typing in the app under test.
- **Looking at the VM yourself.**
  - Hyper-V Manager's basic (not enhanced) session window leaves the session where it is.
  - A Remote Desktop session takes the VM's screen away from vmtest. Disconnect when you're done.
    The next vmtest command moves the session back to the screen. While you're still connected, vmtest says so and waits for you.

### Several VMs

Several Claude sessions can test at once, each in its own VM. The pool is the first VM
(ClaudeTesting) and copies of it named `ClaudeTesting-2`, `ClaudeTesting-3` and so on.

- **How many.** `VMTEST_POOL` sets it. Unset, it's one VM per 5 GB of memory beyond 12 GB, or one
  per 4 logical processors, whichever is fewer, from 1 to 3. A 16 GB PC keeps one VM; a 32 GB PC with
  12 processors gets three.
- **Making them.** `vmtest prepare -Pool` copies the first VM's Clean checkpoint once into a
  read-only base disk, then makes each copy with a differencing disk on top of it, so each copy costs
  only what it changes. Each copy gets its own Windows computer name and network address, signs in by
  itself, and gets its own Clean. It takes a few minutes per VM, and the other VMs keep working meanwhile.
- **Memory.** Each VM starts with 4 GB and can grow to 6 GB, and a saved VM uses none. Measured, a VM
  asks for 2 to 3 GB for light work and up to about 4.5 GB for heavy work; see
  [`docs/memory-evaluation.md`](docs/memory-evaluation.md). `begin` won't start a VM unless this PC would
  still have `VMTEST_RESERVE_GB` free; it says so instead.
- **Checkpoints stay on their VM.** A task's checkpoint lives on the VM it last saved on, and `begin`
  prefers that VM. If it's busy, the task starts from Clean on another VM and `begin` says so; saving
  there replaces the older checkpoint.
- **Copies vmtest didn't make are left alone.** vmtest only ever deletes or remakes a VM whose notes
  say `prepare -Pool` made it.

### What's in Clean

The VMs' own Windows setup is up to you, but every VM should start ready for a test, with nothing
to install first and nothing that interrupts a run. [`image/Install-PoolImage.ps1`](image/Install-PoolImage.ps1)
makes that image, inside a VM, run elevated. It's safe to run again. It puts in:

- long paths on, for deep repo folders;
- Windows Update unable to download or restart on its own (policy and a 5-year pause; its
  service is left alone, since Windows sets it back), and the Store's automatic app updates off: a restart mid-run lost a test pass;
- Git for every user, with `core.longpaths`;
- the Visual C++ runtime (x64), which wxPython, PyQt and other native packages need;
- the WebView2 runtime (JAWS's Speech History and apps' formatted views use it) and the .NET 10
  desktop runtime;
- Python 3.12, 3.13 and 3.14 for every user (`-Python` changes the list), the first on PATH and
  the rest through `py -3.x`, with the Store's `python` stand-ins removed;
- NVDA, given its installer (`-NvdaInstaller`, checked against its pinned hash and signature),
  installed but not started;
- JAWS, given its installer (`-JawsInstaller`, checked against its signature), with no licence:
  it runs 40 minutes at a time, then needs a restart. Its first-run dialogs are off for the test user;
- notification toasts off and OneDrive not started, since both took the foreground by themselves.

It writes `C:\vmtest\image.txt` in the VM, the record of what that image holds.

What that costs:

- **Patches arrive only when Clean is refreshed.** With Windows Update held off, a VM is as up to
  date as its Clean. Refresh it monthly, after Patch Tuesday (see "Keeping Clean up to date"), and
  whenever a test needs a newer Windows.
- **Versions aren't pinned.** winget installs whatever version of Git, the runtimes and Python is
  current that day, so two images made a month apart differ. `image.txt` records what each got.
- **JAWS is checked by signature only.** Its installer must be signed by Freedom Scientific, but no
  hash is pinned, so any signed JAWS installer passes. NVDA's is pinned to one hash.

To give a pool VM this image (it works on one VM at a time, so a busy VM can wait):

1. `vmtest begin -Repo vmtest-image -Branch refresh -Task <vm> -VM <vm>`, which starts from Clean.
2. `push` the script and the installers, then
   `run "powershell -NoProfile -ExecutionPolicy Bypass -File C:\vmtest\files\Install-PoolImage.ps1 -NvdaInstaller ... -JawsInstaller ..." -Elevated -Timeout 3600`.
3. `run "shutdown /r /t 3" -Elevated`, then `begin` again (same task) once it's back, and check
   with `run` that no screen reader started by itself.
4. `vmtest prepare -Force -Repo vmtest-image -Branch refresh -Task <vm>` saves the result as that
   VM's new Clean and frees it. A task's checkpoint made from the old Clean is kept, and still
   restores to what it was.

`prepare` works on the VM its task holds, on whichever PC that is: the task named with `-Repo`,
`-Branch` and `-Task`, or the one the folder is on. With `-Force` it stops if that task holds no VM,
and with no task at all it wants `-VM` (and `-HostName` with several PCs); it never falls back to a
PC's first VM. `-VM` must be one of the pool's VMs. And it follows the rule in "Who may destroy a
VM's state" like every other command.

Keep an export of a finished Clean off the PC as well (`Export-VMSnapshot`), so a pool can be
rebuilt without redoing all of this.

### Cleaning up checkpoints

A task that never ran `end` leaves its checkpoint behind, and each holds everything that task
changed: tens of GB. `vmtest cleanup` lists them all, with what it would do and why, and
`vmtest cleanup -Apply` deletes the ones whose work is finished.

- **Finished** needs plain evidence: a pull request from the task's own branch (a fork's branch of
  the same name doesn't count) merged after the
  checkpoint was last saved (asked of `gh`, which sees squash merges too), no pull request from it
  still open, and nothing on the branch, here or on origin, beyond what merged. A branch that's
  merely deleted, or has no commits of its own, proves nothing: it may live on another PC, or its
  work may not be committed yet. Without `gh`, nothing counts as finished. Anything it can't decide
  is kept, and it says why.
- It finds each task's repo and branch from a record every task leaves when it takes a VM, or, for
  an unnamed task's checkpoint made before vmtest kept them, by working out which branch (here, on
  origin, or in the repo's recent merged pull requests) makes the checkpoint's name. A named task's
  checkpoint with no record is kept.
- Deleting a checkpoint can't be undone. Run `cleanup` first, read its list, then `cleanup -Apply`.
- It never deletes Clean, a checkpoint whose name vmtest didn't make, one on a VM outside the pool,
  one whose task holds a VM, one saved again after `cleanup` looked at it, or any on a VM that is
  running (deleting one merges its disk, which would slow a test in progress; the next cleanup gets
  it).
- Only `cleanup -Apply` deletes. The list it sends to the PC with the VMs is its own: vmtest refuses
  one typed by hand, and never passes one on.

### When the disk fills up

Checkpoints and running VMs share one drive. If it runs out of space, Hyper-V pauses every running VM
on it.

- `begin` and `save` say so when less than 30 GB is free where the VMs' disks are, and when one of
  them fails, its error says so too. They only warn: they still do what you asked.
- `status` shows a VM Hyper-V paused this way as `PausedCritical`, with what to do: free up space on
  that drive, then run `begin` from the task that holds it, which resumes it with its programs still
  open.

### Keeping Clean up to date

Clean doesn't get Windows updates by itself. To refresh it, use a throwaway task on the first VM:

1. `vmtest begin -VM ClaudeTesting -Repo vmtest -Branch refresh`, which starts from Clean.
2. Apply updates with `vmtest run ... -Elevated` or Windows Update. A VM made with
   `Install-PoolImage.ps1` has Windows Update switched off: run the script with `-AllowUpdates`
   first, which turns it back on and changes nothing else, and run it again without that afterwards,
   which turns it off again and leaves the rest as it is.
3. `vmtest prepare -Force -Repo vmtest -Branch refresh` (the same task). This saves the result as the new Clean and frees the VM.
4. `vmtest prepare -Pool -Force` remakes the copies from the new Clean, so they don't drift apart.
   It skips a copy a task is using, and a copy holding a task's saved state, and names those tasks;
   once they `end` (or `begin` and `save` on another VM), run it again. A copy already made from the
   current Clean is left as it is.

## Using VMs on another PC

A PC can use the test VMs of another Windows PC on the same network, as well as its own or instead
of them. That PC is the host. Commands run on its VMs over PowerShell remoting, and nothing else
changes for you or for Claude. Two PCs with three VMs each make a pool of six.

It's off until you run `vmtest host` (below). After that, whenever this PC is on a network the host
was set up on, vmtest uses both PCs' VMs:

- `begin` takes a free VM on any of them. It tries the PC with this task's checkpoint first (where
  it also takes the idle VM holding that checkpoint, as on one PC), then the others. Only once no PC
  has a free VM does it save and take another idle one, or use `-Force`. If it starts from Clean on
  one PC while the task's checkpoint is on another, it says so: a checkpoint can't move between PCs.
- It never gives a task VMs on two PCs: when another open session has this task's VM, or a `begin`
  failed partway and left the VM held, it stops there.
- Every other command goes to the PC whose VM the task holds.
- `status` lists every PC's VMs, and `where` says which PC and VM this task holds, and where its
  checkpoints are.
- `-HostName <computer>` (or `-HostName local`) keeps a command to one PC. A `-HostName` vmtest isn't
  using at the moment (another network, say) is refused, never ignored. `prepare` stays on this PC
  unless it's given, or goes to the host when this PC has no test VMs of its own.

### On the host

1. Set it up as in "One-time setup" above: Hyper-V, the ClaudeTesting VM, and so on. You can run
   `vmtest prepare` from the host itself, or from the other PC once it's connected.
2. Turn on PowerShell remoting, from an administrator PowerShell:
   `Enable-PSRemoting -Force`
3. Make sure its network is Private, not Public, in Settings, Network and internet. Remoting refuses
   Public networks.
4. The account you'll connect with must be in the host's **Hyper-V Administrators** group, or be an
   administrator there. For a Microsoft account, the account name is `MicrosoftAccount\you@example.com`.
5. Use the same Windows account that uses vmtest on the host itself, if anyone does. vmtest keeps
   its locks in that account's `%LOCALAPPDATA%\vmtest`, so a different account would have its own
   locks, and the two could take the same VM. `vmtest host` warns when the account isn't the one
   signed in at the host's screen.
6. If vmtest is also run on the host itself, from its own copy, keep that copy at this version or
   newer. An older one doesn't know which locks belong to sessions on other PCs, and could take
   their VMs.

### On your PC

1. If the two PCs aren't in a domain, trust the host by name, from an administrator PowerShell:
   `Set-Item WSMan:\localhost\Client\TrustedHosts -Value HOSTNAME -Concatenate -Force`
2. Run this once, in your own PowerShell window, because it asks for the account and password:
   `powershell -NoProfile -ExecutionPolicy Bypass -File "$env:VMTEST_HOME\vmtest.ps1" host HOSTNAME`
   It:
   - checks that the host answers and that the account can manage Hyper-V there;
   - saves the sign-in to `%LOCALAPPDATA%\vmtest\hosts\HOSTNAME.xml`, protected so that only your
     Windows account on this PC can read it;
   - copies vmtest to `C:\vmtest-tool` on the host (or `VMTEST_HOST_PATH`);
   - lists the host's VMs.
   - records the network this PC is on, so the host is used whenever this PC is on it again.
3. That's all: the next vmtest command uses both PCs. Nothing needs restarting.
4. To use the host on another network as well, run, once you're on it:
   `powershell -NoProfile -ExecutionPolicy Bypass -File "$env:VMTEST_HOME\vmtest.ps1" host HOSTNAME -AddNetwork`
   It checks the saved sign-in and asks for no password. A sign-in saved by an earlier vmtest has no
   network recorded, so run this once for it too.
5. To choose the PCs yourself, set `VMTEST_HOSTS`, for example `setx VMTEST_HOSTS local,HOSTNAME`,
   then restart Claude Code. `local` alone means this PC's VMs only. To use only the host's VMs
   (a PC without Hyper-V needs nothing: it uses the host alone already), `setx VMTEST_HOST HOSTNAME`.
6. To stop using a host, delete `%LOCALAPPDATA%\vmtest\hosts\HOSTNAME.xml` and `HOSTNAME.json`.
7. Run the command in step 2 again whenever the password changes.

Which networks count: those on this PC's own network adapters, or on a Hyper-V external switch,
which shares one. A VPN such as Tailscale, and Hyper-V's internal Default Switch, are connected
wherever the PC is, so they don't count. A network is known by its name and its router's hardware
address together, so a Wi-Fi network elsewhere with the same name doesn't match. If you replace
the router, run `-AddNetwork` again.

### What happens to each command

- Every command except `host` goes to the PC it's meant for (see above), with the same parameters,
  and comes back with the same output and exit code. A command for this PC's VM runs here, without
  the network.
- `begin` starts its answer with the PC it chose, for example "On HOSTNAME: The test VM...". VMs on
  different PCs can have the same name, so name the PC too when you tell someone which VM.
- vmtest notes which PC each task's VM is on in `%LOCALAPPDATA%\vmtest\placed-*.json`, so commands
  go straight there. If the note is out of date, it asks the other PCs. `end` removes it.
- A PC that can't be reached is skipped, and the output says so. `end` is the exception: that PC
  may hold the task's VM for a session still using it, so `end` deletes nothing on any PC and exits
  with an error. Run it again once every PC can be reached, or give `-HostName` to end the task on
  one PC only; the other PC's checkpoint stays until `end` reaches it.
- `cleanup -Apply` likewise deletes nothing, and exits with an error, if any PC can't be listed.
- The task is still named from the repo and branch of the folder you run vmtest in, here.
- Files on this PC are copied to the host first, then into the VM as usual: the folder or file for
  `deploy`, the file for `push`, and the script for `run -ScriptFile`. The copies on the host are
  deleted afterwards. Large builds take longer, since they're copied twice.
- `shot` saves the picture on the host, then copies it back to the path you gave.
- Each command first checks that the host's copy of vmtest is the same as this one, and copies it
  over when it isn't. Don't edit the copy on the host; it's replaced.
- Settings such as `VMTEST_POOL` and `VMTEST_RESERVE_GB` are the host's own. Set them on the host.
- The idle limits, `VMTEST_STALE_MINUTES` and `VMTEST_OPEN_STALE_MINUTES`, go along with each command
  when they're set on this PC, so `begin` follows the same limits on every PC. One that isn't set
  here is the host's own.

### Locks across PCs

- The locks, checkpoints and pool belong to the host, so several PCs can share one host, and a
  PC's tasks are kept apart from another PC's exactly as on one PC.
- A lock taken from another PC records that PC's name along with the Claude session.
- With each command, a PC sends the host the list of its processes that are open. So a
  session on the same PC as the one asking can be checked: once it has closed, another session
  there can take over its VM.
- A session on any other PC can't be checked, so it counts as open. vmtest never takes a VM from a
  session that may still be using it. The longer idle limit (`VMTEST_OPEN_STALE_MINUTES`) still
  frees it in the end.

### Limits

- The host drives its VMs over PowerShell Direct, as on one PC. Only the step from your PC to the
  host uses the network.
- Commands from other PCs wait for each other on the host. A command typed at the host's own
  keyboard at the same moment doesn't wait for them, so avoid using vmtest on the host itself while
  other PCs use it.
- Two PCs with different versions of vmtest replace each other's copy on the host in turn. Keep
  them on the same version.
- Outside a domain, the sign-in goes (by NTLM) to whatever PC answers to the host's name. On
  another network, something else could answer to it. That's why a host is only used on the
  networks it was set up on, matched by name and router. `VMTEST_HOSTS` and `VMTEST_HOST` don't check
  the network, so turn them off away from home. With both set, `VMTEST_HOSTS` decides.
- Each PC lets one vmtest command at a time change its VMs, whether it came from that PC or another,
  by holding a file (`vmtest-lock.gate`) next to the locks.
- One VM per session holds across PCs: `begin` won't give a session a VM on one PC while it holds
  one for another task on another.
- `vmtest prepare -Pool` takes a few minutes per VM. It runs on the host; keep this PC awake until
  it finishes.

## What it can and can't tell you about accessibility

vmtest reads the VM through the .NET UI Automation client. Screen readers use the native UI
Automation API and MSAA, so what vmtest sees is close to what they use, but not the same.

It reports:

- control type, name, AutomationId, value and states;
- the announced type, when an app changes it;
- help text;
- whether a control is offscreen;
- whether a control that should be reachable from the keyboard can't be focused;
- where focus is after every action.

For classic Win32 controls that the .NET client sees as plain panes (the buttons in a MessageBox,
for example), it adds their MSAA role, and takes their name and value from MSAA when the .NET
client has none, as in `Pane [MSAA role: push button] 'No'`. Classic menus are read the same way:
each item's name, keyboard shortcut and state, with the highlighted one marked.
`invoke` presses such controls through MSAA's default action.

It doesn't tell you:

- **What a screen reader actually says.** "Focus:" is a snapshot after the action.
  - If an app moves focus without the matching event, a screen reader may say nothing.
  - Notifications and live regions aren't recorded.
  - Speech capture with NVDA is issue #141.
- **Whether something works from the keyboard,** when you use `invoke`, `setvalue` or `focus`.
  Those act through the accessibility API directly. Use `keys "{TAB}"` and friends to check keyboard access.
- **Everything a screen reader reads.** `tree` shows the control view. Some text screen readers
  read in browse mode isn't in it. Position in a set ("2 of 5"), heading levels and LabeledBy aren't shown.

## Tests

`Invoke-Pester vmtest\tests` runs these with Pester 3.4, which comes with Windows. Hyper-V is
replaced by a fake that keeps checkpoints in memory, and the VM name points at one that doesn't
exist. They cover:

- every script parses and is plain ASCII;
- checkpoint names, including their hash, and recovering from a save that was cut short;
- `begin`'s resume-or-restore decision, for every VM state;
- the lock, `save`, `end`, `prepare` and `run`'s argument checks;
- the one rule for destroying a VM's state, as a table of every kind of holder (free, this task,
  this session's sibling task, another open session, a closed one, one that can't be checked)
  with and without `-Force`, and `begin -Force`, `end -Force`, `prepare -Force` and `prepare -Pool`
  each held to it;
- `cleanup`: its verdicts against a real git repo, a checkpoint saved again after the decision,
  a fork's pull request, gh missing or failing, and a delete list typed by hand or forwarded;
- the pool: which VM `begin` picks, saving an idle task, the memory check, `-Wait`, per-VM locks,
  the pool's size and names, and that `prepare -Pool` never touches a VM it didn't make;
- Claude sessions: which session holds a lock, longer idle time for open sessions, keeping a second
  session off the same task, taking over from a closed one, and the notes a task gets when its VM
  was taken;
- reading who is signed in;
- VMs on another PC, with the remote session faked: which commands copy files there and back, the
  staging folder being deleted, keeping vmtest the same on both PCs, output and exit codes coming
  back, and sessions on other PCs (open, closed, or counted as open because they can't be checked).

What was checked by hand on the Arm64 Surface host (Windows 11 build 26340, VM build 26300):

- **Checkpoints:** begin, save, resume and end, including `begin` after the VM was saved outside vmtest. A resumed task came back with its programs open.
- **Driving programs:**
  - Hyper-V Manage `--demo`, Notepad and Calculator (a packaged app).
  - A WinForms MessageBox, read through MSAA and pressed through MSAA.
  - An administrator-owned window: refused without `-Elevated`, and driven with it.
- **Commands:** winget, exit codes, `%%`, UTF-8 output, scripts that throw, and timeouts.
- **Errors:** a missing program, control or window each gave a clear message, as did a command from a task that doesn't hold the VM.
- **Screenshots:** both from the agent and from the host.
- **A real-world test:** a second Claude session used vmtest to test QuickMail's MSI install, first run and uninstall prompts.
- **VMs on another PC:** from the Arm64 PC to an x64 host on the home network, with a Microsoft
  account: `host`, `status`, `begin`, `windows`, `focused`, `push`, `run` (exit codes too),
  `run -ScriptFile`, `deploy` of a folder, `launch`, `keys`, `type`, `tree`, `close`, both kinds of
  `shot`, `save`, `begin` again, and `end`. After the Claude session that held a VM there closed, the
  host saw that from the next session's list, and that session took the VM over without `-Force`.

## Known limits

- **Speed:** each request starts a new PowerShell in the VM and compiles a little C#, so a command takes a few seconds.
- **winget local manifests:** `winget install --manifest` stops at the mark-of-the-web step in this
  VM, for any package. Catalog installs work. See issue #142. For now, install an MSI directly with
  `msiexec` through `run`.
- **Host screenshots:** `-FromHost` pictures are 1024x768 at most.
- **WPF menus:** a WPF window whose menu was opened and then closed with Escape can ignore `close`.
  vmtest says so; use `keys '%{F4}'`.
