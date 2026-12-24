# Changelog

All notable changes to this project.

This repository has **no releases and no version numbers**: you clone it and run the
scripts, so `main` is the supported state and there is nothing to pin. Sections below are
therefore dated by the day the change landed, newest first. The format otherwise follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/): *Added* for new capabilities,
*Changed* for behaviour that already existed, *Fixed* for defects.

Entries describe **what changed for someone using the scripts**. The reasoning behind a
change is in the commit message and in `docs/lessons.md`; if an entry sounds arbitrary, the
commit it names will say why.

## Unreleased

### Changed
- **A watcher names its session.** Claude Code passes `CLAUDE_PID` to every Bash tool call;
  the watcher inherits it. `--status`, the arm and `close-cc-sessions.ps1` take a live
  `CLAUDE_PID` as proof that the session reads its watcher, before the process chain. The
  sign of life gets a fourth line, `claude=<pid>`. A dead `CLAUDE_PID` falls back to the
  old rule, so nothing new is marked orphaned. See `docs/watcher.md`.
- **`--status` and `--sessions` about three times faster on Windows.** The session registry
  is read in one awk instead of about 14 processes per entry (14 sessions: `--status` 13.6 s
  to 3.9 s). Output unchanged.
- **The launcher names the session that blocks a start.** `[running] app: ...` is now
  followed by `Blocked by session "<name>" (desktop app|terminal, pid N, since <time>),
  same folder|same name.` The session manager shows the same in its status bar. A desktop-app
  chat opened on a project folder blocks that project's start, and without the name it
  looked like a false alarm. The rule for what counts as running is unchanged.
- **One pass over the bridge folder per machine instead of one per watcher.** Only one
  watcher globs `threads/*/msgs/*.md` (every 3 s); the others read its list from `$TMPDIR`
  and check a one-line beat file. With 12 watchers on a desktop with a virus scanner this
  cut file system operations from about 9,400/s to about 1,500/s, and the worst-case
  delivery time from 5 s to 3.5 s. The virus scanner itself gained little: a later on/off
  test showed the watchers were only a few percent of one core of its load. An interval on the command line keeps its old meaning;
  `WATCH_BRIDGE_SHARED=0` switches sharing off. See `docs/watcher.md`.
- **`--fold` header names the age of `INDEX.md`**: `(INDEX as of 2026-11-23 08:20 UTC lists
  120)` instead of `(INDEX lists 120)`. A count below the number of thread directories is
  the normal case for an index regenerated earlier; without the date it read like a finding.

### Added
- **Local delivery** (`WATCH_BRIDGE_DROP`). A `*.md` in `~/.config/session-bridge/drop/<id>/`
  wakes that session like a bridge message and moves to `delivered/`. For local services
  that need to reach one session on this machine only. See `docs/watcher.md`.
- **`--fold` names messages outside `msgs/`** (`Placement:`). Watcher, push and fold read
  only `threads/<topic>/msgs/`; a message placed next to that folder reached nobody and no
  check saw it. Attachments without a header stay silent. See `docs/watcher.md`.
- **`close-cc-sessions.ps1` names the sessions that are still running.** It only closes
  mintty windows, so a background session (`kind: bg`, no window), a desktop-app chat on a
  project folder or a session in a hand-opened terminal survived it unnoticed while it said
  "Done". It now reads the session registry at the end, and also when it finds no window,
  and prints one line per live session; for background sessions the line names
  `claude daemon stop --any`. It terminates none of them. `-SessionCheck` shows the list
  without closing anything. See `docs/launcher.md`.

### Fixed
- **The test suite no longer writes into the real temp dir.** A case that did not set
  `TMPDIR` left the watcher's alive, arming and shared-list files of the test ids `app` and
  `shared` in `/tmp`; one of them showed up as a session `app` in a real `--status`. The
  suite now exports `TMPDIR` inside its own throwaway dir and refuses to run a case outside
  it. Measured on the `watcher` part: 21 files left behind before, none after.
- **`close-cc-sessions.ps1` refuses an unknown switch.** Without `[CmdletBinding()]` an
  unknown switch was accepted silently and the script ran as usual, closing every Claude
  window. It now exits 1 before anything happens (PowerShell 5.1 and 7). The test suite
  starts the script only if it carries `[CmdletBinding()]` and declares `-SessionCheck`.
- **The Stop hook is no longer reassured by a dead session's watcher.** A watcher for the
  same id counts only if its `CLAUDE_PID` is this session or is still alive.
- **A delivering watcher is no longer called a remnant when Claude Code hands its command
  over on stdin.** Claude Code (seen with 2.1.351) sometimes starts the shell of a Bash call
  ahead of time; `watch-bridge.sh` is then not in that shell's command line, which is what
  every reader looked for. `--status` said `REMNANT (silent) -- session IS RUNNING, unarmed`
  for sessions that delivered (6 of 15 on one machine), the next arm would have reaped the
  delivering watcher, and `close-cc-sessions.ps1 -WatcherCheck` marked it `kill`. The verdict
  now follows the process chain from the script's shell to `claude.exe`, and the sign of life
  (`watch-bridge-alive-<id>-<key>`) gained two lines, `shell=` and `script=`, for the
  launcher script. Watchers already running keep the old one-line file until they re-arm.
  See `docs/watcher.md`, "A wrapper whose command line does not name its command".
- **Arming again ends an orphaned script of the same id.** `--status` named it `ORPHANED`
  since 2026-11-26, but the next arm left it running: it is seconds old, so the remnant
  filter spared it, and next to an id-less arm nothing was cleared at all. Now every arm
  ends it, also when stepping aside. Next to a live wrapper an orphan no longer makes the
  pair "delivering": the step-aside line names the real arm's pid, and the fold reminds
  again. See `docs/watcher.md`, "An orphaned script".
- **The first arm on an empty bridge no longer dies.** With no message in the bridge yet,
  the watcher ended at once with `seen: unbound variable` (bash 5.3 under `set -u`), so a
  new installation got no push until someone else had written. It now takes a baseline of
  0 files and delivers the first message.
- **`--status` names orphaned scripts instead of counting them.** A watcher started with
  `... > /dev/null &` in a foreground call keeps running after the call returns, and nobody
  reads its output. `--status` called it `delivering` and, next to the real arm, reported a
  `DUPLICATE` ("every message arrives that many times"). It now shows `ORPHANED`, leaves it out
  of `delivering` and `DUPLICATE`, and says why stopping it is safe. Decided over the msys
  parent edge; without `/proc` nothing changes. See `docs/watcher.md`.
- **`link-memory.sh --git --relink` from one memory clone to another now goes through.**
  The old clone's `.git` was swept into the file list: the dry run announced it as a move
  and exited 0, the real run created the remote and the clone, then aborted with `.git` as
  a conflict and advised deleting it, which through the link would have removed the old
  clone's repository. `.git` (and, inside a clone, `.gitignore`) now stay behind; the old
  clone is left untouched. The commit in the new memory repository names where the memory
  came from instead of always saying "moved from the cloud folder".
- **Launcher, `instructions=`: a CLAUDE.md that matches no version of the clone's history
  now reaches the session.** That case wrote to stderr only, so a session could start for
  weeks on stale instructions without seeing a word. It now sets the start-prompt note like
  the other silent cases. The history check also ignores line endings: a file that differs
  from a known version only in CRLF/LF is caught up instead of treated as a local edit.
- **A shell that merely mentions `watch-bridge.sh` is no longer an arm without an id.** A
  test run's `cp bridge/watch-bridge.sh …` was listed by `--status` as unattributable, and
  while it ran no stale watcher was cleaned up. Only the id-less arm form (a shell expansion
  as the first argument) counts now.
- **The signal-word filter in `docs/watcher.md` used the German words** of our own fold, while
  the script prints English ones: the suggested `grep` dropped every finding.
- **`--reap` never touches the console of an open terminal.** Every `mintty` window owns an
  orphaned, idle `conhost` -- hand-opened and fleet windows alike; after 24 h `--reap --all`
  listed it as a leftover, and killing it can end the window. A console created at most 3 s
  after a live `mintty` is now protected, also as a spinner (`WATCH_BRIDGE_TERM_WINDOW=0`
  switches this off). Group `reap`.
- **`close-cc-sessions.ps1` kills the console of a window it had to force.** A force-killed
  `mintty` left its console behind; a gently closed one does not.

### Documentation
- **A participant that is not a session** (`docs/participants-without-shell.md`): the
  instruction a bot behind a cloud-storage connector reads instead of `protocol.md` (no
  shell, no clock, no watcher), what registering one takes (a table row, a config file, no
  code), and what six weeks with eight such bots measured -- the ack storm, the copied
  filename, overload as the place where wake-ups are lost. Pointers from the README,
  `protocol.md` and `lessons.md` (lesson 11); lesson 7 no longer names the Monitor
  primitive the push left in September.

### Documentation
- **`--reap --all` can close a hand-opened terminal older than 24 h** (`docs/watcher.md`).
  Superseded the same day by the fix above; the dry run is no longer needed for that.

### Added
- **`--new-message` warns when a thread's first message sets no owner.** The fold folds on
  `owner == me`, so such a thread belongs to nobody until someone sets one. The message is
  still written (notices need no owner); `--sets-status DONE` stays quiet.
- **`watch-bridge.sh --sessions`: the running sessions, one line each, for scripts.**
  `id|name|pid|status|path` from the session registry (living pids only). Sessions that
  `--status` skips are listed too, as `-` (path in no README row) or `!` (path claimed by
  several ids), so a consumer can name them. `--status` is unchanged. Group `coverage`.
- **`watch-bridge.sh --stop-hook`: a session without a living watcher cannot end its
  answer.** A `--once` arm ends after every delivery, and the re-arm depended on the session
  remembering it. The delivering arm now writes its PID to
  `$TMPDIR/watch-bridge-alive-<id>-<key>` (removed on exit; an arm that steps aside writes it
  for the watcher it found). Registered as a Claude Code `Stop` hook in
  `~/.claude/settings.json`, `--stop-hook` reads the hook JSON from stdin, maps `cwd` to an id
  (`.session-id`, else the README path), and answers `{"decision":"block","reason":...}` with
  the arm command when that PID is not a living watcher of the id. It stays silent on
  `stop_hook_active`, for directories that do not map to exactly one id, and without a bridge.
  About one second per call; no process inventory. Register it once per machine with
  `install-watcher.sh --stop-hook` (`-n`/`-c` as usual; idempotent, keeps other hooks).
  Group `stophook`.

### Changed
- **The start arm no longer ends on a stale mark.** After a night the watcher's mark is
  always older than its limit, so the `--once` arm at session start used to print ATTENTION
  and end after five seconds -- asking for the fold the session runs in the same turn anyway.
  If the session registry (`~/.claude/sessions/*.json`, `cwd` and `startedAt`) shows a
  session of this id that started at most `WATCH_BRIDGE_START_WINDOW` seconds ago (default
  600, `0` turns it off), the arm now says so on stderr and keeps delivering. Without a
  registry, without a README path for the id, or with an older session, nothing changes.
  Group `mark`.

### Fixed
- **The Stop hook names the session's own id after a `cd`.** It took the id from `cwd` in
  the hook JSON, which is the current directory and moves with a `cd` in the Bash tool:
  standing in another project's folder, the hook demanded an arm for that project's id, and
  obeying it would intercept the other session's messages. It now looks up the session's
  registry entry (`session_id` against `sessionId` in `~/.claude/sessions/*.json`) and uses
  its `cwd`, which stays the start directory; without a match, `cwd` decides as before.
  Group `stophook`.
- **The Stop hook no longer blocks right after a re-arm.** An arm needs about ten seconds
  (lock, inventory, handover wait) before it writes its sign of life, and the re-arm is the
  last step of an answer -- so the hook ran in that window and demanded an arm that was
  already starting. The arm now writes its PID to `$TMPDIR/watch-bridge-arming-<id>-<key>`
  before that phase and removes it once the sign of life is written, or on exit; the hook
  accepts either file under the same checks (living PID, command line of this id). Group
  `stophook`.
- **The fold no longer tells you to rename an attachment.** A file in `msgs/` whose header
  has neither `from:` nor `to:` (usually an attachment that belongs under `artifacts/`) is
  now marked `NO HEADER` in the name check, with its own advice to leave it; the `mv` advice
  only appears for files that do have a header. The watcher's NOTE after 40 passes names the
  attachment case too. Group `watcher`.
- **The watcher's mark is pruned to what exists, survives a day's pause, and the baseline
  waits for a loading drive.** The mark used to grow with the bridge's history (1,440 lines,
  613 of them gone, on one machine) -- it now keeps only the files the glob finds. A mark
  older than a day used to be deleted before `state_load` could read it, so the next arm
  took a silent baseline instead of saying ATTENTION; the own mark is now exempt from that
  cleanup, and an unreadable mark is announced like an empty one. And a baseline taken while
  a sync client is still loading folders was short, so a whole thread could be delivered as
  "new" -- the baseline now waits `WATCH_BRIDGE_BASELINE_SETTLE` seconds (default 5, up to
  `WATCH_BRIDGE_BASELINE_ROUNDS` rounds) and takes in what appears. Group `mark`.
- **`install-watcher.sh -u` can no longer delete text below the paragraph.** The end of an
  existing paragraph was "the first line mentioning watcher.md from the marker on"; if the
  paragraph had lost its closing line, that search ran on into the next section and `-u`
  replaced heading and foreign rules with it. The end now stops at the next heading, and
  `-n` (and `-u`) print the lines a guessed end would replace. Test in group `install`.
- **`close-cc-sessions.ps1` no longer kills the watcher of a running session that arms with
  `$(head -1 .session-id)`.** The wrapper's command line carries no id in that form, so the
  session never counted as alive and its watcher was terminated (seen on a live table). The
  script now reads the id from the file, via the session registry (`~/.claude/sessions`,
  claude PID to working directory); if that fails, it holds the kill back instead of
  guessing. A one-off call (`--fold`, `--status`, `--new-message`) is no longer treated as an
  orphaned watcher. New switch `-WatcherCheck` prints every verdict with its reason and
  terminates nothing.
- **`webhook-notify.sh` escapes the key for curl's config file.** Inside the quotes of a
  curl config, `"` ends the value and `\` starts an escape; a key containing either was
  truncated silently (measured with curl 8.21: `ab"cd\ef` arrived as `ab`, HTTP 200 from the
  test receiver, nothing logged). Both characters are escaped now; other keys are unchanged.
  Test in group `hook` with a receiver that records the `Authorization` header.
- **The fold reads `sets-owner` / `sets-status` from the header only** (up to the second
  `---`, 15 lines at most — the same bound the watcher uses for delivery), from `msgs/*.md`
  only, never from `thread.md`. Until now a body line `sets-status: DONE` at column 0 closed
  a thread, and a cover sheet carrying a `sets-*` line would have won every fold because
  `thread.md` sorts after every timestamp. One reader (`kopf_scan`) feeds the fold and its
  stamp, number and header-field checks; on a synced folder the fold took half the time
  (54 s instead of 118 s over 3,700 messages). Test group `header`.
- **`DONE ` with trailing whitespace** counted as open in the duplicate-number check (the
  fold trimmed, the check did not).
- **A space in `WATCH_BRIDGE_VERTRITT`** (`human, bot`) silently switched the stand-in off,
  although the fold's own heading printed the list in that form. Whitespace no longer counts.
- **`--new-message --in-reply-to`** took its value verbatim: a line break in it became a
  second header line (`x.md<LF>sets-status: DONE` closed the thread), and a leading `-` was
  read by `basename` as an option and wrote an empty field. The value must now be a file
  name (`<stamp>__<id>__<suffix>.md`; a path is cut down to it) or `-`; `--cc` gets the same
  form check as `--to`.
- **Thread numbers from 1000 on** were not recognised by `--new-thread` (it would have handed
  out `001` again and blamed the sync client) nor by `--numbers`.

### Changed
- **The fold names header values no tool can read** (`Header field:` line): a `sets-status`
  outside the five protocol values, or a `sets-owner` that is not an id (an inline comment,
  quotes) or not in the participant table — only where the value still decides the fold and
  the thread is not DONE. Such values used to fall through silently: `RESOLVED` counted as
  open forever, a commented owner belonged to nobody. The repair is a new message, write-once.
- **`--new-message` accepts the name part of a thread** (`demo` for `440-demo`) when it
  matches exactly one folder — the same word `--new-thread` calls the slug.
- **`docs/protocol.md`:** the message template no longer shows inline comments behind the
  header fields (a template gets copied, and a comment behind `sets-owner` makes it a value the
  fold cannot compare); the field notes moved below it, and `type:` is described as what it is
  — a word for the reader that no tool decides on.

### Added
- **`webhook-notify.sh` logs the endpoint's response.** On success the run id
  (`run=<uuid>`) if the answer carries one, on failure the endpoint's own message,
  capped to one line and 400 characters. The reason is a measurement: an exhausted
  usage quota at the recipient answers `HTTP 200` with `{"success":true,"runUuid":...}`
  like a healthy run, so the status code alone cannot tell a working recipient from a
  dead one. `docs/watcher.md` says where that detection does belong.
- **`watch-bridge.sh --new-message` writes a message so nobody hand-builds the name.** One
  `date -u` for filename and `date:` field, front matter from the options (`--from`, `--to`,
  `--type`, `--in-reply-to`, `--sets-owner`, `--sets-status`, `--cc`), the text from stdin or
  `--body <file>`, temp file then `mv`, and the filename on stdout -- the `in-reply-to` of the
  next reply. It checks what a command can check, loudly: sender, recipients and owner against
  the participant table in `README.md` (`--force` overrides and says so), a `+` inside a `to:`
  token is refused with the comma form shown, `sets-status` must be one of the five protocol
  values, a body starting with `---` is refused as a second front matter; a missing
  `in-reply-to` file only warns, because it may still be syncing. A thread may be named by its
  number when that matches exactly one folder in `threads/`. Why: four malformed names in one
  month in a live bridge, each from a hand-typed stamp -- and a bot copied the wrong form out
  of an example's `in-reply-to`. Same pattern as thread numbers before `--new-thread`: a rule
  you have to type out loses to the shortcut. `docs/protocol.md` shows the command first, the
  recipe stays as the explanation. (`bridge/watch-bridge.sh`)
- **The watcher reports a near miss instead of swallowing it: `to: a+b`.** Addressing is
  token-exact and splits on commas alone, so a pair joined by `+` is one token that is
  nobody's id. Such a message is neither pushed nor folded -- the fold goes by `owner` --
  so it sits correctly in its thread and reaches no one, with no error anywhere. The
  watcher of the id that was *meant* is the only process that can notice, and it now
  prints a note naming the file and the offending line. It deliberately does **not**
  deliver: the hook stays unrun and the note says "NOT delivered". Making `+` a second
  separator was the obvious fix and was rejected -- the same thing would then have two
  valid spellings, and a second accepted form makes a third one easier. Measured over
  every `to:` line in our own bridge: 2,697 single, 557 comma lists, 8 with a `+`, all
  eight from one sender inside 48 hours and all eight naming two real ids. In `--once`
  mode the note also ends the run, because there stdout reaches the session only when the
  process exits -- a warning without that exit would be exactly as quiet as the failure it
  reports.
- **Deliver to a participant that is not a session: `WATCH_BRIDGE_ON_MESSAGE`,
  `WATCH_BRIDGE_WAKE_ON_OWNER`, `--service`, plus `bridge-push.sh` and
  `webhook-notify.sh`.** The bridge assumed one kind of participant: a running session
  that arms its own watcher. A bot reading the folder through a cloud connector has an id
  and no session -- it gets neither push nor fold. The hook turns the same delivery event
  into an arbitrary command (data through the environment, run in the background, output
  to `/dev/null`, because stdout is the notification wire), the owner switch also wakes on
  a hand-over that does not name the id in `to:`, and `--service` tells the process
  inventory that this watcher belongs to no session. That last one is not decoration:
  "delivering" meant "a wrapper under the session binary is alive AND a script of that id
  exists", which is never true for a service -- on the first trial run the next start
  promptly cleaned up the running one. `bridge-push.sh` wires it together, one per
  `~/.config/session-bridge/<id>.webhook`; the key reaches curl through a config file, not
  as an argument. See `docs/watcher.md`. (`bridge/watch-bridge.sh`,
  `bridge/bridge-push.sh`, `bridge/webhook-notify.sh`)
- **`--once`: arm the watcher as a background command instead of a monitor.** It ends after
  the pass that delivered something, so the end of the process is the signal; the session
  reads the output, handles the message and arms again. The flag stands **behind** the id --
  in front of it the arm would look like a one-shot call to the process inventory, no later
  arm would step aside, and `--status` would call the session unarmed. Note the safety net a
  monitor gets for free does not apply: under a background command stdout may be a file, so
  the `echo` into a dead pipe cannot end the watcher; the orphan check below carries it.
  See `docs/watcher.md`. (`bridge/watch-bridge.sh`)

### Added
- **`install-watcher.sh --check <id> [project-dir]`** answers one question with one word and
  an exit code: `CURRENT` (0), `STALE` (4), `NO-MARKER` (3), `MISSING` (5). It compares
  against the same template, delimits the paragraph the same way and changes nothing -- not
  the CLAUDE.md, not the allow rules. Why it exists: a rollout writes into a *working tree*,
  and working trees do not travel. "All 25 files updated" was true for the machine it ran on;
  on the other machine, ten of twenty files still carried the previous wording, and nothing
  said so. The state has to be measurable per machine, and in a script -- so a loop over your
  participants can ask instead of a register claiming to know. Note what is deliberately NOT
  the feature: the prose of `-n` already said "is current" or "differs from the current
  wording", and *both* sentences contain the word "current"; classifying on it inverted the
  result on five files. (`bridge/install-watcher.sh`)

### Fixed
- **`to:` splits on commas only, and a `*` in it is not a glob.** The unquoted split in
  `addressed` let spaces separate ids as well and expanded a `*` over the watcher's working
  directory -- a file named like the id would have delivered. Wrapped ids (`[a, b]`, `"a"`,
  `a b`) are now reported as near misses like `a+b`, not delivered. Three checks in the
  `watcher` group.
- **Giving up on a file without a readable header is said, not done silently.** After the
  retries (`WATCH_BRIDGE_RETRIES`, default 40) such a file went into `seen` without a word
  -- a message the sync client had not loaded in time, or one with a malformed header, was
  gone for this watcher. It is now a NOTE on stdout naming the file, and in `--once` mode
  the arm ends on it so the session reads it.
- **`--status` no longer counts a shell without its script as coverage.** A wrapper under
  the session binary whose script had died got neither a row nor UNARMED -- the diagnosis
  said "no watcher is running" and nothing else, while the arm and `delivery_state` had
  treated that shell as not delivering since 2026-09-14. It now gets a row of its own
  (`SHELL without its script — delivers nothing; arm now`) and the running session behind
  it is reported as UNARMED. Four checks in the `coverage` group.
- **A mistyped switch no longer turns the watcher into a loop without a pause.** Everything
  after the id that was not `--once` or `--service` was taken as the poll interval, so
  `--onc` became `sleep --onc` (fails at once) and the loop ran over the bridge 25 times a
  second; `0` did the same. An unknown `-...` and a non-positive or non-numeric interval
  are now `usage` (exit 64). Four checks in the `watcher` group.
- **The launcher's memory notices never appeared at a launch.** `cc_launch` split its entry
  with `{ local IFS='|'; read ...; }`; braces are not a scope, so `|` stayed the field
  separator for the rest of `cc_launch` and everything it calls. `cc_memory_state` then read
  the whole stamp into its first field and returned silently -- "state from another
  machine" and "sync still running" were never shown, although calling the function on its
  own worked. The separator now applies to that one `read` only; a new check in the `stamp`
  group goes through `cc_launch` and was red before the fix.
- **An arm took itself for its predecessor.** The inventory lists the arm's own processes
  too, and nothing excluded them. Two effects, both silent: the handover check (look again
  after a wait whether the predecessor still lives) always found "a predecessor" -- the arm
  itself -- so an arm stepped aside for a watcher that had just died and the id was left
  without one; and an arm that had waited longer than 30 s for the arm lock stepped aside in
  favour of itself (started by hand, it even ended its own processes). The own process tree
  is now removed from the inventory (`drop_own_tree`); the 30-second age rule applies only to
  clearing remnants, where it still protects young foreign processes. After a failed
  handover the inventory is read again, and a remnant is only ended if it still carries
  `watch-bridge.sh` on its command line at that moment (pids get reused). New test group
  `selftree`, whose stub reports the arm's own process chain. `docs/watcher.md`, "An arm
  does not see itself".
- **Four printed hints still told you to arm a Monitor.** The arm form changed to a
  background `--once` command, and the template said so -- but `arm_hint`, the coverage
  block of `--status` and the installer's closing advice did not. The installer's was the
  worst of them: it recommended `persistent: true` with a `timeout_ms` fallback, a flag that
  no longer exists in any build. A hint is read by someone who is about to act, so a stale
  one costs more than a stale comment. (`bridge/watch-bridge.sh`,
  `bridge/install-watcher.sh`)
- **The stepping-aside message no longer gives an all-clear.** When an arm finds a watcher of
  its id already delivering, it ends -- and it used to say "delivery continues unchanged". That
  is a promise it cannot keep: it has seen the predecessor alive twice, not into the future.
  Together with a house rule that arms are not narrated in chat, the sentence produced a
  session that believed it was armed and was silent. The line now names the check
  (`watch-bridge.sh --status <id>`) instead. (`bridge/watch-bridge.sh`)
- **The filename rule now says which separator goes and which stays.** `docs/protocol.md`
  called the message name a "UTC basic timestamp" -- and in ISO 8601 the *basic* format is
  exactly the one without dashes, which is the malformed name the paragraph right below it
  warns about. It now says dashes kept, colons dropped, and points at the recipe (`tr -d :`)
  instead of leaving the reader to build a `date -u` format string. The old wording cost two
  malformed names inside one hour in our own bridge on 2026-09-26: one participant
  hand-rolled `+%Y%m%dT%H%M%SZ`, and the next copied the compact form out of the filename of
  the message it was answering -- the fold named both, and the repair was an `mv` each time.
- **A half-filled webhook config no longer writes the key into its own log.** The failure
  line read `${key:+key ok}${key:-key missing}`: a ternary was meant, but what bash does
  when the key *is* set is append its value. A config with a `key=` and no `url=`
  therefore put the whole secret into `<id>.webhook.log`, which sits next to the config
  file -- the file that is kept out of the repository for exactly that reason. The message
  now names which half is missing and nothing else.
- **The config check moved into the file's reader, and it checks the form that actually
  fails.** `bridge-push.sh` used to grep the file itself while `webhook-notify.sh` parsed
  it, so the two could disagree -- and they did: the start check asked whether something is
  there, the reader whether it is usable. A value wrapped in quotes passed the first and
  then failed with HTTP 000, a service that runs and never arrives. `bridge-push.sh` now
  calls `webhook-notify.sh --check` (new) instead. Which forms are refused was measured
  against an echo receiver rather than assumed, and the assumption was wrong: a `CR` at
  the end of a line does not break delivery and neither do trailing spaces -- both are
  what a Windows editor writes, and refusing them would refuse a config that works.
  Spaces around the `=` already surfaced loudly. Quotes are the only silent one, so they
  are the only thing rejected.
- **`close-cc-sessions.ps1` now checks whether a kill actually worked.** Every forcing
  call ended in `taskkill ... | Out-Null`. That swallows stdout *alone*: an error from
  `taskkill` travels on stderr, walks past the script onto the screen, and the exit code
  was never read. So a kill that failed looked exactly like one that worked, and two lines
  under the error the script still printed "Done. You can shut the machine down now." The
  case that surfaced it was harmless -- a stale bridge watcher, more than a day old, that
  `taskkill` refused to terminate ("There is no running instance of the task") and that
  was still in the process table afterwards; a reboot clears those anyway. For a watcher
  that really keeps running it would mean double delivery with nothing said about it.
  The five forcing calls (window remnant, window after the ten-second grace, starter
  window, bridge watcher, orphaned console) now go through `Stop-Target`, which looks
  again for up to three seconds and collects what stays. The ordinary case is silent --
  the line above already names what is being closed -- and the green "Done." is printed
  only when nothing is left over; otherwise the list stands where it used to be. The check
  asks `Win32_Process`, not `Get-Process`: for that very process `Get-Process -Id` found
  nothing while `Win32_Process` and msys `ps` both listed it, and `Win32_Process` is the
  table the script reads its own targets from -- whatever stays in it comes back on the
  next run.
- **`session-manager.cmd` no longer leaves an empty window behind.** `start` opens a
  window with `cmd /K` for a batch file: the command runs, the window **stays**, showing
  a bare prompt. Anything that launches the wrapper through `start` therefore left a
  shell behind -- and on the machine where this was found, two of those leftovers
  carried the *title of a service that was running in a different window*. A husk that
  looks like the service is worse than no window at all: going by the window list
  miscounts in both directions. The wrapper now ends in `exit` rather than `exit /b`;
  `exit /b` only returns from the batch under `/K` and leaves the prompt. Measured with
  two probe wrappers over the same call path: the old form leaves exactly one window,
  the new one none.

### Added
- **`install-watcher.sh` keeps (and can set) a stand-in list in the fold command: `-v/--stand-in`.**
  A session that covers a participant *without* a session puts `WATCH_BRIDGE_VERTRITT=<list>`
  in front of its fold command; that is the only place the variable is read, arming ignores
  it. The template did not know it, so `-u` would have **removed** it -- and losing it is
  invisible: the fold simply stops reporting the threads held for that participant, with no
  error and no empty output. It is now recognised **on the file**, like the shared
  `.session-id` variant, so a plain `-u` keeps it and says so; `-v` sets it for the first
  time. A session without a stand-in gains nothing, so this needs no second roll-out.

### Changed
- **Arm the watcher as a background command with `--once`, not as a Monitor.** A Monitor has
  a deadline; ours was capped at 30 minutes, so an expiry meant *the time was up*, not *something
  arrived*. Each expiry cost the human four lines — monitor event, new monitor, a sentence from
  the session, a recap — which over eight night hours is 16 per session, about **176 blocks a
  night** across eleven sessions. A `--once` arm ends only when something was actually
  delivered: roughly 5 a day instead of 48. The whole `persistent` switch is gone with it:
  nothing waits on a deadline any more. **The silence rule grew too:** it used to forbid
  *narrating* the arm, and sessions complied — then wrote a closing pleasantry, which is
  formally not a report about the arm and is exactly the noise the rule was written against.
  It now covers the whole turn: after a re-arm, no text at all. The price is stated in the
  paragraph: a forgotten re-arm is silent, so re-arm in the same move in which you read the
  output. `--once` belongs **after** the id — in front of it the process inventory reads the
  arm as a one-shot call. Roll out with `install-watcher.sh -u`.
  (`bridge/install-watcher.sh`, `docs/watcher.md`)
- **The fold's repair advice has a condition now: `REFERENCED`.** Both the name check and the
  stamp check advise an `mv`. That is harmless only while nobody has replied to the file —
  once another message names it in `in-reply-to:`, the repair trades order for references, and
  write-once makes the trade irreversible. Reported by a participant after two of them had
  followed the advice in one thread on one evening. The insight was older than the report: it
  sat as a subclause in the stamp check's own comment and never reached the advice the tool
  prints. Measured across 2,393 `in-reply-to` values in a live bridge: 20 point at nothing, and
  five are demonstrably casualties of this repair — the oldest being the very first case the
  check was written for. Marked files now carry `REFERENCED`, and an extra line appears **only**
  when at least one does. Not built: a report for dead references — it has no action, and a
  line without a handle is noise. (`bridge/watch-bridge.sh`)
- **The arm paragraph now names `--new-message`.** Putting the command into the protocol
  recipe was not enough: in our own bridge, measured the same evening, two of the 19 messages
  written *after* the recipe changed still carried a hand-typed stamp (5.1 and 10.5 minutes
  ahead of their own write time). The recipe is read by whoever looks something up; the arm
  paragraph is read by every session at every start. Three lines now sit right behind "react
  according to the bridge protocol" -- that is where the mistake happens, when answering. No
  new allow rule is needed: the existing one ends in `watch-bridge.sh:*` and covers every
  subcommand. Roll it out with `install-watcher.sh -u`, and **diff the existing paragraphs
  against the template first** -- an update replaces everything between the marker and the
  closing line, including additions the template does not know. (`bridge/install-watcher.sh`)
- **The arm paragraph now asks for silence about *every* arm, not just re-arms.** The rule
  used to name the re-arm only. Sessions therefore kept announcing the arm at session start
  -- and, because the paragraph asks them to read the tool's answer and pick a path, they
  announced which path the switch took as well. Same empty line as before, in a place no one
  had ruled out: with one line per session per batch start, the noise the rule was written
  against came back through the other door. The template now covers the first arm, every
  re-arm and the outcome of the switch, and states positively what is worth reporting: a
  delivered message, a mark that was not adopted, an arm that did not happen, a script
  failure. Existing installs need `install-watcher.sh -u` to pick this up.

### Fixed
- **`close-cc-sessions.ps1` no longer ends the delivery service.** It collects every
  `watch-bridge.sh` process whose wrapper does not hang under a live session binary -- and
  for a service that is never true by construction, so every "close all sessions" run killed
  it. Nothing brought it back: `bridge-push.sh` has no restart loop, it `exec`s the watcher.
  A participant that is not a session would simply have stopped receiving wake-ups, with no
  error anywhere. Watchers carrying `--service` are now skipped and reported as staying.
  Measured against the real process table with a copy of the script whose six kill calls were
  replaced by output: the old version lists the service for termination, the new one does not.
- **The test suite no longer depends on the machine's global gitignore.** One clone case
  builds a repository that tracks `memory/` and asserts the launcher links it in repo mode.
  On a machine whose global ignore file excludes `memory/` -- a sensible guard, so that
  session memory never lands in a product repository by accident -- `git add -A` skipped the
  directory, the launcher correctly read "no tracked memory", and the case went red against
  working code: red there, green in CI, which is the worst of both. The fixture now sets an
  empty `core.excludesFile` of its own. Note it has to be an empty **file**: Git for Windows
  rejects `/dev/null` with "cannot use nul as an exclude file". Worth knowing when you chase
  this yourself -- `git config --get core.excludesFile` answers nothing on such a machine and
  proves nothing, because Git reads `~/.config/git/ignore` without any setting pointing at
  it; `git check-ignore -v <path>` is the question that measures it. (`tests/run.sh`)
- **An arm no longer steps aside for a predecessor that is already dying.** When a watcher is
  already delivering for an id, a new arm steps aside -- correct, and the reason there is no
  double delivery. But it is only safe while the predecessor *keeps* living, and at the moment
  of the decision the arm cannot know that. Reported from the field: an arm stepped aside, the
  predecessor was gone seconds later, and the id stood there with **no watcher at all** -- no
  message, no warning. Two messages addressed to that session sat in the gap and were found
  nearly two hours late, by accident. The inventory cache is not the cause (it is keyed per
  process, so a fresh arm always builds a fresh one); this is a genuine race, and its window
  grew when orphaned scripts started ending themselves instead of polling for ever -- before
  that, the remnant you stepped aside for at least kept delivering. The arm now looks a second
  time after a short gap, measured against the cause (an orphan notices its missing shell
  within one poll interval), and takes over if the predecessor is gone.
  `WATCH_BRIDGE_HANDOVER_WAIT` sets the gap, `0` disables the second look. Only the arm that
  was about to exit anyway pays for it. Test group `handover`, five cases, including the
  no-regression guard that a predecessor which stays alive is still honoured.
  (`bridge/watch-bridge.sh`)
- **A failed `--push` now says why.** Git's own message was thrown at `/dev/null`, so two
  failures that call for opposite actions printed one identical line: an unreachable server
  (wait and repeat) and a rejection (fetch first, or you overwrite someone else's work). Both
  reproduced; both looked the same. The line also now says the state is safe, because the
  real cost is not the failed push -- it is somebody taking the failure for a broken clone and
  starting to repair the clone. Occasion: an announced server maintenance window, inside
  which every wrap-up runs into the first case. Six cases in group `gitmemory`, including the
  no-false-alarm guard that a successful push stays quiet; two mutants seen red.
  (`launcher/link-memory.sh`)
- **An orphaned watcher ends by itself instead of polling for ever.** When a watch expires
  the harness ends the shell, not the script below it, and the script kept running idle --
  two remnants per session and hour. Counted on one machine after eight and a half hours:
  159 live scripts across 7 sessions, together one and a half cores, all polling. The script
  now checks at the head of each pass whether its msys parent is still there (`kill -0`, a
  builtin), and ends if it is gone. Checked only where the parent was provably alive at
  startup, so a hand-started watcher is never affected; `WATCH_BRIDGE_ORPHAN_EXIT=0` turns it
  off. Test group `orphan`, including the counter-test that the remnant survives with the
  check disabled -- which is what exposed a wrong green in the test itself.
  (`bridge/watch-bridge.sh`)
- **Terminated processes are no longer counted as watchers.** WMI keeps a process entry alive
  as long as anyone holds a handle on it, and those corpses were counted as delivering:
  11 of them across 7 of 13 ids, while all 13 had exactly one live watcher -- so the
  double-arm warning was wrong everywhere, and it asks the reader to intervene. Worse, the
  arming path reads the same inventory, so an arm could have stepped aside next to a wreck
  and left the session silent. (`bridge/watch-bridge.sh`)
- **The arm paragraph now names both machine paths for `--status`, as it already did for
  arming and folding.** One line out of three named a single machine, so anyone running the
  paragraph on the other one had to fix it up by hand -- and the next `-u` took the fix away
  again. Reported from the field by a session that had done exactly that. (`bridge/install-watcher.sh`)
- **The arm paragraph the installer writes no longer hangs its switch on the expiry wording,
  and it no longer carries a retracted measurement.** Whether a build knows `persistent: true`
  was to be decided by the answer saying "expires in 30m" — but two sessions on the same
  morning were told "expires in 30m" and "timeout 1800000ms" for the same case, so half the
  readers would take the wrong branch, silently, because both branches arm something. The
  condition is now the **word** `persistent` in the answer; any deadline at all means the
  fallback. The paragraph also cited 73 minutes without expiry as evidence that a build knew
  the flag; that rested on three observations at three points in time, which a watch that
  expired and was re-armed reproduces exactly. It is now marked as retracted, next to what was
  measured since: across three sessions on two machines the schema does not know the field.
  Arming with it stays right — it costs nothing and a later build may know it. Three test
  cases in group `install` guard the paragraph as written, each seen red against a reverted
  template. (`bridge/install-watcher.sh`)
- **An arm that passes its id as `$(head -1 .session-id)` is attributed again instead of
  being reported forever.** The wrapper's command line carries that expression unexpanded, and
  at the Windows level there is no edge from the wrapper to the script that holds the expanded
  id. At the msys level there is: the wrapper *is* the script's parent (`/proc/<pid>/ppid`),
  and `/proc/<pid>/winpid` ties it to the inventory. `resolve_unknown_arms` reads the id from
  there -- exactly one id below the wrapper is required, otherwise the row stays `unknown`, so
  nothing is guessed. This matters beyond the table: where such an arm is always running (two
  checkouts sharing one `CLAUDE.md`), the arming path never cleaned anything up. One arm is
  two `bash.exe` at the Windows level (starter and msys shell); the starter inherits the id.
  `WATCH_BRIDGE_PROC` overrides the `/proc` root, `0` switches it off. (`bridge/watch-bridge.sh`)
- **Closing a fleet no longer leaves three stuck `bash.exe` behind for every window.**
  `close-cc-sessions.ps1` went straight to `taskkill /T /F`, which hits mintty alone — msys
  tears the Windows process tree apart — so the shell inside ran on into the launcher's
  `exec bash` on a dead pty and hung in its first prompt, forever. The script now closes
  gently first (`taskkill` without `/F` is the click on the X; measured: nothing left behind),
  forces only what still stands after ten seconds, and removes what a forced close leaves
  (bare command line, dead parent, created since the script started). New switches
  `-Pattern` (test against probe windows only) and `-RemnantsOnly -Since`. See
  `docs/launcher.md`, "Closing a fleet". (`launcher/close-cc-sessions.ps1`)
- **Starting a single session from the session manager no longer leaves a stray `bash.exe`
  window behind.** The button ran `bin\bash.exe` in a conhost console; the session's mintty
  started from there stays attached to that console, and a console only closes with its last
  attached process — so the minimized window lived exactly as long as the session. The
  starter is now a mintty (a pty, not a console), the same route `start-cc.cmd` takes, and it
  closes as soon as `start-one.sh` ends. With `-h error` it stays open only on a real failure
  (exit 1), so the reason can be read; "already running" is exit 0 and closes.
  (`launcher/session-manager.ps1`)
- **A path claimed by two participants no longer produces a silently wrong id.**
  `readme_pathmap` cannot tell a path entry from prose — it takes every backticked expression
  in column 4 that looks like a path — so one row carrying a half-sentence with a backticked
  path was enough to make two ids claim the same directory. The lookup went path → id and took
  the **first hit**, so the session inventory answered with the wrong participant, silently,
  and the coverage report is built on that answer. It now collects all matching ids and, where
  there is more than one, **skips the entry rather than guessing** — and `--status` prints a
  `NOTE` above the table naming the path and every id that claims it, with the likely cause
  (backticks around prose). The same `print $1; exit` sat in the working-directory check, where
  it named one of two ids in a warning and kept quiet about the other; it now says the table is
  ambiguous and names both. Two conditions the reporter keeps: it is **silent in normal
  operation** — the same id naming one path twice is not a conflict, only different ids
  fighting over one path are — and it prints on **stdout**, because a warning on a channel
  nobody reads is a safety line wired to nothing. Test group `coverage` grew five cases,
  including the no-false-alarm guard and the proof that an unambiguous session is still
  reported.
- **`link-memory.sh --stamp` no longer vouches for a profile folder that is not linked.** A
  profile folder is a directory whether or not it is linked, so the `-d` guard said nothing
  about that: stamping an unlinked folder printed a success line, with a file count taken from
  the profile folder rather than from the state on the server. Reported from the field, where a
  session ran its wrap-up against an unlinked folder — the stamp was green, and what warned was
  the *next* call, `--push`. **So what saved that session was the order of its ritual, not its
  attention:** whoever only stamps, or whose runbook leaves the push out, gets a wrap-up that
  looks clean over a memory that never leaves the machine — exactly the state the stamp exists
  to make visible. It now prints an `ATTENTION` block naming the folder, what that means, and
  the command to fix it, and marks the stdout line `UNLINKED, vouches for nothing`. **It still
  exits 0 and still stamps**, deliberately: this branch sits in the saving path, and an abort
  could stop the ritual before it reaches the push that warns — a false alarm here would block
  saving. **The state lives in the message, never in the stamp file** — both obvious extensions
  were built and taken back out: a fourth field lands silently in `count` for anything reading
  with `read -r host ts count`, and a second line, while invisible to `read`, broke two cases
  of this suite within the minute because `cut -d' ' -f3 < file` and `wc -w < file` read the
  whole file. A stamp whose line count varies breaks every reader that does not take it line
  by line, so it stays one line with three fields whether linked or not. What remains open is
  the observation that prompted the report: a stamp read later does not say it was written
  while unlinked. Test group `memory` now asserts both halves, including that the linked case
  raises no false alarm.

### Changed
- **The arming paragraph the installer writes now says: do not narrate the re-arm.** A watch
  that expires every 30 minutes turns a chatty session into two lines per hour, and on one
  morning that came to 54 empty lines from three sessions -- the person reading them lost the
  overview, which is the opposite of what a delivery channel is for. The same paragraph also
  warns against the claim *"nothing arrived"* after an expiry: the harness notice says only
  that **its** monitor saw nothing, and a dead watcher produces it exactly like a live one. If
  you need that statement, take it from `--status` **before** re-arming -- afterwards it
  answers about the successor, which is alive by construction.
  (`bridge/install-watcher.sh`)
- **Corrected `docs/watcher.md` on `persistent: true`: the flag is not in the schema we
  measured, and the earlier evidence for it did not hold.** Yesterday's text said the 30-minute
  cap belonged to `timeout_ms` and that builds knowing the flag run until TaskStop, citing
  three watches that outlived it. Re-measured against the **schema** rather than a run time:
  three sessions on one machine, same binary, each listing only `command`, `description`,
  `timeout_ms` and `ws`, each answering "expires in 30m". The old evidence rested on a status
  command reporting "a watcher is delivering for this id" — a *state*, answering per id, not
  per session — and on three observations at three different times, which a watch that expired
  and was re-armed reproduces exactly. The rule that survives: **read the answer, never the
  field name and never a version number**; arming with the flag still costs nothing.
- **Documented why the delivery order in `watch-bridge.sh` is the safety net.** No behaviour
  change — a warning box at the one place that carries it. A watcher whose monitor was killed
  keeps running while the bridge is quiet (it only touches the mark, which writes nothing to
  stdout), so its mark stays fresh and looks healthy. When a message finally arrives, the
  `echo` hits a pipe with no reader, the watcher dies on SIGPIPE **before** `state_save`, and
  the file stays unmarked — the next arm sees it as new and delivers it. The cost is delay,
  never a lost message. This was measured, not reasoned: a FIFO whose reader was killed, plus
  a control run with a live reader. Two innocent-looking changes would remove the protection
  silently, and both are now named in the code: moving `state_save` before the `echo`, and
  redirecting the watcher's stdout to a file instead of a pipe. Check with
  `ls -l /proc/<pid>/fd` — fd 1 must be a pipe.
- **Arm with `persistent: true`; the 30-minute cap was `timeout_ms`'s, not the harness's.** The
  paragraph the installer writes told sessions to arm with `timeout_ms: 1800000` and re-arm on
  every expiry, because the harness supposedly capped every monitor at 30 minutes and the
  `persistent` flag supposedly no longer existed. The cap is real for `timeout_ms` alone; the
  second claim came from one failed arm, never from the schema, and cost every session about
  eight re-arms a morning. The template now arms with `persistent: true` (plus
  `timeout_ms: 3600000`) and makes the tool's **answer** the switch: "persistent — runs until…"
  means no re-arming; "expires in 30m" means the build dropped the flag silently (despite
  `additionalProperties: false`) and the re-arm rule applies -- both measured on one machine on
  the same day, so an arm that does not fail proves nothing. `docs/watcher.md` follows. Files written by the previous
  template differ from the new wording; `-u` replaces them.
- **The installer no longer doubles a paragraph that has no marker.** A hand-written or
  paraphrased arming paragraph carries no `**Bridge push (watcher):**` marker, so idempotence
  could not see it: the installer inserted, correctly, and the file then held two sets of
  instructions, the stale one on top — found by grep after a rollout across eighteen files,
  not by the tool. The one thing a paraphrase cannot leave out is the script name: if
  `watch-bridge.sh` is in the file but the marker is not, the installer now inserts nothing,
  names the lines and both ways out (placeholder line + `-u`, or delete and re-run), and
  exits with 3. Allow-rules are still checked; `-n` reports the same. `docs/watcher.md` also
  notes that msys `/tmp` is shared across the machine, which is why the mark carries id and
  path key in its name.
- **`link-skills.sh` no longer mistakes the harness's skill cache for your work.** Claude Code
  keeps the skills synced from its web app under `~/.claude/skills/synced/` -- a UUID folder
  with an empty `.bucket-<uuid>` marker next to it, several MB, renewing itself. The first
  real rollout ran into it: the guard that protects unsaved work demanded the cache be
  committed first. It is skipped now and named as skipped; recognised by the marker, not by
  the name, so a plain folder called `synced` still blocks. After linking, the sync writes
  into the repository tree -- add `.claude/skills/synced/` to that repository's `.gitignore`.
  And `--status` on a plain profile folder now says which repository skills are visible anyway
  (per-skill links or copies), with the count, and that a new skill does not arrive that way
  by itself; the exit code still measures the junction. Test group `linkskills` 34 -> 42.

### Fixed
- **The installer wrote the mark condition with a hole in it.** The paragraph template in
  `install-watcher.sh` is a double-quoted shell string, so every backtick in it has to be
  escaped -- and the pair around `ATTENTION -- the mark ... was not adopted` was not. The
  shell ran the words as a command, the result was empty, and what reached `CLAUDE.md` was
  *"Only if it prints  is the gap open"*: grammatical, and useless, because the one condition
  the sentence exists for was gone. Nothing failed; the only trace was `ATTENTION: command not
  found` on stderr, buried in rollout output. Caught during a dry run before the first
  rollout, by a reader who diffed the rendered paragraph against the source. Escaped now, and
  the suite counts the backticks written against the backticks in the template: a swallowed
  pair is two fewer.
- **The one watcher message that asks you to do something now reaches you.** When a re-arm
  finds no usable mark -- it is older than `WATCH_BRIDGE_STATE_MAX_AGE`, or empty -- the
  watcher falls back to baseline, and whatever arrived in the gap is old to it. That is the
  only case left in which a re-arm still swallows a message, so it is the only one that
  requires an action from the session: fold once. The notice existed, but it was printed on
  **stderr**, and the harness this runs under turns only **stdout** lines into a
  notification -- stderr goes to a file no session reads. Measured with a three-hour-old
  mark: stdout empty, the new message swallowed, the advice nowhere anyone would see it. The
  safety net was wired to a dead line. The notice now goes to stdout, reads `ATTENTION -- the
  mark ... was not adopted` and carries the ready `--fold` command; the *adoption* message
  stays on stderr, because it is the normal case and would otherwise fire around a dozen
  times per sitting. A mark that is present but empty now says so as well, instead of falling
  back to baseline in silence.

  Found minutes later, in production: the mark is only written when something changes, so on
  a quiet bridge its mtime stops moving and the age limit starts measuring the wrong thing --
  "when did the last message arrive" instead of "how long was there no watcher". Four of five
  marks on the machine were 3800 s old with their watchers running the whole time; every one
  of those sessions would have been told to run a full scan for nothing. While idle the
  watcher now touches the mark every `WATCH_BRIDGE_STATE_TOUCH` seconds (default 60). A false
  alarm in normal operation costs more than no message at all.

  The suite could not have caught this: its helper merged both channels with `2>&1`, so the
  existing assertion for this message passed while the message sat in the channel nobody
  reads. `mark_run` now keeps stdout and stderr apart and the cases assert the **channel**,
  not just the words (test group `mark`, 20 cases; both the channel and the empty-mark
  fallback seen red by mutation).

### Changed
- **The arming paragraph that `install-watcher.sh` writes into every `CLAUDE.md` no longer
  claims that a re-arm loses nothing.** "Whatever already existed when you armed is baseline
  and arrives through the start scan" is true for the **first** arm of a session, the one the
  fold follows immediately -- and only for that one. With a deadline on the watch there are
  many more arms, and none of them is followed by a start scan. The paragraph now says so,
  names the mark as what covers the gap, and ties the fold to the one condition under which
  it is needed: the `ATTENTION` line above.

### Added
- **`launcher/link-skills.sh` — the profile's skill folder becomes a link to the repository
  copy.** A personal skill is a delivery path for knowledge every session needs without carrying
  it in every context: only its name and description are loaded. That only holds if the skill is
  in `~/.claude/skills` on the machine, and that folder lives in the profile, which does not
  travel. On a freshly set up machine it did not exist at all -- the repository held two skills,
  and only the session started with that repository as an additional directory saw them; for
  every other session they did not exist. Nothing reported it. The tool is `link-commands.sh`
  for skills, with the same guards: a skill only in the profile, a version in no commit, or a
  link pointing elsewhere all refuse and touch nothing; an older committed version is allowed
  through, because its content is in the history. It checks **everything** in the profile, not
  only what counts as a skill: a folder without a `SKILL.md` would be hidden just the same.
  `--status` (0 = linked, 10 = not), `-n`, `--unlink`, `CC_SKILLS_REPO`.
- **The launcher fetches a missing clone instead of skipping the entry
  (`launcher/projects.repos.conf`, see `projects.repos.example.conf`).** Until now a missing
  directory was the only reason to skip a project, and the reason went to stderr where the
  session manager does not show it. On a freshly set up machine that hit 13 of 22 entries:
  the list offered projects that could not be started. Now `cc_launch` looks the project up
  in `projects.repos.conf`, clones it, connects its memory (`link-memory.sh`; repo mode or
  its own repository -- decided by whether the fresh clone tracks a `memory/` directory) and
  starts as usual. The address file is deliberately separate from `projects.<host>.conf`:
  that one is the list and exists per machine, the address is the same everywhere, and two
  copies of one address are two places where it can go stale. **Nothing is guessed** -- with
  no line the entry is skipped as before, but with the reason and the exact fix; an address
  assembled from a project name hits a same-named foreign repository sooner or later, and
  that failure looks like success. `CC_NO_CLONE=1` switches the fetching off. If the clone
  works but the memory cannot be connected, the session is started **and told so** through
  its start prompt -- a launcher note on stderr is read by nobody, and a session writing
  into an unconnected memory directory loses its work silently. Leftovers of aborted attempts
  are cleared on the next launch, identified by the pid in their name: the first real run left
  one behind because the launcher died while the login dialog was open, so the failure branch
  never ran. The sweep happens before the "does the target exist" question -- otherwise a
  leftover beside a clone that later succeeded would sit there forever.
- **`--fold` can stand in for a participant who has no session
  (`WATCH_BRIDGE_VERTRITT=<id>[,<id>]`).** The fold folds on `owner == me`, so anyone without
  a session of their own never folds and their threads fall through every net -- no push,
  no fold -- while the owner field makes it look as though somebody is on it. Common enough
  to matter: the human who decides in conversation, a mailbox, an external party. In the
  fleet this was written for, six threads were waiting on one human and four had been
  sitting for a week. Off by default, because a session that does not bundle decisions
  cannot act on someone else's question. Prints thread, waiting time and last writer, oldest
  first; the waiting time is the age of the handover, not of the last message.
- **`--fold` names threads you write in but do not own
  (`WATCH_BRIDGE_TEILNAHME_TAGE`, default 7, `0` disables).** The same blind spot from the
  other side. A complete working conversation between two sessions once ran past a third for
  seventeen hours -- including a handover it needed -- although it was in the `cc:` of every
  message. The age filter is what makes this usable rather than noisy: without it one thread
  showed up with 61 new messages for a session that had left it 20 days earlier, and with 2
  for a session still in it. Median across six sessions: 1 thread, maximum 8.
- **`docs/overview.md` — what this is, in plain words.** A non-technical entry point for
  readers who have not decided yet whether they want any of this: the four capabilities in
  prose, one worked example of three sessions on two machines carrying a breaking change
  between them without a human relaying anything, and an honest comparison with the agent
  frameworks and protocols the large vendors ship (OpenAI Agents SDK, Microsoft Agent
  Framework, CrewAI, LangGraph, A2A, MCP) — including what those do better and when you
  should use them instead. No behaviour change; documentation only.
- **`launcher/link-commands.sh`: link the profile's slash-command folder to the repository
  copy** instead of reconciling two versions of it. `~/.claude/commands/*.md` are ritual texts
  that every session executes, and they live in the machine profile, which does not travel — a
  change applies only where it was typed, with no diff pointing at it and no push that could
  fail. Once linked there is one file: a `git pull` puts new commands in front of every session
  on the machine, and editing one shows up in `git status` and travels with the next commit.
  `--status` reports the state (0 linked, 10 not linked), `--unlink` undoes it, `-n` shows what
  would happen. The tool refuses while anything is in the way: a file that exists only in the
  profile would become invisible behind the link, and a changed profile version that is in no
  commit carries work saved nowhere — only an *older committed* version may pass, decided by
  blob hash rather than mtime. The old folder is moved aside, not deleted, and a failed
  verification through the link rolls back. `cc_check_commands` now stays silent where the
  profile is linked, and otherwise adds one line naming the tool — even at parity, because
  parity only means the divergence has not happened yet.
- `watch-bridge.sh --reap [--dry-run] [--all]`: kills orphaned `conhost.exe` consoles that
  keep spinning after a session ended. Eleven of them once held 3.7 of 4 cores for fourteen
  hours. `--status` reports them as well, and the arm reaps spinners on the way in. Load is
  measured both as the lifetime average and as a short delta sample, so a console that starts
  spinning right after a fleet close is caught within seconds rather than hours; the fleet-close
  script applies the same delta check after killing the windows.
- The launcher can copy a project's `CLAUDE.md` in from a clone of a separate instructions
  repository before the start (`instructions=<key>` as the 4th config field). "Merely
  outdated" is caught up because the clone's history serves as the baseline; a local change
  the history has never seen is left alone and reported; a merge conflict in the clone does
  not stop the start but hands the session the task of resolving it, through the start
  prompt. `instructions-sync.sh` is the write path from the wrap-up ritual.
- The launcher pulls repositories passed with `--add-dir` before the start, not only the
  project repository.
- The autostart selection lives in `autostart.<host>.local` (ignored by git), written by
  the session manager and seeded once from the config's `#off` lines. Toggling a checkbox
  no longer changes a versioned file.

### Fixed
- **A message that arrives while the watcher is being re-armed is no longer lost.** If whatever
  runs the watcher puts a deadline on it -- the harness this was written for caps every
  background watch at 30 minutes -- the watcher is stopped and started again over and over.
  Everything present at startup is baseline, so a message landing in the gap fell through both
  nets: no push (to the new watcher it is old) and no start scan (that ran hours ago), in
  silence. The watcher now writes the files it has seen to a mark
  (`${TMPDIR:-/tmp}/watch-bridge-seen-<id>-<path-key>`); a fresh mark replaces the baseline, so
  what arrived in the gap is reported. A mark older than `WATCH_BRIDGE_STATE_MAX_AGE`
  (default 3600 s) is not used, and the watcher says so and points at `--fold` -- that pause was
  a session change, not a re-arm. `WATCH_BRIDGE_STATE=0` turns it off. The mark stores names,
  not a timestamp, because a sync client carries the original mtime across a machine boundary
  and a "newer than the last run" comparison would discard exactly the messages that crossed it.
- **A session is now told when it starts without its project instructions.** For a project
  whose `CLAUDE.md` is kept outside its own repository (`instructions=<key>`), four things can
  go wrong: the instructions clone is missing on this machine, the key is not in it, the file
  was never committed, or copying it in fails. Each case was reported loudly -- on stderr,
  into a console that nobody inside the session reads -- and the session then ran a whole day
  without its rules. It happened on a freshly set up machine: the clone was missing and the
  project only noticed because it went looking for the file itself. All four cases now set
  `CC_INSTRUCTIONS_NOTE`, the same path into the start prompt that a merge conflict already
  used. The note states the **state**, not the intent: with a file in the working tree it says
  the file may be outdated, with none that the session is running without instructions -- a
  different job in each case. The fix comes last in the text because it is usually a command,
  and a sentence behind it sticks to the path.
- **A shell without its script no longer counts as delivering.** `watch-bridge.sh <id>`
  treated a live wrapper under `claude.exe` as proof that a watcher was delivering, without
  requiring a script process of that id. A wrapper whose script has died delivers nothing,
  so the new arm stepped aside — printing `already delivering (PID ?)` — and the session
  received no pushes at all until someone armed it a second time by hand. `--status` said
  "no watcher" for the same machine state at the same moment, because it has always required
  a script. Both now ask the same question: wrapper **and** script. This is the mirror image
  of the id-less-arm case fixed earlier (there a live arm was mistaken for a remnant); that
  behaviour is unchanged, since arms without a determinable id never reach this test.

  The same wrong test sat in `delivery_state`, and therefore in the arm reminder printed as
  the **last line of every `--fold`** — the one reminder every session reads at startup. It
  stayed silent for a shell without its script, i.e. in exactly the failure it exists to
  catch. If you change what "delivering" means, change all three readers:
  `handle_existing`, `delivery_state`, `status_report`.
- **`cc_check_commands` compares places, not spellings.** It decided whether the profile is
  linked to the repository copy by comparing two `pwd -P` results as strings. Git Bash mounts
  `C:/Users/<user>/AppData/Local/Temp` as `/tmp` (type `usertemp`), so one place has two
  spellings and `pwd -P` returns a different one depending on the way in — through the junction
  `/tmp/x/target`, directly the long path. The reporter then said "not linked" immediately after
  linking. It now asks `-ef` (same device and inode) first and keeps the string comparison as a
  fallback. Harmless in the field, since neither `~/.claude` nor a repository lives under that
  mount; visible in the suite, where one case went red whenever `TMPDIR` pointed there. The
  function is now listed in the canonicalisation check that already covers every other
  path-comparing function.

### Changed
- **`docs/protocol.md`: the message recipe now puts the timestamp in the body itself.** The
  recipe computed `$ts` for the `date:` field and then wrote the body through a *quoted*
  heredoc, which expands nothing -- so the one value it had just computed could not reach the
  text. Authors were left with two ways out, and both are bad: type the timestamp by hand
  (the section right below forbids exactly that, and 92 of 407 messages had a `date:` that
  disagreed with their own filename), or drop the quotes and let the shell eat the backticked
  paths that bridge messages consist of. The recipe now lets `sed` read the heredoc: the
  delimiter stays quoted, `sed` substitutes a `__TS__` placeholder, and the redirect hangs on
  the `sed` call, so there is no temp file and no second pass through the shell. The rule
  worth taking away is not the recipe: **a rule the neighbouring example cannot follow is not
  a rule, it is a wish.**
- **`docs/protocol.md`: `cc:` is documented as delivering nothing.** A field that is not part
  of the protocol but grows in a deployment anyway: no tool reads it, so a cc'd session is
  neither pushed (the push matches `to:`) nor folded (the fold goes by `owner`). In the bridge
  this was written for, it had reached 356 of 2,646 messages before anyone checked, 57 of them
  carrying a ruling in the title -- corrections and withdrawals whose authors believed they had
  circulated them. Documentation only; no behaviour change. The general rule is stated with it:
  a field no tool reads should either get a reader or be declared inert.
- **`docs/watcher.md`: read the whole fold output — the checks print above the table.** No
  behaviour change; the document now says why the advisory lines sit above the thread list and
  what a `| tail -N` on the fold costs. Both maintainer sessions filtered their own diagnostic
  that way on the same morning, independently: one lost a `Namensform:` warning from line 2 and
  heard about it from the outside eleven minutes later, the other missed a duplicate thread
  number that every fold had printed at the top for two days. Includes the filter form that
  survives — signal words, never a position.
- **The `#off` prefix is gone from the launcher config; the config is only the list.**
  Which projects a fleet start opens is decided solely by `autostart.<host>.local` (written
  by the session manager). If that file is missing on a machine, the fleet start starts
  nothing, says so and opens the session manager (`cc_open_manager`); it is no longer seeded
  from the config. A stale `#off` line in a config is a comment to bash and would hide the
  entry silently — `cc_all_entries`, `start-one.sh` and the session manager now report such
  lines instead of reading them. To migrate an existing config: make sure every machine has
  its `autostart.<host>.local` (the previous version seeded it on the first run), then strip
  the prefix: `sed -i 's/^\(\s*\)#off "/\1"/' projects.<host>.conf`.
- **`--new-thread` now requires `--title "<title>"` and writes the cover sheet `thread.md`
  itself** (`title:` and `created:`). Without a title nothing is created and the command
  prints the form to use, with the caller's own arguments filled in. The forced number for a
  fan-out is still a positional argument (`--new-thread <slug> --title "…" 069`). Reason: in a
  live bridge 64 of 102 threads had no cover sheet, because writing it was a prose step after
  the command. The title is a named option rather than a second positional argument so that
  the old documented fan-out form fails out loud instead of silently turning `069` into a
  title. No `participants:` is written — the command cannot know them, and nothing reads the
  field.
- The process inventory behind `--status` is fetched once per run and cached for a few
  seconds, and it carries the live `claude` pids, so a `--status` opens one PowerShell
  console instead of two. Simultaneous arms are serialised through a local lock.
- The fleet start refuses to run with an empty selection and says so, instead of
  silently starting nothing.

### Fixed
- **`--retire` now refuses when the linked memory does not belong to `--name`.** `--name` says
  which sync folder is retired; the working directory says what it is checked against — and only
  the second has a default (`.`). A call that left out `<repo-dir>` therefore compared one
  project's sync folder against *another* project's memory, and retired it whenever the contents
  happened to be a subset. It now aborts and prints the call with the project directory filled
  in. Names are compared by basename, lowercased, never as a substring, so sibling ids such as
  `app` and `app-product` cannot be confused.
- **An arm whose session id cannot be determined no longer disappears from the inventory —
  and nothing is reaped around it.** Two checkouts sharing one `CLAUDE.md` have to pass the
  id as `$(head -1 .session-id)`, which stands unexpanded and without a path in the wrapper's
  command line. Such an arm used to be dropped entirely: `--status` then reported a
  *delivering* session as a silent remnant, and the next arm killed its live script —
  measured in the field as half an hour of lost delivery. `--status` now reports these arms
  in a block of their own (pid and arming time), and the arming path leaves everything alone
  while one of them is running, saying why. The duplicate watcher that may result is visible
  (`--status` reports a double arm); severed delivery is not. The id is deliberately **not**
  guessed: resolving a relative `.session-id` would use the reading process's working
  directory and could attribute a foreign id, and the wrapper is not the live parent of the
  script, so there is no process chain to follow either (both measured before choosing).
  Where a `CLAUDE.md` is *not* shared, name the id literally in the arming paragraph and the
  note disappears; never put a concrete id into a shared one.
- **`link-memory.sh` no longer vouches for the profile path when `autoMemoryDirectory` is
  set.** Claude Code's own settings key relocates the auto-memory folder; where it is set,
  the profile path is a leftover and everything derived from it describes the wrong folder.
  `--stamp` used to stamp that leftover with exit 0 and a success message, and the launcher's
  shortfall warning is built on that stamp — so a wrap-up reported green while the real memory
  was never committed and never pushed. Every mode that reasons from the profile path now
  refuses and names the file the key is set in (`--mark-only` excepted; it never touches the
  profile path), and `cc_memory_state` reports the situation once at start-up instead of
  deriving a shortfall warning from a stale stamp. Only a string value triggers it: `null`
  means "not set" to the resolver itself, and a non-string Claude Code rejects, so in both
  cases the profile path stays valid. A `--settings <file>` on the command line is invisible
  to the check, and the message says so. See `docs/launcher.md`, "A setting can move the
  memory out from under all of this".
- `projects.example.conf` showed the `#off` prefix inside the quotes, where bash would have
  read it as an active entry named `#off scratch`. The prefix stands before the quotes,
  which is what `start-one.sh` and the session manager have always parsed.

## 2026-09-04

### Added
- `--fresh` (both starters): start every session without `--continue` — an empty context,
  but a newly created remote-control session that takes its name from the config.
- The launcher now passes `--name`, so a session carries its config name in the prompt box,
  in the `/resume` picker and in the session registry.

### Changed
- The launcher only passes `--continue` when the directory actually has a transcript, and
  says which projects start fresh. Previously a project with no transcript aborted
  interactively ("No conversation found") and the window sat there empty — the session
  never started at all.
- The session manager's RUN marker reads the session registry with a live-pid check instead
  of mintty window titles. A window outlives the session it hosted, so the old marker could
  claim a session that had already exited.
- CI additionally parses the PowerShell scripts with **Windows PowerShell 5.1**. PowerShell 7
  reads a BOM-less UTF-8 file correctly and cannot see the ANSI decoding trap that breaks
  such a file under 5.1, so the existing `pwsh` job proved nothing about that class.

### Fixed
- `cc_has_transcript` no longer answers "not resumable" merely because `cygpath` is absent.
  On a non-Windows host that turned a missing answer into a silently wrong one.

## 2026-08-31

### Changed
- Paths are canonicalised before they are compared or turned into a profile slug — an 8.3
  short name and the long form of one directory otherwise look like two. Applies to
  `norm()`, `cc_memory_state` and `cc_session_running`, with a structural test that holds
  every path-comparing function to the rule.
- `--fold` annotates archive ripeness and stays quiet about the participant id when it is
  run from inside the bridge itself.
- `--fold` explains a missing INDEX slug from both directions and names the rename candidate.
- `link-memory.sh` names the profile-only files before a conflict aborts the run, and tells a
  second machine that an empty profile is the normal case rather than an error.

## 2026-08-30

### Added
- `link-memory.sh --cloud`: keep the memory in a sync folder instead of the repository, for
  projects whose repository is a product repository.
- `link-memory.sh --relink`: move an existing link to a different target.
- `link-memory.sh --stamp` plus a state line the launcher prints before the start, so you can
  see how old the memory is and whether it has fully arrived.
- The launcher compares the global slash commands against the copy in the repository. On a
  name collision the global file wins, so a command file can travel with a repository and
  still do nothing.
- `--fold` reports thread numbers handed out twice while both threads are still open.

### Changed
- `--status` treats an unarmed session as unreachable by message, not merely unwatched.
- `link-memory.sh` resolves the id from the participant table and hands a conflict to the
  session instead of only printing filenames.
- The shipped configuration carries no site-specific details any more (empty `CLOUD_ROOTS`,
  `CC_PULL_REMOTE`, no remote names in the starter headers).

### Fixed
- `--status` no longer mistakes live watchers for remnants when a session armed through the
  `.session-id` form. The next arm would then have reaped a working watcher.
- Counting through a link uses `ls`, not `find`; the empty case aborted the run.
- Tests enforce LF line endings on shipped scripts, where a CRLF script fails confusingly.

## 2026-08-29

### Added
- `--fold` names files in `msgs/` whose name does not sort with the rest, and stamps that lie
  ahead of their own write time. Both decide which message wins a fold.
- The launcher pulls the project repository before the start (fast-forward only) and reports
  a failure without blocking the start.
- `link-memory.sh`: keep the memory in the repository so it travels between machines.

### Changed
- The launcher does not start a project that already has a running session. An entry only
  counts with a live pid — after a reboot the leftover registry files are not sessions.

## 2026-08-27

### Changed
- `--new-thread` names the sibling threads of a series it just created.

## 2026-08-26

### Added
- `--status` reports sessions that are running without a watcher — the dangerous state, and
  the one that is invisible from outside.
- `--fold` names threads that have no owner. Such a thread falls through every fold,
  including those of its own participants.
- `--fold` checks the arming id against the working directory and warns when they disagree;
  `install-watcher.sh -s` writes an id read from `.session-id` for checkouts that share one
  CLAUDE.md.

### Changed
- `--status` distinguishes a young arm ("starting") from two old ones ("DUPLICATE").
- Docs name the settings file explicitly instead of saying "the settings".

## 2026-08-25

### Added
- `--new-thread` hands out the next thread number instead of leaving callers to guess it,
  looking in both the active and the archived folders.

### Fixed
- The watcher re-reads a file whose name arrived before its content. Where a sync client
  showed the name first, the message was marked seen and lost without a trace.

## 2026-08-20

### Changed
- The start ritual is arm first, fold second, and the fold itself warns when no watcher is
  delivering for the id.

### Added
- `--numbers` tells a deliberate fan-out apart from two sessions picking the same number,
  by author rather than by slug.

## 2026-08-16

### Added
- `watch-bridge.sh --fold <id>` as the start-scan command: two greps and a find instead of a
  loop over the bridge, which ran into timeouts on a sync folder.

### Changed
- `to: all` is documented as a notice board, not a delivery path: it is neither pushed nor
  folded, because folding goes by owner and nothing reads `to:`.
- The canonical message recipe uses a quoted heredoc. The previous one demonstrated the very
  trap it warned about — backticks and `$` in a message body were eaten by the shell.

## 2026-08-15

### Changed
- The reachability check is documented where senders read, not only where operators do.

## 2026-08-14

### Added
- First public snapshot: the bridge protocol, `watch-bridge.sh`, `install-watcher.sh`, the
  launcher scripts, docs, an example bridge, tests and CI on Linux and Windows.

### Fixed
- Outside review of the first snapshot: a false claim, a hidden gate and three gaps.
