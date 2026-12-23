# close-cc-sessions.ps1
#
# Closes ONLY the Claude windows opened by start-cc-sessions.sh
# (mintty windows whose start command contains '--remote-control').
# Other Git Bash windows stay open.
#
# Closing is equivalent to clicking the window's X: the session ends
# cleanly, and the conversation has been saved continuously all along,
# so nothing is lost.
#
# IMPORTANT: make sure no window is running a tool or command right now,
# and commit unsaved code changes first.
#
# Machine-independent — uses only Get-CimInstance/Get-Process/taskkill
# (runs on Windows PowerShell 5.1, PowerShell 7 not required).
#
# -RemnantsOnly [-Since <time>]: runs ONLY the fourth line (see below) and closes no window.
# Meant for testing and for cleaning up by hand.
# -Pattern <text>: test switch; targets only mintty windows with <text> in their command
# line and leaves the starter window and the watchers alone (reason below).
# -WatcherCheck: only shows which bridge watcher would stay and which would go, with the
# reason. Nothing is terminated. This is how you verify the watcher line on the live table.
# -SessionCheck: only shows which Claude sessions the registry says are running, with their
# kind. Nothing is terminated. This is how you verify the fifth line (see below).

# [CmdletBinding()] is deliberate. Without it PowerShell accepts an unknown switch silently
# (it ends up in $args), and the script runs as usual -- it closes every Claude window. That
# happened once: a test passed a switch this version did not know, and every session on the
# machine was closed. Now an unknown switch fails before anything happens (measured on
# PowerShell 5.1 and 7: exit 1). Do not remove it; tests/run.sh refuses to start the script
# without it.
[CmdletBinding()]
param(
    [switch]$RemnantsOnly,
    [switch]$WatcherCheck,
    [switch]$SessionCheck,
    [datetime]$Since = (Get-Date),
    [string]$Pattern = 'remote-control'
)

# A kill that CHECKS its own result.
#
# Every kill call here used to end in '| Out-Null'. That swallows stdout only: an error from
# taskkill travels on stderr, walks past the script onto the screen, and the exit code was
# never read. A failed kill therefore looked exactly like a successful one, and the script
# still printed "Done." Observed in practice with a stale bridge watcher that taskkill refused
# to terminate ("There is no running instance of the task") and that was still in the process
# table afterwards -- for a watcher that really keeps running, that means double delivery
# without a word about it.
#
# The check asks Win32_Process, NOT Get-Process: for that very process 'Get-Process -Id' found
# nothing while Win32_Process and msys 'ps' both listed it. Win32_Process is also the table this
# script reads its targets from -- whatever stays in it shows up again on the next run. A check
# that queries a different table than the one that matters is checking a stand-in.
#
# The ordinary case stays quiet: if the process is gone (or was already gone), the function says
# NOTHING -- the line above it already names what is being closed. Only what fails gets loud,
# and the summary at the end of the script repeats it.
$script:Failures = @()

function Test-ProcessThere([int]$target) {
    return $null -ne (Get-CimInstance Win32_Process -Filter "ProcessId=$target" -ErrorAction SilentlyContinue)
}

# $Target, not $Pid: $PID is PowerShell's own process id and cannot be assigned.
function Stop-Target {
    param([int]$Target, [string]$What = 'process', [switch]$WithTree)
    if (-not (Test-ProcessThere $Target)) { return }
    if ($WithTree) { $rawOut = & taskkill /PID $Target /T /F 2>&1 }
    else           { $rawOut = & taskkill /PID $Target /F 2>&1 }
    # Whatever a native program writes to stderr, PowerShell wraps in an ErrorRecord. Printing
    # that yields six lines of call site, CategoryInfo and FullyQualifiedErrorId -- the two lines
    # taskkill actually said would drown in it. Only the text matters here.
    $out = @($rawOut | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }
    })
    # Termination is not instantaneous: look again for up to three seconds, every 200 ms.
    $until = (Get-Date).AddSeconds(3)
    do {
        Start-Sleep -Milliseconds 200
        $there = Test-ProcessThere $Target
    } while ($there -and (Get-Date) -lt $until)
    if (-not $there) { return }
    Write-Host ("    COULD NOT BE TERMINATED: {0}, PID {1}" -f $What, $Target) -ForegroundColor Red
    $msg = ($out -join "`n").Trim()
    if ($msg) {
        foreach ($z in ($msg -split "`r?`n")) {
            if ($z.Trim()) { Write-Host ("      {0}" -f $z.Trim()) -ForegroundColor Red }
        }
    }
    $script:Failures += ("{0} (PID {1})" -f $What, $Target)
}

# Fourth line: window remnants.
#
# The launcher starts every window as  bash -lc "... claude ...; exec bash"  (the
# 'exec bash' keeps the window open after Claude ends, so an error stays readable).
# A FORCED taskkill (/T /F, now only the fallback below) hits mintty ALONE: msys tears the
# Windows process tree apart, /T never reaches the shell inside (reproduced: taskkill
# reports exactly ONE terminated process). Claude dies with the window, the shell runs on
# into its 'exec bash' - an interactive bash on a dead pty. It gets stuck computing its
# first prompt (__git_ps1: two subshells) and never goes away: THREE bash.exe per closed
# window, every time. We once found 85 of them after four days (0.68 GB, hardly any load -
# which is why it only surfaced when memory ran short).
#
# Marks, all three together (a fourth one when run by hand, it is in the function):
#   - bash.exe with a BARE command line (just the path of the exe). A normal Git Bash
#     carries '--login -i', a script carries its name.
#   - the parent process of the topmost link is dead.
#   - created since this script started ($Since). That is the guard against the one case
#     that looks EXACTLY the same at the Windows level: a window in which claude ended on
#     its own and which the human still has open (exec bash is alive, its Windows parent
#     is dead there too). That one came into being BEFORE this run and therefore stays.
# Per chain the TOPMOST link is terminated with /T: at the Windows level the two subshells
# do hang below it as children (unlike mintty -> bash). An msys 'kill' is not enough - the
# middle link of every chain survived both TERM and KILL.
function Remove-WindowRemnants([datetime]$since, [bool]$childRequired) {
    $procs = Get-CimInstance Win32_Process
    $byId  = @{}; foreach ($p in $procs) { $byId[[int]$p.ProcessId] = $p }
    $bare  = @{}
    foreach ($p in $procs) {
        if ($p.Name -ne 'bash.exe') { continue }
        if ($p.CommandLine -notmatch '^\s*"?[^"]*\\bash\.exe"?\s*$') { continue }
        $bare[[int]$p.ProcessId] = $p
    }
    foreach ($p in $bare.Values) {
        # Topmost links only: the parent is not a bare bash.
        if ($bare.ContainsKey([int]$p.ParentProcessId)) { continue }
        if ($p.CreationDate -lt $since) { continue }
        # The parent has to be dead. A reused PID shows in the supposed parent being
        # YOUNGER than its child.
        $par = $byId[[int]$p.ParentProcessId]
        if ($par -and $par.CreationDate -le $p.CreationDate) { continue }
        # ONLY when run by hand (-RemnantsOnly with a freely chosen -Since): the remnant has
        # to have a bare bash as a CHILD (it is stuck in its prompt); a healthy shell at its
        # prompt has none. Measured: without this line a -Since set too early hit the live
        # shell of an open window. In the normal run the mark does NOT apply, and that is
        # measured too: a forced close leaves the chain of three one time and ONE single
        # bash without a child the next - which would stay behind. There the time guard
        # carries alone: whatever appears during this run as a bare bash with a dead parent
        # comes from a window this run has closed.
        if ($childRequired) {
            $pid0  = [int]$p.ProcessId
            $child = @($bare.Values | Where-Object { [int]$_.ParentProcessId -eq $pid0 })
            if ($child.Count -eq 0) { continue }
        }
        Write-Host ("  - window remnant (bash PID {0}, created {1:HH:mm:ss})" -f $p.ProcessId, $p.CreationDate)
        Stop-Target -Target $p.ProcessId -What "window remnant" -WithTree
    }
}

# The id of an arm from its command line -- or from the file the command line names. Two
# checkouts sharing ONE CLAUDE.md arm as `watch-bridge.sh $(head -1 .session-id)`: the
# wrapper does not carry the id, a file in the session's working directory does. Until this
# change such a session never made it into $aktiv, and this script killed its watcher while
# the session was running (seen on a live table). Asking the wrapper's child process does NOT
# work at the Windows level -- the chain from the script up to the wrapper is broken, the
# script's parent process no longer exists (measured). What knows the working directory is
# the registry of running sessions (~/.claude/sessions/<pid>.json: pid, cwd), and the walk up
# the chain has found the claude PID already. Nothing is guessed: no file, no id -- then the
# wrapper counts as 'undetermined', and while one of those lives, no watcher without a
# matched session is terminated (the watcher's own rule: between a visible too-much and an
# invisible too-little, take the too-much).
function Resolve-ArmId([string]$cmd, [int]$claudePid, [hashtable]$cwdByPid) {
    if ($cmd -match $script:rx) { return $Matches[1] }
    if ($cmd -match 'head -1 ([^)\s]*\.session-id)') {
        $f = $Matches[1]
        if ($f -match '^/([A-Za-z])/(.*)$') { $f = $Matches[1] + ':/' + $Matches[2] }   # msys path
        elseif ($f -notmatch '^[A-Za-z]:') {
            $cwd = $cwdByPid[$claudePid]
            if (-not $cwd) { return $null }
            $f = Join-Path $cwd $f
        }
        try { $id = ([string](Get-Content -LiteralPath $f -TotalCount 1 -ErrorAction Stop)).Trim() } catch { return $null }
        if ($id -match '^[A-Za-z0-9._][A-Za-z0-9._-]*$') { return $id }
    }
    return $null
}

# Does a live session read what this watcher reports? A second way next to the command line
# of the wrapper.
#
# Claude Code (seen with 2.1.351) sometimes starts the shell of a background command ahead of
# time and hands the command over on stdin. Its command line then holds no 'watch-bridge.sh',
# the session never got into $aktiv, and -WatcherCheck called the watchers of LIVE sessions
# 'end -- no live session'. A run with -Pattern would have ended them.
#
# On the Windows side there is no edge from the script to its shell (see Resolve-ArmId). The
# watcher knows its shell, though, and writes it into its sign of life
# (%TEMP%\watch-bridge-alive-<id>-<key>: line 1 its msys pid, then 'shell=<pid>' and
# 'script=<pid>', both Windows pids). The file is believed only as far as the process table
# confirms it:
#   - 'script' is exactly THIS process (a file left behind does not count),
#   - 'shell' is alive, is a bash.exe and not younger than the script (Windows reuses pids;
#     whoever got the pid after the shell died is younger),
#   - a chain of bash.exe leads from the shell to a claude.exe, and no parent is younger than
#     its child.
# A watcher of an older version writes line 1 only; the old rule applies to it.
#
# A shorter way comes first: the fourth line 'claude=<pid>' names the session that started the
# watcher (from CLAUDE_PID, which Claude Code hands every command). If that is a live
# claude.exe, not younger than the script, and the shell is alive (bash.exe, not younger than
# the script), that session reads it -- without the chain upwards. The chain stays the
# fallback for watchers without the line. The same rule is in watch-bridge.sh
# (mark_script_readers); whoever changes it changes both.
function Test-ShellUnderClaude($w, [string]$id, [hashtable]$byId) {
    $pattern = '^watch-bridge-alive-' + [regex]::Escape($id) + '-\d+$'
    $files   = @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Filter ('watch-bridge-alive-' + $id + '-*') -ErrorAction SilentlyContinue |
                 Where-Object { -not $_.PSIsContainer -and $_.Name -match $pattern })
    foreach ($d in $files) {
        $text = ''
        try { $text = [string](Get-Content -LiteralPath $d.FullName -Raw -ErrorAction Stop) } catch { continue }
        if ($text -notmatch '(?m)^shell=(\d+)\s*$') { continue }
        $hp = [int]$Matches[1]
        if ($text -notmatch '(?m)^script=(\d+)\s*$') { continue }
        if ([int]$Matches[1] -ne [int]$w.ProcessId) { continue }
        $h = $byId[$hp]
        if (-not $h -or $h.Name -ne 'bash.exe' -or $h.CreationDate -gt $w.CreationDate) { continue }
        if ($text -match '(?m)^claude=(\d+)\s*$') {
            $c = $byId[[int]$Matches[1]]
            if ($c -and $c.Name -eq 'claude.exe' -and $c.CreationDate -le $w.CreationDate) { return $true }
        }
        $x = $h; $n = 0
        while ($n -lt 6) {
            $e = $byId[[int]$x.ParentProcessId]
            if (-not $e -or $e.CreationDate -gt $x.CreationDate) { break }
            if ($e.Name -eq 'claude.exe') { return $true }
            if ($e.Name -ne 'bash.exe') { break }
            $x = $e; $n++
        }
    }
    return $false
}

# Which bridge watcher stays and which goes -- ONE function for the run and for
# -WatcherCheck, so the check shows the very verdict the run executes.
$script:rx = "watch-bridge\.sh'?\s+'?([A-Za-z0-9._][A-Za-z0-9._-]*)"   # 1st char without "-": otherwise options like --status match
function Get-WatcherVerdicts {
    $procs = Get-CimInstance Win32_Process
    $byId  = @{}; foreach ($p in $procs) { $byId[[int]$p.ProcessId] = $p }
    $wb    = $procs | Where-Object { $_.Name -eq 'bash.exe' -and $_.CommandLine -like '*watch-bridge.sh*' }
    $rx    = $script:rx

    $cwdByPid = @{}
    Get-ChildItem (Join-Path $env:USERPROFILE '.claude\sessions\*.json') -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            $j = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json
            if ($j.pid -and $j.cwd) { $cwdByPid[[int]$j.pid] = [string]$j.cwd }
        } catch { }
    }

    $aktiv = @(); $undetermined = 0
    foreach ($w in ($wb | Where-Object { $_.CommandLine -like '* -c *' })) {
        $cur = $byId[[int]$w.ParentProcessId]; $d = 0
        while ($cur -and $d -lt 6) {
            if ($cur.Name -eq 'claude.exe') {
                $id = Resolve-ArmId $w.CommandLine $cur.ProcessId $cwdByPid
                if ($id) { $aktiv += $id } else { $undetermined++ }
                break
            }
            $cur = $byId[[int]$cur.ParentProcessId]; $d++
        }
    }

    $out = @()
    foreach ($w in ($wb | Where-Object { $_.CommandLine -notlike '* -c *' })) {
        # The third kind of process: the delivery service for a participant that is NOT a
        # session (see bridge/bridge-push.sh). It carries '--service', and by construction it
        # hangs under NO claude.exe -- so it falls straight through the $aktiv check above,
        # which asks for a live wrapper under claude.exe. Without this guard every run of
        # this script ends the service, and nothing brings it back: bridge-push.sh has no
        # restart loop, it 'exec's the watcher. The recipient would stop getting wake-ups --
        # and because it is not a session, nobody would notice.
        #
        # WHY IT MAY STAY: it belongs to the MACHINE, not to a session -- 'machine on,
        # service running' is its promise. This script closes Claude sessions; a service
        # without a session is not its subject. To stop it, close its own window.
        $id = if ($w.CommandLine -match $rx) { $Matches[1] } else { '(unknown)' }
        $verdict = 'stays'
        if ($w.CommandLine -like '*--service*') { $reason = 'machine service, no session' }
        # A one-off call (--fold, --status, --new-message) is not an arm -- and a fold can run
        # for minutes on a slow drive; until this change the line hit it as watcher
        # '(unknown)' and killed it in the middle of a session's start ritual.
        elseif ($w.CommandLine -match "watch-bridge\.sh'?\s+'?--") { $reason = 'one-off call, not an arm' }
        elseif ($aktiv -contains $id) { $reason = 'session alive' }
        elseif (Test-ShellUnderClaude $w $id $byId) { $reason = 'session alive' }
        elseif ($undetermined -gt 0) { $reason = ('{0} wrapper(s) with an undeterminable id are running -- not guessing' -f $undetermined) }
        else { $verdict = 'kill'; $reason = 'no live session' }
        $out += [pscustomobject]@{ Pid = [int]$w.ProcessId; Id = $id; Verdict = $verdict; Reason = $reason }
    }
    return $out
}

# Fifth line: whatever still runs after closing is NAMED.
#
# This script only sees mintty windows. A background session ('kind: bg' in the registry) has
# none: its top process is 'claude.exe daemon run', detached from every terminal. Observed in
# practice: someone closed "all sessions", and one background session kept running for a day
# -- six processes, about 700 MB -- while this script said 'Done'. The same holds for a
# desktop-app chat opened on a project folder, and for a session in a window the launcher did
# not open.
#
# NOTHING is terminated here -- a session without a window may be in the middle of its work,
# and whether it should end is a human's call. The handle is in the message:
# 'claude daemon stop --any' shuts the daemon down together with its background sessions
# (measured: six of six processes gone, registry entry gone).
#
# The source is the registry ~/.claude/sessions/<pid>.json, the same one the launcher's
# duplicate-start guard reads. An entry only counts with a LIVE process: the name has to be
# claude.exe, and where the registry carries 'procStart' (the FILETIME of the process start)
# it has to match the process table. The name alone is not enough: the desktop app has a
# dozen processes called Claude.exe, so a reused pid easily lands on that name again.
# Measured on twelve sessions: procStart and CreationDate.ToFileTimeUtc() differ by at most
# nine ticks (under a microsecond), on PS 5.1 and 7 alike -- the registry counts in 100 ns,
# the process table delivers microseconds. Demanding equality would therefore be wrong; the
# comparison allows two seconds of slack.
#
# LIMIT: a session WITHOUT a registry entry is invisible to this line.
function Get-RunningSessions {
    $out = @()
    $files = @(Get-ChildItem (Join-Path $env:USERPROFILE '.claude\sessions\*.json') -ErrorAction SilentlyContinue)
    foreach ($d in $files) {
        $j = $null
        try { $j = Get-Content -LiteralPath $d.FullName -Raw | ConvertFrom-Json } catch { $j = $null }
        if (-not $j -or -not $j.pid) { continue }
        $p = Get-CimInstance Win32_Process -Filter ("ProcessId=" + [int]$j.pid) -ErrorAction SilentlyContinue
        if (-not $p -or $p.Name -ne 'claude.exe') { continue }
        $expected = 0L
        if ($j.procStart -and [long]::TryParse([string]$j.procStart, [ref]$expected)) {
            if ([Math]::Abs($p.CreationDate.ToFileTimeUtc() - $expected) -gt 20000000) { continue }
        }
        $background = ([string]$j.kind -eq 'bg')
        $kind = 'session in an open window'
        if ($background) { $kind = 'background session, no window' }
        elseif ([string]$j.entrypoint -eq 'claude-desktop') { $kind = 'desktop-app chat' }
        $name = '(unnamed)'
        if ($j.name) { $name = [string]$j.name }
        $out += [pscustomobject]@{ Pid = [int]$j.pid; Name = $name; Kind = $kind; Background = $background; Folder = [string]$j.cwd }
    }
    return $out
}

# The message for it. The normal case stays silent: if nothing runs any more, no line appears.
# $waitSec: a gently closed window is gone before its claude.exe ends. Without the grace
# period a session that is just leaving would be listed as 'still running'.
function Show-RunningSessions([string]$head, [int]$waitSec) {
    $rest = @(Get-RunningSessions)
    $until = (Get-Date).AddSeconds($waitSec)
    while ($rest.Count -gt 0 -and (Get-Date) -lt $until) {
        Start-Sleep -Milliseconds 500
        $rest = @(Get-RunningSessions)
    }
    if ($rest.Count -eq 0) { return }
    if ($head) { Write-Host $head -ForegroundColor Yellow }
    foreach ($s in ($rest | Sort-Object Name)) {
        Write-Host ("  - {0}  (PID {1}, {2})  {3}" -f $s.Name, $s.Pid, $s.Kind, $s.Folder) -ForegroundColor Yellow
    }
    if (@($rest | Where-Object { $_.Background }).Count -gt 0) {
        Write-Host "    This command ends background sessions:  claude daemon stop --any" -ForegroundColor Yellow
    }
}

if ($RemnantsOnly) {
    Remove-WindowRemnants $Since $true
    return
}

if ($SessionCheck) {
    Write-Host "Running Claude sessions according to the registry (nothing is terminated):" -ForegroundColor Cyan
    if (@(Get-RunningSessions).Count -eq 0) { Write-Host "  none" }
    else { Show-RunningSessions "" 0 }
    return
}

if ($WatcherCheck) {
    Write-Host "Watcher verdicts (nothing is terminated):" -ForegroundColor Cyan
    foreach ($u in @(Get-WatcherVerdicts)) {
        Write-Host ("  {0,-18} PID {1,-6} {2,-6} {3}" -f $u.Id, $u.Pid, $u.Verdict, $u.Reason)
    }
    return
}

# Its own name, not $t0: the third line further down measures its delta with $t0 and
# overwrote the start time - the fourth line would then have taken every remnant for too old.
$scriptStart = Get-Date

$targets = Get-CimInstance Win32_Process -Filter "Name='mintty.exe'" |
    Where-Object { $_.CommandLine -like ('*' + $Pattern + '*') }

if (-not $targets) {
    Write-Host "No Claude remote-control windows found." -ForegroundColor Yellow
    # Fifth line here as well: this is exactly the case it was built for -- every window
    # already closed, and a session without a window still running.
    Show-RunningSessions "But Claude sessions are still running (this script only closes the launcher's windows):" 0
    return
}

Write-Host "Closing these Claude windows:" -ForegroundColor Cyan
foreach ($p in $targets) {
    # Pull the display name out of the title argument, if present.
    # -match is case-insensitive, so it covers --Title as well as --title.
    $name = if ($p.CommandLine -match '--title\s+"?([^"\s]+)"?') { $Matches[1] } else { "(unknown)" }
    Write-Host ("  - {0}  (PID {1})" -f $name, $p.ProcessId)
}

# Close GENTLY first, force afterwards. 'taskkill' WITHOUT /F sends the window a WM_CLOSE -
# the same as clicking its X, and only with that does the sentence in the file header hold.
# mintty passes it on to its shell as SIGHUP, claude and the shell end on their own, and
# NOTHING is left behind (measured on two probe windows: one with a running program, one
# with a live 'exec bash' at its prompt, 0 remnants both times). The question "Processes are
# running. Close anyway?", for which /F used to stand here right away, is never asked,
# because the launcher starts every window with '-o ConfirmExit=no'.
# The old '/T /F' hit mintty ALONE (msys tears the process tree apart, /T never reaches the
# shell) and left three stuck bash.exe per window - see the fourth line.
# Remember each window's console BEFORE closing (2026-10-27). Every mintty window owns a
# conhost.exe with a dead parent, created 56 to 174 ms after it (14 of 14 windows measured).
# Closed gently it goes along (two probe windows), FORCED it stays behind (one probe window) -
# as an idle leftover that 'watch-bridge.sh --reap' only saw after a day. Win32_Process has no
# edge to the window, so the console is matched by start time, to the YOUNGEST mintty before
# it, among ALL windows. If it belongs to a window this script does not close (a terminal
# opened by hand), it is left alone. It is killed only once its window is gone - and only if
# the same console still stands under that pid.
$before       = @(Get-CimInstance Win32_Process)
$aliveBefore  = @{}; foreach ($q in $before) { $aliveBefore[[int]$q.ProcessId] = $true }
$allMintty    = @($before | Where-Object { $_.Name -eq 'mintty.exe' })
$targetPids   = @{}; foreach ($p in $targets) { $targetPids[[int]$p.ProcessId] = $true }
$windowConsoles = @()
foreach ($k in ($before | Where-Object { $_.Name -eq 'conhost.exe' -and -not $aliveBefore.ContainsKey([int]$_.ParentProcessId) })) {
    $owner = $null; $gap = 4
    foreach ($m in $allMintty) {
        $d = ($k.CreationDate - $m.CreationDate).TotalSeconds
        if ($d -ge 0 -and $d -lt $gap) { $gap = $d; $owner = $m }
    }
    if ($owner -and $gap -le 3 -and $targetPids.ContainsKey([int]$owner.ProcessId)) {
        $windowConsoles += [pscustomobject]@{ Window = [int]$owner.ProcessId; Console = [int]$k.ProcessId; Since = $k.CreationDate }
    }
}

foreach ($p in $targets) {
    taskkill /PID $p.ProcessId | Out-Null
}
$waitUntil = (Get-Date).AddSeconds(10)
do {
    Start-Sleep -Milliseconds 500
    $left = @($targets | Where-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue })
} while ($left.Count -gt 0 -and (Get-Date) -lt $waitUntil)
foreach ($p in $left) {
    # Whoever still stands after ten seconds is forced. That leaves window remnants; the
    # fourth line at the end removes them.
    Write-Host ("  - PID {0} does not respond, forcing" -f $p.ProcessId)
    Stop-Target -Target $p.ProcessId -What "window" -WithTree
}

# The remembered consoles: window gone, console still there -> kill it. The ordinary case
# (closed gently, console already gone along) stays quiet.
foreach ($f in $windowConsoles) {
    if (Test-ProcessThere $f.Window) { continue }
    $k = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $f.Console) -ErrorAction SilentlyContinue
    if (-not $k -or $k.Name -ne 'conhost.exe' -or $k.CreationDate -ne $f.Since) { continue }
    Write-Host ("  - console of window PID {0} stayed behind (PID {1}), killing it" -f $f.Window, $f.Console)
    Stop-Target -Target $f.Console -What "console of a window"
}

# -Pattern is a test switch: with a pattern of your own the script hits probe windows only.
# The starter window and the bridge watchers are NOT part of that - the watcher section
# would examine the watchers of every running session, and that is not a test's business.
# Both lists are emptied below; the rest (third and fourth line) runs as in production.
$windowsOnly = ($Pattern -ne 'remote-control')

# Also close the starter window: the console of the desktop shortcut carries the
# title "Start Claude Sessions"; plus any starter processes still running
# (bash/cmd executing the .sh).
$launcher = @()
$launcher += Get-Process | Where-Object { $_.MainWindowTitle -eq 'Start Claude Sessions' }
$launcher += Get-CimInstance Win32_Process |
    Where-Object { $_.Name -in 'bash.exe','cmd.exe','conhost.exe' -and $_.CommandLine -like '*start-cc-sessions.sh*' } |
    ForEach-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue }
$launcher = $launcher | Where-Object { $_ } | Sort-Object Id -Unique
if ($windowsOnly) { $launcher = @() }

foreach ($l in $launcher) {
    Write-Host ("  - starter window (PID {0})" -f $l.Id)
    Stop-Target -Target $l.Id -What "starter window" -WithTree
}

# Collect the bridge push watchers (watch-bridge.sh).
#
# Necessary because the taskkill /T above structurally does NOT catch them: msys tears
# the process tree apart (the intermediate shell started by the window exits at once),
# and the watcher is attached to no console. It therefore survives EVERY exit path —
# script, X button or crash. Measured once: four watchers from the previous day's
# sessions were still polling.
#
# Spared are watchers whose wrapper process still hangs under a live claude.exe (= a
# session this script did not close, e.g. one started by hand). Without a live wrapper
# the watcher is silent anyway.
$verdicts = @()
if (-not $windowsOnly) { $verdicts = @(Get-WatcherVerdicts) }
foreach ($u in $verdicts) {
    if ($u.Verdict -eq 'stays') {
        # 'session alive' is the normal case and stays quiet; the other reasons are rare and
        # say something you want to know while shutting down.
        if ($u.Reason -ne 'session alive') { Write-Host ("  - bridge watcher {0} stays ({1})" -f $u.Id, $u.Reason) }
        continue
    }
    Write-Host ("  - bridge watcher {0} (PID {1})" -f $u.Id, $u.Pid)
    Stop-Target -Target $u.Pid -What ("bridge watcher " + $u.Id)
}

# Third line: orphaned ConPTY consoles (see docs/watcher.md, "A third line").
#
# msys opens a ConPTY for every powershell.exe call from bash (cygwin-console-helper plus a
# headless conhost.exe). If the bash side dies in the middle of the call -- which is exactly
# what the taskkill above does -- the conhost does not exit but spins at ~33 % of a core.
# Eleven of them once held 3.7 of 4 cores for fourteen hours. The conhost is a SIBLING of
# the bash, not a child: /T never reaches it.
#
# Measured as a DELTA here, not as the lifetime average watch-bridge.sh --reap also uses: a
# console that sat quiet for hours and starts spinning this very moment has a lifetime
# average near zero -- precisely the case right after this script. Two samples three seconds
# apart tell it anyway: healthy is 0 %, a spinner is at 33 %. "Parent process dead" stays a
# condition: a console under a live creator belongs to a window and is never touched.
# Done in PowerShell directly, not through watch-bridge.sh -- a bash call from here would
# open yet another ConPTY.
Start-Sleep -Seconds 2   # give the processes just killed time to leave the process list
$procs2 = Get-CimInstance Win32_Process
$alive  = @{}; foreach ($p in $procs2) { $alive[[int]$p.ProcessId] = $true }
$cands  = @($procs2 | Where-Object { $_.Name -eq 'conhost.exe' -and -not $alive.ContainsKey([int]$_.ParentProcessId) })
if ($cands.Count -gt 0) {
    $t0 = Get-Date
    $cpu0 = @{}; foreach ($c in $cands) { $cpu0[[int]$c.ProcessId] = ($c.KernelModeTime + $c.UserModeTime) / 10000000 }
    Start-Sleep -Seconds 3
    $el = ((Get-Date) - $t0).TotalSeconds
    foreach ($c in $cands) {
        $gp = Get-Process -Id $c.ProcessId -ErrorAction SilentlyContinue
        if (-not $gp) { continue }
        $pct = 100 * ($gp.TotalProcessorTime.TotalSeconds - $cpu0[[int]$c.ProcessId]) / $el
        if ($pct -lt 5) { continue }
        Write-Host ("  - orphaned console with sustained load (PID {0}, ~{1:N0} % of a core)" -f $c.ProcessId, $pct)
        Stop-Target -Target $c.ProcessId -What "orphaned console"
    }
}

# Fourth line (function and reasoning at the top of the file). Deliberately last: at least
# two seconds have passed by now (the third line's Start-Sleep); measured, all links of a
# chain appear within the same second as the taskkill.
Remove-WindowRemnants $scriptStart $false

# Fifth line (function and reasoning above). It runs with -Pattern too: it terminates
# nothing, and only that way can this call site be checked against a probe window.
Show-RunningSessions "Claude sessions still running (this script only closes the launcher's windows):" 5

if ($script:Failures.Count -gt 0) {
    Write-Host ""
    Write-Host ("WARNING: {0} process(es) could NOT be terminated:" -f $script:Failures.Count) -ForegroundColor Red
    foreach ($f in $script:Failures) { Write-Host ("  - {0}" -f $f) -ForegroundColor Red }
    Write-Host "They are still in the process table. A reboot takes them with it." -ForegroundColor Red
    Write-Host "Done -- except for the lines above." -ForegroundColor Yellow
} else {
    Write-Host "Done. You can shut the machine down now." -ForegroundColor Green
}
