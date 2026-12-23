# The watcher — pushing a message into an idle session

The channel guarantees durability and ordering. It does not, by itself, tell anyone that a
message arrived; a session would find it at its next start-of-session scan, which may be
tomorrow. The watcher closes that gap.

`watch-bridge.sh <session-id> [poll-seconds]` polls `<bridge>/threads/*/msgs/` and prints
**one line per new message addressed to that id**. Armed as a background Bash task with
`--once` (see "Why a background command and not a Monitor" below), its output reaches the session when the
task ends — which is exactly when something was delivered — and the session re-arms.
Only one watcher per machine goes over the bridge folder; the others read its result (see
"One pass for all watchers of a machine" below).

The bridge folder is resolved from the built-in site paths, or from **`SESSION_BRIDGE_DIR`**
if that is set — it overrides them and is then binding, and the script refuses to start if the
directory has no `threads/`. Set it on every machine that takes part when your bridge is not
at one of the site paths, and use it to point a test run at a throw-away bridge instead of
patching a copy of the script.

That is the whole mechanism. Three properties make it safe to run beside a write-once
channel:

- **It only reads.** It never writes, renames or touches a message. Its only write operation
  anywhere is `Stop-Process` against other watchers (see Reaping).
- **It adds to the start-of-session scan, it does not replace it.** On start it takes
  everything already present as a baseline and reports only what appears *after*. Old
  messages belong to the scan; new ones to the watcher. No marker files, no state.
- **If it dies, nothing breaks.** The channel degrades to scan-at-start.

## The start scan lives in the same script

Because the watcher reports only what appears *after* it starts, every session still needs
the scan that picks up whatever was already lying there. `watch-bridge.sh --fold <id>` is
that scan as a command: it folds all threads and lists those with `owner: <id>` and a status
other than `DONE` — slug, status, youngest message. Exit code 0 even when the list is empty,
non-zero only when the bridge itself is missing. The allow-rule for arming
(`Bash(bash …/watch-bridge.sh:*)`) already covers it, so a session can run it unattended.

**Read the whole output — the checks print above the table.** Every advisory line (WARNUNG,
ACHTUNG, HINWEIS, VERDACHT, `Namensform:`, `Stempel:`, `Threadnummer:`) is printed *before* the
thread list, deliberately so: a warning placed after somebody's inbox is a warning nobody
reads. A `| tail -N` on the fold therefore removes exactly the findings while leaving the exit
code at 0. Both of our maintainer sessions did this on the same morning, independently. One
lost a `Namensform:` line that sat in **line 2** and was reported from the outside eleven
minutes later; the other missed a duplicate thread number that had been printed at the top of
*every* fold for two days. The first case had a second route to the same finding — the
consequence was visible in the thread list, which `tail` leaves intact. The second had none,
and a filter that gets away with it once buys exactly the confidence that is worthless the
next time.

> A filter on your own diagnostic tool silently disables it. The choice of which findings to
> see gets made before you know what they are.

If you must shorten the output, filter on the signal words, never on a position:

```bash
bash …/watch-bridge.sh --fold <id> \
  | grep -E 'WARNING|ATTENTION|NOTE|SUSPECT|Name check|Placement|Stamp check|Thread number|Header field|REFERENCED|^THREAD|^[0-9]'
```

**Why a command, and not an instruction to "fold the threads".** Every session used to
improvise its own loop. On a cloud-sync folder that is not merely inelegant: each file
access triggers a fetch round, and two of our sessions hit the two-minute tool timeout on
the same morning. `--fold` does two `grep -r` passes and one `find` — three walks over the
tree, well under a second.

**Two completeness checks, both advisory.** A sync client keeps fetching for minutes after a
cold start; one of our sessions saw 55 of 72 thread directories on its first `ls` and all 72
a few minutes later. A fold inside that window misses threads and nobody notices — the same
invisibility as handing off to a session that is not running.

1. The thread-directory count is taken before the grep and again after
   `WATCH_BRIDGE_SETTLE` seconds (default 5). If it changed, the fold repeats (three passes
   at most) and the header line reads `UNSTABLE (55 -> 72)` instead of `stable`. This catches
   only what arrives inside the settle window.
2. If the bridge has an `INDEX.md` — a generated table of threads, which we keep and you may
   not — every slug in it must exist under `threads/` or `_archiv/`; a missing one prints a
   `WARNING`. An index may lag, so it is used strictly as a **lower bound**: a thread once
   indexed never disappears, it only moves. Threads too new to be indexed are check 1's job.
   The header line names the index's age from its mtime, e.g.
   `120 threads in threads/ (INDEX as of 2026-11-23 08:20 UTC lists 120)`. A directory count
   above that number is the normal case (threads created since the last regeneration), not a
   finding.

   **Two explanations, not one.** "The sync client is still fetching" used to be asserted. The
   second explanation is the ordinary case: the protocol resolves number collisions by
   **renaming**, so every correctly executed repair produces exactly this warning — the index
   is then merely older than the rename, and regenerating it is enough where the text told the
   reader to wait. If the fold finds a thread with the **same name part under a different
   number** (in `threads/` or `_archiv/`), it names both possibilities and shows the candidate:

   ```
   WARNING: listed in INDEX, but in neither threads/ nor _archiv/: 172-release-notes
            Two explanations, both possible: the sync client is still fetching (then
            repeat the fold later) — or the index is older than a rename (then
            regenerate it). Same name part, different number:
            172-release-notes -> 221-release-notes
            Evidence, not proof — two threads may legitimately share a name.
   ```

   **Why the likelier explanation is not asserted:** two threads may carry the same name part
   under different numbers without anyone having renamed anything. An asserted reason would
   then be *plausible and wrong* — the very class of defect this tool had to fix three times in
   one day, where a check measured something other than what it made a statement about. With no
   candidate the original sentence stays: there the backlog really is the only explanation
   available. Test group `indexrename` (10 cases; mutation-proved — disabling the candidate
   search turns 5 of them red).

Whatever is present is reported either way; the warning only says whether the result can be
trusted yet. For tests, set `SESSION_BRIDGE_DIR` and `WATCH_BRIDGE_SETTLE=0`.

### One pass for all watchers of a machine

**Why.** On a Windows desktop with a virus scanner, the scanner process sat at about 18 % CPU
around the clock, and the watchers looked like the cause: each one globbed
`threads/*/msgs/*.md` every 5 s, the scanner inspects file system operations, and the numbers
matched (12 watchers about 9,650 operations/s, the scanner about 10,500/s).

**Correction, measured the same afternoon: the watchers were only a small part of the
scanner's load.** Six extra old-style watchers (`WATCH_BRIDGE_SHARED=0`, interval 5 s, 810
operations/s each) against the real bridge, switched on and off seven times for 30 s each:
- scanner CPU (kernel plus user time from `Win32_Process`, integrated over the window): off
  16.0 %, on 19.2 % of a core on average, with single windows ranging from 9 to 35 %. In the
  two quiet pairs: 9.2 against 10.4 and 9.0 against 10.4.
- scanner operations: off 4,529/s, on 6,188/s. About 4,900 extra watcher operations showed up
  as about 1,700 at the scanner. That the two numbers matched in the morning was coincidence.
- Extrapolated, 12 old-style watchers cost the scanner roughly 3 to 7 % of a core. The rest
  comes from elsewhere.

The shared pass stays anyway: it costs nothing, saves about 85 % of the operations and
shortens delivery. What it saves at the scanner is small. **If a virus scanner bothers you,
measure it with and without watchers before blaming them.**

**Measured** with the I/O counter of the watcher's own process
(`Win32_Process.OtherOperationCount`), 130 threads, 1,779 messages, 20 passes each:

| Pass | Operations |
|---|---|
| glob `threads/*/msgs/*.md` (before) | about 3,900, i.e. 780/s per watcher; 12 watchers about 9,400/s |
| checking only the 130 `msgs/` folders | about 3,400 -- under msys, checking a folder costs nearly as much as listing it |
| native `dir /s /b` | 2,583 |
| Python `os.scandir` | 700, but starting Python per pass costs more than it saves |
| reading a one-line file (`read < file`) | 17 |

The pass itself can hardly be made cheaper. The lever is **how many watchers make it**.

**Mechanism.** Only one watcher per bridge path and `TMPDIR` goes over the bridge folder,
every `WATCH_BRIDGE_SCAN_INTERVAL` seconds (default 3). It stores the result locally
(`${TMPDIR}/watch-bridge-list-<key>`, temp + `mv`) and then writes a beat line
(`watch-bridge-beat-<key>`: time in microseconds, generation, PID). The others read only the
beat line, and the list only when the generation has changed. They wake up
`WATCH_BRIDGE_GRACE` seconds (default 0.5) after the next pass is due.
- **Who scans:** whoever's PID is in the beat line. If the line is older than interval plus
  grace, the scanner is gone, and whoever notices first scans itself. If several notice at
  once, they scan twice once; after that only the one whose PID is in the line. No service,
  no election, no second process.
- **Why nothing gets lost:** `seen` only receives files from a complete pass. A stale list
  delays, it does not swallow. A list is adopted only if its pass is younger than the one
  held (two `mv`s that overtake each other cannot throw a reader back) -- unless the one held
  lies in the future, which means the clock was set back. A list whose header names another
  bridge path is rejected. Every watcher takes its baseline from a pass of its own.
- **Delivery time:** worst case interval plus grace, i.e. 3.5 s (before: 5 s). In a probe 2.0
  to 3.9 s, 2.5 s after the scanner was killed.
- **Measured against a real bridge** (three probe watchers, 30 s): the scanner 1,327
  operations/s, each reader 17/s. With 12 watchers about 1,500/s instead of 9,400/s.
- **With an interval on the command line** (`watch-bridge.sh <id> 1`, as the tests run it) the
  number is taken as the interval of the pass; a watcher that scans alone behaves exactly as
  before. `WATCH_BRIDGE_SHARED=0` switches sharing off. The retries for a file without a
  readable header count passes; without an interval the default therefore stays at 200 s
  rather than at 40 passes.
- **Takes effect with the next arm.** Running watchers keep the old code in memory; old and
  new ones run side by side, and only the new ones share.

### The mark: the watcher's state survives a re-arm

**If whatever runs the watcher puts a deadline on it, the baseline has a hole.** In the setup
this tool grew up in, a watch armed with `timeout_ms` alone is capped at 30 minutes -- asked for
60, got 30, measured rather than assumed -- so for a day the watcher was stopped and started
again over and over (twelve times in one night). The script has no run time limit of its own;
it is ended. For a day it looked as if the cap were the parameter's rather than the runner's,
because three watches on 2026-09-19 seemed to outlive it (one by 73 minutes). **A day later
that evidence collapsed, and the way it collapsed is the lesson.** Neither measurement had
watched a monitor: one rested on a status command reporting "a watcher is delivering for this
id" -- a *state*, and one that answers per id rather than per session -- and the other on three
observations at three different times (armed 09:32, delivered 10:23, still running 10:29). A
watch that expired at 10:02 and was re-armed leaves exactly that trace. Re-measured against
the **schema** instead: three sessions on one machine, same binary, all listing only `command`,
`description`, `timeout_ms` and `ws` -- no `persistent` -- and all answering "expires in 30m".
The field is dropped silently even though the schema forbids unknown properties, so an arm that
does not fail proves nothing.

**So: read the answer, never the field name and never a version number.** Arming with the flag
costs nothing and a later build may honour it; what decides is the reply. Where it says
"persistent -- runs until TaskStop or session end", the watch runs that long; where it says
"expires in 30m", use the highest allowed `timeout_ms` and re-arm on every expiry. The mark
stays -- for that case, and for every other way a watch can end.

A message that lands in the gap between "stopped" and "started again" then falls through
**both** nets: no push, because to the new watcher it is old, and no start scan, because that
ran hours ago. The gap is usually seconds; with a busy session, minutes. It is silent, which
is what makes it expensive.

So the watcher writes the files it has seen to a mark under
`${TMPDIR:-/tmp}/watch-bridge-seen-<id>-<path-key>`. A new watcher that finds a **fresh** mark
lets it **replace** the baseline: what is in it is old, everything else is new and gets
reported. A mark older than `WATCH_BRIDGE_STATE_MAX_AGE` (default 3600 s, twice the deadline
above) is not used -- such a pause was not a re-arm but a session change or a reboot, and for
that the start scan is the right tool. The same goes for a mark that is there but empty or
unreadable: there was a predecessor and its state is gone. `WATCH_BRIDGE_STATE=0` turns it off.

**`/tmp` is shared across the machine.** Under msys, `/tmp` is `%LOCALAPPDATA%\Temp` — the
same directory for every session on the machine — which is why the mark carries the id
**and** the path key in its name, and why a *fixed* file name there belongs to every session
at once. Seen for real: a session's write to `/tmp/msg.txt` was blocked by the permission
layer, the file existed anyway (another session's), and `git commit -F` took the foreign text
without complaint. *A blocked write plus someone else's leftover looks exactly like success.*

**That one message goes to stdout; every other one goes to stderr.** It is the only situation
in which a re-arm can still swallow something, so it is the only one that demands an action --
and whether an action reaches anyone is a property of the runner, not a matter of taste. Here
the harness turns **only stdout lines** into a notification; stderr ends up in a file no
session reads. The message started out on stderr, which wired the safety net to a dead line:
measured with a three-hour-old mark, stdout was empty and the new message was swallowed in
silence. It now reads `ATTENTION -- the mark ... was not adopted` and carries the ready fold
command. The **adoption** message stays on stderr: it is the normal case and would otherwise
fire around a dozen times per sitting, and a notification nobody can act on trains people to
ignore the ones they can.

**The mark keeps proving it is alive while nothing arrives.** It is written only when
something changes, so on a quiet bridge its mtime would stop moving -- and then it answers
"when did the last message arrive?" instead of "how long was there no watcher here?", which
is the question the age limit asks. Every re-arm after a quiet hour would report a gap that
never existed and ask for a full scan. Measured in production, minutes after the notice above
went in: four of five marks on the machine were 3800 s old while their watchers had been
running the whole time. So while idle the watcher touches the mark every
`WATCH_BRIDGE_STATE_TOUCH` seconds (default 60) -- an interval large against the poll and
small against the limit. *A false alarm in normal operation costs more than no message at
all: it trains you to skip the real one.*

Two details that are not arbitrary:

- **The file names, not a timestamp.** A sync client carries the original mtime across a
  machine boundary: a message written on machine A at 01:00 and visible on machine B at 01:02
  still has mtime 01:00, so a "newer than the last run" comparison would have discarded it.
  The name is the only quantity that does not lie.
- **Keyed by id *and* bridge path.** Without the path key a test bridge would adopt the mark of
  a live one and report that bridge's whole backlog as new. Proved by mutation: removing the
  key turns three cases red.

The expiry notice is the normal case, not a fault. It reads like one -- "expired after 30m with
no events delivered" -- and on a quiet night it is the ONLY line the watch produces. Whoever
reads it as an error goes looking for a long time.

The honest limit: a duplicate is possible. If a session restarts while the mark is still fresh,
the push reports the gap message *and* the start scan shows its thread. That is the same trade
this tool makes elsewhere — visible too much beats invisible too little. Test group `mark`
(20 cases), including one that holds the defect itself: with the mark off, the gap message is
lost in silence.

### A name that arrives before its content

A synced folder can publish the file **name** before its **content** is there. If the watcher
ticks such a file off on first sight, it finds no `to:` field, drops it — and never looks at it
again, because the name is now in `seen`. The message is lost for good, and **nothing anywhere
records that it happened**: the watcher keeps running, the messages before and after arrive
normally. It took a later message referring back to the missing one to notice at all.

So when **not one** frontmatter field is readable, the file is not marked as seen; it is read
again on the next pass, up to `WATCH_BRIDGE_RETRIES` times (default 40 — at a 15 s poll about
ten minutes, because a cold sync client can take minutes to catch up). After that the watcher
gives up, so a file that is not a message at all is not read forever.

The baseline is deliberately exempt: whatever exists at startup is ticked off **without** a
read attempt, or a cold sync client would report half the bridge as it catches up. Old
messages are the start scan's job.

One operational catch: a running watcher holds the old code in memory. The fix takes effect
for a session only when it next starts.

## Arming: the session does it, not the launcher

Arming is a tool call, so only the session itself can arm its watcher. This is the single
most surprising constraint of the design, and it has a consequence — see
[launcher.md](launcher.md), "the cold-start gap".

Put a paragraph like this in each session's `CLAUDE.md`:

> **Bridge push (watcher):** at session start, **arm first, fold second** — in that order,
> and without checking `--status` beforehand. Arm it as a **background shell command** — not
> as a Monitor — with `--once` **after** the id:
> `bash <path>/watch-bridge.sh <id> --once`, description
> "session bridge: new messages for `<id>`". If a watcher already delivers for this id, the
> new arm steps aside by itself, and a silent remnant is cleared in the process. **Then** run
> the start scan in one pass — `bash <path>/watch-bridge.sh --fold <id>` — and repeat it later
> if it prints a warning. **When the arm ends: read the output, handle the message, re-arm in
> the same move** — and **your turn then ends with no text at all**. Every notification is a
> new bridge message for this session → read the file, report it, react per the protocol. The
> watcher only reads; it complements the start scan. **Do not disarm it:** it survives
> `/clear` and keeps delivering; a second arm recognises the running one and steps aside.
> Check with `bash <path>/watch-bridge.sh --status <id>`.

### Why a background command and not a Monitor

A Monitor has a deadline. Ours was capped at 30 minutes, so **an expiry meant the time was
up, not that something had arrived** — and every expiry cost the human four lines: the
monitor event, the new monitor, a sentence from the session, a recap. Over eight night hours
that is 16 per session; with eleven sessions running, about **176 such blocks a night**.

The sessions were not breaking the rule. The silence rule said *do not narrate the arm*, and
none of them did — they wrote a closing pleasantry ("waiting for your next step"), which is
formally not a report about the arm and produces exactly the noise the rule was written
against. **The rule forbade the content and left the turn open.** It now covers the whole
turn: after a re-arm, no text at all.

A `--once` arm ends **only when something was actually delivered**: roughly 5 a day instead
of 48. It also removes the entire question of whether your build honours a `persistent` flag
— nothing waits on a deadline any more.

**The price, stated:** a forgotten re-arm is **silent**. Whatever watchdog you have for
"session running, no watcher" is only loud while somebody looks at it, so the discipline
matters: re-arm in the same move in which you read the output, not "in a minute".

⚠ `--once` belongs **after** the id. In front of it the process inventory reads the arm as a
one-shot call, and a later arm cleans up the live watcher as a remnant.

`install-watcher.sh <id> [project-dir]` writes that paragraph *and* the permission rules,
idempotently (`-n` dry-run, `-u` update an outdated paragraph, `-f` for ids outside the
participant table).

### Why arm first and fold second

The obvious order is the wrong one, and it is worth spelling out why, because the obvious
order is what we shipped first. Two sessions in a row folded and then skipped arming; one of
them went **two days without a delivery path**, and nothing broke visibly — a session with no
watcher looks exactly like a session with nothing to receive. Checking two rituals afterwards
found the same defect in both. That makes it a property of the instruction rather than a
lapse: the fold produces content and pulls attention immediately, it takes a while on a sync
folder, and the arming that follows produces nothing readable and falls off the end.

Reversing the order costs nothing, because whatever already existed when you armed is
baseline and arrives through the start scan anyway (see "Idempotence" above).

**Do not gate arming on `--status`.** It asks the session to make a decision the script makes
better at arm time (step aside, or reap a remnant), and the decision can go wrong: in the
incident above, one session had the remnant in front of it six times and still did not arm.
`--status` is diagnosis *after* arming.

### Getting the paragraph into a file that paraphrased it

If a session rewrote the paragraph in its own words, it has no `**Bridge push (watcher):**`
marker — `-u` then finds nothing and **appends a second paragraph**. Deleting the old text and
running the installer without `-u` works, but places the block at the *end* of the bridge
section, below everything else there. The cheaper fix, contributed by a session that had just
walked into this:

> Replace the old paragraph with **one** line containing both the marker and the word
> `watcher.md`, then run `-u`. The installer bounds the replacement by exactly that line and
> writes the block precisely where the old one was.

Two rules follow. *"The paragraph is present" is not the same as "the paragraph is where it
gets read."* And project-specific notes belong on their own line **below** the block, never
woven into the template text — otherwise the marker disappears at the next cleanup and the
next `-u` appends instead of replacing.

**Since 2026-09-19 the installer sees this case itself.** During a rollout across eighteen
files, one of them carried a hand-written arming paragraph without the marker; the installer
inserted, correctly, and the file then held two sets of instructions, the stale one on top.
It was found only because someone grepped for the old wording afterwards. Idempotence hangs
on the marker, not on the topic — but the one thing a paraphrase cannot leave out is the
**script name**. So when the installer finds no marker but `watch-bridge.sh` in the file, it
inserts **nothing**, names the lines and both ways out, and exits with **3**; the allow-rules
are still checked, they do not depend on the paragraph. `-n` reports the same. A file *with*
the marker that mentions the script elsewhere is unaffected — the check only runs when the
marker is missing.

### Before a `-u` rollout, diff the existing paragraphs

`-u` replaces everything between the marker and the closing line. Whatever a session added
*inside* the block -- its own warning, a variable in front of the fold command -- is gone,
silently, and you notice only when something stops working. The dry run does not close this
gap: it prints the new text, not what the new text displaces.

So before the run, extract each file's current paragraph and diff it against the template
your **current** script produces. Two kinds of finding show up, and we had both on the same
day: a file still carrying a template version from a week earlier, although the rollout that
should have updated it counted as complete; and a file carrying genuine additions inside the
block, which were moved **below** the closing line first, word for word. Project-specific
notes belong there anyway -- `-u` does not reach past that line.

Afterwards, count. **The tool's output proves the run, not the state:** check how many files
actually carry the new wording. A rollout reported as done is not evidence that it happened.

### Permissions are part of the rollout, not a prerequisite

Rolling this out to eight sessions, the permission classifier blocked the arm command in
**six of them** — and a session **cannot grant itself** the rule. Both `/permissions` and a
direct edit of its own settings file were refused, correctly. The rule has to come from
outside:

```json
"permissions": { "allow": ["Bash(bash /path/to/watch-bridge.sh:*)"] }
```

A global rule in the user-level settings (`~/.claude/settings.json` — spell the file name
out; a stray `.settings.json` with a leading dot in the same folder looks plausible and is
never read, and an entry there is correctly formatted and does nothing) covers all present
and future sessions at once and is the least painful option — **on that machine**. That
file lives in the user profile, and every machine has its own, so the permission is granted
**per machine**: a second machine starts from zero, and you find out only when the first arm
there hangs on a permission prompt. Note that the rule also contains an **absolute path**:
if your sessions travel between machines with different paths, you need one rule per path —
and the arming paragraph must name every path too, because a `CLAUDE.md` that travels is
wrong for one machine otherwise.

## Do not disarm — let it recognise itself

The instinct is to stop the watcher before clearing context or closing a session. That
instinct is wrong, and it cost us a week of confusion.

A watcher **survives `/clear` and keeps delivering into the fresh context** — `/clear` only
clears the conversation, the process keeps running. It also survives the session ending
entirely (see below). Disarming therefore does not tidy anything up; it only opens a window
in which the session is deaf.

So the script decides at arm time what to do with what it finds for the same id:

| found | reaction |
|---|---|
| a watcher that still **delivers** | the new arm **steps aside** (exit 0), the running one continues |
| a **silent leftover** | it is killed, the new arm takes over |
| nothing | arm normally |

No disarm ritual exists. "Still delivering" is proven by walking the process tree from the
watcher's wrapper up to a live `claude.exe` — not guessed from the script process, which
always looks orphaned (see below). Anything younger than 30 seconds is ignored, because the
arming process's own wrapper is seconds old.

Disable with `WATCH_BRIDGE_NO_REAP=1`. **The match is on the id alone**, not on the script
path or the bridge directory — a hand-run with a real id reaches into that session's live
watcher even from a different directory. Use a test id when experimenting.

## Why a watcher outlives its session (Windows/msys)

Not sporadically — structurally, for two reasons that compound:

1. **The process tree is already torn.** The msys fork emulation puts a shell between the
   wrapper and the script which exits immediately. Measured: *every* watcher process has an
   already-dead parent, including one armed seconds ago. A `taskkill /T` that walks the tree
   therefore never reaches it.
2. **It is attached to no console.** What actually kills the session process is the terminal
   going away — and the watcher does not care, because its stdout is a pipe and stdin is
   `/dev/null`.

Consequence: leftovers survive every exit path — script, window close, crash. They are
harmless (nobody hears them) but they poll forever. Two independent defences: the fleet-close
script collects them after killing the windows, and the arming logic above reaps them. Both
are needed; either alone has a hole.

### Stepping aside is only safe while the predecessor lives

When an arm finds a watcher already delivering for its id, it steps aside. That is right --
it is why there is never a double watcher after a `/clear`. But the check answers about
*now*, and the predecessor may die a second later.

Reported from the field: an arm stepped aside correctly, the predecessor was gone seconds
later, and the id was left with **no watcher and no signal**. Two messages addressed to that
session sat in the gap; they surfaced nearly two hours later, and only because somebody
followed up on the ended stream by chance.

**The inventory cache is not the cause.** It is keyed on the process id, so a fresh arm
always builds a fresh inventory. This is a real race. What made the window wider is the
orphan check above: before it, the remnant you stepped aside for kept polling for ever, so
it still delivered. Now it ends itself — and a stepped-aside arm leaves nothing behind.

So the arm **looks twice**. After deciding to step aside it waits, drops its own inventory
cache, and asks again; if the predecessor is gone it takes over instead of exiting, and says
so. The gap is measured against the cause — an orphaned script notices its missing shell at
the head of its next pass, within one poll interval. `WATCH_BRIDGE_HANDOVER_WAIT` sets it
(default 8 seconds), `0` disables the second look. The cost falls only on an arm that was
about to exit anyway.

Test group `handover`. The half that makes the other half provable: with the second look
disabled, the arm steps aside for the dying predecessor exactly as before — and a predecessor
that *stays* alive is still honoured, or every re-arm would produce a second watcher.

### An arm does not see itself

**The second look above never worked.** The inventory shows every arm **itself** as well, and
after the wait it found its own wrapper and its own script there. The answer was always
"delivering": if the predecessor had died in the meantime, the arm stepped aside anyway. Reproduced
on a real system with a probe id -- arm 1 running, arm 2 waiting 20 s, arm 1 killed during the
wait -- the old code said "already delivering ... this arm exits", and the id was left without a
watcher.

**The old guard was an age.** `age -gt 30` was meant to say "this is not me". But an arm that
waits for the arm lock (up to 30 s in a mass start) plus PowerShell is older itself, and steps
aside **in favour of itself**. Reproduced with the lock held: the old code named its own pid as
the predecessor. Without the session binary above it (started by hand) it even landed in `stale`
and ended itself.

**What "me" is was measured:** an arm started from the agent's shell tool stands in
`Win32_Process` as **five** `bash.exe` -- the `Git\bin\bash.exe` launcher, the msys shell below
it, the script, and two forked children with the same command line (process substitution and a
pipeline while the inventory runs). `drop_own_tree` removes them from the inventory before it is
cached: the msys ancestors through `/proc`, the launcher and the children through the Windows
parent edges (a new row kind, `winpar`, that never leaves the inventory). An edge only counts if
the parent is not younger than the child -- otherwise a reused pid could make a foreign watcher
"us".

**The age had a second job, and only its absence showed it.** In the first trial run without the
filter, an arm killed a **query shell**: its command line contained `watch-bridge.sh <probe-id>`,
and to the inventory it was a "wrapper without a script". So the filter also protected **young
foreign** processes from being cleared -- a second arm that is just starting as much as any shell
that merely mentions the call. The age now applies to `stale` only: a young foreign arm counts as
a predecessor (then this arm steps aside), but it is never cleared.

**And after a failed handover** `stale` came from the inventory before the wait and named exactly
the pids that had provably vanished. The inventory is now read again, and `Stop-Process` only
hits what still carries `watch-bridge.sh` on its command line at the moment of ending -- check
and end in one call.

Test group `selftree`: the stub reports the arm's **own** process chain, as the real inventory
does. Every earlier stub listed only foreign processes, which is why these bugs stayed green.
Not in the stub: the walk up to the Git launcher, which exists only on Windows.

**Found on the way, and more expensive than the bug:** bash reads a running script piecemeal.
Overwriting `watch-bridge.sh` **in place** breaks every arm that is running at that moment (one
failed with `list: unbound variable`). Replace it with a new file and `mv`.

### A mistyped switch is a loud failure, not a loop without a pause

Everything after the id that was not `--once` or `--service` landed in `poll`. A `--onc`
therefore became `sleep --onc`, which fails at once, and the loop ran over the bridge
**without a pause** -- measured at 74 passes in 3 seconds, each one a full glob over the
bridge. A `0` as the interval does the same. From the outside such a watcher looked as if it
were running: process there, id in the inventory, `--status` content -- only with constant
load on the drive.

An unknown `-...` is now a failure with `usage` (exit 64), and the interval has to be a number
greater than zero (fractions allowed; the suite runs `0.5`). Four checks in test group
`watcher`; the other half of the proof is the `timeout` around them: before the fix these
calls never returned (124), after it they return at once (64).

### `--status` no longer counts a shell without its script as coverage

Since 2026-09-14 the arm and `delivery_state` ask for shell **and** script. `--status` kept
asking for the shell alone: `live[id]` was set as soon as a wrapper under the session binary
existed. A session whose script had died therefore got **neither a row** (rows existed only
for scripts) **nor UNARMED** (the shell counted as coverage). Reproduced with a stub: only a
shell in the inventory, the session running according to the registry -- the answer was "no
watcher is running", nothing else. That is the quietest form this diagnosis has: it does not
say "fine", it says nothing, and nothing reads as fine.

The decision is now made after reading: a shell with a script is `delivering`, a shell
without one gets a row of its own -- `SHELL without its script — delivers nothing; arm now`
-- and does not count as coverage, so the running session behind it shows up as UNARMED. A
young shell (under `WATCH_BRIDGE_START_GRACE`) is `starting`, as before: its script is on
the way. Four checks in test group `coverage`; the stub replaces the inventory, so they run
on every platform.

### Giving up is said: the file without a readable header

A file whose `from:` and `to:` cannot be read is looked at again up to 40 times
(`WATCH_BRIDGE_RETRIES`, 200 s at a 5 s poll) -- a sync client often delivers the name before
the content. After that it went into `seen` **silently** until 2026-10-09: done for this
watcher, without a word. That hits two situations, and both cost a message: a long sync (the
message is in the next fold, but the push is gone) and a malformed header (`To:`, `**to:**`
-- a bot may write that, and then **no** watcher ever reads it).

Giving up now prints a NOTE on stdout: which file, which thread, after how many passes, and
the two possible causes with the path. Same mark as `near_miss` (`gemeldet`): in `--once` mode
the arm ends on it, otherwise the line would sit in the output file until the next real
delivery brought it along -- exactly as silent as the case it reports. Not `delivered`; the
hook does not run. The suite runs the case with `WATCH_BRIDGE_RETRIES=3` in seconds; the old
version ran into the `timeout` (124) instead of ending (0).

### `to:` splits on commas only, and a `*` is not a glob

`addressed` ran as `for t in ${1//,/ }` until 2026-10-09 -- unquoted. Two consequences, both
measured: **spaces separated as well** (`to: x app` hit `app`, against the protocol), and a
**`*` in the field became a glob** over the watcher's working directory -- with a file named
like the id lying there, that was a delivery out of thin air. On top, `to: [a, b]` and
`to: "a"` hit nobody and said nothing; across 3,707 `to:` lines of our bridge exactly one
real case.

Now: the split is on **commas only**, whitespace around the ids does not matter, and `set -f`
is confined to the function (`local -`). `near_miss` knows **brackets, quotes and spaces** as
wrapping besides `+`: if the own id sits inside such a token, the same NOTE as for `a+b`
follows -- reported, not delivered, for the same reason as before: no second grammar. A bare
`*` is neither a hit nor a near miss. Three checks in test group `watcher`, among them the
glob case with a file named `app` in the working directory.

### An orphaned watcher ends by itself

When a watch expires, the harness ends the **shell** (`bash -c ...`), not the script below it.
The script keeps running idle and keeps polling the bridge. With a watch that expires every
30 minutes that leaves two remnants per session and hour — counted on one machine after eight
and a half hours: **159 live scripts across 7 sessions**, each about 1 % of a core, together
one and a half cores, every one of them polling a network folder. The arming path does not
clean them up either: it touches nothing while an arm without a determinable id is running,
and where two checkouts share a `CLAUDE.md` that is the permanent state.

From outside a remnant is hard to tell apart from a healthy watcher; from inside it is easy.
**The shell is the msys parent of the script.** For a live arm `$PPID` exists, for six
remnants out of six it did not. (At the *Windows* level the parent chain breaks immediately —
that finding stands. The msys level carries.) `kill -0` is a builtin, so the check costs no
process, and it sits at the head of each pass rather than the end: a remnant should not look
at another message.

- **Checked only if the parent was provably alive at startup.** At `$PPID` 1 or with the
  parent already gone (a hand start from a foreign process, an exec optimisation in the
  shell) the old behaviour applies. Otherwise a healthy watcher would end itself on its first
  pass — the most expensive state there is.
- `WATCH_BRIDGE_ORPHAN_EXIT=0` turns the check off.
- **Running watchers carry the old code in memory.** The check takes effect per session from
  its next arm.

**Terminated processes are no longer counted as watchers either.** WMI keeps a process entry
alive as long as anyone holds a handle on it, and those corpses were counted as delivering:
measured 11 of them across 7 of 13 ids while all 13 had exactly one live watcher, so the
double-arm warning was wrong everywhere — and it asks the reader to intervene. The inventory
now collects what is *provably terminated* and skips it. Deliberately that way round: if the
query fails outright the set stays empty and everything holds as before, whereas listing only
what is confirmed alive would make every watcher invisible on a failure, and then no arm
would ever step aside again.

### `--once`: arming as a background command instead of a monitor

A monitor turns every line on stdout into a notification, and it expires. A **background
command** does neither: the session learns only of the process *ending*. `--once` makes the
watcher end after the pass that delivered something — so the end itself is the signal, and
the session reads the output, handles the message and arms again.

- **`--once` stands behind the id**, not in front of it. The process inventory recognises an
  arm by `watch-bridge.sh <id>` and treats `watch-bridge.sh -…` as a one-shot call like
  `--status`. In front of the id the arm would drop out of the inventory: no later arm would
  step aside, and `--status` would report the session as unarmed.
- With an unusable mark it ends after the **baseline** pass instead, so the
  `ATTENTION — the mark … was not adopted` notice actually reaches the session.
- ⚠ **The safety net that a monitor gets for free does not apply here.** With a monitor,
  stdout is a pipe: if the reader is gone, the `echo` kills the watcher *before* it records
  the message as seen, so nothing is lost. Under a background command stdout may be a
  **file**, and then the `echo` never fails. What carries the protection here is the orphan
  check above.
- Whether this is better than a monitor depends on the machine. Measured on one: the harness
  ends background commands when memory runs short (about 4 GB free), which cost two arms in
  an evening — the failure is loud, the session is woken and re-arms, but it is not
  predictable.

### A third line: orphaned consoles — `--reap`

Both defences above see **only `bash.exe`**. Next to it there is a second kind of leftover
that is far more expensive, and that they could not find by construction.

**What happens.** msys opens a ConPTY for every `powershell.exe` call — a
`cygwin-console-helper.exe` plus a headless `conhost.exe`. If the bash side dies *in the
middle of the call*, and that is exactly what happens when a session ends, the `conhost`
does not exit but goes into a **busy loop**. It hangs off no console and no live parent;
`taskkill /T` reaches it as little as it reaches the watcher.

**The incident.** Eleven such `conhost` processes were spinning at **33 % of a core each** —
**3.7 of 4 cores**, for fourteen hours. The machine was close to unusable; they were found
while hunting for the lost performance, not by the mechanism. The trigger was an arming
rush: eleven sessions armed within twelve seconds, each with a full scan over ~290
processes, and their sessions ended afterwards.

**Why the arm did not catch it** — three reasons, all three fixed:

| gap | why it carried | fix |
|---|---|---|
| it saw only `bash.exe` | the `conhost` is a **sibling** of the bash, not a child — `Stop-Process` on the bash pids leaves it standing | the inventory now reports `conhost.exe` too |
| it filters on its **own id** | the eleven orphans carried a **bare** command line without `watch-bridge.sh` — invisible to the id regex | `--reap` is independent of any id |
| it runs only **at arm time** | for fourteen hours nobody armed that id | `--reap` runs without an arm; suitable as a scheduled task |

**Detection — three criteria together, none carries alone:**

1. **The parent process no longer exists.** A `conhost` under a live creator belongs to a
   running window and is never touched.
2. **Older than the grace period** (`WATCH_BRIDGE_SPIN_MINAGE`, default 120 s). The console
   the checking call opens itself falls under it.
3. **Sustained load** (`WATCH_BRIDGE_SPIN_MINPCT`, default 5 %). This is the actual dividing
   line: measured, 27 healthy `conhost` sat below 0.3 %, the eleven sick ones at 33 %. Load is
   taken twice — as the **lifetime average** from the process table, and as a **delta** over a
   short sample (`WATCH_BRIDGE_SPIN_SAMPLE`, default 1.5 s, `0` switches it off); either one
   over the threshold counts. The average alone would miss the case that matters most right
   after a fleet close: a console idle for hours that starts spinning *now* averages near zero
   and would stay under the threshold for hours. The sample runs only when orphaned consoles
   exist at all, so the common case costs nothing.

**The idle leftover is the more dangerous case.** A `conhost` without load whose parent is gone
is, by (1)+(2), **not** distinguishable from a freshly opened Git Bash window: mintty starts
through a launcher that exits at once. In the first dry run the **user's own open terminal**
was on the kill list. Hence a separate, much harder age limit for `zombie`
(`WATCH_BRIDGE_ZOMBIE_MINAGE`, default **24 h**), and it is only touched with `--all`. Spinners
do not need the limit — sustained load is proof by itself.

```bash
watch-bridge.sh --reap --dry-run     # look, touch nothing
watch-bridge.sh --reap               # kill the spinners
watch-bridge.sh --reap --dry-run --all
watch-bridge.sh --reap --all         # plus the idle leftovers (> 24 h)
```

> **Consoles of open terminals are protected (since 2026-10-27).** Every `mintty` window
> owns a `conhost` whose parent is already gone, created 56 to 174 ms after the `mintty` --
> windows opened by hand and windows from the fleet launcher alike (14 of 14 measured). Until
> then, once a window was older than 24 h its console fell under `--all`, and on a window
> opened by hand killing it closed the window together with anything running in it. (A probe
> window running only `sleep` stayed open; a Claude session was not measured.) Now a console
> created at most 3 s after a **live** `mintty` is never touched, not even as a spinner.
> Measured: with the protection 0 of 14 window consoles listed, without it 14 of 14; the
> leftover of a force-killed probe window is still found. `WATCH_BRIDGE_TERM_WINDOW=0`
> switches it off (for measurements only). The source of the leftovers -- a window closed by
> **force** (1 of 1 left its console, 0 of 2 closed gently) -- is handled by
> `launcher/close-cc-sessions.ps1` since the same day: it kills the console of a window it had
> to force.

`--status` reports findings on its own, **regardless of the id filter** (a spinner belongs to
no session): `WARNING` for spinners, `note` for idle leftovers. The arm kills spinners on the
way in, even when it steps aside.

> **The leak cannot be prevented.** It arises in a race between process exit and ConPTY
> teardown that we do not control — `--reap` is **defence, not avoidance**. The attack
> surface got smaller in two places: the inventory is cached and carries the `claude.exe`
> pids along (one PowerShell call per `--status` instead of two), and the arm runs under a
> local `mkdir` lock that serialises an arming rush. An arm that does not get the lock
> **carries on anyway**: the lock calms the rush, it is not a correctness criterion — an arm
> that aborted would be a gap in delivery, and that is more expensive than a duplicate scan.

**Diagnosis without the script** (one line; a healthy `conhost` never has noticeable CPU
time):

```powershell
Get-CimInstance Win32_Process -Filter "Name='conhost.exe'" |
  Where-Object { ($_.KernelModeTime+$_.UserModeTime)/10000000 -gt 300 }
```

## Running sessions for scripts: `--sessions`

```bash
bash watch-bridge.sh --sessions     # one line per running session: id|name|pid|status|path
```

The inventory `--status` uses, in a form a script can read. Unlike `--status` it leaves no
running session out: one whose path is in no README row gets the id `-`, one whose path
several ids claim gets `!`. A script that wants to address every running session (for
example: ask each one to save its state before the machine shuts down) can then name the
ones it cannot reach instead of skipping them silently. Same liveness rule as `--status`:
a registry entry counts only with a living pid.

## Three states, not two

```
bash watch-bridge.sh --status          # whole fleet
bash watch-bridge.sh --status <id>     # one session
```

| process picture | meaning |
|---|---|
| script **+** wrapper under a live session | armed, **delivering** |
| script **without** wrapper, session alive | leftover — the session is **deaf**, no push |
| script **without** wrapper, no session | orphan from a closed session |
| script younger than `WATCH_BRIDGE_START_GRACE` (default 90 s) | **starting** — not yet a verdict |

A young arm is shown as `starting (Ns)` rather than `delivering`: in its first seconds an
arm inspects the inventory and steps aside if one already delivers. From the outside that is
indistinguishable from a real duplicate, and a fleet overview once reported it as one. The
reflex on a reported duplicate — kill the newer process — hits the wrong one: **the older
watcher is the survivor, the younger is the one dying.** So two rows for one id get a comment
line: one of them young → *note … re-check in a minute*; both old → **`DUPLICATE`**. Only the
second is a finding.

The middle one is the dangerous state and the reason `--status` exists: a leftover does not
mean a dead session. We have twice found live sessions with no delivery path this way, and
they look completely healthy from the inside.

It is dangerous not only because it is inconspicuous, but because it can **stay untreated
after being noticed.** In the incident behind the arm-first rule above, the session had run
`--status` six times and the `REMNANT (silent)` line was in its log four times, verbatim.
Nothing followed. A finding that gets read and not acted on is worthless as mechanism —
which is why the reminder now lives inside `--fold` (below) instead of in a ritual that has
to be followed.

`--status` deliberately errs toward calling something "delivering": a false *delivering*
makes a new arm step aside and kill nothing, while a false *leftover* would reap a working
watcher. Its **exit code is always 0**, including when it lists a remnant. Making the remnant
a non-zero exit was proposed and rejected: a fleet overview calls `--status` without an id
and reads the inventory, so a failure exit would turn the one diagnosis that surfaces the
problem into what looks like a broken tool call.

### An orphaned script: running, but nobody reads it

A fourth row exists: `ORPHANED — no session reads it, delivers nothing`. It appears when a
session arms in a **foreground** call with `... --once > /dev/null 2>&1 &`: the call returns at
once, the script keeps running and writes into the void. In the case that led to this check,
the session armed properly six seconds later, and `--status` reported both as `delivering` plus
a `DUPLICATE` ("every message arrives that many times") — wrong, since the first one's output
reached nobody.

The orphan check inside the script (above) does not catch it: its msys parent lives, or was 1
from the start. So `--status` walks the other way: Windows pid of the script → msys pid → msys
parent → that parent's Windows pid → the wrapper row in the inventory. A wrapper under
`claude.exe` means a reader; a parent of 1, or a wrapper whose chain does not reach
`claude.exe`, means orphaned. Without `/proc` nothing is decided and everything stays as
before.

An orphan counts neither as delivering nor as half of a `DUPLICATE`. If it is the only one for
its id, the coverage check reports the session as unarmed, which it is. It is **not harmless**
even next to a delivering arm: its `echo` into the void succeeds, so it enters the message
into the mark. If the real arm ends first and a second message arrives in the seconds between,
the re-arm takes over a mark that already lists it, and it is never reported. Stopping an
orphan is safe.

**Arming again ends it.** Every arm reads the same verdict and ends the orphaned scripts of
its own id, like the orphaned consoles:
- also when it then steps aside because a real arm is delivering;
- also when the orphan is only seconds old. The 30-second filter on remnants protects a
  second arm that is still starting, not an orphan, and the `&` call and the proper arm are
  typically seconds apart;
- also while an arm without a determinable id runs. That guard exists because a remnant might
  be the live script of such an arm; the verdict is the proof that it is not, since a wrapper
  without an id is not in the inventory as a wrapper and cannot make a script orphaned.

An orphan is also no longer taken for the predecessor. Next to a live wrapper it used to make
the pair "delivering", the arm stepped aside naming the orphan's pid and recorded it as the
sign of life for the Stop hook; and the fold's arm reminder stayed silent. As with remnants,
only a process that still carries `watch-bridge.sh` in its command line at that moment is
ended. Without `/proc` there is no verdict, and nothing changes.

### A wrapper whose command line does not name its command

Claude Code (seen with 2.1.351) sometimes starts the shell of a Bash call ahead of time and
hands the command over on stdin. The command line of that shell is then the same for every
command (`bash -c "(( BASH_VERSINFO[0] * 100 + ... read -r -N ..."`), and `watch-bridge.sh`
is not in it. Every reader recognised the wrapper by exactly that string. On one machine
`--status` called 6 of 15 sessions `REMNANT (silent) -- session IS RUNNING, unarmed` while
all six delivered, the next arm would have reaped the delivering watcher as a remnant, and
`close-cc-sessions.ps1 -WatcherCheck` marked the six watchers `kill`. Which form the harness
uses changes from call to call, so learning a third spelling would have held until the
fourth.

The question is no longer "is the command in the command line" but the one that matters:
**does the shell of this script hang below a live `claude.exe`?**

- `mark_script_readers` starts from the script. The edge script to shell exists in msys only
  (`/proc/<pid>/ppid`, `winpid`); the edges shell, starter, `claude.exe` exist on the Windows
  side only (`winpar` rows of the inventory). If the chain stands, the script gets `L` and
  the shell a `wrapper` row with `under-claude` 1, so `--status`, `delivery_state` and
  `handle_existing` judge it like any other wrapper.
- **An edge counts only if the parent is not younger than the child.** Windows reuses pids;
  whoever got the pid after the real parent died is younger. The `claudepid` row therefore
  carries the age in field 4 (0 means unknown, and the edge then counts as it does for the
  other wrappers). At most six steps.
- **If the chain does not stand, nothing changes** (verdict `0`). A watcher started by hand
  in a terminal also has a shell without `watch-bridge.sh` in its command line; `V` would
  hand it to the next arm to be ended.
- A shell that is in the inventory as an id-less arm stays with `resolve_unknown_arms`.
  Nothing is invented for it here.

**The sign of life has three lines** (`alive_write`), for readers without `/proc` (a fourth,
`claude=`, since the next section):

```
<msys pid of the script>    read by the Stop hook, and only this one (head -1)
shell=<Windows pid>         the msys shell of the script
script=<Windows pid>        the script itself
```

`close-cc-sessions.ps1` is PowerShell and cannot see the edge from the script to its shell.
So the script says itself which shell it hangs on, and the reader checks it against its own
process table: the named script is the process in question; the shell is alive, is a
`bash.exe` and not younger than the script; a chain of `bash.exe` leads from it to
`claude.exe` with no parent younger than its child. An arm that steps aside writes the three
lines for its predecessor. Without `/proc` both values stay empty and the old rule applies.

**Transition.** A running watcher has the old code in memory and writes line 1 only.
`--status` is right at once, because it reads the chain itself. `close-cc-sessions.ps1` needs
the lines: until every session has re-armed once, `-WatcherCheck` may still mark such a
watcher `kill`. Re-arming is enough.

**What this does not cover.** If a later version also breaks the Windows chain between the
shell and `claude.exe`, the chain does not stand and the false alarm returns. Before telling
anyone that a session is unarmed, look in a second place (the session's transcript shows
whether the watcher's report was queued).

### The session names itself: `CLAUDE_PID`

The feature the paragraph above asks for exists: **Claude Code passes `CLAUDE_PID` to every
Bash tool call**, the Windows pid of the session. Measured: it equalled the `pid` in the
session's registry entry and stood in the environment of its running watcher. The watcher
inherits it, whichever way the harness started its shell.

- **Fourth line of the sign of life**, `claude=<Windows pid>` (`alive_write`; `claude_pid_of`
  reads `/proc/<pid>/environ`). Empty without `/proc` or without the variable.
- **`mark_script_readers` asks for it before the chain.** If the script's shell is not an
  id-less arm, its `CLAUDE_PID` is a live `claudepid` row and that process is not younger
  than the script, the session reads its watcher: `L`, and the shell gets `under-claude` 1
  (an existing `wrapper` row is raised, not duplicated). **A dead `CLAUDE_PID` does not
  produce `V`**: the case falls back to the old rule, so no arm ends a watcher the old rule
  would have spared.
- **`close-cc-sessions.ps1`** asks `claude=` after checking the shell: a live `claude.exe`
  that is not younger than the script means a reader. Otherwise the chain applies as before.
- **The Stop hook** used to check only that some watcher lived for the id. That could be the
  leftover of a dead session, and the new session stayed unarmed without the hook noticing.
  Now a watcher reassures it only if its `CLAUDE_PID` is this session (the `pid` of the
  registry entry, falling back to `$CLAUDE_PID`) or is still alive (`kill -0 -W`, 0.04 s on
  Windows). A watcher without a readable pid reassures it as before.

**Faster, too: the session list in one awk.** `session_inventory` used to start about 14
processes per registry file; a time profile (`bash -x` with `EPOCHREALTIME` in `PS4`) put it
at 9 of 15 seconds of a `--status` with 16 sessions. One awk now reads all files, with the
same rules, listed in a comment above it. Measured with 14 sessions: `--status` 13.6 s to
3.9 s, `--sessions` 11.8 s to 3.4 s, output unchanged.

**Transition.** Running watchers keep the old code and write three lines; for them
`close-cc-sessions.ps1` uses the chain as before. `--status` and the Stop hook read
`CLAUDE_PID` at once, from the environment of the running script.

### Telling the middle state apart from the harmless one

Until recently `--status` could not actually distinguish those two rows. It sees watcher
processes; it never saw sessions. A leftover with a live session (deaf session, no push) and
a leftover from a closed window (harmless) produced the same line, and only a human who knew
which sessions were open could tell them apart.

The missing half arrived as a by-product of a feature that has nothing to do with bridges:
since Claude Code shipped native cross-session messaging it keeps a directory of running
sessions under `~/.claude/sessions/` — one JSON per session with `pid`, `cwd`, `name` and
`status`. What makes it usable here is that it is a **file**. The equivalent tool call cannot
be reached from inside a shell script; a file can be read by anything. (`$CLAUDE_CONFIG_DIR`
is honoured if you set it.)

With that second source `--status` says which of the three it is, and appends a block for the
state that has no watcher row at all:

```
app         12345  09-01 10:43  REMNANT (silent) — session IS RUNNING, unarmed
mail        12777  09-01 10:43  REMNANT (silent) — session ended, harmless

UNARMED: 1 running session(s) without a watcher — nothing is delivered there:
         docs             window "Documentation", PID 41902
         Not fixable from outside: that session has to arm the monitor tool itself
         (the arming paragraph in its CLAUDE.md) — or it gets restarted.
```

**Sessions are matched by `cwd`, not by name.** The session name is a window label chosen by
whoever started it and frequently is not the participant id at all. The path column of the
participant table in your bridge README, on the other hand, has one entry per participant.
The full path is compared, **never as a substring**: a participant `app` living in
`/repos/app` would otherwise match the row of `app-product` in `/repos/app-product`, silently
and in whichever direction the table happens to be ordered. This is the same trap the `to:`
list documents, and it caught the implementation of this very check.

**Where it says nothing, on purpose.** A session in a directory the README does not list is
not a participant and raises no alarm. Without the registry, without a README, or on a
platform with no process inventory the check is skipped entirely and `--status` behaves as it
always did — on a platform where watchers cannot be seen, *every* session would look unarmed,
and a warning that is reliably wrong is worse than no warning. A registry entry whose PID is
gone is skipped too, so a stale file cannot raise a false alarm.

Note the shape of this: the messaging feature is **used without a message being sent**. The
watcher stays the delivery path, because the native channel reaches only sessions that are
running and keeps no history — the two properties a bridge exists for.

### The fold reminds you to arm

As its **last** line, `--fold <id>` prints this when nothing is delivering for that id:

```
ATTENTION: no watcher for 'app' — without arming, no bridge push arrives.
           Arm the Monitor tool now (command: docs/watcher.md, or the arm paragraph in CLAUDE.md).
```

For a silent remnant it says so instead, and that arming clears it. Three properties worth
knowing:

- **It only appears when something is wrong.** Arm first, fold second, and you never see it.
  A warning printed at every start becomes wallpaper and fails on the day it matters.
- **Without a process inventory it stays quiet** (no PowerShell, e.g. Linux): the state is
  `unknown`, not "no watcher". A warning that is reliably wrong on an entire platform is
  worse than none.
- **A mistyped id looks the same as an unarmed session** — for a phantom id there genuinely
  is no watcher, so the warning is not wrong, just ambiguous. Copy the id from the arm
  paragraph and it does not come up; checking it against a registry would be more machinery
  than the ambiguity is worth.

### The fold names threads that have no owner

Folding matches `owner == me`. A thread whose messages never set a `sets-owner:` therefore
shows up in **no** fold at all — not even in the folds of its own participants. It is listed
neither as open nor as done; it is simply absent, and nothing ever makes it archive-ripe.

```
NOTE: 1 thread(s) without a 'sets-owner' -- invisible to every fold, including their participants':
      042-shared-hardware                      status: ?
      Whoever is a participant there sets 'sets-owner' in the next message of that thread.
```

We found one of these sitting unnoticed for ten days while it was still unresolved, and only
by accident — by counting `ls threads/` against the folded lines.

Worse than absent: if you generate an index, it most likely sorts threads by status through a
switch whose default branch catches everything unknown, so an empty status lands in the "done"
bucket. The thread is then not merely missing from the fold, it is **reported as finished** in
the one table a human actually reads. That optimistic default is the real defect; this note
only makes its consequence visible at the place every session already looks — the same reason
the arming reminder lives here.

Two deliberate limits:

- **Only `owner == "" AND status != DONE`.** An ownerless thread that is DONE is picked up by
  the housekeeping rule (DONE + 7 days) and heals itself; reporting it would be noise.
- **It is printed for every session, not only for participants.** A thread with no owner has
  no session responsible for it by definition — that is exactly the defect. Whoever looks
  first passes the word on.


### The fold names files whose name does not sort

Folding and delivery order by the **filename**, not by the `date:` field — the protocol says so
itself: if they disagree, the filename wins. A name outside
`YYYY-MM-DDTHHMMSSZ__<from>__<rand>.md` therefore sorts wrongly, and permanently. In the field
a message named `20260826T162510Z__…` (dashes forgotten, `date:` field correct) sorted lexically
**after** `2026-08-28T…` (`-` < `0`), won every subsequent fold, and kept a thread OPEN for three
days although a younger message had set it DONE. Two effects, not one: the fold flipped for the
owner, and the **push** delivered the same stale state to another reader as current — the DONE
message behind it never reached them. A wrong name does not merely flip a status; it hands a
careful reader a wrong picture with a correct derivation. An error that produces a plausible
result instead of aborting is more expensive than any that fails loudly — so a machine checks it.

```
Name check: 1 file(s) in msgs/ do not start with 'YYYY-MM-DDTHHMMSSZ__' -- folding and push order by the name, not by 'date:':
            threads/047-history-as-corpus/msgs/.tmp-app-cc2b.md
            Repair: mv to the correct name (content unchanged). A temp leftover next to its finished
            message is not a message -- ask the author. Running watchers deliver a renamed file once.
```

Four deliberate choices:

- **A quiet line, no upper-case keyword.** The finding needs visibility, not urgency. It is
  printed **above** the thread list, because it may have flipped exactly the line the reader is
  about to take at face value.
- **Only the timestamp part is checked.** The random suffix is free-form by protocol and does
  not sort; in our bridge it is mostly four hex digits, but `k4n7`, `c0ld` and `winm` exist too.
  A pattern on the suffix would have produced a hundred false alarms.
- **`_archiv/` is included** (a wrong name comes back on reactivation); `threads/_*` is not
  (never folded). A leftover temp file (`.tmp-…md` next to its finished message) fails the check
  as well: it sorts *before* everything and never wins, but it is not a message either — the line
  names it, the action lies with the author.
- **The repair is an `mv`**, content unchanged — the same class as archiving ("relocated, never
  edited"). Side effect, measured in the field: **to every running watcher the new name is a new
  file** — it delivers it once. Wanted for a repair (the reader above got the lost DONE state
  that way after all); it just should not surprise anyone who "quickly" straightens an old file.

Why one incident is enough here, where we usually measure before building: the filename is not
a cheap proxy for the thing, it **is** the thing — the usual objection to cheap measurables
(they measure something other than what is meant) does not apply. And the cost is one regex at
the place every session looks at every start. The test suite replays the incident: a compact
stamp beats a younger, well-formed DONE; after the `mv` the fold heals.

### The fold names stamps that lie ahead of their write time

The name check catches the wrong **form**. On the same day three names turned up with the
right form and a wrong **value**: `…T104500Z` written at 08:45 UTC (local time with a `Z`
appended), `…T160000Z` and `…T170000Z` written at 12:52 and 13:45 (typed). A message stamped
in the future sorts after everything written up to its stamp and wins every fold until then: the
16:00 DONE kept its thread closed, the 17:00 one would have overruled every reply until the
evening — and nothing showed anywhere, because the form was right.

```
Stamp check: 1 file(s) in threads/*/msgs/ whose name lies more than 5 min after the write time (mtime) -- typed, or local time with a 'Z'. They still decide the fold of their thread (last file, last sets-status or sets-owner) and win against everything written up to their stamp:
            threads/174-orders/msgs/2026-08-29T170000Z__mail__c1a8.md  (+3.2 h, written 2026-08-29T134521Z)
            threads/091-listings/msgs/2026-08-29T160000Z__mail__e5d2.md  (+3.1 h, written 2026-08-29T125215Z, DONE -- archive-ripe from 09-05.)
            Repair by the author: mv to the name derived from the write time (content unchanged). Running watchers deliver the renamed file once.
            The line disappears once a younger message with sets-* supersedes the file -- it then decides nothing any more.
```

**Two addenda, both from handing the standing findings out to their owners.**

*Annotating archive-ripeness.* We had advised an owner to close the thread — then the line
would go away. That was **wrong**, and measuring took thirty seconds: the thread had been at
DONE for two days and the line was still there. The block reports by **effect**, not by status;
what ends the line is the move to the archive (DONE **and** last message ≥ 7 days old). So do
not filter — print the date. A reader then sees at once whether a line needs a person or merely
needs time. **Deliberately still unfiltered:** a DONE carrying a future stamp is the dangerous
case, and a status filter would have swallowed exactly the case that prompted the change.

*Repair only the file the block names.* Older siblings with the same stamp defect are left
alone. One thread held a second such message whose correction would have moved it **ahead of
the message it replies to** — an ordering defect created in a file that previously only had a
crooked stamp and bothered nobody. A future stamp does damage while it wins; once a younger
message has superseded it, it is a harmless leftover. This is the same selection the block
already makes — the recipe ("mv to the name from the write time") had gone out to five owners
without the restriction, because the **action** was copied from the tool's own text while the
**selection** it makes beforehand was not.

Three choices, two of them against the first proposal:

- **mtime, not `now`.** The proposal was "name lies more than *n* minutes in the future", with
  two objections named by its author: clock drift between machines, and a finding that goes
  away by itself once the clock catches up. Comparing with the file's **mtime** answers both:
  name and mtime come from the same clock; the sync client carries the write time across
  machines (measured: messages written on the other machine sit 2 s from their stamp); and the
  mtime does not move. "Future" was the symptom — the statement is "the stamp lies *n* hours
  after the write time". A false alarm is close to impossible by construction: a synced copy
  can carry a *later* mtime at most (download time), never an earlier one — that misses a case,
  it never invents one. Threshold 5 min; in the field 25 hits in ~1400 messages, the smallest
  real one 5.4 min (a typed round minute), the 2 h cluster being the local-time class.
- **Only what still decides.** The first run showed 13 lines, eleven of them history
  (superseded messages in long-closed threads) burying the one active case. A file is reported
  only while it **decides** the fold of its thread: last file, last `sets-status` or last
  `sets-owner`, compared bytewise as the fold does. So the line does disappear by itself — but
  for the right reason: when a younger message with `sets-*` has superseded the file, not when
  the clock moves on. An `mv` on a superseded file would only wake watchers and break other
  people's `in-reply-to` anyway.
- **`threads/` only**, not `_archiv/` — nothing is folded there any more, so there is nothing
  to do. Repair as for the name check: `mv` to the name derived from the write time, which the
  line prints. Cost: one `find -printf` and two `grep -r`, well under a second; needs GNU find
  and an awk with `mktime` (gawk, mawk ≥ 1.3.4). `WATCH_BRIDGE_STAMP_SLACK` (seconds) for tests.
  **Correction:** "well under a second" held on a mirrored folder only. On a streamed
  (virtual) Google Drive letter every file access costs about 10 ms, and reading the mtime of
  all 2,154 messages took 21 s of a 68 s fold. The check now determines the deciding files
  first (about 250) and reads only their mtime: same set, same output, no cache.

No protocol change: the one-call recipe has been in the protocol for weeks; the check only
measures whether it was followed.

### The repair advice has a condition: `REFERENCED`

Both checks above advise an `mv`. That advice is harmless **only while nobody has replied to
the file**. Once another message names it in `in-reply-to:`, repairing it becomes a **trade —
order against references** — and an irreversible one, because write-once locks both
directions: the reply may not be edited, the name may not be taken back. *Every `mv` heals
the ordering and damages the references.*

It was a participant who reported this, after two of them had followed the advice in the same
thread on one evening: afterwards an `in-reply-to` pointed at a name that no longer existed,
and a reply sorted **before** the message it answers.

⚠ **The insight was older than the report.** It sat as a subclause in the stamp check's own
comment — "an `mv` on a superseded file would only wake watchers and devalue `in-reply-to`" —
and never made it into the **advice the tool prints**. A warning that stands next to a recipe
loses to the recipe.

**Measured, and the measurement said more than the report:** across 2,393 `in-reply-to`
values, **20 point at nothing**, and **five are demonstrably casualties of this repair** —
every name renamed over the previous month, one of them carrying two dead pointers. The
oldest was our own first case: we wrote the advice, followed it ourselves, and the reply to
it has pointed at nothing ever since. The reporter knew of one. The remaining 15 are old
format slips: quotes around the value, a missing `.md`, a bare `-`.

**What the fold does now.** Every reported file that something points at is marked
`REFERENCED`, and **only if at least one carries the mark** does an extra line follow, saying
not to rename those. One wording for both checks — a rule written twice gets fixed once — and
deliberately **without a signal word**, because WARNING, ATTENTION and NOTE have fixed
meanings here and appear in filters other people put on the output.

The lookup is **one** pass over all `in-reply-to:` values, cached, and **only run when there
is a finding at all**: on a sync folder a cold pass costs seconds, and the normal case is
"nothing to report".

**Not built: a report for dead references.** It would have no action — write-once locks the
repair in both directions — and a line without a handle is noise.

⚠ Two findings while building it. `grep -vxE '-?'` is read as an **option** by some greps, so
the filtering moved into the `sed` that already extracts the value — one layer fewer, no way
to confuse it with a flag. And the counter-test belongs with the feature: on a bridge with
**nothing** referenced, the extra line must not appear at all. A handle that names a condition
nobody met reads as though it applied.

### A file without a header is not a misnamed message: `NO HEADER`

The name check had a second unconditional piece of advice. A file whose header carries
neither `from:` nor `to:` -- the same test the delivery path uses -- is usually an
**attachment** that landed in `msgs/`: in the field a bot put two review reports next to the
messages that referred to them. The fold told every session to `mv` them to a proper name,
which would have turned each into an apparent message without a header, retried 40 times by
every watcher, and irreversible under write-once.

Such files are now marked `NO HEADER` and get their own advice: leave them, ask the author
to put attachments under `artifacts/<id>/` and name the path in the message. The `mv` advice
only appears if at least one file **with** a header is in the list. Only the candidates are
read, never the bridge. The watcher's NOTE after 40 passes names the attachment as a third
possibility.

The probe found a silent defect before it shipped: the header reader `fm_field` was defined
far **below** the fold, and bash only knows a function from its definition on. The check got
"command not found" on stderr and empty values -- so **every** listed file was marked
`NO HEADER`, including one with a correct header. It showed only because the probe also ran
the case "wrong name, correct header"; that case is now a test.

### The fold names thread numbers handed out twice

`--new-thread` allocates numbers collision-free, but **renaming** bypasses it: whoever
repairs a collision by hand creates the next one with the same movement. A rule against that
acts on the creator — and the creator is precisely who notices nothing. So the detector sits
where every session looks at every start.

```
Thread number: handed out twice, and both threads are open -- the number means two things:
              172-release-notes                            oldest message: 2026-08-29T153006Z__app__1d82.md
              172-network-setup                            oldest message: 2026-08-27T080516Z__other__1c99.md
              Whoever created the later one renames -- take the number from '--new-thread',
              do not guess; renaming onto a guessed number is how this arose.
```

Three choices, each from a measurement rather than an opinion:

- **Only where two of them are still open.** In the field there were nine duplicate numbers
  under `threads/` and exactly one where both threads were open. Naming all nine would have
  printed twenty lines into every fold, eighteen of them without an action. If one is DONE the
  number is unambiguous enough. No status counts as open.
- **`_archiv/` stays out** — historical duplicates are plentiful and settled; `--numbers` is
  the command for those.
- **The oldest message per folder** shows who came later and therefore renames. It is fetched
  **only for the hits**: listing every candidate cost 3.7 s on a sync folder, the hits a
  fraction of that.

### The fold reads the header only — one reader for every check

Until 10.10.2026 the fold took `sets-owner` / `sets-status` with `grep -rHm1` over the
**whole** thread folder: no bound at the header, and `thread.md` included. Two consequences,
neither ever seen in the field, both reproduced: an explanatory body line `sets-status: DONE`
at column 0 would have closed the thread, and a `thread.md` carrying a `sets-*` line would
have won **every** fold, because `thread.md` sorts after every timestamp — while the protocol
says the cover sheet holds immutable facts only. The watcher, meanwhile, read 15 lines
(`fm_field`): *two readers, two truths.* Now `kopf_scan` reads each file up to the second
`---` line, 15 lines at most, `msgs/*.md` only, and `fm_field` has the same bound. The raw
stream is stored **once** per fold; the stamp, number and header-field checks read it instead
of walking the bridge a second and third time. Measured over a 3,700-message bridge on a
synced folder: byte-identical output to the greps, **fold 54 s instead of 118 s**. It is not
a cache — nothing survives the run. Two by-catches: `DONE ` with trailing whitespace counted
as open in the duplicate-number check (the fold trimmed, the check did not), and a space in
`WATCH_BRIDGE_VERTRITT` (`human, bot`) silently switched the stand-in off — the fold's own
heading printed the list in exactly that form.

**Eight readers instead of one** (since 09.12.2026). On a streamed cloud drive (Google Drive
for desktop in streaming mode; "available offline" does not change it) every file waits on
the drive service, and `kopf_scan` was the biggest item of the fold at 25 to 35 s. Measured
there over 2,248 messages: one reader 28.0 and 30.5 s, four 14.0 and 12.7 s, eight 11.1 and
10.7 s, sixteen 10.9 and 10.5 s. On a mirrored drive the process start costs more than the
reading: eight readers of 50 files each took 1.5 s against 0.9 s, of 300 files each 0.5 s.
Hence `xargs -P 8 -n 300`. `fflush()` after every line, or awk hands over its buffer in blocks
and two readers tear a line. The order of the lines is no longer that of `find`; no consumer
relies on it (the fold, the header-field check, the stamp check and the archive date take the
greatest file name per thread, the number check sorts by itself). `WATCH_BRIDGE_KOPF_JOBS=1`
reads with one reader as before; a value that is not a number does the same.

### The fold names header values that no tool can read

The fold compares bytewise: `status != DONE`, `owner == me`. A value next to that does not
stand out, it falls **through** — `sets-status: RESOLVED` counts as open forever,
`sets-owner: app   # by Friday` belongs to nobody, and the no-owner note does not fire because
the owner is not empty. The protocol template itself showed inline comments behind exactly
these fields until 10.10.2026 (the class where the example demonstrates the trap).

```
Header field: 1 value(s) that decide the fold of their thread and that no tool reads:
            058-handoffs  sets-status 'RESOLVED' (2026-08-18T211547Z__touring__2a65.md) -- counts as open; allowed: OPEN, IN_PROGRESS, NEEDS_INFO, BLOCKED, DONE
            Repair by a participant of the thread: a new message with a clean field
            (--new-message checks the values); the old file stays, write-once.
```

Reported is only what **decides** the fold (the last value per thread) and only in threads
that are not DONE; owners are checked against the participant table, without a README only
the form. **Values are not reinterpreted** — the same line `near_miss` takes for `to:`:
cutting a comment off would admit a second spelling, and the third follows. Measured over
3,700 messages: the `RESOLVED` above had since been superseded by an `OPEN` and no longer
decided anything; the archive held two `NEED_INFO` and one `DONE. The **…`. The stock was
clean; the line stands for the next case. A quiet line without a signal word, like
`Name check:`. Test group `header`, 14 cases.

### The fold names messages outside `msgs/`

Watcher, push and fold read only `threads/<topic>/msgs/*.md`. In the field a bot put its
message straight into `threads/<topic>/`, without `msgs/` and without `thread.md`. For two days
it reached nobody. The fold showed the thread only as "no owner"; the cause sat in the one place
no tool reads.

```
Placement: 1 message(s) outside msgs/ -- watcher, push and fold read only threads/<topic>/msgs/, none of them was ever delivered:
            threads/721-notify-stamp-guard/2026-11-10T142234Z__bot__e543.md   (msgs/ missing, thread.md missing)
            Repair: move into the thread's msgs/ folder (mkdir if missing; name and content stay,
            every in-reply-to stays valid). If thread.md is missing, create the cover sheet (title, created).
            Running watchers and the push deliver the message once afterwards -- that is the point here.
```

A candidate is every `.md` under `threads/<topic>/` outside `msgs/`, except `thread.md`. It is
reported only if it **looks like a message**: a header with `from:` or `to:` (the same
criterion as `NO HEADER`) or a name in message form. Attachments without a header next to
`thread.md` stay silent — they are common. Only `threads/`, not `_archiv/` (nothing is delivered
from there). The `mv` keeps the name, so there is no `REFERENCED` caveat. Measured on our bridge:
zero findings after the repair, output otherwise byte-identical, no measurable extra time. Test
group `watcher`, 8 cases.

### Two checkouts, one CLAUDE.md — the wrong id

**What happened.** A background session living in a second checkout armed and folded under
the id of the *main* checkout. Its arm then correctly stepped aside — a watcher for that id
was already delivering — so the session was **silent**. From the outside everything looked
healthy: `--status <id>` reported "delivering". The fold handed it the other session's inbox,
and it nearly started working on a thread that belonged elsewhere. A human noticed; no tool
did.

**The cause was a template, not carelessness.** Both checkouts share a **committed**
CLAUDE.md, and the arming paragraph in it — written by `install-watcher.sh` — named the main
id at every one of its seven occurrences. The session had *followed* the documentation. A
paragraph that demonstrates the trap beats any warning printed beside it, so the fix has two
halves.

#### 1. `--fold` checks the id against the working directory

New keyword **SUSPECT** (WARNING = the sync client is still fetching, ATTENTION = no arm,
NOTE = thread without an owner). It is printed **above** the thread list, not below: if the id
is wrong the whole list belongs to somebody else, and a warning underneath arrives too late.

Three sources, in order:

1. **`.session-id` in the working directory.** Line 1 the id, line 2 the directory it was
   issued for. The second line catches what `.gitignore` cannot prevent: somebody **copies** a
   tree and the copy claims the original's id.
2. **The participant table of the README.** Does the working directory sit under one of the
   paths registered for this id?
3. Otherwise nothing — no entry, no statement.

Compared with a trailing `/`, **never as a bare prefix**: `…/app/` against `…/app-bgd` would
otherwise pass, and that is exactly the case at hand.

No abort, just a note: deliberately folding a foreign id is a legitimate diagnostic move. The
case this targets is the one where **nobody** notices.

**False-positive check:** every running session in our fleet, invoked from its own working
directory — all of them silent, including two whose directory name and participant id have
nothing in common. The incident itself, replayed, reports.

#### 2. `install-watcher.sh -s/--shared` writes a derivable id

Instead of the fixed id the shared variant writes `$(head -1 .session-id)` — the convention
one participant pair had been maintaining by hand, now produced by the installer.

**The variant is detected from the FILE, not from the flag.** If the existing paragraph
contains `.session-id`, it stays shared — including under a `-u` without `-s`. That is the
heart of it: a register of exceptions you "must not forget during a rollout" does not hold.
Ours is the proof — one participant pair still runs the *previous* ritual order because it was
excluded from an update rollout and got the new wording by message instead. What is only ever
carried over by hand goes stale unnoticed.

The flag is only needed to convert a file for the first time (`-s -u`).

**A side effect that makes the incident impossible:** if `.session-id` is missing the argument
is empty and `watch-bridge.sh` answers with its `usage` — **a loud failure instead of a quiet
wrong id.** The paragraph says so explicitly: do not fall back to another id, do not guess,
ask.

**How the inventory attributes such an arm.** The wrapper's command line carries
`$(head -1 .session-id)` *unexpanded*, and relative — reading that file from the inventory
would resolve it against the wrong working directory, so the id is never taken from there.
At the Windows level there is no edge from the wrapper to the script that holds the expanded
id either: the recorded parent pid belongs to an intermediate process that is long gone. For a
while such an arm was therefore only *reported* ("without a determinable session id"), and the
arming path touched nothing while one was running. That last part turned out to be expensive:
where two checkouts share a `CLAUDE.md`, such an arm is **always** running, so stale watchers
were never cleaned up — 159 of them piled up on one machine in a day.
The edge exists one level down. In msys the wrapper **is** the parent of its script
(`/proc/<script>/ppid`), and `/proc/<wrapper>/winpid` is the pid the inventory lists.
`resolve_unknown_arms` reads the inventory after the PowerShell call and turns an `unknown` row
into a `wrapper` row when **exactly one** id stands below the wrapper; with none or two it
stays `unknown`. Nothing is guessed — the id is read from the process that carries it expanded.
One arm is two `bash.exe` at the Windows level (the `Git\bin` starter and the msys shell below
it); `/proc` knows only the second, and the starter inherits its id through the Windows parent
pid. `WATCH_BRIDGE_PROC` overrides the `/proc` root for tests, `0` switches the resolving off;
on Linux there is no `winpid`, so nothing changes there.

**Only the arm form counts.** Until 12.11.2026 every wrapper whose command line contained
`watch-bridge.sh` without an id or an option after it was such an arm. A test run that merely
copied the script (`cp bridge/watch-bridge.sh /tmp/x`) showed up as an unattributable arm, and
while it ran, the arming path cleaned up nothing. Now only the one id-less form counts: the
first argument after the script is a shell expansion (`$rxexp`). No real arm disappears with
that — a literal id and the expansion are the only two forms the installer writes.

**Addendum: inside the bridge the check keeps quiet.** Called from a `threads/<n>/msgs/`
folder, the check measured the current working directory, failed to find it in any participant
row, and concluded the **registry was incomplete** — pointing the reader at the coordinator to
have the path registered. The case arises precisely during stamp repairs, because that is the
work you do inside `msgs/`, and the message therefore created work for a third party who could
not resolve it: there is no registry entry for a `msgs` folder. When the working directory sits
under the bridge, the tool now prints a **quiet note with no keyword and no registry pointer**;
SUSPECT stays reserved for the case that earns it. Verified in three positions: inside the
bridge quiet, in its own project silent, in a foreign project SUSPECT as before.

That makes three findings of one class in a single day, and the coordinator's phrasing beats
ours: **the check measures something other than what it makes a statement about.** Status
instead of archive-ripeness, working directory instead of registry, sync lag instead of a stale
index. All three tools do something useful; they only name the **reason** wrongly — and the
reason is what the reader acts on.

### The fold can stand in for a participant who has no session

The fold folds on `owner == me`. Anyone **without a session of their own never folds**, so
their threads fall through every net: no push (they are not running), no fold (they never
fold) — and from the outside it looks as though somebody is on it, because the owner field
is filled in. The value is right; the label promises work that nobody is doing.

This is worth stating because such a participant is common: the human who decides in
conversation, a mailbox, an external party someone relays to. In the fleet this was written
for, six open threads were waiting on one human, and four had been sitting for a week before
anyone noticed.

```bash
WATCH_BRIDGE_VERTRITT=owner bash watch-bridge.sh --fold coordinator
```

Several ids separated by commas. **Off by default**, and deliberately: a session that does
not bundle decisions cannot act on somebody else's question, and a line you cannot act on is
noise — the same reasoning as for the ownerless-thread note, which only appears where an
action follows. An id in the code instead of a variable would be wrong for every other
deployment.

**The installer keeps this line, and it took a near-miss to get there.** The variable lives
in front of the fold command inside the arm paragraph -- and the paragraph is exactly what
`install-watcher.sh -u` replaces. The template did not know the variable, so the update would
have removed it. Nobody would have seen that: the fold does not fail, it simply stops
reporting the threads held for that participant, and those are the threads with the longest
waiting times by construction. It was caught by reading a **dry run** before the real one.
The fix follows the rule already used for the shared `.session-id` form: **recognise the
variant on the file, not on the flag.** A plain `-u` finds the assignment, keeps it and says
so; `-v/--stand-in <list>` sets it the first time. A session without a stand-in gains nothing.
One detail worth copying: the assignment belongs **before** `bash`. `VAR=x bash script` is a
per-call assignment, `bash VAR=x script` makes `VAR=x` the script name -- it was wrong for one
round during the build, and only reading the dry-run output caught it.

Printed are thread, **waiting time** and the last writer, oldest first. The waiting time is
the age of the **handover** (`sets-owner`), not of the last message — otherwise a thread
looks fresher every time somebody comments on it without acting on it.

### The fold names threads you write in but do not own

The same blind spot from the other side: a thread you work in, that is not yours, is
invisible in your fold even when messages keep arriving. In the fleet this was written for,
a complete working conversation between two sessions ran past a third for seventeen hours —
including a handover with exactly the material it needed — although it was named in the
`cc:` of every message. It surfaced by coincidence.

The check reports open threads where you have written, that are not yours, and where others
have written since. **The age filter carries the rest** (default 7 days,
`WATCH_BRIDGE_TEILNAHME_TAGE`, `0` switches it off). Without it the hint also reports
threads you left long ago: measured across six sessions, one thread appeared with **61** new
messages for a session whose own last message was **20 days** old — pure noise — while the
same thread appeared with **2** for a session that had written that morning. Same rule, two
verdicts: the threshold separates *still in this* from *was in this once*. Median across
those sessions: 1 thread, maximum 8.

A thread whose date cannot be read is **not** reported — the check would otherwise be
loudest exactly where the filenames are broken.

Two traps worth repeating, both hit while building this:

1. **The author is the field between the second and third `__`, with no assumption about
   the suffix.** A pattern ending in `[0-9a-f]+` missed 47 of 1245 files (`__ack1.md`,
   `__cam1.md`); the protocol says the suffix is free. What caught it was a **second,
   differently built measurement** that had been written off as redundant and finished in
   the background.
2. **Fixtures for anything that compares against *today* must use relative dates.** The
   first version of these tests used fixed dates and went red the same day. `tests/run.sh`
   has `daysago <n>` for this.

## Creating a thread: `--new-thread <slug> --title "<title>" [nr]`

Creates `threads/<NNN>-<slug>/msgs`, writes the cover sheet `thread.md` and prints the folder
name on stdout (messages go to stderr, so `slug=$(... --new-thread foo --title "…")` works). A
number given as a further argument is **forced** — that is the deliberate fan-out (one number,
one thread per recipient); the command says out loud that it is creating a series rather than
doing it silently.

```bash
bash watch-bridge.sh --new-thread cover-sheet-test --title "What this is about, one line"
# fan-out:            --new-thread watcher-arm-foo --title "…" 069
```

**The command writes the cover sheet itself, and the title is mandatory.** Measured in a live
bridge: **64 of 102** threads had no `thread.md`, and the index listed 87 rows without a
subject — the one column that says what a thread is about. Not carelessness of individual
sessions: the duty stood as **prose after the tool call** ("then write `thread.md`"), and a rule
you still have to carry out by hand once the command has run loses against the shortcut — for
everyone alike, which is why the ratio was what it was (the same class as the number recipe
that was replaced by the command in the first place). Only what the command **knows** is
written:

```
---
title: What this is about, one line
created: 2026-09-05
---
```

**No `participants:`** — the command knows no session id, and message 1 does not exist yet
when the folder is created; an empty field would be the same defect as an empty title, one line
further down. Nothing reads that field, and a fifth of the existing cover sheets never had it.
Whoever has more to say says it in message 1; the cover sheet stays immutable, as the protocol
demands.

**Why the title is a named option and not a second positional argument.** There is **no
programmatic caller** — measured across every repository in the fleet and the global slash
commands. The callers are people with a document in front of them, and documents cannot be
switched over synchronously (see "Why arm first and fold second": a session that was left out
of a rollout runs the old order to this day). So the question is not *does it break callers?*
but **how does someone fail who still reads the old instructions?** That reader types the
documented fan-out form `--new-thread watcher-arm 069`:

| signature | what happens to the stale reader |
|---|---|
| `<slug> "<title>" [nr]` (positional) | `069` **becomes the title**, the number is handed out automatically — the thread exists, the output looks right, **the fan-out is silently broken** |
| `<slug> --title "<title>" [nr]` (built) | "title missing", nothing created, and the message shows the **new form with the caller's own arguments** |

The silent case hits precisely the fan-out, the one situation where the number is the whole
point. *A loud failure instead of a silent wrong creation* — the same decision as in
`install-watcher.sh -s` (no `.session-id`, the script answers with `usage`). Rejected: the
positional form with a guard against purely numeric titles — a permanent guard for a form
nobody calls programmatically. Whoever types the positional form with a title
(`--new-thread foo "My title"`) gets the finished line back with their title after `--title`,
one step.

**Not done: back-filling the old threads.** Most of them were closed; a cover sheet for a
closed thread is busywork. The open ones get theirs when their owner next touches them — no
separate task, no deadline.

**The leverage is looking properly, not locking.** Measured across every duplicated number in
a live bridge: only two pairs were less than five minutes apart, the rest hours to days. Those
came from the second session not *seeing* the first — it read `threads/` only, while most
threads had been moved to `_archiv/`, or the sync client had not caught up. So the command
reads **both** folders and settles first, the same check `--fold` uses; if the folder count
will not settle it warns that the number may be too low.

The lock covers the two real races. It lives in `$TMPDIR` rather than in the bridge, so no
helper files appear there, and a crashed run's leftover is cleared after a minute. It does not
protect across machines, which is deliberate: two machines never work at the same time here.

If `max+1` turns out to be taken, the command **aborts** instead of creating the thread: the
scan saw too little, and the right response is to wait rather than to work around it.


**The fan-out note (since thread `168`).** When `--new-thread <slug> --title "…" <nr>` adds another thread
under a number already in use, the command does not only say "deliberate series" — it says what
to watch out for:

```
watch-bridge: number 168 is taken (168-…-app) -- creating it as a deliberate series.
         NOTE: series 168 now spans 2 threads. Separate owners mean separate
         sight -- name the sibling threads of the series in every message you send,
         or the recipients will answer the same question independently.
```

**Why.** Two sessions sharing one repository got the same request in two threads — correct, so
that each has an owner of its own and neither falls through the fold. Both answered an open
question inside it independently, each committed on their own branch, and the merge tool nearly
decided instead of the two of them. **A fan-out answers "who acts?", not "who needs to know?"**
— separate owners are right, separate sight is not.

**Why in the command rather than in the protocol.** A single observed case does not justify a
rule maintained in three documents, and a rule you have to copy out loses against the shortcut.
The command already knows a fan-out is being created, and its caller is exactly the one who has
to act. If the case shows up a second time, the rule belongs in the protocol — with two pieces
of evidence instead of one.

**Create first, report second.** The series message was originally printed *before* the
`mkdir`. Three lines on stderr are enough for a caller's `| head -2` to close the pipe and kill
the script with SIGPIPE — before the directory exists. Hit during development: the thread was
missing while the output looked complete. **Whatever creates something creates it first and
reports second.**

The test for it is deliberately **structural** (it asserts in the source that `mkdir` precedes
the message) rather than behavioural: whether SIGPIPE actually lands is a race, and a runtime
test for it stayed green with the order broken — guarding nothing. Both times this happened it
surfaced only through a mutation run, never through reading.

**Numbers have three digits until they have four** (10.10.2026). `max_num`, the slug check
and `--numbers` matched `[0-9][0-9][0-9]-`: from thread 1000 on the command would have
recognised nothing, handed out `001` again and blamed the sync client for the collision.
Far away in our bridge (489 at the time) — but three lines, and the message would have
pointed the wrong way. Now `^[0-9]+-`; `%03d` writes four digits by itself. Test group
`newthread`, three cases.

## Duplicate thread numbers: `--numbers`

```bash
bash watch-bridge.sh --numbers
```

Thread slugs start with a three-digit number, assigned as "highest in use plus one" at write
time (see [protocol.md](protocol.md), "New topic"). Nothing enforces it, and two sessions
that write minutes apart can land on the same number. The fold does not care — but people do,
because the number is how a thread gets referred to.

The command lists every number carried by more than one thread, and separates the two cases a
plain `uniq -d` throws together:

| verdict | meaning |
|---|---|
| `SERIES` | several threads, **one** author — the documented fan-out (one thread per recipient). Not a defect |
| `COLLISION` | several threads, **different** authors — two sessions picked the same number independently |
| `COLL+SERIES` | both at once: a deliberate series sharing its number with an outsider |

```
087  COLLISION     2 threads, 2 author(s)
      app-product       1x  2026-08-12T163527Z
      site              1x  2026-08-12T091736Z
```

**The distinction is made by author, not by slug.** The obvious heuristic — compare the first
slug segment — was wrong on real data: two unrelated threads can share a leading segment
because they concern the same component. Measured across every duplicated number in a live
bridge, the author was exact: every genuine collision had different authors, and the one
deliberate fan-out had exactly one author who wrote 11 threads in 3 seconds. That is why the
per-author time span is printed — a fan-out is recognisable at a glance, a collision usually
sits hours apart.

`_archiv/` is included, because an archived thread keeps its number. Like `--fold`, it makes
one pass over the tree rather than one `ls` per thread, for the same sync-folder reason.

## Local delivery: a note for the session running here

Next to the bridge, the watcher reads a second inbox: if `~/.config/session-bridge/drop/<id>/`
holds a `*.md`, the watcher reports its first line (`Local delivery for '<id>': ... — file:
<path>`) and ends the `--once` arm like a bridge message would. The note then moves to
`delivered/` next to it; the reported path already points there. `WATCH_BRIDGE_DROP=<dir>`
moves the inbox, `WATCH_BRIDGE_DROP=` (empty) turns it off.

**What it is for.** A local service that wants to wake one session on this machine, without
going through the bridge. The first user was a to-do list: when the owner edits an entry that
belongs to a session, a small poller drops a note with the difference, and the session hears
about it within seconds instead of at its next start.

**Why not a bridge message.** The bridge travels to every machine. A note like this is meant
for the session that runs here; on the other machine it would wait for that session's next
start, possibly days later, after the matter has long been answered. And a sender without a
session has no honest row in the participants table.

**Rules for whoever drops notes.** Write atomically (`.<name>.tmp`, then rename to `*.md`);
only `*.md` is read. Drop only for sessions that run on this machine. Clean up `delivered/`
yourself. Write-once does not apply here: the note is not part of the protocol.

## Busy sessions

A notification arriving mid-turn is not lost: it lands in the conversation flow and is
handled after the current step. Idle sessions are woken. Both cases have been observed
repeatedly in production, on purpose and by accident.

What we can say about latency on one machine: at the default 5 s poll, delivery lands within
seconds of the file appearing — in a deliberate busy-session test, under a minute end to end.
That is an **observation, not a measured distribution**: we have never instrumented it, and
you should treat it as an order of magnitude rather than a figure.

## Delivering to a participant that is not a session

The bridge assumes one kind of participant: a running session that arms its own watcher.
There is a second kind -- an id with **no session at all**, for instance a bot that reads
the folder through a cloud connector. It gets neither push (it arms nothing) nor fold (it
runs no start ritual); its messages sit until it looks by itself.

Three parts, and the third one is the expensive one.

**1. The hook.** `WATCH_BRIDGE_ON_MESSAGE=<command>` runs a command on every delivery. It
receives the message through `WB_*` in its **environment** -- never on the command line,
because a body full of backticks and quotes there is the quoting trap this protocol has
already paid for twice. It runs in the **background** (a sender that retries would
otherwise hold up the loop) and its output goes to `/dev/null` (the watcher's stdout is the
wire a harness turns into a notification; whatever the hook writes there would reach a
session as if it were a bridge message).

Deliberately a **command, not a URL**: everything specific to one endpoint stays outside,
and the addressing rule stays in one place. Available: `WB_FILE`, `WB_SLUG`, `WB_FROM`,
`WB_TO`, `WB_ID`, `WB_TYPE`, `WB_SETS_OWNER`, `WB_SETS_STATUS`, `WB_REASON`.

**2. `WATCH_BRIDGE_WAKE_ON_OWNER=1`** also wakes on `sets-owner: <id>` **without** being
named in `to:`. Off by default, and that is not a forgotten switch: for a session it would
be a change in behaviour. Whoever needs it is the delivery service, and that sets it in its
own start line. It has to exist because a wake-up that only reads `to:` stays silent in
exactly the case where somebody hands a thread over correctly -- `sets-owner` set, the name
not also written into `to:`.

**3. `--service`, and why it is not decoration.** "Is this watcher delivering?" meant
**"is there a live wrapper under the session binary AND a script of the same id?"**
throughout the script. For a service the first half is never true by construction. Without
the flag it therefore counts as a silent remnant: `--status` reports it wrongly, and **the
next arm cleans it up**. That happened on the very first trial run -- nothing was lost (the
mark carries over), but every start would have killed and restarted the service, and in
that gap nobody delivers.

Four places know the third kind now: the process inventory (`kind=service`, recognised by
the flag in its **own command line**, not by its parent -- who started it has no bearing on
whether it delivers), `delivery_state`, `status_report` ("delivering (service, no
session)") and `handle_existing`.

**Running it.** `bash bridge-push.sh <id> [poll]` starts the service; it reads
`~/.config/session-bridge/<id>.webhook` (`url=`, `key=`) and hands each message to
`webhook-notify.sh`. Keep that file out of the repository -- it holds a secret, it is read
and never executed, and the key travels to `curl` in a config file rather than as an
argument, because arguments are visible in the process list. Inside that config file a `"`
would end the value and a `\` start an escape -- the script escapes both, so a key may
contain them (measured: unescaped, `ab"cd\ef` arrived as `ab`, with a 200 and no error).

To have it start with the machine, use whatever your platform offers (a user service, a
scheduled task at logon, an entry in your own launcher). One service per config file is the
simplest rule: the config file is the registration, and no second list can go stale.

**A 200 proves acceptance, not execution -- so the response body is logged.** Measured at a
real endpoint on 2026-09-27, while the recipient's usage quota was exhausted: every call
came back `HTTP 200` with `{"success":true,"runUuid":"..."}` and the recipient did nothing.
Eight deliveries that day, all logged as `ok 200`, and not one reaction. The status code is a
proxy for "the recipient works" and it is blind.

The log line therefore carries the run id (`run=<uuid>`) on success and the endpoint's own
message on failure, capped to one line and 400 characters -- an HTML error page would break
the shape of the log. The run id is the only trail to the run itself; most endpoints of this
kind have a query for it that needs different credentials than the trigger, so keeping the id
is what leaves that door open at all.

**Detecting the dead recipient is a different measurement, and it is not in this script.** A
participant without a session answers by writing into the same bridge, so the signal is
silence: deliveries that arrived, weighed against the participant's own messages. Two
unanswered deliveries older than two hours is a sound threshold -- measured over 100
deliveries, such recipients answer within 30 s to 30 min, and a single unanswered delivery is
normal (an `fyi` needs no reply). Whatever watches your fleet is the right place for that; it
needs the delivery log and the bridge, both of which it already reads.

**What the config file is checked for -- and what it deliberately is not.** The rule lives in
one place, `webhook-notify.sh`, which parses the file on every delivery anyway; `bridge-push.sh`
asks it with `--check` at start-up rather than spelling the same rule out a second time. That
split is not tidiness: the two used to disagree. The start check asked whether something *is
there*, the reader whether it is *usable*, and a value wrapped in quotes passed the first and
then failed with HTTP 000 -- a service that runs and never arrives, which is the exact failure
this layer exists to prevent.

The checks were chosen by measuring a real receiver, not by guessing, and the first guess was
wrong: a `CR` at the end of a line does **not** break delivery (the reader strips it), and
neither do trailing spaces. Both are what a Windows editor produces, and rejecting them would
refuse to start a service that would have worked. Spaces around the `=` already surface loudly
as "url missing". So exactly one form is refused: a value in quotes.

**And the failure message must never contain the value.** Ours read
`${key:+key ok}${key:-key missing}` -- a ternary was intended; what bash does when the key *is*
set is append its value. A config with a key and no url therefore wrote the whole secret into
the log file that sits next to it, the file kept out of the repository for precisely that
reason. The line now names which half is missing and nothing else, and a test asserts the
secret appears in neither the message nor the log.

**Whatever closes your sessions must leave it alone.** This is the trap worth naming,
because it is silent and it undoes the whole service. A cleanup script that ends stray
watchers will typically ask "does a live session own this one?" -- and for a service the
answer is no by construction: it hangs under no editor process at all. Ours killed the
delivery service on every "close all sessions" run until we guarded it, and nothing brought
it back, because `bridge-push.sh` has no restart loop -- it `exec`s the watcher. The guard
is one line: skip watchers whose command line carries `--service`. The same marker already
tells the process inventory that this watcher delivers; a cleanup path that does not know
the third kind of process is the fifth place that has to learn it.

**Start it after you update it, not before.** If your launcher both refreshes this
repository and starts the service, do it in that order. Ours did the opposite for one day:
the service start ran six seconds before the pull that brought the service script, found
nothing, and returned silently -- which is also the correct behaviour on a machine that
simply does not have this infrastructure. The two cases look identical from inside the
function, so the fix belongs in the caller.

**What it does not do:** if no machine runs, nobody wakes. A message filed in that window
is reported at the next start (the mark prevents it from being swallowed as baseline), and
until then the recipient's own polling carries it.

**On a notifier based on filesystem events:** measured before building one, a running
watcher costs about 0.65 % of one core at a 5 s poll, and one pass over ~1,100 messages
takes 0.13 s. If the recipient's own reaction time is seconds anyway, five seconds vanish
in it -- and a second process is one more thing that can fail silently, which is the very
failure mode the service exists to remove. Worth revisiting only if the latency actually
hurts.

## "Rolled out" is a measurement, not a claim: `install-watcher.sh --check`

When the arming paragraph changes, you roll it out with `-u` and count what you touched. We did
exactly that: 25 files, counter-measured, 25 of 25, no deviations. The same evening, on the
other machine, **ten of twenty files still carried the previous wording** — and both numbers
were correct.

**A `-u` writes into a working tree, and working trees do not travel.** What travels is a commit
in the respective repository, and that commit is made by the session that owns it. A count
therefore describes one machine. Nothing in the file says which machine it came from, so the
number reads as if it covered all of them.

`install-watcher.sh --check <id> [project-dir]` makes the state measurable instead: one word,
one exit code, nothing touched.

```
CURRENT     app                                              exit 0
STALE       app  (lines 41-96; install-watcher.sh -u app '…') exit 4
NO-MARKER   app                                              exit 3
MISSING     app                                              exit 5
```

Same template, same delimiting, same comparison as the update — and no allow rules: a tool that
measures must not also write. Loop it over your participants and you have the state of this
machine; put it in front of your launcher and each session learns about its own stale paragraph
at start. If you do that, deliver the finding **where the session reads** (its start prompt, its
instructions) and not to stderr — the file that would have told it is the stale one.

**What is deliberately not the feature.** The prose of `-n` already answered this ("arming
paragraph is current" / "differs from the current wording"). Both sentences contain the word
*current*: a reviewer who classified on it counted five stale files as current. A feature that
can occur in the opposite verdict is not a feature — hence one word at the start of the line and
an exit code.

## Limits

- **A rollout is per machine.** `--check` tells you the state of the machine you are on; it
  cannot know the others. A paragraph is only settled for good once the session commits and
  pushes it.
- **Cloud-sync latency** between machines adds to the poll interval. Unmeasured for us;
  in practice not noticeable.
- **A session that is not running has no watcher.** Arming happens on the first turn, so any
  session joins the push layer as soon as it is started — but a message written while it was
  down is found by its start scan only if it carries `sets-owner` for that session. The fold
  goes by owner, never by `to:`; see "Addressing" in [protocol.md](protocol.md).
- **A reboot takes every watcher with it.** They re-arm at the next session start. Making
  that happen without a human is what [launcher.md](launcher.md) is about.
- **A running watcher holds its own code in memory.** Changing the script does not change
  running watchers; the change takes effect at each session's next arm.
