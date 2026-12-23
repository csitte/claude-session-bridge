#!/usr/bin/env bash
#
# watch-bridge.sh <session-id> [poll-seconds] — watcher for the session bridge.
# watch-bridge.sh --status [session-id]       — watchers AND running sessions (diagnosis):
#                                               reports who runs without being armed.
# watch-bridge.sh --fold <session-id>         — start scan: open threads owned by <id>;
#                                               warns at the end if no watcher delivers.
# watch-bridge.sh --numbers                   — thread numbers used more than once (diagnosis).
# watch-bridge.sh --new-thread <slug> --title "<title>" [nr]
# watch-bridge.sh --new-message <slug|nr> --from <id> --to <a,b> [options]   (text from stdin)
#                                            -- writes a message: ONE clock reading for
#                                               filename and date:, front matter from the
#                                               options, ids checked against README.md.
#                                             — creates threads/<NNN>-<slug>/msgs, writes the
#                                               cover sheet thread.md (title, created) and prints
#                                               the folder name; [nr] forces a number (a
#                                               deliberate series, e.g. a fan-out). The title is
#                                               mandatory: without it nothing is created.
# watch-bridge.sh --reap [--dry-run] [--all]  — reaps orphaned ConPTY consoles that keep
#                                               spinning after a session ended (--all takes
#                                               the idle leftovers too). Independent of any
#                                               id; suitable as a scheduled task.
# Operational docs: docs/watcher.md (arming, busy behaviour, switching it off, start scan,
# orphaned consoles).
#
# Polls <bridge>/threads/*/msgs/ for new .md files and prints ONE line on stdout per
# message addressed `to: <session-id>` (thread slug + sender + file). Intended as the
# command of the harness Monitor primitive: every line becomes a task notification
# that re-invokes the idle session.
# Without [poll-seconds] all watchers of a machine share ONE pass over the bridge folder,
# every 3 s (see "Shared pass" below). With it, the number is the interval of that pass; a
# watcher that scans alone then behaves exactly as before.
#
# `to:` may be a list (`to: app, app-b`) — then every session named reports it.
#
# Rules:
#   - READ ONLY — the write-once property of the bridge stays untouched.
#   - Ignore own posts (`from: <session-id>`).
#   - Ignore `_` directories (_archiv/ lives outside threads/ anyway).
#   - Idempotence: baseline at start — everything that already exists when the watcher
#     starts belongs to the session's start scan; only what appears AFTERWARDS is
#     reported. Restarting the session => new baseline; the start scan catches the rest.
#
#   - `to: all` is DELIBERATELY NOT reported (no twelve-fold simultaneous wakeup);
#     broadcasts are caught by each session's start scan. A written-out list
#     (`to: app, app-b`) is a different thing and IS reported: it is bounded and
#     visible in the file — the sender meant it that way.
#
#   - At start the watcher decides what to do about its own kind: if one already
#     delivers for the same id, THIS arm steps aside (exit 0) and leaves the running
#     delivery alone; if the process found is a silent remnant, it is reaped and this
#     arm takes over. Delivery therefore survives a `/clear` with neither a gap nor a
#     duplicate, and nobody has to disarm anything beforehand.
#     Disable with WATCH_BRIDGE_NO_REAP=1. Background: docs/watcher.md.

set -u

usage() {
  cat >&2 <<'EOF'
usage: watch-bridge.sh <session-id> [poll-seconds] [--once]
       watch-bridge.sh --status [session-id]
       watch-bridge.sh --sessions         (running sessions: id|name|pid|status|path)
       watch-bridge.sh --fold <session-id>
       watch-bridge.sh --numbers
       watch-bridge.sh --new-thread <slug> --title "<title>" [number]
       watch-bridge.sh --new-message <slug|nr> --from <id> --to <a,b> [--type t] [--in-reply-to f]
                       [--sets-owner id] [--sets-status s] [--cc a,b] [--body file]   (text from stdin)
       watch-bridge.sh --reap [--dry-run] [--all]
       watch-bridge.sh --stop-hook        (Claude Code Stop hook, JSON on stdin)
EOF
  exit 64
}

# Resolve the bridge path. $SESSION_BRIDGE_DIR beats everything and is then BINDING
# (no silent fallback to the site paths — otherwise a test would run against the real
# bridge unnoticed). Without the variable, the site block below applies.
bridge=""
resolve_bridge() {
  if [[ -n "${SESSION_BRIDGE_DIR:-}" ]]; then
    bridge="${SESSION_BRIDGE_DIR%/}"
    [[ -d "$bridge/threads" ]] || {
      echo "watch-bridge: SESSION_BRIDGE_DIR='$bridge' has no threads/" >&2; exit 1; }
  else
    local p
    # ---- SITE BLOCK: bridge folder per machine, or just set SESSION_BRIDGE_DIR ----
    for p in "$HOME/session-bridge" "/c/session-bridge"; do
      if [[ -d "$p/threads" ]]; then bridge="$p"; break; fi
    done
  fi
  [[ -n "$bridge" ]] || {
    echo "watch-bridge: no bridge directory found (set SESSION_BRIDGE_DIR)" >&2; exit 1; }
}

# --- Threads with no owner, reported as part of the fold ----------------------
# A message that sets no `sets-owner:` leaves its thread invisible to EVERY fold --
# including the folds of its own participants, because folding matches `owner == me`.
# Field report: one such thread sat unseen for ten days while it was still unresolved,
# and it was found by accident, by counting `ls threads/` against the folded lines.
#
# Worse than invisible: a generated index usually sorts by status through a switch whose
# default branch catches everything unknown, so an empty status lands in the "done"
# bucket. The thread is then not merely missing, it is REPORTED AS FINISHED. That
# optimistic default is the real defect; this check only makes the consequence visible
# at the place every session looks at anyway.
#
# Reported only for `owner == "" AND status != DONE`: an ownerless DONE thread is picked
# up by the housekeeping rule (DONE + 7 days) and heals itself, so reporting it would be
# noise. Reported to EVERY session, not only to participants -- a thread without an owner
# has no session responsible for it by definition; whoever looks first passes the word on.
#
# Its own keyword: WARNING is the sync backlog, ATTENTION the missing arm.
orphan_hint() {
  local tmp="$1" n slug st kind
  grep -q '^X|' "$tmp" || return 0
  n=$(grep -c '^X|' "$tmp")
  echo "NOTE: $n thread(s) without a 'sets-owner' -- invisible to every fold, including their participants':"
  while IFS='|' read -r kind slug st; do
    printf '      %-40s status: %s\n' "$slug" "$st"
  done < <(grep '^X|' "$tmp")
  echo "      Whoever is a participant there sets 'sets-owner' in the next message of that thread."
}

# --- Referenced? The condition under the repair advice ------------------------
# The name check and the stamp check both advise an `mv`. That advice is harmless only
# while nobody has replied to the file. As soon as another message names it in
# `in-reply-to:`, the repair becomes a TRADE -- order against references -- and an
# irreversible one, because write-once locks both directions: you may not edit the
# reply, and the author may not take the name back.
#
# The insight was older than the report that prompted this: it sat as a SUBCLAUSE in the
# stamp check's comment ("an `mv` on a superseded file would only wake watchers and
# devalue `in-reply-to`") and never made it into the ADVICE the tool prints. Same class
# as a warning next to a recipe that demonstrates the trap -- the recipe wins.
#
# Measured over a live bridge (2,393 `in-reply-to` values): 20 point at nothing, and five
# of those are demonstrably casualties of this very repair -- every name that was renamed
# over a month, one of them carrying two dead pointers. The remaining 15 are old format
# slips (quotes around the value, a missing `.md`, a bare `-`).
#
# NOT built: a separate report for dead references. It has no action -- write-once locks
# the repair in both directions -- and a line without a handle is noise.
#
# ONE pass over all `in-reply-to:` values, cached, and **only called when there is a
# finding** -- on a sync folder a cold pass costs seconds, and the normal case is "nothing
# to report". Grepping per hit would not be cheaper (the bottleneck is reading the files,
# not the pattern) and is worse with several hits.
_irt_loaded=0
_irt_names=""
referenced_names() {
  if [[ $_irt_loaded -eq 0 ]]; then
    _irt_loaded=1
    _irt_names=$( cd "$bridge" 2>/dev/null || exit 0
        grep -rh --include='*.md' '^in-reply-to:' threads _archiv 2>/dev/null \
        | tr -d '\r' \
        | sed -e 's/^in-reply-to:[[:space:]]*//' -e "s/^['\"]//" -e "s/['\"]\$//" -e '/^-\{0,1\}$/d' \
        | LC_ALL=C sort -u )
  fi
  printf '%s' "$_irt_names"
}

# Does another message point at this file via `in-reply-to`? $1 = path or filename.
# The BASENAME is compared whole, never as a substring.
is_referenced() {
  local base="${1##*/}"
  referenced_names | grep -qxF "$base"
}

# The addition under the repair advice -- ONE wording for both checks, because a rule
# written twice gets fixed once. Deliberately WITHOUT a signal word: WARNING, ATTENTION
# and NOTE have fixed meanings in the fold and appear in filters other people put on the
# output. Both checks are quiet lines, and so is this.
irt_hint() {
  echo "            Do NOT rename anything marked 'REFERENCED': another message names that file"
  echo "            in 'in-reply-to'. An mv kills the reference, and write-once locks both"
  echo "            directions -- you trade order for references. Leave it; folding takes the"
  echo "            last file, not the reply chain."
}

# --- Start scan: fold the threads, show the open ones owned by <id> -----------
# The fold the protocol defines (docs/protocol.md, "State is derived, never stored"):
# per file the FIRST `sets-owner:`/`sets-status:` line, filename = chronological order,
# last value per thread wins. Done here in two `grep -r` passes plus one `find` rather
# than a loop over each file: on a cloud-sync folder every single file access triggers a
# fetch round, and a per-file loop took so long that it hit the two-minute tool timeout.
#
# Two completeness checks, because a sync client keeps fetching for minutes after a cold
# start — one of our sessions saw 55 of 72 thread directories on its first `ls` and all of
# them minutes later. A fold in that window misses threads and nobody notices:
# (1) compare the directory count before the grep and after a short settle time — if it
#     changed, fold again; (2) every slug listed in an INDEX.md (if you keep a generated
#     index) must exist under threads/ or _archiv/. Both are advisory: whatever is there is
#     always reported, the warning only says the result is not yet trustworthy.
# Pull a frontmatter field from the first 15 lines (CR-tolerant, trimmed).
# The header ends at the second `---` line, after 15 lines at the latest -- the same bound
# as `kopf_scan` in the fold (since 10.10.2026; before that the fold read without a bound,
# and two readers had two truths). First hit wins, surrounding whitespace and CR go.
fm_field() { # $1=field $2=file
  awk -v f="$1" '
    NR>15 { exit }
    { sub(/\r$/, "") }
    /^---[ \t]*$/ { if (++d >= 2) exit; next }
    index($0, f ":")==1 { v=substr($0, length(f)+2); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v); print v; exit }
  ' "$2" 2>/dev/null
}

# --- Fifth check: filenames that do not sort -----------------------------------
# Folding and delivery order by the FILENAME, not by `date:` (protocol: "if they
# disagree, the filename wins"). A name outside the pattern
# `YYYY-MM-DDTHHMMSSZ__<from>__<rand>.md` therefore sorts wrongly — and permanently:
# in the field, `20260826T162510Z__…` (dashes forgotten) sorted lexically AFTER
# `2026-08-28T…` (`-` < `0`), won every subsequent fold, and pushed a three-day-old
# state to a reader as current; the DONE message behind it never reached them. The
# error produces a plausible result instead of an abort — which is why a machine
# checks it, not attention.
#
# ONLY the timestamp part is checked: the random suffix is free-form by protocol
# (mostly hex in the field, but also `k4n7`, `c0ld`, `winm`) and does not sort. A
# leftover temp file (`.tmp-…md`) fails the check too and is named — it sorts BEFORE
# everything and never wins, but it is not a message either. The repair is an `mv`
# (content unchanged, write-once kept); every running watcher sees the new name as a
# new file and delivers it once — wanted for a repair, it just should not surprise
# anyone. A quiet line, no upper-case keyword: the finding needs visibility, not
# urgency. `_archiv/` is included: a wrong name comes back on reactivation.
#
# NO HEADER: a file whose header carries neither `from:` nor `to:` -- the same test the
# delivery path uses -- is not a message with a wrong name but usually an ATTACHMENT that
# landed in `msgs/` (in the field a bot put two review reports next to its messages). For
# such a file the `mv` advice is WRONG: a name in message form would turn it into an
# apparent message without a header, which every watcher retries 40 times -- and under
# write-once that cannot be undone. Those files get their own mark and their own advice;
# the `mv` advice only appears if at least one file WITH a header is in the list. Only the
# candidates are read (usually none), never the whole bridge.
name_hint() {
  local bad n f referenced=0 noheader=0 withheader=0
  bad=$( cd "$bridge" 2>/dev/null || exit 0
         find threads _archiv -mindepth 3 -maxdepth 3 -path '*/msgs/*.md' -not -path 'threads/_*' 2>/dev/null \
         | tr -d '\r' | grep -v -E '/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z__[^/]*\.md$' | sort )
  [[ -n "$bad" ]] || return 0
  n=$(printf '%s\n' "$bad" | wc -l | tr -d ' ')
  echo "Name check: $n file(s) in msgs/ do not start with 'YYYY-MM-DDTHHMMSSZ__' -- folding and push order by the name, not by 'date:':"
  while IFS= read -r f; do
    if [[ -z "$(fm_field from "$bridge/$f")" && -z "$(fm_field to "$bridge/$f")" ]]; then
      noheader=1; printf '            %s   NO HEADER\n' "$f"
    elif is_referenced "$f"; then withheader=1; referenced=1; printf '            %s   REFERENCED\n' "$f"
    else                          withheader=1;               printf '            %s\n' "$f"; fi
  done <<< "$bad"
  if [[ $withheader -eq 1 ]]; then
    echo "            Repair: mv to the correct name (content unchanged). A temp leftover next to its finished"
    echo "            message is not a message -- ask the author. Running watchers deliver a renamed file once."
  fi
  if [[ $noheader -eq 1 ]]; then
    echo "            Do NOT rename anything marked 'NO HEADER': it has neither 'from:' nor 'to:' -- usually an"
    echo "            attachment that belongs under artifacts/<id>/, or the sync client is still loading it. A"
    echo "            message-shaped name would make it a message without a header. Leave it (write-once); ask"
    echo "            the author to put attachments under artifacts/ and name the path in the message."
  fi
  [[ $referenced -eq 1 ]] && irt_hint
  return 0
}

# --- Messages outside msgs/ (since 12.11.2026) ---------------------------------
# Watcher, push and fold read only `threads/<topic>/msgs/*.md`. A message lying next to
# that folder reaches NOBODY, and no check saw it: in the field a bot put its message
# straight into `threads/<topic>/`, without `msgs/` and without `thread.md`. It lay there
# for two days and the addressee never got the task. The fold showed the thread only as
# "no owner" -- the cause was invisible because it sat in the one place no tool reads.
#
# A candidate is every `.md` under `threads/<topic>/` outside `msgs/`, except the cover
# sheet `thread.md`. It is reported only if it LOOKS like a message: a header with `from:`
# or `to:` (the same criterion as the delivery path and NO HEADER above) or a name in
# message form. Attachments without a header next to `thread.md` are allowed and common;
# naming them would be noise without an action.
#
# Only `threads/`, not `_archiv/`: nothing is delivered from there, the finding would have
# no consequence. `msgs/` is pruned, so the pass reads only the thread folders themselves;
# `thread.md` is skipped before any header is read (it would fail the criterion anyway --
# the exclusion saves one read per thread on a cloud-sync folder, nothing else).
# The repair is an `mv` into `msgs/`: the file name stays, so every `in-reply-to` stays
# valid (it compares the name only) -- unlike a rename in `name_hint`, there is no
# REFERENCED caveat here.
placement_hint() {
  local cand f n=0 list="" extra d
  cand=$( cd "$bridge" 2>/dev/null || exit 0
          find threads -mindepth 2 \( -type d -name msgs -prune \) -o \
               \( -type f -name '*.md' -print \) 2>/dev/null \
          | tr -d '\r' | grep -v -E '^threads/_|^threads/[^/]*/thread\.md$' | sort )
  [[ -n "$cand" ]] || return 0
  while IFS= read -r f; do
    if [[ -n "$(fm_field from "$bridge/$f")" || -n "$(fm_field to "$bridge/$f")" ]] \
       || [[ "${f##*/}" =~ ^[0-9]{4}-?[0-9]{2}-?[0-9]{2}T[0-9]{6}Z__ ]]; then
      n=$((n+1))
      d="${f#threads/}"; d="threads/${d%%/*}"
      extra=""
      [[ -d "$bridge/$d/msgs" ]]      || extra+="msgs/ missing"
      [[ -f "$bridge/$d/thread.md" ]] || extra+="${extra:+, }thread.md missing"
      list+=$(printf '            %s%s' "$f" "${extra:+   ($extra)}")$'\n'
    fi
  done <<< "$cand"
  [[ $n -gt 0 ]] || return 0
  echo "Placement: $n message(s) outside msgs/ -- watcher, push and fold read only threads/<topic>/msgs/, none of them was ever delivered:"
  printf '%s' "$list"
  echo "            Repair: move into the thread's msgs/ folder (mkdir if missing; name and content stay,"
  echo "            every in-reply-to stays valid). If thread.md is missing, create the cover sheet (title, created)."
  echo "            Running watchers and the push deliver the message once afterwards -- that is the point here."
  return 0
}

# --- The fold's header reader (since 10.10.2026) ------------------------------
# ONE pass over `threads/*/msgs/*.md` that reads only the HEADER of each file: up to the
# second `---` line, at most 15 lines -- the same bound `fm_field` uses on the delivery
# path. Until 10.10. the fold fetched its fields with `grep -rHm1 '^sets-…:'` over the
# whole thread folder: with no bound at the header (an explanatory body line
# `sets-status: DONE` at column 0 would have closed the thread) and including
# `thread.md` (which sorts after every timestamp and would have won every fold -- the
# protocol says it holds immutable facts only). Two readers, two truths: the watcher
# read 15 lines, the fold everything. The field bridge (3,700 messages, archive
# included) had not a single case on 10.10. -- the defect was dormant; it is removed
# anyway because the fold is the second net, and a silent misreading there costs a
# message.
#
# Output in the FORM of the old greps (`O:./slug/msgs/file:sets-owner: value`,
# `S:…:sets-status: value`) so that every consumer (do_fold, stamp_hint, number_hint)
# reads the same raw stream; measured over the field bridge on 10.10.: byte-identical
# 1,609 lines, 11 s instead of 24 s (two greps). Values are NOT cleaned here -- a `#`
# comment or quotes in a value are a finding for `header_hint`, not a spelling variant
# (the same line `near_miss` takes for `to:`). Call from `$bridge/threads`. `xargs -r`:
# with no hits awk must not wait on stdin. CR is stripped (files from Windows writers).
#
# Parallel since 09.12.2026: on a streamed cloud drive (Google Drive for desktop in
# streaming mode) every file waits on the drive service, and the header reader was the
# biggest item of the fold at 25 to 35 s. Measured there over 2,248 messages: one reader
# 28.0 / 30.5 s, four 14.0 / 12.7 s, eight 11.1 / 10.7 s, sixteen 10.9 / 10.5 s. On a
# mirrored drive every process start costs more than the reading: eight readers of 50
# files each took 1.5 s against 0.9 s, of 300 files each 0.5 s. Hence eight readers of
# 300 files. Every line is written on its own (`fflush()`): otherwise awk hands over its
# buffer in blocks, and two readers can tear a line in the middle. The ORDER of the lines
# is no longer that of `find`; no consumer relies on it (each takes the greatest file
# name per thread or sorts by itself). `WATCH_BRIDGE_KOPF_JOBS=1` reads with one reader
# as before.
kopf_scan() {
  local jobs="${WATCH_BRIDGE_KOPF_JOBS:-8}"
  [[ "$jobs" =~ ^[0-9]+$ && "$jobs" -ge 1 ]] || jobs=1
  find . -mindepth 3 -maxdepth 3 -path './*/msgs/*.md' -print0 2>/dev/null \
  | xargs -0 -r -P "$jobs" -n 300 awk '
      FNR==1 { d=0; o=0; s=0 }
      FNR>15 { nextfile }
      { line=$0; sub(/\r$/, "", line) }
      line ~ /^---[ \t]*$/ { if (++d >= 2) nextfile; next }
      !o && index(line, "sets-owner:")==1  { o=1; print "O:" FILENAME ":" line; fflush() }
      !s && index(line, "sets-status:")==1 { s=1; print "S:" FILENAME ":" line; fflush() }
    ' 2>/dev/null
}
# The raw stream of the running fold: fold_report stores it once, the checks read it
# instead of walking the bridge a second and third time. Empty = read it yourself.
WB_KOPF_FILE=""
kopf_lines() { # -> the raw stream, from the store or fresh
  if [[ -n "$WB_KOPF_FILE" && -r "$WB_KOPF_FILE" ]]; then cat "$WB_KOPF_FILE"
  else ( cd "$bridge/threads" 2>/dev/null || exit 0; kopf_scan ); fi
}

# --- Sixth check: stamps that lie ahead of their own write time --------------
# The name check catches the wrong FORM. On the same day three names turned up with
# the right form and a wrong VALUE: `…T104500Z` written at 08:45 UTC (local time with
# a `Z` appended) and `…T160000Z` / `…T170000Z` written at 12:52 and 13:45 (typed).
# Same effect as the compact stamp: a message stamped in the future sorts AFTER
# everything written up to its stamp, and wins every fold until then — a DONE from the
# future keeps a thread closed for hours without anything showing anywhere.
#
# The name is compared with the file's MTIME, not with `now`. Two objections to a
# `now`-based check, both answered by the mtime: (1) no clock drift — name and mtime
# come from the same clock, and the sync client carries the write time across
# machines (measured: 2 s apart on the other machine); (2) no expiry — the mtime does
# not move, the finding stays until someone acts; "future" was only the symptom, the
# statement is "stamp lies n hours after the write time". A false alarm is close to
# impossible by construction: a synced copy can carry a LATER mtime (download time)
# at most, never an earlier one — that misses a case, it never invents one. Threshold
# 5 min (in the field: 25 hits in ~1400 messages, smallest real one 5.4 min — a typed
# round minute; the 2 h cluster is the local-time-with-Z class). `threads/` only, not
# `_archiv/`: nothing is folded there any more, so there is nothing to do. Repair as
# for the name check: `mv` to the name derived from the write time (the line prints
# it), content unchanged, running watchers deliver it once. Needs GNU find
# (`-printf`) and an awk with mktime/strftime (gawk, mawk >= 1.3.4).
stamp_hint() {
  local bad n line slack="${WATCH_BRIDGE_STAMP_SLACK:-300}"
  # Only files that STILL DECIDE the fold of their thread are reported: the lexically
  # last file, the last one carrying `sets-status:` or the last one carrying
  # `sets-owner:` — the same three quantities do_fold reads, compared bytewise as
  # there. Without the filter the field bridge showed 13 lines, eleven of them history
  # (superseded messages in long-closed threads) burying the one active case; an `mv`
  # on a superseded file would also only wake watchers and break `in-reply-to`. So the
  # line does go away by itself — but when a younger message with sets-* has
  # superseded the file, i.e. when it decides nothing any more, not when the clock
  # catches up with its stamp.
  local deciding
  last_per_thread() { tr -d '\r' | awk -F/ '{ if ($NF > m[$2]) m[$2]=$NF } END { for (s in m) print "threads/" s "/msgs/" m[s] }'; }
  # Owner and status files from the header reader's raw stream (header only, never
  # `thread.md`) -- the same source as do_fold, or there would be two readers again.
  deciding=$( { kopf_lines | grep '^O:' | cut -c3- | cut -d: -f1 | last_per_thread
        kopf_lines | grep '^S:' | cut -c3- | cut -d: -f1 | last_per_thread
        ( cd "$bridge/threads" 2>/dev/null || exit 0
          find . -mindepth 3 -maxdepth 3 -path './*/msgs/*.md' 2>/dev/null ) | last_per_thread
      } | LC_ALL=C sort -u )
  # Read the mtime of the deciding files only, not of the whole folder. Until this change,
  # `find -printf %T@` read the mtime of EVERY message in `threads/` and then threw away
  # all but the deciding ones. Measured on a machine whose bridge sits on a streamed
  # (virtual) Google Drive letter: every file access costs about 10 ms there, and this
  # one step took 21 s of a 68 s fold (2,154 files instead of about 250 deciding ones).
  # On a mirrored folder it was 0.2 s. Same result, no cache: the set is the same, only
  # the order of selecting and reading is swapped. `threads/_*` stays excluded as before.
  # `find` rather than `stat`, so the mtime keeps the same fractional digits.
  bad=$( cd "$bridge" 2>/dev/null || exit 0
         printf '%s\n' "$deciding" | grep -v -e '^$' -e '^threads/_' | tr '\n' '\0' \
         | xargs -0 -r sh -c 'find "$@" -maxdepth 0 -printf "%T@ %p\n"' find 2>/dev/null \
         | tr -d '\r' | grep -E '/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z__[^/]*\.md$' \
         | TZ=UTC0 awk -v slack="$slack" '
             { mt = $1 + 0; p = substr($0, index($0, " ") + 1)
               k = split(p, a, "/"); s = a[k]
               ts = mktime(substr(s,1,4) " " substr(s,6,2) " " substr(s,9,2) " " substr(s,12,2) " " substr(s,14,2) " " substr(s,16,2))
               if (ts - mt > slack)
                 printf "%s|%.1f|%s\n", p, (ts - mt) / 3600, strftime("%Y-%m-%dT%H%M%SZ", mt, 1) }' \
         | LC_ALL=C sort )
  [[ -n "$bad" ]] || return 0

  # --- annotate archive-ripeness ------------------------------------------------
  # Deliberately NOT filtered by status -- a `DONE` with a future stamp is the most
  # dangerous case (it holds the thread shut until the clock catches up with the invented
  # time; that is exactly what prompted this check), so a status filter would have swallowed
  # its own founding case. But the line did not say whether it needs somebody or merely
  # time: the advice "close the thread and it goes away" turned out to be wrong -- a thread
  # can sit at DONE for days and the line stays. What ends it is the move to the archive
  # (DONE AND last message >= 7 days). So do not filter, annotate: **a line with an expiry
  # date is no longer a permanent line.**
  local status_map
  status_map=$( kopf_lines | grep '^S:' | cut -c3- \
      | awk -F: '{ p=$1; sub(/^\.\//,"",p); split(p,a,"/"); v=$3; gsub(/^[ \t]+|[ \t]+$/,"",v)
                   if (a[3] > f[a[1]]) { f[a[1]]=a[3]; s[a[1]]=v } }
                 END { for (t in s) print t "\t" s[t] }' )
  annotate() { # $1 = path -> "" or ", DONE -- archive-ripe from DD.MM."
    local t last d
    t="$(printf '%s' "$1" | cut -d/ -f2)"
    [[ "$(awk -F'\t' -v t="$t" '$1==t{print $2}' <<<"$status_map")" == "DONE" ]] || return 0
    last="$(ls -A "$bridge/threads/$t/msgs" 2>/dev/null | LC_ALL=C sort | tail -1)"
    d="$(TZ=UTC0 date -u -d "${last:0:10} +7 days" +%d.%m. 2>/dev/null)" || return 0
    printf ', DONE -- archive-ripe from %s' "$d"
  }

  n=$(printf '%s\n' "$bad" | wc -l | tr -d ' ')
  echo "Stamp check: $n file(s) in threads/*/msgs/ whose name lies more than $((slack/60)) min after the write time (mtime) -- typed, or local time with a 'Z'. They still decide the fold of their thread (last file, last sets-status or sets-owner) and win against everything written up to their stamp:"
  local referenced=0 mark
  while IFS='|' read -r line n2 wr; do
    mark=""; if is_referenced "$line"; then referenced=1; mark=", REFERENCED"; fi
    printf '            %s  (+%s h, written %s%s%s)\n' "$line" "$n2" "$wr" "$(annotate "$line")" "$mark"
  done <<< "$bad"
  echo "            Repair by the author: mv to the name derived from the write time (content unchanged). Running watchers deliver the renamed file once."
  echo "            The line disappears once a younger message with sets-* supersedes the file -- it then decides nothing any more."
  [[ $referenced -eq 1 ]] && irt_hint
  return 0
}

# --- Seventh check: thread numbers handed out twice --------------------------
# Prompted by two collisions within fifteen minutes, both from sessions working carefully.
# `--new-thread` allocates numbers collision-free (both directories, abort rather than
# dodge when max+1 is taken) -- but RENAMING bypasses it: whoever repairs a collision by
# hand creates the next one with the same movement. A rule against that lives in the
# protocol, but it acts on the CREATOR, and the creator is precisely who notices nothing.
# Hence this detector: it shows up in every session's next start scan, no matter who made
# the collision or whether they knew the rule. Do not rely on discipline where you can
# measure.
#
# `threads/` only, not `_archiv/`: historical duplicates are plentiful and settled -- that
# is what `--numbers` is for.
#
# And there only where AT LEAST TWO of the same-numbered threads are still open. Measured,
# not assumed: in the field there were nine duplicate numbers under `threads/`, but only one
# where two threads were genuinely open. Naming all nine would print twenty lines into every
# fold of every session, eighteen of which give nobody anything to do -- a message carries
# only if it names an action. If one of the two is DONE the number is unambiguous enough:
# people talk about the open one. No status counts as open.
#
# Per folder the oldest message is named: by the rule, whoever came later renames, and
# without that column everyone would have to look it up.
number_hint() {
  local dup num d st n_open hits="" report="" st_all
  dup=$( cd "$bridge/threads" 2>/dev/null || exit 0
         ls -d -- */ 2>/dev/null | sed 's|/$||' | grep -vE '^_' \
         | grep -E '^[0-9]+-' | cut -d- -f1 | LC_ALL=C sort | uniq -d )
  [[ -n "$dup" ]] || return 0
  # ONE grep pass over the candidate folders rather than one per folder: on a cloud-sync
  # folder every access is a fetch round.
  # Since 10.10.2026 from the header reader's raw stream (header only, no `thread.md`),
  # filtered to the numbers concerned.
  st_all=$( kopf_lines | grep '^S:' | cut -c3- \
            | grep -E "^\./($(printf '%s\n' "$dup" | paste -sd'|' -))-" )
  # Two passes, and the expensive one runs over the hits only: listing the msgs/ directories
  # (for the oldest message) costs a fetch round each -- measured 3.7 s over all candidates,
  # a fraction over the hits. Decide what to report first, then fetch the display for it.
  while IFS= read -r num; do
    [[ -n "$num" ]] || continue
    n_open=0
    for d in "$bridge/threads/$num"-*/; do
      [[ -d "$d" ]] || continue
      # Trailing whitespace off, as in the fold -- without that `DONE ` counted as open here.
      st=$(printf '%s\n' "$st_all" | grep -F "$(basename "$d")/msgs/" | LC_ALL=C sort | tail -1 \
           | sed 's/.*sets-status:[[:space:]]*//; s/[[:space:]]*$//')
      [[ "$st" == "DONE" ]] || n_open=$((n_open+1))
    done
    (( n_open >= 2 )) && report+="$num"$'\n'
  done <<< "$dup"
  while IFS= read -r num; do
    [[ -n "$num" ]] || continue
    for d in "$bridge/threads/$num"-*/; do
      [[ -d "$d" ]] || continue
      hits+=$(printf '              %-44s oldest message: %s\n' \
              "$(basename "$d")" "$(ls -A "$d/msgs" 2>/dev/null | LC_ALL=C sort | head -1)")$'\n'
    done
  done <<< "$report"
  [[ -n "$hits" ]] || return 0
  echo "Thread number: handed out twice, and both threads are open -- the number means two things:"
  printf '%s' "$hits"
  echo "              Whoever created the later one renames -- take the number from '--new-thread',"
  echo "              do not guess; renaming onto a guessed number is how this arose."
}

# --- Eighth check: header values no tool reads (since 10.10.2026) --------------
# The fold compares `sets-status` with `DONE` and `sets-owner` with its own id -- bytewise.
# A value next to that does not stand out, it falls THROUGH: `sets-status: RESOLVED` counts
# as open forever, `sets-owner: x   # by Friday` belongs to nobody -- and the no-owner NOTE
# does not fire, because the owner is not empty. Our own protocol template showed inline
# comments behind exactly these fields until 10.10. Measured over 3,700 messages: one
# `RESOLVED` (later superseded by an `OPEN`, so no longer deciding), two `NEED_INFO` and
# one `DONE. The **…` in the archive; comments and quotes: none. The stock is clean; the
# check stands for the next case, not for the stock.
# Reported is only what DECIDES the fold (the last value per thread) and only in threads
# that are not DONE; values are not reinterpreted (the same line `near_miss` takes for
# `to:`): the author repairs -- with a new message, write-once. Owners are checked against
# the participant table; without a README only the form. A quiet line like `Name form:` --
# visibility, not urgency.
header_hint() {
  local ids="" known=0 slug field value file out="" n
  if [[ -r "$bridge/README.md" ]]; then ids="$(readme_ids "$bridge/README.md")"; known=1; fi
  while IFS=$'\t' read -r slug field value file; do
    [[ -n "$slug" ]] || continue
    case "$field" in
      status)
        case "$value" in OPEN|IN_PROGRESS|NEEDS_INFO|BLOCKED|DONE) continue ;; esac
        out+="            $slug  sets-status '$value' ($file) -- counts as open; allowed: OPEN, IN_PROGRESS, NEEDS_INFO, BLOCKED, DONE"$'\n' ;;
      owner)
        if [[ "$value" =~ ^[a-z0-9][a-z0-9._-]*$ ]]; then
          [[ $known -eq 0 ]] && continue
          grep -qx -- "$value" <<<"$ids" && continue
          out+="            $slug  sets-owner '$value' ($file) -- not in the participant table; nobody folds this thread"$'\n'
        else
          out+="            $slug  sets-owner '$value' ($file) -- not an id (comment, quotes, spaces?); nobody folds this thread"$'\n'
        fi ;;
    esac
  done < <(kopf_lines | awk '
      { k=substr($0,1,1); rest=substr($0,3); i=index(rest,":"); path=substr(rest,1,i-1); rest=substr(rest,i+1)
        n=split(path,p,"/"); slug=p[2]; file=p[n]; if (slug ~ /^_/) next
        i=index(rest,":"); v=substr(rest,i+1); sub(/^[[:space:]]+/,"",v); sub(/[[:space:]]+$/,"",v)
        if (v=="") next
        if (k=="O") { if (file>=fo[slug]) { fo[slug]=file; ow[slug]=v } }
        else        { if (file>=fs[slug]) { fs[slug]=file; st[slug]=v } } }
      END { for (s in fs) if (st[s]!="DONE") print s "\tstatus\t" st[s] "\t" fs[s]
            for (s in ow) if (st[s]!="DONE") print s "\towner\t" ow[s] "\t" fo[s] }' | LC_ALL=C sort)
  [[ -n "$out" ]] || return 0
  n=$(printf '%s' "$out" | grep -c .)
  echo "Header field: $n value(s) that decide the fold of their thread and that no tool reads:"
  printf '%s' "$out"
  echo "            Repair by a participant of the thread: a new message with a clean field"
  echo "            (--new-message checks the values); the old file stays, write-once."
}

fold_report() {
  local me="$1" settle="${WATCH_BRIDGE_SETTLE:-5}"
  resolve_bridge
  local n1 n2 pass=0 tmp
  tmp=$(mktemp) || exit 1
  WB_KOPF_FILE="$tmp.kopf"
  # shellcheck disable=SC2064  # expand $tmp now, not when the trap fires
  trap "rm -f '$tmp' '$tmp.kopf'" EXIT

  count_threads() { ls -d "$bridge"/threads/*/ 2>/dev/null | wc -l | tr -d ' '; }
  do_fold() { # -> lines "slug|status|owner|last-file", only owner==me && status!=DONE
    ( cd "$bridge/threads" 2>/dev/null || exit 0
      # Two passes over the tree instead of one per file:
      #   O:./slug/msgs/file:sets-owner: value   (first hit in the HEADER per file, kopf_scan)
      #   S:./slug/msgs/file:sets-status: value
      #   L:./slug/msgs/file                     (all messages -> youngest per thread)
      # The header stream is stored: stamp_hint, number_hint and header_hint read it
      # instead of walking the bridge again (11 s per walk on a synced folder).
      kopf_scan > "$WB_KOPF_FILE"
      { cat "$WB_KOPF_FILE"
        find . -mindepth 3 -maxdepth 3 -path './*/msgs/*.md' 2>/dev/null | sed 's/^/L:/'
      } | tr -d '\r' | awk -v me="$me" -v vert="${WATCH_BRIDGE_VERTRITT:-}" '
        # The stand-in list is a comma list; the fold header prints it with ", " itself --
        # a space in it silently switched the stand-in off until 10.10.2026. Whitespace
        # does not count.
        BEGIN { gsub(/[[:space:]]/, "", vert) }
        { k=substr($0,1,1); rest=substr($0,3)
          if (k=="L") path=rest; else { i=index(rest,":"); path=substr(rest,1,i-1); rest=substr(rest,i+1) }
          n=split(path, p, "/"); slug=p[2]; file=p[n]        # p[1]="." from the leading ./
          if (slug ~ /^_/) next
          if (k=="L") { if (file>last[slug]) last[slug]=file
                        alle[slug]=alle[slug] " " file
                        # The author is the field between the second and third "__" --
                        # NO assumption about the suffix. In our own bridge 47 of 1245
                        # files carry a non-hex one (`__ack1.md`, `__cam1.md`), and the
                        # protocol says the suffix is free. The test includes the
                        # separators so `__app__` never matches `__app-b__`.
                        if (index(file, "__" me "__")>0 && file>mine[slug]) mine[slug]=file
                        next }
          i=index(rest,":"); v=substr(rest,i+1); sub(/^[[:space:]]+/,"",v); sub(/[[:space:]]+$/,"",v)
          if (v=="") next
          if (k=="O") { if (file>=fo[slug]) { fo[slug]=file; owner[slug]=v } }
          else        { if (file>=fs[slug]) { fs[slug]=file; status[slug]=v } } }
        END { for (s in last) {
                if (owner[s]=="") { if (status[s]!="DONE") orph[++no]=s "|" (status[s]==""?"?":status[s]); continue }
                if (owner[s]==me && status[s]!="DONE")
                  printf "T|%s|%s|%s|%s\n", s, (status[s]==""?"?":status[s]), owner[s], last[s]
                # Standing in for a participant with no session of their own. Their
                # threads fold nowhere. fo[s] is the file that last set the owner: the
                # waiting time is the age of the HANDOVER, not of the last message.
                else if (vert!="" && status[s]!="DONE" && index(","vert",", ","owner[s]",")>0)
                  printf "C|%s|%s|%s|%s\n", s, owner[s], fo[s], last[s]
                # Participation: open threads I have written in that are not mine, and
                # where others have written since. They fall out of the fold, which goes
                # by owner.
                else if (status[s]!="DONE" && mine[s]!="" && last[s]>mine[s]) {
                  n2=split(alle[s], fs2, " "); c=0
                  for (j=1;j<=n2;j++)
                    if (fs2[j]>mine[s] && index(fs2[j], "__" me "__")==0) c++
                  if (c>0) printf "P|%s|%s|%s|%d\n", s, mine[s], last[s], c } }
              for (i=1;i<=no;i++) printf "X|%s\n", orph[i] }' \
      | sort )
  }

  n1=$(count_threads)
  while :; do
    do_fold > "$tmp"
    pass=$((pass+1))
    sleep "$settle"
    n2=$(count_threads)
    [[ "$n2" != "$n1" && $pass -lt 3 ]] || break
    echo "watch-bridge: the thread count changed during the fold ($n1 -> $n2) — the sync client is still fetching, folding again." >&2
    n1=$n2
  done

  # INDEX slugs as a lower bound (advisory: an index is regenerable and may lag).
  local missing="" s idx_n=0
  local -a missing_slugs=()
  if [[ -r "$bridge/INDEX.md" ]]; then
    while IFS= read -r s; do
      idx_n=$((idx_n+1))
      if [[ ! -d "$bridge/threads/$s" && ! -d "$bridge/_archiv/$s" ]]; then
        missing+="${missing:+, }$s"; missing_slugs+=("$s")
      fi
    done < <(sed -n 's/^| `\([^`]*\)` |.*/\1/p' "$bridge/INDEX.md" | tr -d '\r')
  fi

  # A missing slug has two explanations and from the outside you cannot tell which
  # one holds: the sync client is still fetching — or the index is older than a
  # rename. The second is not a corner case: the protocol resolves number
  # collisions by renaming, so *every* correctly executed repair produces this
  # warning.
  # A thread carrying the same name part under a different number is **evidence,
  # not proof** — two threads may share a name without anyone having renamed
  # anything. So it is shown as a candidate and the reason is not asserted: one
  # extra line is cheaper than the next plausible wrong reason.
  rename_candidates() { # $1 = missing slug -> one candidate per line
    [[ "$1" == [0-9]*-* ]] || return 0
    local tail="${1#*-}" d b
    for d in "$bridge/threads/"*-"$tail" "$bridge/_archiv/"*-"$tail"; do
      [[ -d "$d" ]] || continue
      b="${d##*/}"
      [[ "$b" == "$1" ]] || printf '%s\n' "$b"
    done
  }

  local note="stable" idx_note=""
  [[ "$n2" != "$n1" ]] && note="UNSTABLE ($n1 -> $n2)"
  # With the index's age: its count is almost always below the directory count, because
  # threads arrive after the last regeneration. Without a date that read like a finding (it
  # sat as an open item for twelve days where this was written). Time from the mtime, not
  # from the text, so it does not depend on what a generator writes. Without GNU `date -r`
  # the old form stays.
  if [[ $idx_n -gt 0 ]]; then
    local idx_when
    idx_when=$(date -u -r "$bridge/INDEX.md" '+%Y-%m-%d %H:%M UTC' 2>/dev/null) || idx_when=""
    idx_note=" (INDEX${idx_when:+ as of $idx_when} lists $idx_n)"
  fi
  echo "Bridge fold for '$me': $n2 threads in threads/$idx_note — $note."
  if [[ -n "$missing" ]]; then
    echo "WARNING: listed in INDEX, but in neither threads/ nor _archiv/: $missing"
    local cand="" c
    for s in "${missing_slugs[@]}"; do
      while IFS= read -r c; do
        [[ -n "$c" ]] && cand+="${cand:+, }$s -> $c"
      done < <(rename_candidates "$s")
    done
    if [[ -n "$cand" ]]; then
      echo "         Two explanations, both possible: the sync client is still fetching (then"
      echo "         repeat the fold later) — or the index is older than a rename (then"
      echo "         regenerate it). Same name part, different number:"
      echo "         $cand"
      echo "         Evidence, not proof — two threads may legitimately share a name."
    else
      echo "         The sync client is probably still fetching — repeat the fold later."
    fi
  fi
  # BEFORE the thread list, not after: if the id is wrong the whole list belongs
  # to somebody else. In the incident above the session read the foreign inbox and
  # nearly worked in it — a warning underneath would arrive too late.
  checkout_hint "$me"
  # Also BEFORE the list: a wrong name may have flipped exactly the line the
  # reader is about to take at face value.
  name_hint
  placement_hint
  stamp_hint
  number_hint
  header_hint
  proxy_hint "$tmp"
  participation_hint "$tmp"
  local slug st ow last kind
  if ! grep -q '^T|' "$tmp"; then
    echo "no open thread with owner '$me'."
  else
    printf '%-40s %-12s %s\n' "THREAD" "STATUS" "LAST MESSAGE"
    while IFS='|' read -r kind slug st ow last; do
      printf '%-40s %-12s %s\n' "$slug" "$st" "$last"
    done < <(grep '^T|' "$tmp")
  fi
  orphan_hint "$tmp"
  arm_hint "$me"
}

# --- Standing in for a participant who has no session -------------------------
# The fold folds on `owner == me`. Anyone without a session of their own never folds, so
# their threads fall through every net: no push (they are not running), no fold (they never
# fold) -- and from the outside it looks as though somebody is on it, because the owner
# field is filled in. The value is right and the label promises work that nobody is doing.
#
# This is not hypothetical. In the bridge this was written for, one participant is a human
# who decides in conversation and has no session at all; six open threads were waiting on
# him and four had been sitting for a week before anyone noticed.
#
# WHY A VARIABLE AND NOT A FIXED ID: an id in the code would be wrong for every other
# deployment. Whoever stands in says so at the call site:
#   WATCH_BRIDGE_VERTRITT=owner bash watch-bridge.sh --fold coordinator
# Several ids separated by commas. Empty (the default) means no block at all, which is the
# right thing for every session that stands in for nobody: they cannot act on someone
# else's decision, and a line they cannot act on is noise.
proxy_hint() { # $1 = fold's tmp file
  grep -q '^C|' "$1" 2>/dev/null || return 0
  local slug ow setzer last tage autor heute_s s_s
  heute_s=$(date -u +%s)
  # The ids go in the HEADING, not in a closing line: the loop below sits behind a pipe and
  # therefore in a subshell, so a variable set inside it is empty again afterwards.
  echo "WAITING ON ${WATCH_BRIDGE_VERTRITT//,/, } (has no session, so never folds):"
  while IFS='|' read -r _ slug ow setzer last; do
    tage=""
    if [[ "$setzer" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}) ]]; then
      s_s=$(date -u -d "${BASH_REMATCH[1]}" +%s 2>/dev/null || echo "")
      [[ -n "$s_s" ]] && tage=$(( (heute_s - s_s) / 86400 ))
    fi
    autor="${last#*Z__}"; autor="${autor%%__*}"
    printf '  %-40s %-7s last: %s\n' "$slug" "${tage:+${tage} d}" "${autor:-?}"
  done < <(grep '^C|' "$1" | sort -t'|' -k4,4)
  echo "         The age is that of the handover, not of the last message."
}

# --- Threads I write in but do not own ----------------------------------------
# The same blind spot from the other side: a thread I work in, that is not mine, is
# invisible in my fold even when messages keep arriving.
#
# THE AGE FILTER CARRIES THE REST. Without it the hint also reports threads one left long
# ago: measured across six sessions, one thread showed up with 61 new messages for a
# session whose own last message was 20 days old -- pure noise -- and the same thread
# showed up with 2 new messages for a session that had written that morning. Same rule,
# two verdicts; the threshold separates "still in this" from "was in this once".
# Median across those sessions: 1 thread, maximum 8.
participation_hint() { # $1 = fold's tmp file
  grep -q '^P|' "$1" 2>/dev/null || return 0
  local tage="${WATCH_BRIDGE_TEILNAHME_TAGE:-7}" slug meine last n alt heute_s s_s zeilen=""
  [[ "$tage" == 0 ]] && return 0          # 0 switches the check off
  heute_s=$(date -u +%s)
  while IFS='|' read -r _ slug meine last n; do
    alt=""
    if [[ "$meine" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}) ]]; then
      s_s=$(date -u -d "${BASH_REMATCH[1]}" +%s 2>/dev/null || echo "")
      [[ -n "$s_s" ]] && alt=$(( (heute_s - s_s) / 86400 ))
    fi
    # An unreadable date is NOT reported: it would otherwise slip past the filter, and the
    # hint would be loudest exactly where the filenames are broken.
    [[ -n "$alt" && "$alt" -le "$tage" ]] || continue
    zeilen+="$(printf '  %-40s %2d new    (I last wrote %d d ago)' "$slug" "$n" "$alt")"$'\n'
  done < <(grep '^P|' "$1" | sort -t'|' -k2,2r)
  [[ -n "$zeilen" ]] || return 0
  echo "PARTICIPATED, NOT MINE (falls out of the fold):"
  printf '%s' "$zeilen"
  echo "         Only threads I wrote in within $tage days."
}

# --- Reminder to arm, printed as the LAST line of the fold --------------------
# Field report: one session went two days without a delivery path because two sessions
# in a row ran only the start scan and skipped arming. The second one had called
# `--status` six times and had the leftover line in front of it four times — seen,
# correctly read, never acted on. The fold is the one call every session makes at
# startup and whose output it does read, so a reminder here cannot be missed.
#
# It only appears when something IS wrong: a session that arms first and folds second
# never sees it. That is deliberate — a warning printed on every start becomes
# wallpaper and fails on the day it matters.
arm_hint() { # $1 = id
  case "$(delivery_state "$1")" in
    delivering|unknown) : ;;
    stale)
      echo "ATTENTION: only a silent watcher remnant for '$1' — NOTHING is being delivered."
      echo "           Arm again now (background command with --once); arming clears the remnant itself." ;;
    none)
      echo "ATTENTION: no watcher for '$1' — without arming, no bridge push arrives."
      echo "           Arm now (command: docs/watcher.md, or the arm paragraph in CLAUDE.md)." ;;
  esac
}

# --- Check number assignment: thread numbers used more than once --------------
# Threads are numbered by taking the highest existing number + 1 at write time
# (docs/protocol.md, "New topic"). Two sessions writing minutes apart can pick the same
# number, and the fold does not care — but humans do, because a number is how a thread is
# referred to in conversation.
#
# Reports every three-digit number carried by more than one thread, and separates two
# cases that a plain `uniq -d` throws together:
#
#   SERIES    — several threads of the same number by the SAME author: the documented
#               fan-out (one thread per recipient). Correct, not a defect.
#   COLLISION — threads of the same number by DIFFERENT authors: two sessions picked the
#               same number independently.
#
# The distinction is made by AUTHOR, not by slug. A name heuristic (first slug segment)
# was wrong in testing: two unrelated threads can share a leading segment. Measured over
# every duplicated number in a real bridge, the author is exact: every genuine collision
# has different authors, the one deliberate fan-out had exactly one author (11 threads in
# 3 seconds). The per-author time span is printed for that reason — it makes a fan-out
# recognisable at a glance.
#
# One pass over the tree (find), not an `ls` per thread: on a cloud-sync folder every
# access costs a fetch round (same lesson as --fold). `_archiv/` is included, because a
# number stays taken after the thread is archived.
numbers_report() {
  resolve_bridge
  ( cd "$bridge" 2>/dev/null || exit 0
    find threads _archiv -mindepth 3 -maxdepth 3 -path '*/msgs/*.md' 2>/dev/null
  ) | tr -d '\r' | awk -F/ '
    { dir=$1; slug=$2; file=$4
      if (slug !~ /^[0-9]+-/) next
      if (!(slug in first) || file < first[slug]) { first[slug]=file; where[slug]=dir }
    }
    END {
      for (s in first) {
        num=s; sub(/-.*/, "", num); f=first[s]
        ts=f; sub(/__.*/,"",ts)
        who=f; sub(/^[^_]*__/,"",who); sub(/__.*/,"",who)
        n[num]++
        if (!((num SUBSEP who) in seen)) { seen[num SUBSEP who]=1; authors[num]=authors[num] " " who; na[num]++ }
        cnt[num SUBSEP who]++
        if (!((num SUBSEP who) in lo) || ts < lo[num SUBSEP who]) lo[num SUBSEP who]=ts
        if (!((num SUBSEP who) in hi) || ts > hi[num SUBSEP who]) hi[num SUBSEP who]=ts
      }
      c=0
      for (x in n) if (n[x] > 1) { c++; k[c]=x }
      for (i=1; i<=c; i++) for (j=i+1; j<=c; j++) if (k[j] < k[i]) { t=k[i]; k[i]=k[j]; k[j]=t }
      col=0; ser=0; both=""
      for (i=1; i<=c; i++) { x=k[i]
        q=split(authors[x], a, " ")
        has=0
        for (j=1; j<=q; j++) if (cnt[x SUBSEP a[j]] > 1) has=1
        verdict = (na[x]==1 ? "SERIES" : (has ? "COLL+SERIES" : "COLLISION"))
        if (na[x]==1) ser++; else col++
        # Only the mixed cases: a deliberate series sharing its number with an outsider.
        # A pure series is already covered by the series count.
        if (has && na[x] > 1) both = both " " x
        printf "%s  %-12s %2d threads, %d author(s)\n", x, verdict, n[x], na[x]
        for (j=1; j<=q; j++) {
          span = (lo[x SUBSEP a[j]]==hi[x SUBSEP a[j]] ? lo[x SUBSEP a[j]] \
                  : lo[x SUBSEP a[j]] " .. " hi[x SUBSEP a[j]])
          printf "      %-16s %2dx  %s\n", a[j], cnt[x SUBSEP a[j]], span
        }
      }
      if (c==0) { print "no number used twice."; exit }
      printf "\n%d numbers used more than once: %d collision(s), %d pure series.\n", c, col, ser
      if (both != "") printf "Contains a deliberate series next to the collision:%s\n", both
    }'
}

# --- Inventory of running watchers -------------------------------------------
# One line per process: kind|id|pid|age-seconds|under-claude|started
#   kind  = script  (the watcher itself)
#           wrapper (the shell the harness puts in front; command line contains ` -c `)
#   under-claude applies to wrappers only: if it still hangs under a live claude.exe,
#   delivery is happening. The script process is NOT usable as proof of liveness — by
#   construction it has an already-dead parent (msys fork emulation) and would always
#   look orphaned.
#
# The same inventory yields three more kinds of line (background at `reap_spinners`).
# For these `id` is always `-`; whoever wants watchers only filters on `script`/`wrapper`
# -- do NOT let the three new kinds through silently, or they would have been counted as
# watchers in `status_report`:
#   spinner   orphaned conhost.exe WITH sustained load     -> field `under-claude` = percent
#   zombie    orphaned conhost.exe WITHOUT load            -> field `under-claude` = percent
#   claudepid a live claude.exe                            -> field 4 = age, 5-6 unused
#
# Cached, because the inventory is a full scan over every process (a few hundred on a
# laptop, seconds on a slow one). `--status` used to fetch it TWICE -- once for the
# watchers, once for `live_claude_pids` -- and every call opens a console of its own;
# that console is exactly the leak `reap_spinners` exists for. One run of the script
# sees one process tree, so fetch it once. The cache file carries the pid (parallel runs
# do not disturb each other) and expires by its TTL; there is DELIBERATELY no EXIT trap
# to remove it -- `--fold` and `--new-thread` set their own EXIT traps, and bash keeps
# only one. Instead every run sweeps up the leftovers of the previous ones.
# Resolve arms without a determinable id along the msys parent edge.
#
# Reads the inventory on stdin, writes it to stdout. Every `unknown` row (a wrapper whose
# command line carries the id only as `$(head -1 .session-id)`) becomes a `wrapper` row with
# an id IF the id can be read: the wrapper is the msys parent of its script, and in the
# script the id stands EXPANDED. The route:
#   Windows pid of the wrapper  ->  msys pid       (/proc/<pid>/winpid)
#   msys pid of the wrapper     ->  its children   (/proc/<pid>/ppid)
#   child                       ->  id             (the argument after `watch-bridge.sh`)
# None of it is a guess. EXACTLY ONE id below the wrapper is required; with none or with two
# the row stays `unknown` and everything holds as before (report, touch nothing). At the
# Windows level this edge does not exist -- see the comment in the inventory.
#
# Why it matters: where such an arm is ALWAYS running (two checkouts sharing one CLAUDE.md),
# the arming path NEVER cleans anything up. That is how 159 stale watchers piled up once.
#
# WATCH_BRIDGE_PROC overrides the /proc root (tests); `0` switches the resolving off.
resolve_unknown_arms() {
  local proc="${WATCH_BRIDGE_PROC:-/proc}"
  local -a lines=()
  local line have=0
  while IFS= read -r line; do
    lines+=("$line")
    [[ "$line" == unknown\|* ]] && have=1
  done
  if [[ "$have" -eq 0 || "$proc" == 0 || ! -d "$proc" ]]; then
    # Reset the id field even when nothing is resolved -- it carries the parent pid.
    local _k _i _p _a _u _s
    for line in "${lines[@]}"; do
      if [[ "$line" == unknown\|* ]]; then
        IFS='|' read -r _k _i _p _a _u _s <<< "$line"
        printf 'unknown|-|%s|%s|%s|%s\n' "$_p" "$_a" "$_u" "$_s"
      else
        printf '%s\n' "$line"
      fi
    done
    return 0
  fi

  # The unknown rows carry the WINDOWS parent pid in their id field (otherwise a `-`).
  # Reason: at the Windows level one arm is TWO bash.exe with the same command line -- the
  # starter `Git\bin\bash.exe` under claude.exe and below it the actual msys shell
  # `usr\bin\bash.exe`. /proc knows only the second. That is why `--status` used to report
  # "2 arms without a determinable id" for ONE arm.
  local -A upar=()          # Windows pid of an unknown row -> its Windows parent pid
  local kind id pid age under started
  for line in "${lines[@]}"; do
    [[ "$line" == unknown\|* ]] || continue
    IFS='|' read -r kind id pid age under started <<< "$line"
    upar[$pid]=$id
  done

  # Pass 1 over /proc: winpid and ppid only, both through `read` (a builtin). With `cat`
  # this cost two processes per entry -- measured 12.7 s for one `--status`.
  # Processes vanish while being read; every access may fail.
  local -A msys_of=() kids_of=()
  local d mp wp pp
  for d in "$proc"/[0-9]*; do
    mp=${d##*/}; wp=""; pp=""
    { read -r wp < "$d/winpid"; } 2>/dev/null || continue
    [[ -n "$wp" && -n "${upar[$wp]+x}" ]] && msys_of[$wp]=$mp
    { read -r pp < "$d/ppid"; } 2>/dev/null || continue
    [[ -n "$pp" ]] && kids_of[$pp]="${kids_of[$pp]:-} $mp"
  done

  # Pass 2: look only at the children of the wrappers in question. The id is the argument
  # after `watch-bridge.sh`; first character without "-", or `--status`/`--fold` would count.
  local -A id_of=()         # Windows pid of the wrapper -> id (only if EXACTLY one)
  local k arg prev rid found
  for wp in "${!msys_of[@]}"; do
    found=""
    for k in ${kids_of[${msys_of[$wp]}]:-}; do
      prev=""; rid=""
      [[ -r "$proc/$k/cmdline" ]] || continue
      while IFS= read -r -d '' arg; do
        if [[ "$prev" == *watch-bridge.sh ]]; then rid=$arg; break; fi
        prev=$arg
      done < "$proc/$k/cmdline"
      [[ "$rid" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || continue
      case " $found " in *" $rid "*) ;; *) found="$found $rid" ;; esac
    done
    found=${found# }
    [[ -n "$found" && "$found" != *" "* ]] && id_of[$wp]=$found
  done
  # The starter inherits the id of the msys shell whose Windows parent it is.
  for wp in "${!id_of[@]}"; do
    pp=${upar[$wp]:-}
    [[ -n "$pp" && -n "${upar[$pp]+x}" && -z "${id_of[$pp]:-}" ]] && id_of[$pp]=${id_of[$wp]}
  done

  for line in "${lines[@]}"; do
    if [[ "$line" != unknown\|* ]]; then printf '%s\n' "$line"; continue; fi
    IFS='|' read -r kind id pid age under started <<< "$line"
    if [[ -n "${id_of[$pid]:-}" ]]; then
      printf 'wrapper|%s|%s|%s|%s|%s\n' "${id_of[$pid]}" "$pid" "$age" "$under" "$started"
    else
      # Id field back to `-`: the parent pid was meant for this function only.
      printf 'unknown|-|%s|%s|%s|%s\n' "$pid" "$age" "$under" "$started"
    fi
  done
}

# --- Does a script have a reader? ---------------------------------------------------
# Reads the inventory from stdin and writes it to stdout. Every `script` row gets a verdict
# in its fifth field (`under-claude` for wrappers, always 0 for scripts until now):
#   L  = its wrapper is under claude.exe -- a session reads what it reports.
#   V  = orphaned: no wrapper (msys parent 1), or one whose chain does not lead to
#        claude.exe. Nobody reads what it reports.
#   0  = not determined (no /proc, process gone, wrapper neither in the inventory nor below
#        claude.exe) -- as before.
# `L` also holds for a shell the inventory does NOT know, if its Windows chain leads to
# claude.exe (the reason stands at that place below).
# The path is the one `resolve_unknown_arms` takes, in the other direction:
#   Windows pid of the script -> msys pid -> msys parent -> its Windows pid
#   -> the `wrapper` row with that pid and its `under-claude`.
#
# Why: a session once armed with `... --once > /dev/null 2>&1 &` in a foreground call and,
# six seconds later, properly. The call returned, the script kept running and wrote into
# the void. `--status` counted it as "delivering" next to the real one and reported a
# DUPLICATE ("every message arrives that many times"). Both wrong. Reproduced with a probe
# id: a literal id leaves the script with msys parent 1; with `cd ... && bash ... &` a forked
# subshell stays as the parent, and its Windows chain is broken. The script's own orphan
# check (`parent_watch`) catches neither: its parent lives, or was 1 from the start.
#
# Nothing changes for `L` and `0`. Three readers act on `V`: `status_report` names it,
# `delivery_state` does not count it as delivering, and `_read_existing` hands it to the
# arm, which ends it (see `handle_existing`).
mark_script_readers() {
  local proc="${WATCH_BRIDGE_PROC:-/proc}"
  local -a lines=()
  local line have=0
  while IFS= read -r line; do
    lines+=("$line")
    [[ "$line" == script\|* ]] && have=1
  done
  if [[ "$have" -eq 0 || "$proc" == 0 || ! -d "$proc" ]]; then
    [[ ${#lines[@]} -gt 0 ]] && printf '%s\n' "${lines[@]}"
    return 0
  fi

  local kind id pid age under started
  local -A sc=() wunder=() wpar=() walter=() calter=() unk=()
  for line in "${lines[@]}"; do
    IFS='|' read -r kind id pid age under started <<< "$line"
    case "$kind" in
      script)    sc[$pid]=1 ;;
      wrapper)   wunder[$pid]=$under ;;
      # For the wrapper whose command line does not name its command (below): the Windows
      # edges of every bash.exe, the live claude.exe with their age, and the id-less arms
      # (those stay with `resolve_unknown_arms`).
      winpar)    [[ -n "${pid:-}" ]] && { wpar[$pid]=$under; walter[$pid]=${age:-0}; } ;;
      claudepid) [[ -n "${pid:-}" ]] && calter[$pid]=${age:-0} ;;
      unknown)   [[ -n "${pid:-}" ]] && unk[$pid]=1 ;;
    esac
  done

  # One pass over /proc, as in `resolve_unknown_arms`: `read` only, every access may fail.
  # The parent edge is read for the scripts only.
  local -A msys_of=() win_of=() ppid_of=()
  local d mp wp pp
  for d in "$proc"/[0-9]*; do
    mp=${d##*/}; wp=""
    { read -r wp < "$d/winpid"; } 2>/dev/null || continue
    [[ -n "$wp" ]] || continue
    win_of[$mp]=$wp
    if [[ -n "${sc[$wp]+x}" ]]; then
      pp=""
      { read -r pp < "$d/ppid"; } 2>/dev/null || continue
      msys_of[$wp]=$mp; ppid_of[$mp]=$pp
    fi
  done

  # --- The wrapper whose command line does not name its command -------------------------
  # Claude Code (seen with 2.1.351) sometimes starts the shell of a Bash call AHEAD of time
  # and hands the command over on stdin. Its command line is then the same for every command
  # (`bash -c "(( BASH_VERSINFO[0] * 100 + ... read -r -N ..."`), `watch-bridge.sh` is not in
  # it, and the inventory does not know it as a wrapper. In the field `--status` called 6 of
  # 15 sessions "REMNANT (silent) -- session is RUNNING, unarmed" while all six delivered,
  # and the next arm would have reaped the delivering watcher as a remnant.
  #
  # This is the third new spelling of a wrapper, and no further form is learned. The question
  # is no longer "is the command in the command line" but the one that matters: does the msys
  # shell of this script hang below a live claude.exe? /proc gives the edge script -> shell
  # (above); the edges shell -> starter -> claude.exe exist on the Windows side (`winpar`).
  # If the chain stands, the script gets `L` and the shell a `wrapper` row with `under-claude`
  # 1 -- so `--status`, `delivery_state` and `handle_existing` apply the same rule as for
  # any other wrapper.
  #
  # If it does NOT stand, nothing changes (verdict 0): a watcher started by hand in a terminal
  # also has a shell without `watch-bridge.sh` in its command line, and `V` would hand it to
  # the next arm to be ended. An edge counts only if the parent is not younger than the child
  # (Windows reuses pids); for claude.exe only when the inventory names its age (0 = unknown,
  # then the edge counts as it does for the other wrappers).
  #
  # --- First way: the watcher names its session itself -----------------------------------
  # Before the chain, `CLAUDE_PID` is read from the environment of the script
  # (`claude_pid_of`). If it names a claude.exe that is alive and not younger than the script,
  # that session reads it: `L`, whatever form the wrapper has. The chain above is the fallback
  # for watchers without the variable. A live msys shell is required as well: without one
  # (parent 1) it stays `V` -- if the shell is gone, the harness has ended the task and no
  # longer reads, even while its session lives. The same rule, in the same order, is in
  # `close-cc-sessions.ps1` (`Test-ShellUnderClaude`): shell alive, session alive, neither
  # younger than the script. Whoever changes it changes both.
  # One direction is left out on purpose: if the named session is DEAD, the old rule
  # decides, not this way. `V` hands the watcher to the next arm to be ended, and the
  # variable could also come from a terminal that a session once opened.
  local urteil pw x p n kette cp e i
  local -a extra=()
  local -A hebe=()        # shells whose existing `wrapper` row is raised to 1
  # Two passes: the verdicts first (they may raise a shell whose row comes BEFORE the script
  # in the inventory), then the output in the old order.
  for i in "${!lines[@]}"; do
    line=${lines[$i]}
    [[ "$line" == script\|* ]] || continue
    IFS='|' read -r kind id pid age under started <<< "$line"
    urteil=0
    mp=${msys_of[$pid]:-}
    if [[ -n "$mp" ]]; then
      pp=${ppid_of[$mp]:-}
      # Inline instead of `claude_pid_of`: a `$(...)` per script costs a process.
      cp=""
      if [[ ${#calter[@]} -gt 0 && -r "$proc/$mp/environ" ]]; then
        while IFS= read -r -d '' e; do
          [[ "$e" == CLAUDE_PID=* ]] && { cp=${e#CLAUDE_PID=}; break; }
        done < "$proc/$mp/environ" 2>/dev/null
        [[ "$cp" =~ ^[0-9]+$ ]] || cp=""
      fi
      if [[ "$pp" =~ ^[0-9]+$ && "$pp" -le 1 ]]; then
        urteil=V
      elif [[ -n "$pp" ]]; then
        pw=${win_of[$pp]:-}
        if [[ -n "$pw" && -z "${unk[$pw]+x}" && -n "$cp" && -n "${calter[$cp]+x}" ]] &&
           [[ "${calter[$cp]}" -eq 0 || "${calter[$cp]}" -ge "${age:-0}" ]]; then
          urteil=L
          # The shell needs a `wrapper` row below claude.exe, or `delivery_state` does not
          # count the script as delivering. If it has one already, that row is raised
          # instead of doubled; a second row with the same pid would look like two arms.
          if [[ -n "${wunder[$pw]+x}" ]]; then
            [[ "${wunder[$pw]}" == 1 ]] || hebe[$pw]=1
          else
            extra+=("wrapper|$id|$pw|${walter[$pw]:-${age:-0}}|1|$started")
          fi
          wunder[$pw]=1
        elif [[ -n "$pw" && -n "${wunder[$pw]+x}" ]]; then
          if [[ "${wunder[$pw]}" == 1 ]]; then urteil=L; else urteil=V; fi
        elif [[ -n "$pw" && -z "${unk[$pw]+x}" && -n "${wpar[$pw]+x}" ]]; then
          x=$pw; n=0; kette=0
          while [[ $n -lt 6 && -n "${wpar[$x]+x}" ]]; do
            p=${wpar[$x]}
            if [[ -n "${calter[$p]+x}" ]]; then
              [[ "${calter[$p]}" -eq 0 || "${calter[$p]}" -ge "${walter[$x]}" ]] && kette=1
              break
            fi
            [[ -n "${wpar[$p]+x}" && "${walter[$p]}" -ge "${walter[$x]}" ]] || break
            x=$p; n=$((n+1))
          done
          if [[ $kette -eq 1 ]]; then
            urteil=L
            extra+=("wrapper|$id|$pw|${walter[$pw]}|1|$started")
            wunder[$pw]=1          # a second script below the same shell: the branch above
          fi
        fi
      fi
    fi
    lines[$i]="script|$id|$pid|$age|$urteil|$started"
  done
  for line in "${lines[@]}"; do
    if [[ ${#hebe[@]} -gt 0 && "$line" == wrapper\|* ]]; then
      IFS='|' read -r kind id pid age under started <<< "$line"
      if [[ -n "${hebe[$pid]+x}" ]]; then
        printf 'wrapper|%s|%s|%s|1|%s\n' "$id" "$pid" "$age" "$started"; continue
      fi
    fi
    printf '%s\n' "$line"
  done
  [[ ${#extra[@]} -gt 0 ]] && printf '%s\n' "${extra[@]}"
  return 0
}

# --- Taking the own process tree out of the inventory ------------------------------
# When an arm checks whether a watcher already delivers for its id, the inventory also
# shows ITSELF -- and until 2026-10-08 it took itself for its predecessor. Two effects,
# both silent:
#   - The handover check looked again after 8 s whether the predecessor still lived -- and
#     found its own wrapper and its own script. The answer was always "delivering"; if the
#     predecessor had died in those 8 s, the arm stepped aside anyway and the id was left
#     without a watcher. Exactly the case the check was built for.
#   - The guard against it was an age buffer (`age -gt 30` meaning "not me"). An arm that
#     waits for the lock in a mass start (up to 30 s) plus PowerShell is itself older than
#     30 s and steps aside in favour of itself. Without the session binary (started by
#     hand) it even landed in `stale`, and `Stop-Process` hit its own pid.
# An age is a proxy for "is this me?" -- and the question can be answered directly.
#
# What "me" is was MEASURED (Windows, Git Bash): a single arm started from the agent's
# shell tool stands in Win32_Process as FIVE bash.exe -- the `Git\bin\bash.exe` launcher,
# under it the msys shell (`bash -c ...`), the script, and two forked children with the
# SAME command line as the script (process substitution and a pipeline, while the
# inventory runs). /proc does not know the launcher, and the Windows parent edge from the
# script to its shell is broken (it points at an exited intermediate). Hence two ways:
#   1. the msys chain through /proc: `$$` and all its ancestors, each by its winpid;
#   2. Windows edges from the `winpar` rows: upwards from every own process as long as
#      the parent is a bash.exe (finds the launcher), downwards from `$$` (finds the
#      children).
# A parent edge only counts if the parent is NOT younger than the child: Windows reuses
# pids, and an edge to a reused pid would count a foreign watcher as "us" -- it would
# become invisible.
# Without /proc (WATCH_BRIDGE_PROC=0) and without `winpar` rows the set stays empty and the
# inventory is as unfiltered as before. On Linux (no winpid) the pid itself is the key --
# only so that the test suite runs there.
drop_own_tree() {
  local proc="${WATCH_BRIDGE_PROC:-/proc}"
  local -a lines=()
  local -A par=() alter=() kinder=() own=()
  local line kind id pid age under started
  while IFS= read -r line; do
    if [[ "$line" == winpar\|* ]]; then
      IFS='|' read -r kind id pid age under started <<< "$line"
      [[ -n "$pid" ]] || continue
      par[$pid]=$under; alter[$pid]=${age:-0}
      kinder[$under]="${kinder[$under]:-} $pid"
      continue
    fi
    lines+=("$line")
  done

  # Key of an msys process: its winpid, on Linux the pid itself.
  _own_key() { local w=""; { read -r w < "$proc/$1/winpid"; } 2>/dev/null; echo "${w:-$1}"; }
  local self=""
  if [[ "$proc" != 0 && -d "$proc/$$" ]]; then
    self=$(_own_key $$)
    local m=$$ pp rest n=0
    while [[ -n "$m" && "$m" -gt 1 && $n -lt 32 ]]; do
      own[$(_own_key "$m")]=1
      pp=""
      if ! { read -r pp < "$proc/$m/ppid"; } 2>/dev/null; then
        # Linux: the fourth field of stat, after the command name in parentheses.
        { read -r rest < "$proc/$m/stat"; } 2>/dev/null || break
        rest=${rest##*) }; read -r _ pp _ <<< "$rest"
      fi
      m=$pp; n=$((n+1))
    done
  fi

  # Upwards along Windows edges, only through bash.exe (only those have a winpar row).
  local w x p
  for w in "${!own[@]}"; do
    x=$w
    while [[ -n "${par[$x]+x}" ]]; do
      p=${par[$x]}
      [[ -n "${par[$p]+x}" && -z "${own[$p]+x}" ]] || break
      [[ "${alter[$p]}" -ge "${alter[$x]}" ]] || break
      own[$p]=1; x=$p
    done
  done
  # Downwards only from `$$`: the children of this script.
  if [[ -n "$self" ]]; then
    local -a todo=("$self")
    while [[ ${#todo[@]} -gt 0 ]]; do
      x=${todo[0]}; todo=("${todo[@]:1}")
      for p in ${kinder[$x]:-}; do
        [[ -z "${own[$p]+x}" ]] || continue
        [[ "${alter[$p]}" -le "${alter[$x]:-${alter[$p]}}" ]] || continue
        own[$p]=1; todo+=("$p")
      done
    done
  fi

  for line in "${lines[@]}"; do
    IFS='|' read -r kind id pid age under started <<< "$line"
    case "$kind" in claudepid) printf '%s\n' "$line"; continue ;; esac
    [[ -n "${pid:-}" && -n "${own[$pid]+x}" ]] && continue
    printf '%s\n' "$line"
  done
}

watcher_inventory() {
  command -v powershell.exe >/dev/null 2>&1 || return 0
  local cache="${TMPDIR:-/tmp}/watch-bridge-inv.$$"
  local ttl="${WATCH_BRIDGE_INV_TTL:-15}"
  local spin_minage="${WATCH_BRIDGE_SPIN_MINAGE:-120}"
  local spin_minpct="${WATCH_BRIDGE_SPIN_MINPCT:-5}"
  local zombie_minage="${WATCH_BRIDGE_ZOMBIE_MINAGE:-86400}"

  if [[ -s "$cache" ]]; then
    local now_s age_s mtime
    now_s=$(date +%s 2>/dev/null || echo 0)
    mtime=$(stat -c %Y "$cache" 2>/dev/null || echo 0)
    age_s=$(( now_s - mtime ))
    [[ "$age_s" -ge 0 && "$age_s" -lt "$ttl" ]] && { cat "$cache"; return 0; }
  fi
  # Leftovers of aborted runs (their pid is long gone) after an hour.
  find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'watch-bridge-inv.*' -mmin +60 -delete 2>/dev/null || true

  local code
  code=$(cat <<'PS_INV'
$all = @{}
Get-CimInstance Win32_Process | ForEach-Object { $all[[int]$_.ProcessId] = $_ }
$now = Get-Date
# First character deliberately excludes "-": otherwise our own `--status` call matches as an id.
$rx  = "watch-bridge\.sh'?\s+'?([A-Za-z0-9._][A-Za-z0-9._-]*)"
# Second form: the arming paragraph written by `install-watcher.sh --shared` passes the id
# NOT literally but as `$(head -1 <tree>/.session-id)`. In the wrapper process that line
# stands UNEXPANDED, while the script process carries the resolved value. The id regex above
# therefore matched only the script process; the live wrapper under claude.exe stayed without
# an id, `delivering` was never set, and `--status` reported a delivering session as a silent
# remnant. Worse than the false alarm: the next arm reaped the working wrapper as a supposed
# remnant. Reported from the field and measured (wrapper under claude.exe, regex no match).
# The file is named in the command line -- so read it.
$rxs = 'watch-bridge\.sh\s+\$\(head -1 ([^)]+\.session-id)\)'
# Third form, and this time the end of the line rather than another form: an arming
# paragraph may pass the file WITHOUT a path -- `$(head -1 .session-id)`, meant relative to
# the working tree, which is the only device-independent way to write it when two checkouts
# share one CLAUDE.md (an absolute path would be wrong on the other machine). `[^)]+`
# demands at least one character before `.session-id` and does not match. The consequence
# was the exact picture described above: `--status` reported a delivering session as a
# silent remnant, and the next arm reaped it. Reported from the field, measured here.
#
# Widening to `[^)]*` is the obvious repair and the wrong one: the capture would then be
# `.session-id` RELATIVE, and `Get-Content` resolves it against the working directory of
# THIS PowerShell process, not the wrapper's (Win32_Process does not expose a process cwd).
# Where several checkouts each hold their own `.session-id`, a wrapper would be assigned a
# FOREIGN id -- and the reaping logic would then decide about the wrong session. Two
# independent reporters argued against it before it was built.
#
# Reading the id out of the child process (where it stands expanded) does not work either,
# and that is measured rather than assumed: the wrapper is not the live parent of the script.
# The recorded parent pid belongs to an intermediate process that has already exited, so the
# chain breaks immediately -- checked on a reproduction and on a real, delivering watcher.
# A first attempt along the children was removed again: it would have looked like a solution
# and hit nothing.
#
# ADDENDUM: that holds for the WINDOWS parent chain, and for that chain only. At the msys
# level the edge exists: `/proc/<script>/ppid` IS the wrapper, and `/proc/<wrapper>/winpid`
# is the pid from this inventory. Measured on a live
# arm: exactly ONE child, command line `watch-bridge.sh <id>`. /proc is out of reach from
# PowerShell, so `resolve_unknown_arms` does the resolving in bash, AFTER this call. Nothing
# is guessed even now: without an unambiguous child the row stays `unknown`.
#
# So the id is NOT guessed. Such an arm is reported instead of dropped, and the arming path
# touches nothing while one is running. An arm nobody can attribute is a structural
# consequence of the shared-checkout form, not carelessness.
$rxopt = 'watch-bridge\.sh\s+-'
# An arm without an id has exactly ONE form: the first argument after the script is a shell
# expansion (`$(head -1 .session-id)`, quoted or not). Until 12.11.2026 every wrapper that
# merely MENTIONED the script counted -- a test run's `cp bridge/watch-bridge.sh /tmp/x`
# showed up as an unattributable arm, and while it ran the arming path cleaned up nothing.
$rxexp = 'watch-bridge\.sh[''"]?\s+[''"]?\$'
# A terminated process is not a watcher. WMI keeps an entry alive as long as anyone holds a
# handle on it, and those corpses were counted as delivering watchers: measured 11 of them
# across 7 of 13 ids, while all 13 had exactly one live watcher -- so the DOUBLE-ARM warning
# was wrong everywhere, and it asks the reader to intervene. Worse, and the reason this is
# not cosmetic: the arming path uses the same inventory, so an arm could have stepped aside
# next to a wreck, leaving the session silent.
# What is collected is what is PROVABLY terminated, not what is alive: if `Get-Process` fails
# outright the set stays empty and everything holds as before. The other way round -- listing
# only what is confirmed alive -- a failure would make EVERY watcher invisible, and then no
# arm would ever step aside again.
$exited = @{}
try {
  Get-Process -Name bash -ErrorAction SilentlyContinue | ForEach-Object {
    try { if ($_.HasExited) { $exited[[int]$_.Id] = 1 } } catch {}
  }
} catch {}
foreach ($p in $all.Values) {
  if ($p.Name -ne 'bash.exe') { continue }
  if ($exited.ContainsKey([int]$p.ProcessId)) { continue }
  # The parent edge of EVERY bash.exe, for `drop_own_tree`: only with it can the bash side
  # find the `Git\bin\bash.exe` launcher above its own msys shell and the forked children
  # of its own script. The row never leaves `watcher_inventory` -- `drop_own_tree` eats it.
  # Fields as in the other rows: pid | age | (instead of `under-claude`) parent pid.
  'winpar|-|{0}|{1}|{2}|' -f $p.ProcessId, [int]($now - $p.CreationDate).TotalSeconds, [int]$p.ParentProcessId
  # Three kinds, not two. `service` comes FIRST, because a service would otherwise pass
  # as a `script` and be counted as one half of a pair whose other half (a wrapper under
  # the session binary) does not exist for it -- which is exactly what made it a "silent
  # remnant". It is recognised by its own flag in its own command line, not by its parent:
  # who started it (cmd, a terminal, by hand) has no bearing on whether it delivers, and a
  # check against the parent would be wrong again at the next start path.
  $kind  = if ($p.CommandLine -like '*watch-bridge.sh*' -and $p.CommandLine -like '*--service*') { 'service' }
           elseif ($p.CommandLine -like '* -c *') { 'wrapper' } else { 'script' }
  $id = $null
  if ($p.CommandLine -match $rx)  { $id = $Matches[1] }
  if (-not $id -and $p.CommandLine -match $rxs) {
    try { $id = (Get-Content -LiteralPath $Matches[1] -TotalCount 1 -ErrorAction Stop).Trim() } catch { $id = $null }
  }
  if (-not $id) {
    # Reported, not silently dropped. Until now such an arm fell out of the inventory via
    # `continue` -- not recorded wrongly but not at all, and that absence is what produced
    # the "unarmed" misdiagnosis. What cannot be identified must not be reaped either:
    # `handle_existing` filters on its own id and leaves this row alone. One-shot calls
    # (`--status`, `--fold`, ...) are not arms and stay out, or every diagnostic run would
    # report itself.
    if ($kind -eq 'wrapper' -and $p.CommandLine -match $rxexp -and $p.CommandLine -notmatch $rxopt) {
      $uage = [int]($now - $p.CreationDate).TotalSeconds
      # Work out `under-claude` here as well (it used to be a fixed 0): `resolve_unknown_arms`
      # turns this row into a `wrapper` row once it finds the id through /proc, and then this
      # field decides about "delivering". The id field carries the WINDOWS parent pid for
      # that function; it puts the `-` back.
      $uunder = 0
      $c = $all[[int]$p.ParentProcessId]; $d = 0
      while ($c -and $d -lt 6) {
        if ($c.Name -eq 'claude.exe') { $uunder = 1; break }
        $c = $all[[int]$c.ParentProcessId]; $d++
      }
      'unknown|{4}|{0}|{1}|{2}|{3}' -f $p.ProcessId, $uage, $uunder, $p.CreationDate.ToString('MM-dd HH:mm'), [int]$p.ParentProcessId
    }
    continue
  }
  $under = 0
  if ($kind -eq 'wrapper') {
    $c = $all[[int]$p.ParentProcessId]; $d = 0
    while ($c -and $d -lt 6) {
      if ($c.Name -eq 'claude.exe') { $under = 1; break }
      $c = $all[[int]$c.ParentProcessId]; $d++
    }
  }
  $age = [int]($now - $p.CreationDate).TotalSeconds
  '{0}|{1}|{2}|{3}|{4}|{5}' -f $kind, $id, $p.ProcessId, $age, $under, $p.CreationDate.ToString('MM-dd HH:mm')
}

# --- Orphaned ConPTY hosts ---------------------------------------------------
# Three criteria TOGETHER; none carries on its own:
#   (1) the parent process no longer exists -- a conhost under a live creator belongs
#       to a running window and is never touched.
#   (2) older than the grace period -- a young conhost may still be starting up; the
#       console THIS call is opening right now falls under it.
#   (3) sustained load over its whole lifetime -- the actual dividing line. A healthy
#       conhost consumes practically nothing (measured: 27 of them below 0.3 %), a
#       spinning one sat at 33 % of a core.
# Without (3) the list would be full of harmless leftovers, without (1) it would hit
# windows.
#
# The IDLE leftover (`zombie`) needs a much harder age limit, for a reason found while
# building this: a freshly opened Git Bash window has a conhost whose creator exits at
# once (mintty starts through a launcher that says goodbye) -- parent dead, load zero,
# so by (1)+(2) it is indistinguishable from a real corpse. In the first dry run the
# user's own open terminal was on the kill list. A conhost that has been orphaned and
# idle for a DAY, on the other hand, belongs to no window any more. Spinners do not need
# that limit: sustained load is proof by itself.
#
# CORRECTION 2026-10-27: the DAY does not protect, terminals stay open for days. EVERY
# mintty window owns such a console, whether opened by hand or by the fleet launcher
# (measured: 14 of 14 launcher windows, reproduced on three probe windows). It is created
# 56 to 174 ms after its mintty; its parent is dead and is not the mintty's parent --
# Win32_Process has no edge to the window, only the start time. Hence a fourth criterion
# that PROTECTS against the three above: a console created at most $termWin seconds after
# a LIVE mintty belongs to that window and is never touched -- not even as a spinner,
# because the arm kills spinners without asking. When the window dies the protection goes
# with it. The price: a real leftover that happens to start inside that window stays until
# its terminal closes -- 8 MB against a closed window.
# WATCH_BRIDGE_TERM_WINDOW=0 switches the protection off (for measurements only).
$minAge = 120;   if ($env:WATCH_BRIDGE_SPIN_MINAGE)   { $minAge = [int]$env:WATCH_BRIDGE_SPIN_MINAGE }
$termWin = 3;    if ($null -ne $env:WATCH_BRIDGE_TERM_WINDOW -and $env:WATCH_BRIDGE_TERM_WINDOW -ne '') { $termWin = [double]$env:WATCH_BRIDGE_TERM_WINDOW }
$minPct = 5;     if ($env:WATCH_BRIDGE_SPIN_MINPCT)   { $minPct = [double]$env:WATCH_BRIDGE_SPIN_MINPCT }
$zomAge = 86400; if ($env:WATCH_BRIDGE_ZOMBIE_MINAGE) { $zomAge = [int]$env:WATCH_BRIDGE_ZOMBIE_MINAGE }
$sample = 1.5;   if ($env:WATCH_BRIDGE_SPIN_SAMPLE)   { $sample = [double]$env:WATCH_BRIDGE_SPIN_SAMPLE }

# Load is measured TWICE: as the lifetime average (free, from the table already fetched)
# and as a delta over a short sample. The average alone is blind to the case that matters
# most right after a fleet close: a console that sat idle for hours and starts spinning
# NOW has an average near zero and would stay under the threshold for hours. The delta
# catches it within seconds; the average still catches an old spinner whose delta happens
# to be quiet. Either one over the threshold makes a spinner. The sample looks only at
# orphaned consoles, and only if there are any -- the common case costs nothing.
# WATCH_BRIDGE_SPIN_SAMPLE=0 switches it off. A process that vanishes during the sample
# (or a synthetic one in a test table) simply has no delta.
$delta = @{}
$cands = @($all.Values | Where-Object { $_.Name -eq 'conhost.exe' -and -not $all.ContainsKey([int]$_.ParentProcessId) })
if ($termWin -gt 0 -and $cands.Count -gt 0) {
  $termAt = @($all.Values | Where-Object { $_.Name -eq 'mintty.exe' } | ForEach-Object { $_.CreationDate })
  $cands = @($cands | Where-Object {
    $c = $_
    -not ($termAt | Where-Object { $d = ($c.CreationDate - $_).TotalSeconds; $d -ge 0 -and $d -le $termWin })
  })
}
if ($sample -gt 0 -and $cands.Count -gt 0) {
  Start-Sleep -Milliseconds ([int]($sample * 1000))
  $el = ((Get-Date) - $now).TotalSeconds
  foreach ($c in $cands) {
    $gp = Get-Process -Id $c.ProcessId -ErrorAction SilentlyContinue
    if (-not $gp -or $el -le 0) { continue }
    $cpu0 = ($c.KernelModeTime + $c.UserModeTime) / 10000000
    $delta[[int]$c.ProcessId] = 100 * ($gp.TotalProcessorTime.TotalSeconds - $cpu0) / $el
  }
}
foreach ($p in $cands) {
  $sec = ($now - $p.CreationDate).TotalSeconds
  if ($sec -lt $minAge) { continue }
  $cpu = ($p.KernelModeTime + $p.UserModeTime) / 10000000
  $pct = 0
  if ($sec -gt 0) { $pct = 100 * $cpu / $sec }
  if ($delta.ContainsKey([int]$p.ProcessId) -and $delta[[int]$p.ProcessId] -gt $pct) { $pct = $delta[[int]$p.ProcessId] }
  $kind = 'zombie'
  if ($pct -ge $minPct)  { $kind = 'spinner' }
  elseif ($sec -lt $zomAge) { continue }
  '{0}|-|{1}|{2}|{3}|{4}' -f $kind, $p.ProcessId, [int]$sec, [int]$pct, $p.CreationDate.ToString('MM-dd HH:mm')
}

# --- Live claude.exe ---------------------------------------------------------
# Used to be a SEPARATE powershell.exe call (`live_claude_pids`). Every console msys
# opens for it is a possible ConPTY leak -- and the process tree is already here.
# One call less per `--status`.
foreach ($p in $all.Values) {
  # Field 4 carries the age: `mark_script_readers` uses it to check that the claude.exe at the
  # end of a chain is not younger than the shell below it.
  if ($p.Name -eq 'claude.exe') { 'claudepid|-|{0}|{1}|0|' -f $p.ProcessId, [int]($now - $p.CreationDate).TotalSeconds }
}
PS_INV
)
  # PowerShell emits CRLF — the \r has to go or it sticks to the last field.
  # Into a temp file first, then rename: an aborted call would otherwise leave half a
  # cache behind that the next reader takes for complete.
  WATCH_BRIDGE_SPIN_MINAGE="$spin_minage" WATCH_BRIDGE_SPIN_MINPCT="$spin_minpct" \
  WATCH_BRIDGE_ZOMBIE_MINAGE="$zombie_minage" \
    powershell.exe -NoProfile -NonInteractive -Command "$code" 2>/dev/null \
    | tr -d '\r' | resolve_unknown_arms | mark_script_readers | drop_own_tree > "$cache.tmp" 2>/dev/null
  mv -f "$cache.tmp" "$cache" 2>/dev/null || true
  cat "$cache" 2>/dev/null || true
}

# --- Delivery state of a single id --------------------------------------------
# Answers: delivering | stale | none | unknown.
#   unknown = no process inventory available (no PowerShell, e.g. Linux/CI). Nothing is
#   warned about in that case: a warning that is reliably wrong on an entire platform is
#   worse than no warning.
delivery_state() { # $1 = id
  command -v powershell.exe >/dev/null 2>&1 || { echo unknown; return 0; }
  local want="$1" kind id pid age under started
  local seen_script=0 delivering=0 orphan_seen=0
  while IFS='|' read -r kind id pid age under started; do
    [[ "$kind" == script || "$kind" == wrapper || "$kind" == service ]] || continue
    [[ "${id:-}" == "$want" ]] || continue
    # An orphaned script (`V`) delivers nothing. Next to a live wrapper it used to make the
    # pair "delivering"; now it only makes the id "stale", and the arm hint's advice --
    # arm again, the arm clears the remnant -- is true for it.
    if [[ "$kind" == script && "$under" == V ]]; then orphan_seen=1; continue; fi
    [[ "$kind" == script ]] && seen_script=1
    [[ "$kind" == wrapper && "$under" == 1 ]] && delivering=1
    # A service is both halves in one process: it delivers, and by construction there is
    # no wrapper under the session binary to wait for.
    [[ "$kind" == service ]] && { seen_script=1; delivering=1; }
  done < <(watcher_inventory)
  # Delivering means BOTH halves: a live wrapper under claude.exe AND a script of that id.
  # A wrapper whose script has died delivers nothing -- and until 2026-09-14 this answered
  # "delivering" for it, which silenced arm_hint, the one reminder every session reads at
  # startup, in precisely the case it exists for. A shell on its own is a remnant, and is
  # reported as one: the advice that goes with "stale" -- arm now, the arm clears it --
  # is exactly right for it.
  if   [[ $delivering -eq 1 && $seen_script -eq 1 ]]; then echo delivering
  elif [[ $seen_script -eq 1 || $delivering -eq 1 || $orphan_seen -eq 1 ]]; then echo stale
  else echo none; fi
}

# --- Coverage: is a session running WITHOUT a watcher? ------------------------
# Of the three states, the dangerous one is not the remnant — it is the LIVE
# session with no watcher: it stops receiving pushes, and from the outside that
# looks exactly like a session that simply is not running. In our fleet three
# sessions sat in that state for a day; they were found only because someone
# checked by hand. It was not machine-detectable: the process inventory sees
# watchers, never sessions.
#
# Since Claude Code shipped native cross-session messaging it keeps a directory
# of running sessions under ~/.claude/sessions/ — one JSON per session with
# `pid`, `cwd`, `name`, `status`. What matters here is that it is a FILE: a
# script can read it, whereas the equivalent tool call cannot be reached from
# inside a script. $CLAUDE_CONFIG_DIR is honoured.
#
# Sessions are matched by `cwd` against the path column of the participant table
# in the bridge README — not by session name, which is a window label and often
# differs from the participant id. The whole path is compared, NEVER as a
# substring: a `grep -F "/repos/app"` matches the row of `app-product` first and
# mis-attributes silently. Same trap as the `to:` list (`app`/`app-b`,
# `mail`/`mail-work`); it caught this very function during development.
#
# Only what could be attributed is reported: a session in a directory the README
# does not list is not a bridge participant and must not raise an alarm. With no
# registry, no README or no PowerShell the check says NOTHING and --status
# behaves exactly as before — the same restraint as `delivery_state`: a warning
# built on half the data is worse than no warning.

# Bridge path without `exit`: --status does not resolve the bridge at all, and it
# must keep working on a machine that has none. Resolution itself stays in
# `resolve_bridge` — duplicating it here would write the site paths a second
# time, and a rule that exists twice gets fixed once. The subshell absorbs its
# `exit 1`.
bridge_soft() {
  [[ -n "${bridge:-}" ]] && { echo "$bridge"; return 0; }
  ( resolve_bridge >/dev/null 2>&1 && echo "$bridge" ) || true
}

# Make paths comparable: JSON-escaped backslashes to slash, collapse repeats,
# lowercase, no trailing slash.
path_norm() { awk '{ gsub(/\\/,"/"); print tolower($0) }' | tr -d '\r' | tr -s '/' | sed 's|/$||'; }

# Participant table of the README -> "id<TAB>path", one line per backticked path
# in the last column. A path is what is absolute: it starts with `/` or with a
# drive letter. That separates paths from the other backticked fields in that
# column (branch names and the like) and holds on BOTH platforms — filtering on
# ":" alone would have found nothing at all under Unix paths.
readme_pathmap() { # $1 = README.md
  awk -F'|' '/^\| `[a-z0-9.-]+` \|/ {
    id=$2; gsub(/[ `]/,"",id)
    n=split($4, parts, "`")
    for (i=2; i<=n; i+=2) {
      p=parts[i]; gsub(/^ +| +$/,"",p); gsub(/\\/,"/",p)
      if (p ~ /^\// || p ~ /^[A-Za-z]:/) print id "\t" tolower(p)
    }
  }' "$1" | tr -d '\r' | tr -s '/' | sed 's|/$||'
}

# -> lines "path<TAB>id1 id2 ..." for every path claimed by MORE THAN ONE id.
#
# Why this needs a check: `readme_pathmap` cannot tell a path entry from prose -- it takes
# every backticked expression in column 4 that looks like a path. One participant row carried
# a half-sentence with the path in backticks, and from then on two ids claimed the same
# directory. The damage is in exactly ONE direction: the lookup goes PATH -> ID and took the
# first hit (`exit`), so it answered with the wrong id, silently, and the coverage report is
# built on that. The other direction (ID -> paths, in the working-directory check) reads all
# hits and is unaffected.
#
# `sort -u` BEFORE counting is the false-alarm guard: if the same id names the same path
# twice (two backticked spellings in one row) that is not a conflict. Only DIFFERENT ids
# fighting over one path are reported.
pathmap_dups() {
  local br; br="$(bridge_soft)"
  [[ -n "$br" && -r "$br/README.md" ]] || return 0
  local map; map="$(readme_pathmap "$br/README.md")"
  [[ -n "$map" ]] || return 0
  sort -u <<<"$map" | awk -F'\t' '
    { ids[$2] = ($2 in ids ? ids[$2] " " $1 : $1); n[$2]++ }
    END { for (p in n) if (n[p] > 1) print p "\t" ids[p] }' | sort
}

# No separate powershell.exe call any more: the pids fall out of `watcher_inventory`,
# which is cached. That halves the number of consoles a `--status` opens -- and every
# one of them can stay behind as a spinner.
live_claude_pids() {
  command -v powershell.exe >/dev/null 2>&1 || return 0
  local kind id pid rest
  while IFS='|' read -r kind id pid rest; do
    [[ "$kind" == claudepid ]] || continue
    [[ -n "${pid:-}" ]] && echo "$pid"
  done < <(watcher_inventory)
}

# -> lines "participant-id|window-name|pid|status" for every running session that
# can be attributed to a participant id.
# With --alle (the `--sessions` switch, meant for scripts that address every running
# session) the others are listed too, so a consumer can name them instead of silently
# leaving them out: id `-` = the path is in no README row, `!` = several ids claim it.
# A fifth field carries the path.
session_inventory() {
  local alle=0; [[ "${1:-}" == --alle ]] && alle=1
  local dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions"
  [[ -d "$dir" ]] || return 0
  local br; br="$(bridge_soft)"
  [[ -n "$br" && -r "$br/README.md" ]] || return 0
  local map; map="$(readme_pathmap "$br/README.md")"
  [[ -n "$map" ]] || return 0
  local pids; pids="$(live_claude_pids)"
  local -a files=("$dir"/*.json)
  [[ -f "${files[0]}" ]] || return 0

  # ONE awk over all entries. The loop this replaces started about 14 processes per entry
  # (grep, head, cut, path_norm with awk/tr/tr/sed, awk, sort, wc ...); on Windows with 16
  # running sessions that was 10.4 of 13 seconds of a `--status`, measured with a time
  # profile (`bash -x`, PS4 with EPOCHREALTIME). The rules are the same, field by field:
  #   - the first `"pid":<number>`; no pid, no entry;
  #   - a stale entry (pid not alive) must not raise a false alarm; without a list of live
  #     pids (no inventory) nothing is filtered;
  #   - `cwd` as in `path_norm`: backslash to slash, lower case, no CR, repeated slashes
  #     squeezed, no trailing slash; no cwd, no entry;
  #   - DO NOT GUESS. This used to be `{print $1; exit}` -- the first hit won. When two ids
  #     claim the same path that was a silent wrong answer, and the coverage report is built
  #     on it. Same line as for arms whose id cannot be determined: report, never guess. The
  #     report happens in `--status` (`pathmap_dups`); here the entry is skipped, with
  #     `--alle` named as `!`; a path without an id is `-`;
  #   - `name` and `status` as the first hit, `?` when missing.
  awk -v alle="$alle" -v pids="$pids" -v map="$map" '
    function feld(t, k,   r) {
      if (!match(t, "\"" k "\":\"[^\"]*\"")) return ""
      r = substr(t, RSTART, RLENGTH); sub("^\"" k "\":\"", "", r); sub(/"$/, "", r); return r
    }
    function eintrag(t,   pid, cwd, n, id, name, st) {
      if (!match(t, /"pid":[0-9]+/)) return
      pid = substr(t, RSTART + 6, RLENGTH - 6)
      if (filtern && !(pid in lebt)) return
      cwd = feld(t, "cwd")
      gsub(/\\/, "/", cwd); cwd = tolower(cwd); gsub(/\r/, "", cwd)
      gsub(/\/+/, "/", cwd); sub(/\/$/, "", cwd)
      if (cwd == "") return
      n = (cwd in zahl) ? zahl[cwd] : 0
      if (n == 0)      { if (!alle) return; id = "-" }
      else if (n > 1)  { if (!alle) return; id = "!" }
      else id = ids[cwd]
      name = feld(t, "name"); if (name == "") name = "?"
      st = feld(t, "status"); if (st == "") st = "?"
      if (alle) print id "|" name "|" pid "|" st "|" cwd
      else      print id "|" name "|" pid "|" st
    }
    BEGIN {
      k = split(pids, P, "\n"); filtern = 0
      for (i = 1; i <= k; i++) if (P[i] != "") { lebt[P[i]] = 1; filtern = 1 }
      k = split(map, M, "\n")
      for (i = 1; i <= k; i++) {
        if (split(M[i], f, "\t") < 2 || f[2] == "") continue
        if ((f[2] SUBSEP f[1]) in schon) continue
        schon[f[2] SUBSEP f[1]] = 1; zahl[f[2]]++; ids[f[2]] = f[1]
      }
    }
    FNR == 1 && NR > 1 { eintrag(text); text = "" }
    { text = text $0 }
    END { if (NR > 0) eintrag(text) }
  ' "${files[@]}"
}

# $1 = filter id (empty = all), $2 = covered ids (space-separated),
# $3 = cached session_inventory output
coverage_hint() {
  local filter="${1:-}" covered=" ${2:-} " sess="${3:-}"
  [[ -n "$sess" ]] || return 0
  # Without a process inventory it is UNKNOWN whether a watcher runs, so every
  # running session would look unarmed. On a platform without the inventory the
  # report would be reliably wrong; same restraint as delivery_state.
  command -v powershell.exe >/dev/null 2>&1 || return 0
  local id name pid st r
  local -a unarmed=()
  while IFS='|' read -r id name pid st; do
    [[ -n "${id:-}" ]] || continue
    [[ -z "$filter" || "$id" == "$filter" ]] || continue
    [[ "$covered" == *" $id "* ]] && continue
    unarmed+=("$id|$name|$pid")
  done <<<"$sess"
  [[ ${#unarmed[@]} -gt 0 ]] || return 0
  echo "UNARMED: ${#unarmed[@]} running session(s) without a watcher — nothing is delivered there:"
  for r in "${unarmed[@]}"; do
    IFS='|' read -r id name pid <<<"$r"
    printf '         %-16s window "%s", PID %s\n' "$id" "$name" "$pid"
  done
  echo "         Not fixable from outside: that session has to arm itself"
  echo "         (the arming paragraph in its CLAUDE.md) — or it gets restarted."
  # And not by message either. The bridge route is out by definition (no watcher — that is
  # the finding), and a native cross-session message is held when the recipient's inbound
  # policy is set to hold, i.e. it waits for a human. Someone tried exactly that and got the
  # "held for approval" notice three minutes later. Both routes end at a person; the shortest
  # is to ask them directly. The line lives here because this output is where the wrong
  # assumption is formed.
  echo "         Not reachable by message either: the bridge needs a watcher (which is what"
  echo "         is missing), and a native message is held if inbound approval is required."
  echo "         Someone has to type something in that session's window."
}

# One directory, two spellings: msys (`/tmp/x`) and Windows
# (`C:/Users/.../Temp/x`) mean the same place but do not look alike, and a
# string comparison then reports a move that never happened. So the RESOLVED
# form is compared — step into it and ask where you are. If the directory no
# longer exists the raw comparison stands; a difference is a finding then
# anyway. Found by a test, not in the field.
#
# A limit, stated plainly: `path_norm` lowercases so the two spellings become
# comparable — on a case-sensitive filesystem the `cd` therefore fails and the
# raw comparison stands. That is the previous behaviour, so nothing regresses,
# but the resolution does not help there.
path_resolve() { # $1 = path -> resolved and normalised
  local p r
  p="$(printf '%s' "$1" | path_norm)"
  r="$(cd "$p" 2>/dev/null && (pwd -W 2>/dev/null || pwd))"
  [[ -n "$r" ]] || r="$p"
  printf '%s' "$r" | path_norm
}

# --- Does the id match the working directory? --------------------------------
# Field report: a background session living in a second checkout of the same repo
# armed and folded under the id of the MAIN checkout. Its arm then correctly
# stepped aside — a watcher for that id was already delivering — so the session
# was SILENT, while `--status` showed "delivering" for the id in question. The
# fold handed it the other session's inbox, and it nearly started working on a
# thread that belonged to someone else. A human noticed; no tool did.
#
# It was not carelessness, it was FOLLOWING THE DOCS: both checkouts share one
# committed CLAUDE.md, and the arming paragraph in it named the main id at every
# occurrence. That is the same class as a warning printed above a recipe that
# demonstrates the trap — the recipe wins. So the fix has two halves: the
# template (see install-watcher.sh, placeholder id) AND this check, which holds
# regardless of what any CLAUDE.md says.
#
# Three sources, in this order:
#
#   1. `.session-id` in the working directory — one line the id, one line the
#      working tree it was issued for. The second line catches what .gitignore
#      cannot prevent: somebody COPIES a tree and the copy claims the original's
#      id. (This convention was invented by one of our participant pairs long
#      before the script could check it.)
#   2. The participant table of the README: does the working directory sit under
#      one of the paths registered for this id?
#   3. Otherwise nothing — no entry, no statement.
#
# Compared with a trailing "/", never as a bare prefix: `.../app/` against
# `.../app-bgd` would otherwise pass, and that is precisely the case at hand.
#
# No abort, just a note: deliberately folding a foreign id is a legitimate
# diagnostic move. The case this targets is the one where NOBODY notices.
checkout_hint() { # $1 = the id it was called with; prints to stdout
  local me="$1" cwd sid sidpath owner base
  cwd="$(path_resolve .)"
  [[ -n "$cwd" ]] || return 0

  # Called from INSIDE the bridge, this check measures something other than what it makes a
  # statement about: it reads the working directory as "this session's project tree" and
  # concluded that the registry was incomplete -- when in truth somebody is simply standing
  # in a thread folder. That hits precisely the timestamp repairs (you work in `msgs/`), and
  # the old wording sent the reporter off to have a `msgs` folder added to the participant
  # table: work created for a third party who cannot resolve it. Reported from the field.
  # Hence a quiet line here, no keyword and no registry pointer: the fold itself is fine,
  # only the id check has no basis in this location.
  local bdir; bdir="$(cd "$bridge" 2>/dev/null && path_resolve .)"
  if [[ -n "$bdir" && ( "$cwd" == "$bdir" || "$cwd" == "$bdir"/* ) ]]; then
    echo "Note: you are inside the bridge, not in a project directory -- the id check does"
    echo "      not apply here (the fold itself does). Fold from the project directory if"
    echo "      you need it."
    return 0
  fi

  if [[ -r .session-id ]]; then
    sid=$(head -1 .session-id 2>/dev/null | tr -d '\r' | tr -d ' ')
    sidpath=$(sed -n 2p .session-id 2>/dev/null | tr -d '
')
    [[ -n "$sidpath" ]] && sidpath="$(path_resolve "$sidpath")"
    if [[ -n "$sid" && "$sid" != "$me" ]]; then
      echo "SUSPECT: called as '$me', but .session-id in this directory says '$sid'."
      echo "         Everything below then belongs to '$me', not to this session. Clarify first."
      return 0
    fi
    if [[ -n "$sidpath" && "$sidpath" != "$cwd" ]]; then
      echo "SUSPECT: .session-id was issued for '$sidpath', we are in '$cwd'."
      echo "         Looks like a copied working tree — two sessions under one id cannot be"
      echo "         repaired (write-once). Clarify first, do not guess."
      return 0
    fi
    return 0
  fi

  local br map paths
  br="$(bridge_soft)"
  [[ -n "$br" && -r "$br/README.md" ]] || return 0
  map="$(readme_pathmap "$br/README.md")"
  [[ -n "$map" ]] || return 0
  paths="$(awk -F'\t' -v id="$me" '$1==id{print $2}' <<<"$map")"
  [[ -n "$paths" ]] || return 0          # id not in the table -> no statement

  local p ok=0
  # TWO comparisons, the same as in `id_from_table` (link-memory.sh): the full path, and the
  # same path **without its drive letter**. A second machine typically mirrors the layout
  # under another drive (`C:/work/app` against the table's `D:/work/app`), and writing a
  # column of second-machine paths that nobody can verify from the first machine would be
  # guessing rather than knowing.
  #
  # This was missing here after the two-way comparison had been built in link-memory.sh:
  # on the second machine the fold then reported a suspicion for **almost every** session —
  # and a warning that is always there gets skipped, so the check would be useless exactly
  # where it has the most to say. One tool changed, the second one with the same input
  # forgotten.
  local cwd_tail="${cwd#[a-z]:}" p_tail
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    p_tail="${p#[a-z]:}"
    # Equal OR below — with a trailing slash, or 'app' would match 'app-bgd'.
    [[ "$cwd" == "$p" || "$cwd" == "$p"/* ]] && { ok=1; break; }
    [[ "$cwd_tail" == "$p_tail" || "$cwd_tail" == "$p_tail"/* ]] && { ok=1; break; }
  done <<<"$paths"
  [[ $ok -eq 1 ]] && return 0

  # Second PATH -> ID site, found while porting the first one: this was `{print $1; exit}`
  # as well. The damage is smaller than in the inventory -- it is a suggestion to a human,
  # not a data source -- but with a duplicated path it names one of two ids and keeps quiet
  # about the other. That is exactly the kind of answer that ENDS somebody's checking.
  owner="$(awk -F'\t' -v c="$cwd" '$2==c{print $1}' <<<"$map" | sort -u | paste -sd' ' -)"
  base="${cwd##*/}"
  echo "SUSPECT: id '$me', but we are in '$cwd' — that directory is not registered for '$me'."
  if [[ "$owner" == *" "* ]]; then
    echo "         The participant table maps this one directory to SEVERAL ids: $owner."
    echo "         Which one is meant is not written down -- that is a defect in the table."
    echo "         Usually a half-sentence in column 4 is backticked that is prose, not a"
    echo "         path entry. Until that is fixed we do not guess."
  elif [[ -n "$owner" ]]; then
    echo "         The participant table maps it to '$owner'. Did you mean '$owner'?"
  else
    echo "         No participant is registered for it. Did you mean '$base'? Otherwise the"
    echo "         path belongs in the participant table of the bridge README."
  fi
}

# --- Diagnosis: who is running, and are they delivering? ----------------------
# The exit code is ALWAYS 0, even when a silent remnant is listed. Making a remnant exit
# non-zero was proposed and rejected: a fleet overview calls `--status` without an id and
# READS the inventory — a failure exit would turn the very diagnosis that surfaces the
# problem into what looks like a broken tool call. The reminder lives in `--fold`
# (arm_hint) instead, where it fires earlier anyway.
#
# A young arm is reported as `starting`, not `delivering`: in its first seconds an arm
# inspects the inventory and steps aside if one already delivers — or it builds its
# baseline. From the outside both look like a second delivering watcher, and the reflex
# on a reported duplicate is to kill the NEWER one — which is the dying arm, while the
# older one is the survivor. The grace period is generous because the inventory can
# take well over a few seconds under load. Two rows for one id get a comment line.
status_report() {
  local filter="${1:-}" grace="${WATCH_BRIDGE_START_GRACE:-90}"
  local kind id pid age under started st r
  local -A live=() count=() young=() svc=() wrap=() wraprow=() huelle=() orphan=()
  local -a rows=() spinners=() zombies=() unknownarms=()
  while IFS='|' read -r kind id pid age under started; do
    [[ -n "${kind:-}" ]] || continue
    # Orphaned consoles belong to no id and are reported separately. They have to go
    # BEFORE the id filter: with `id` = `-` they would pass an empty filter and stand in
    # the table as a watcher row.
    case "$kind" in
      spinner)   spinners+=("$pid|${age:-0}|${under:-0}|$started"); continue ;;
      zombie)    zombies+=("$pid|${age:-0}|${under:-0}|$started");  continue ;;
      unknown)   unknownarms+=("$pid|${age:-0}|$started");          continue ;;
      claudepid) continue ;;
    esac
    [[ -n "${id:-}" ]] || continue
    [[ -z "$filter" || "$id" == "$filter" ]] || continue
    if [[ "$kind" == wrapper ]]; then
      # A shell alone is NOT "delivering". The arm and `delivery_state` have asked for
      # shell AND script since 2026-09-14; here the shell was enough -- a session whose
      # script had died got neither a row nor UNARMED. Reproduced: a stub with only a
      # shell, session running, and `--status` said "no watcher is running" without any
      # coverage line. Decided below, after reading: shell with script is delivering,
      # shell without script gets a row of its own.
      if [[ "$under" == 1 ]]; then
        wrap["$id"]=1; wraprow["$id"]="$pid|$started|${age:-0}"
        [[ "${age:-0}" -le "$grace" ]] && young["$id"]=1
      fi
    else
      # A service carries its own liveness: it gets a row like a script AND counts as
      # delivering, because the wrapper that would otherwise prove it does not exist for
      # it. Without this line the only delivery path of an id would stand in the
      # diagnostics as a silent remnant for good.
      [[ "$kind" == service ]] && { live["$id"]=1; svc["$id"]=1; }
      # An orphaned script (`mark_script_readers`) gets a row but does not count: it
      # delivers nothing, so it is neither "delivering" nor half of a DUPLICATE. If no other
      # arm exists for the id, the coverage check below reports the session as unarmed --
      # which is exactly what it is.
      if [[ "$kind" == script && "$under" == V ]]; then
        orphan["$pid"]=1
        rows+=("$id|$pid|$started|${age:-0}")
        continue
      fi
      rows+=("$id|$pid|$started|${age:-0}")
      count["$id"]=$(( ${count[$id]:-0} + 1 ))
      [[ "${age:-0}" -le "$grace" ]] && young["$id"]=1
    fi
  done < <(watcher_inventory)
  local wid wpid wstarted wage
  for wid in "${!wrap[@]}"; do
    if [[ -n "${count[$wid]:-}" ]]; then
      live["$wid"]=1
    else
      huelle["$wid"]=1
      IFS='|' read -r wpid wstarted wage <<<"${wraprow[$wid]}"
      rows+=("$wid|$wpid|$wstarted|$wage")
    fi
  done

  # Second source: which sessions are running at all? Only together with it does a
  # remnant become a finding — or, just as usefully, a harmless leftover.
  local sess; sess="$(session_inventory)"
  local -A running=()
  if [[ -n "$sess" ]]; then
    while IFS='|' read -r id r; do
      [[ -n "${id:-}" ]] && running["$id"]=1
    done <<<"$sess"
  fi

  # Duplicated paths: ABOVE the table, like every check here -- a warning printed under a
  # list is a warning nobody reads. On **stdout**, not stderr: the same lesson as the mark
  # notice, which sat on a channel no session reads. In normal operation this stays silent.
  local dups; dups="$(pathmap_dups)"
  if [[ -n "$dups" ]]; then
    echo "NOTE: $(printf '%s\n' "$dups" | wc -l) path(s) in the participant table belong to SEVERAL ids."
    echo "      Path -> id cannot be decided there, so the sessions concerned drop out of the"
    echo "      coverage report instead of being attributed to the wrong id. Usually a"
    echo "      half-sentence in column 4 is backticked that is prose, not a path entry --"
    echo "      then remove the backticks."
    while IFS=$'\t' read -r p pids; do
      [[ -n "${p:-}" ]] && printf '      %s  ->  %s\n' "$p" "$pids"
    done <<<"$dups"
  fi

  if [[ ${#rows[@]} -eq 0 ]]; then
    echo "no watcher${filter:+ for '$filter'} is running."
  else
    printf '%-16s %-8s %-12s %s\n' "SESSION" "PID" "ARMED" "STATUS"
    for r in "${rows[@]}"; do
      IFS='|' read -r id pid started age <<<"$r"
      # ORPHANED comes before the grace period: a script without a reader is not stepping
      # aside, it never had a reader -- "starting" would be a promise without an end.
      if   [[ -n "${orphan[$pid]:-}" ]]; then
        st="ORPHANED — no session reads it, delivers nothing"
      elif [[ "$age" -le "$grace" ]];    then st="starting (${age}s)"
      elif [[ -n "${svc[$id]:-}" ]];     then st="delivering (service, no session)"
      elif [[ -n "${huelle[$id]:-}" ]];  then st="SHELL without its script — delivers nothing; arm now"
      elif [[ -n "${live[$id]:-}" ]];    then st="delivering"
      elif [[ -z "$sess" ]];             then st="REMNANT (silent)"
      elif [[ -n "${running[$id]:-}" ]]; then st="REMNANT (silent) — session IS RUNNING, unarmed"
      else                                    st="REMNANT (silent) — session ended, harmless"; fi
      printf '%-16s %-8s %-12s %s\n' "$id" "$pid" "$started" "$st"
    done
    # Two rows for one id are a finding only once both are old.
    for id in "${!count[@]}"; do
      [[ ${count[$id]} -gt 1 ]] || continue
      if [[ -n "${young[$id]:-}" ]]; then
        echo "note: '$id' has an arm younger than ${grace}s — probably stepping aside right now." \
             "Not a duplicate; re-check in a minute with --status $id."
      else
        echo "DUPLICATE: '$id' has ${count[$id]} old watchers — every message arrives that many times."
      fi
    done
    # Not harmless, even next to a delivering arm: its `echo` goes nowhere and succeeds, and
    # then it enters the message into the mark (case (2) in the warning box before the
    # `state_save` call in the main loop). If the real arm ends first and a second message arrives in the seconds
    # between, the re-arm takes over a mark that already lists it.
    if [[ ${#orphan[@]} -gt 0 ]]; then
      echo "ORPHANED: PID ${!orphan[*]} — started with '&' or its shell is gone; what it reports" \
           "reaches no session. Stopping it is safe: it still enters messages into the mark" \
           "and can swallow one that the next arm should report. Arming again ends it."
    fi
  fi

  # Arms without a determinable id: independent of the id filter, since which session they
  # belong to is precisely the open question. It stands BEFORE the console blocks because it
  # qualifies the table above: a session can appear as "unarmed" there while its watcher is
  # delivering. A note rather than a warning -- nothing is broken as long as nobody takes the
  # table for complete.
  if [[ ${#unknownarms[@]} -gt 0 ]]; then
    echo "note: ${#unknownarms[@]} watcher arm(s) without a determinable session id — they count in"
    echo "      no row above and are not reaped. A session behind one of them can appear as"
    echo "      'unarmed' although it is delivering."
    for r in "${unknownarms[@]}"; do
      IFS='|' read -r pid age started <<<"$r"
      printf '      PID %-8s armed %s (%ss)\n' "$pid" "$started" "$age"
    done
    echo "      Remedy in that session's arming paragraph: name the id literally (or with a"
    echo "      path if it comes from .session-id) — then the line disappears."
  fi

  # Orphaned consoles: their own block with their own signal word, and DELIBERATELY
  # independent of the id filter -- a spinner belongs to no session, and whoever calls
  # `--status <id>` should still learn that the machine is losing CPU time. WARNING,
  # because there is an action; note for the idle leftovers, which only cost memory.
  if [[ ${#spinners[@]} -gt 0 ]]; then
    echo "WARNING: ${#spinners[@]} orphaned console(s) with sustained load — they eat CPU until they are killed:"
    for r in "${spinners[@]}"; do
      IFS='|' read -r pid age under started <<<"$r"
      printf '         PID %-8s ~%s%% of a core, since %s (%sh)\n' \
             "$pid" "${under:-?}" "$started" "$(( ${age:-0} / 3600 ))"
    done
    echo "         Reap: watch-bridge.sh --reap   (look first: --reap --dry-run)"
  fi
  if [[ ${#zombies[@]} -gt 0 ]]; then
    echo "note: ${#zombies[@]} orphaned console(s) without load — they only cost memory (~8 MB each)."
    echo "      Reap: watch-bridge.sh --reap --all"
  fi

  # An id counts as covered when a watcher delivers OR one is coming up right now.
  local covered=""
  [[ ${#live[@]}  -gt 0 ]] && for id in "${!live[@]}";  do covered+=" $id"; done
  [[ ${#young[@]} -gt 0 ]] && for id in "${!young[@]}"; do covered+=" $id"; done
  coverage_hint "$filter" "$covered" "$sess"
  return 0
}

# --- Reaping orphaned consoles: --reap ----------------------------------------
# Incident on a laptop, found while hunting for lost performance rather than by the
# mechanism: eleven `conhost.exe --headless` spinning at 33 % of a core each -- 3.7 of
# 4 cores, for fourteen hours. They hung off eleven bash chains that had armed within
# twelve seconds of each other and whose sessions ended afterwards.
#
# The cause is a race we do NOT control: msys opens a ConPTY for every `powershell.exe`
# call (`cygwin-console-helper.exe` plus a headless `conhost.exe`). If the bash side dies
# in the middle of the call -- which is exactly what happens when a session ends -- the
# conhost does not exit but goes into a busy loop. It cannot be prevented reliably; this
# is therefore defence, not avoidance. What shrinks the attack surface is described at
# `watcher_inventory` (one call instead of two, cached) and at `handle_existing` (arms
# serialised).
#
# Why `handle_existing` did not catch it -- three reasons, all three fixed here:
#   (1) It only looked at `bash.exe`. The conhost is a SIBLING of the bash, not a child;
#       `Stop-Process` on the bash pids leaves it standing.
#   (2) It filters on its own id. The eleven orphans carried a BARE command line without
#       `watch-bridge.sh` -- invisible to the id regex.
#   (3) It runs only at arm time. For fourteen hours nobody armed that id.
# Hence `--reap` is independent of id and arm, and needs no bridge.
reap_spinners() { # $@ = --dry-run | --all
  local dry=0 all=0 a
  for a in "$@"; do
    case "$a" in
      --dry-run|-n) dry=1 ;;
      --all|-a)     all=1 ;;
      "") ;;
      *) echo "watch-bridge: --reap does not know '$a' (allowed: --dry-run, --all)." >&2; exit 64 ;;
    esac
  done
  command -v powershell.exe >/dev/null 2>&1 || {
    echo "watch-bridge: --reap needs PowerShell (Windows only)." >&2; return 0; }

  # Always measure afresh, never from the cache: between the measurement and the
  # `Stop-Process` Windows must not have reused a pid.
  rm -f "${TMPDIR:-/tmp}/watch-bridge-inv.$$" 2>/dev/null || true

  local kind id pid age under started r
  local -a hits=()
  while IFS='|' read -r kind id pid age under started; do
    case "$kind" in
      spinner) ;;
      zombie)  [[ $all -eq 1 ]] || continue ;;
      *)       continue ;;
    esac
    [[ -n "${pid:-}" ]] && hits+=("$kind|$pid|${age:-0}|${under:-0}|$started")
  done < <(watcher_inventory)

  if [[ ${#hits[@]} -eq 0 ]]; then
    if [[ $all -eq 1 ]]; then
      echo "no orphaned consoles."
    else
      echo "no orphaned consoles with sustained load. (--reap --all shows the idle leftovers.)"
    fi
    return 0
  fi

  local list="" n=0
  printf '%-8s %-8s %6s %-14s %s\n' "KIND" "PID" "LOAD" "SINCE" "AGE"
  for r in "${hits[@]}"; do
    IFS='|' read -r kind pid age under started <<<"$r"
    printf '%-8s %-8s %5s%% %-14s %sh\n' \
           "$kind" "$pid" "${under:-?}" "$started" "$(( ${age:-0} / 3600 ))"
    list+="${list:+,}$pid"
    n=$((n+1))
  done

  if [[ $dry -eq 1 ]]; then
    echo "--dry-run: nothing killed. Without the flag $n process(es) would be killed."
    return 0
  fi
  powershell.exe -NoProfile -NonInteractive \
    -Command "Stop-Process -Id $list -Force -ErrorAction SilentlyContinue" >/dev/null 2>&1
  # After reaping, any cached inventory is wrong.
  rm -f "${TMPDIR:-/tmp}/watch-bridge-inv.$$" 2>/dev/null || true
  echo "watch-bridge: $n orphaned console(s) killed (PID $list)."
  return 0
}

# --- Handing out a thread number: --new-thread -------------------------------
# The leverage is NOT the lock, it is looking properly. Measured across every
# duplicated number in a live bridge: only two pairs were less than five minutes
# apart, the rest hours to days. Those did not come from a race but from the second
# session not SEEING the first -- it looked at `threads/` only (most threads had been
# moved to `_archiv/` by then), or the sync client had not caught up. Hence: read
# both folders, and settle first, exactly as --fold does. The lock covers the two
# real races; it lives LOCALLY, not in the bridge, so no helper files appear there.
#
# The command writes the cover sheet ITSELF. Measured in a live bridge: 64 of 102
# threads had no thread.md, and the index -- the one column that says what a thread
# is about -- stayed empty for them. Not carelessness of individual sessions: the duty
# stood as prose AFTER the tool call ("then write thread.md"), and a rule you still
# have to carry out by hand once the command has run loses against the shortcut --
# for everyone alike, which is why the ratio was what it was.
#
# Why the title is a NAMED option and not a second positional argument: there is no
# programmatic caller (measured across every repository and the global commands);
# the callers are people with a document in front of them -- and documents cannot
# be switched over synchronously. So the question is not "does it break callers?"
# but "how does someone fail who still reads the old instructions?". That reader
# types the documented fan-out form `--new-thread watcher-arm 069`. With the title
# as a second positional argument `069` would BECOME the title, the number would be
# handed out automatically, and the fan-out would be silently broken -- precisely
# where the number is the whole point. With `--title` the title is missing, the
# command refuses out loud and prints the new form. A loud failure instead of a
# silent wrong creation, as with install-watcher.sh -s.
#
# `participants:` is deliberately NOT written: the command knows slug, number and
# date, but no session id, and message 1 does not exist yet at creation time. An
# empty field would be the same defect as an empty title, one line further down.
# Nothing reads that field, and many existing cover sheets never had it.
new_thread() { # <slug> --title "<title>" [number, for a deliberate series]
  local slug="" want="" title="" have_title=0 settle="${WATCH_BRIDGE_SETTLE:-5}"
  local a
  while [[ $# -gt 0 ]]; do
    a="$1"; shift
    case "$a" in
      --title)   have_title=1; title="${1:-}"; [[ $# -gt 0 ]] && shift ;;
      --title=*) have_title=1; title="${a#--title=}" ;;
      --*)       echo "watch-bridge: unknown argument '$a'." >&2; usage ;;
      *)
        if   [[ -z "$slug" ]]; then slug="$a"
        elif [[ -z "$want" ]]; then want="$a"
        else echo "watch-bridge: too many arguments ('$a') -- the title goes after --title." >&2; usage
        fi ;;
    esac
  done
  [[ -n "$slug" ]] || usage
  resolve_bridge

  case "$slug" in
    */*)
      echo "watch-bridge: slug contains '/'." >&2; exit 2 ;;
  esac
  # Numbers have three digits until they have four: every place that demanded
  # `[0-9][0-9][0-9]-` would have recognised nothing from thread 1000 on.
  if [[ "$slug" =~ ^[0-9]+- ]]; then
    echo "watch-bridge: the number is handed out, not passed in -- for a deliberate series give it as a further argument." >&2
    exit 2
  fi

  # Title: mandatory, one line, no surrounding whitespace. An empty title would be no
  # gain -- we would trade "no cover sheet" for "title not filled in".
  title="${title//$'\r'/}"
  title="${title#"${title%%[![:space:]]*}"}"
  title="${title%"${title##*[![:space:]]}"}"
  if [[ -z "$title" ]]; then
    if [[ $have_title -eq 1 ]]; then
      echo "watch-bridge: the title is empty." >&2
    elif [[ -n "$want" && "$want" == *[!0-9]* ]]; then
      # The positional form `<slug> "<title>"` from an old instruction: the title is
      # there, just in the wrong place. Hand back the finished line -- one step.
      echo "watch-bridge: title missing -- it goes after --title, not as the second argument:" >&2
      echo "              watch-bridge.sh --new-thread $slug --title \"$want\"" >&2
    else
      echo "watch-bridge: title missing -- --new-thread writes the cover sheet (thread.md) itself and needs it:" >&2
      echo "              watch-bridge.sh --new-thread $slug --title \"<title>\"${want:+ $want}" >&2
    fi
    usage
  fi
  case "$title" in
    *$'\n'*) echo "watch-bridge: the title must be a single line." >&2; exit 2 ;;
  esac
  if [[ -n "$want" ]]; then
    case "$want" in
      *[!0-9]*) echo "watch-bridge: '$want' is not a number -- the title goes after --title." >&2; exit 2 ;;
    esac
  fi

  count_all() { ls -d "$bridge"/threads/*/ "$bridge"/_archiv/*/ 2>/dev/null | wc -l | tr -d ' '; }
  max_num()   { ls -d "$bridge"/threads/*/ "$bridge"/_archiv/*/ 2>/dev/null \
                | sed 's#/$##; s#.*/##' \
                | awk '/^[0-9]+-/ { n = $0; sub(/-.*/, "", n); n += 0; if (n > m) m = n } END { print m + 0 }'; }

  # Settle first: a highest-number that is too low because the sync client is still
  # catching up is precisely the cause this command exists to remove.
  local n1 n2 pass=0
  n1="$(count_all)"
  while :; do
    sleep "$settle"
    n2="$(count_all)"
    pass=$((pass+1))
    [[ "$n2" == "$n1" ]] && break
    if [[ $pass -ge 3 ]]; then
      echo "watch-bridge: WARNING: folder count will not settle ($n1 -> $n2) -- sync still running; the number may be too low." >&2
      break
    fi
    echo "watch-bridge: folder count changed ($n1 -> $n2) -- sync still running, another pass." >&2
    n1="$n2"
  done

  local lock="${TMPDIR:-/tmp}/watch-bridge-newthread.lock" i=0
  # Clear the remains of a crashed run after a minute.
  [[ -d "$lock" ]] && [[ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]] && rmdir "$lock" 2>/dev/null
  until mkdir "$lock" 2>/dev/null; do
    i=$((i+1))
    [[ $i -ge 50 ]] && { echo "watch-bridge: could not take the lock '$lock'." >&2; exit 1; }
    sleep 0.1
  done
  # shellcheck disable=SC2064
  trap "rmdir '$lock' 2>/dev/null" EXIT

  local num
  if [[ -n "$want" ]]; then
    num="$(printf '%03d' "$((10#$want))")"
  else
    num="$(printf '%03d' "$(( $(max_num) + 1 ))")"
  fi

  local d existing=""
  for d in "$bridge"/threads/"$num"-*/ "$bridge"/_archiv/"$num"-*/; do
    [[ -d "$d" ]] || continue
    existing+="${existing:+, }$(basename "$d")"
  done

  local dir="$bridge/threads/$num-$slug"
  [[ -d "$dir" ]] && { echo "watch-bridge: '$num-$slug' already exists." >&2; exit 1; }

  if [[ -n "$existing" && -z "$want" ]]; then
    # max+1 can only be taken if the scan saw too little.
    echo "watch-bridge: $num is taken ($existing) although it should be the next free one -- the sync client is probably still catching up. Try again in a moment." >&2
    exit 1
  fi

  mkdir -p "$dir/msgs" || exit 1

  # The cover sheet is part of creating, not of reporting: first the folder, then
  # thread.md, then talk (see below). Only what the command KNOWS -- title and created;
  # no empty participants field (reasoning at the head of this function). Immutable,
  # as the protocol demands for thread.md; whoever has more to say says it in msg 1.
  {
    printf -- '---\n'
    printf 'title: %s\n' "$title"
    printf 'created: %s\n' "$(date -u +%F)"
    printf -- '---\n'
  } > "$dir/thread.md" || { echo "watch-bridge: could not write '$dir/thread.md'." >&2; exit 1; }

  # Create first, talk afterwards. The series message used to be printed before the
  # mkdir; three lines on stderr are enough for a caller's `| head -2` to close the
  # pipe and kill the script with SIGPIPE -- before the directory existed. Hit during
  # development: the thread was missing while the output looked complete. Whatever
  # creates something creates it first and reports second.
  #
  # A fan-out gives every recipient an owner of their own -- right for the question
  # "who acts?". It does not answer "who needs to know?": in the field two sessions
  # sharing one repository answered the same open question independently, each on
  # their own branch, and the merge tool nearly decided instead of the two of them.
  # Separate owners are right; separate sight is not.
  #
  # The note lives HERE rather than as a rule in the protocol: with a single observed
  # case, maintaining a rule in three documents is the worse deal, and a rule you have
  # to copy out loses against the shortcut. The command already knows a fan-out is
  # being created, and its caller is exactly the one who has to act.
  if [[ -n "$existing" ]]; then
    local n_series
    n_series=$(( $(printf '%s\n' "$existing" | tr ',' '\n' | wc -l) + 1 ))
    echo "watch-bridge: number $num is taken ($existing) -- creating it as a deliberate series." >&2
    echo "         NOTE: series $num now spans $n_series threads. Separate owners mean separate" >&2
    echo "         sight -- name the sibling threads of the series in every message you send," >&2
    echo "         or the recipients will answer the same question independently." >&2
  fi
  echo "$num-$slug"
}


# --- --new-message: write a bridge message without hand-building the name ---------------
#
# Why it exists: four malformed message names in one month in a live bridge, three of them
# from the session that had built the name-form check -- every one from a hand-typed stamp
# (`date -u +%Y%m%dT%H%M%SZ` instead of the recipe, which only drops the colons). A malformed
# name wins every fold until somebody renames it (one thread stayed OPEN for three days), and
# a bot copied the wrong form out of an example's `in-reply-to`. Thread numbers had the same
# pattern, and `--new-thread` ended it: *a rule you have to type out competes with the
# shortcut and loses*. So the command replaces the recipe, not the warning above it.
#
#   watch-bridge.sh --new-message <slug|nr> --from <id> --to <a,b> [--type <t>]
#                   [--in-reply-to <file>|-] [--sets-owner <id>] [--sets-status <s>]
#                   [--cc <a,b>] [--body <file>]        (text from stdin otherwise)
#
# ONE `date -u`, two renderings: filename and `date:` field come from the same clock reading.
# Temp file first, then `mv` -- a watcher reading at the same moment never sees half a file.
# It checks what a command CAN check, and loudly: sender and recipients against the
# participant table in README.md (no guessing, no silence), `+` in `to:` (reaches nobody),
# `in-reply-to` against the thread, `sets-status` against the protocol's five values. The
# body is the caller's; a second front matter inside it is refused. Output: the filename --
# it is the `in-reply-to` of the next reply.

readme_ids() { # $1 = README.md -> every id of the participant table, one per line
  # sed, not awk: the awk rule for the participant table exists exactly ONCE
  # (`readme_pathmap`), and a test keeps its copies identical -- a second awk line with
  # the same gsub was a finding there at once. Only the id column is wanted here.
  sed -nE 's/^\| `([a-z0-9][a-z0-9._-]*)` \|.*$/\1/p' "$1" | tr -d '\r'
}

new_message() {
  local slug="" from="" to="" type="info" irt="-" owner="" status="" cc="" bodyfile="" force=0
  local a
  while [[ $# -gt 0 ]]; do
    a="$1"; shift
    case "$a" in
      --from)          from="${1:-}";     [[ $# -gt 0 ]] && shift ;;
      --from=*)        from="${a#--from=}" ;;
      --to)            to="${1:-}";       [[ $# -gt 0 ]] && shift ;;
      --to=*)          to="${a#--to=}" ;;
      --type)          type="${1:-}";     [[ $# -gt 0 ]] && shift ;;
      --type=*)        type="${a#--type=}" ;;
      --in-reply-to)   irt="${1:-}";      [[ $# -gt 0 ]] && shift ;;
      --in-reply-to=*) irt="${a#--in-reply-to=}" ;;
      --sets-owner)    owner="${1:-}";    [[ $# -gt 0 ]] && shift ;;
      --sets-owner=*)  owner="${a#--sets-owner=}" ;;
      --sets-status)   status="${1:-}";   [[ $# -gt 0 ]] && shift ;;
      --sets-status=*) status="${a#--sets-status=}" ;;
      --cc)            cc="${1:-}";       [[ $# -gt 0 ]] && shift ;;
      --cc=*)          cc="${a#--cc=}" ;;
      --body)          bodyfile="${1:-}"; [[ $# -gt 0 ]] && shift ;;
      --body=*)        bodyfile="${a#--body=}" ;;
      -f|--force)      force=1 ;;
      --*)             echo "watch-bridge: unknown argument '$a'." >&2; usage ;;
      *)
        if [[ -z "$slug" ]]; then slug="$a"
        else echo "watch-bridge: too many arguments ('$a') -- recipients go after --to." >&2; usage
        fi ;;
    esac
  done
  [[ -n "$slug" ]] || { echo "watch-bridge: --new-message needs the thread (slug or number)." >&2; usage; }
  [[ -n "$from" ]] || { echo "watch-bridge: --from <id> is missing -- the sender is part of the filename, the command cannot know it." >&2; usage; }
  [[ -n "$to" ]]   || { echo "watch-bridge: --to <a,b> is missing -- without recipients nobody delivers." >&2; usage; }
  resolve_bridge

  # Thread: the slug verbatim, or a number that matches exactly ONE folder in threads/.
  # Numbers are how threads are named in conversation; a hit in the archive does not count,
  # nobody writes there any more.
  local dir=""
  case "$slug" in
    */*) echo "watch-bridge: thread contains '/'." >&2; exit 2 ;;
  esac
  if [[ -d "$bridge/threads/$slug/msgs" ]]; then
    dir="$bridge/threads/$slug"
  elif [[ "$slug" =~ ^[0-9]+$ ]]; then
    local nr; nr="$(printf '%03d' "$((10#$slug))")"
    local d hits=()
    for d in "$bridge"/threads/"$nr"-*/; do [[ -d "$d" ]] && hits+=("$(basename "$d")"); done
    if [[ ${#hits[@]} -eq 1 ]]; then
      dir="$bridge/threads/${hits[0]}"
    elif [[ ${#hits[@]} -gt 1 ]]; then
      echo "watch-bridge: number $nr is ambiguous (${hits[*]}) -- name the slug." >&2; exit 2
    fi
  else
    # The name part without the number -- that is what `--new-thread` calls the slug, and
    # until 10.10.2026 it was refused here. If it matches exactly ONE folder it is meant;
    # with several the full folder name stays mandatory.
    local d hits=()
    for d in "$bridge"/threads/[0-9]*-"$slug"/; do [[ -d "$d" ]] && hits+=("$(basename "$d")"); done
    if [[ ${#hits[@]} -eq 1 ]]; then
      dir="$bridge/threads/${hits[0]}"
    elif [[ ${#hits[@]} -gt 1 ]]; then
      echo "watch-bridge: '$slug' is ambiguous (${hits[*]}) -- name the full folder." >&2; exit 2
    fi
  fi
  if [[ -z "$dir" ]]; then
    echo "watch-bridge: thread '$slug' does not exist in threads/ (the archive does not count -- nothing is written there)." >&2
    echo "              Create one: watch-bridge.sh --new-thread <slug> --title \"<title>\"" >&2
    exit 2
  fi
  [[ -d "$dir/msgs" ]] || mkdir -p "$dir/msgs" || exit 1

  # Ids: form, and the participant table. The table is the registry -- whoever is not in it
  # gets no push and falls out of every fold. A typo in `--to` would otherwise be exactly the
  # silent kind of failure this channel has most often. Without a README (test bridge, another
  # machine) only the form is checked; `--force` lets unknown ids through -- and says so.
  local ids="" known=1 t unknown=""
  if [[ -r "$bridge/README.md" ]]; then
    ids="$(readme_ids "$bridge/README.md")"
  else
    known=0
  fi
  id_ok() { [[ "$1" =~ ^[a-z0-9][a-z0-9._-]*$ ]]; }
  id_known() { [[ $known -eq 0 ]] || grep -qx -- "$1" <<< "$ids"; }
  if ! id_ok "$from"; then echo "watch-bridge: --from '$from' is not an id (a-z, 0-9, . _ -)." >&2; exit 2; fi
  if ! id_known "$from"; then
    if [[ $force -eq 1 ]]; then echo "watch-bridge: NOTE: sender '$from' is not in the participant table (--force)." >&2
    else echo "watch-bridge: sender '$from' is not in the README's participant table -- a typo? (--force overrides)." >&2; exit 2; fi
  fi
  # `to:` is a comma list. `all` is a notice, not a delivery path -- allowed, but named. A `+`
  # inside a token reaches nobody: refused, not reinterpreted -- otherwise the same thing would
  # have two spellings.
  local tolist="" ccnorm=""
  for t in ${to//,/ }; do
    [[ -n "$t" ]] || continue
    if [[ "$t" == *+* ]]; then
      echo "watch-bridge: '$t' in --to reaches nobody -- the separator is the comma alone: --to '${t//+/, }'." >&2; exit 2
    fi
    if [[ "$t" == all ]]; then
      echo "watch-bridge: NOTE: 'all' is a notice, not a delivery path -- nobody is pushed, nothing is folded." >&2
    elif ! id_ok "$t"; then
      echo "watch-bridge: '$t' in --to is not an id." >&2; exit 2
    elif ! id_known "$t"; then
      unknown+="${unknown:+, }$t"
    fi
    tolist+="${tolist:+, }$t"
  done
  [[ -n "$tolist" ]] || { echo "watch-bridge: --to is empty." >&2; exit 2; }
  if [[ -n "$unknown" ]]; then
    if [[ $force -eq 1 ]]; then echo "watch-bridge: NOTE: recipients not in the participant table: $unknown (--force)." >&2
    else echo "watch-bridge: recipients not in the README's participant table: $unknown -- a typo? (--force overrides)." >&2; exit 2; fi
  fi
  # `cc:` is read by no tool -- but it sits in the header, so it gets the same form check
  # as `--to`; the table is not required.
  for t in ${cc//,/ }; do
    [[ -n "$t" ]] || continue
    id_ok "$t" || { echo "watch-bridge: '$t' in --cc is not an id." >&2; exit 2; }
    ccnorm+="${ccnorm:+, }$t"
  done
  if [[ -n "$owner" ]]; then
    id_ok "$owner" || { echo "watch-bridge: --sets-owner '$owner' is not an id." >&2; exit 2; }
    if ! id_known "$owner"; then
      if [[ $force -eq 1 ]]; then echo "watch-bridge: NOTE: --sets-owner '$owner' is not in the participant table (--force)." >&2
      else echo "watch-bridge: --sets-owner '$owner' is not in the participant table -- a typo? (--force overrides)." >&2; exit 2; fi
    fi
  fi
  case "$status" in
    ""|OPEN|IN_PROGRESS|NEEDS_INFO|BLOCKED|DONE) ;;
    *) echo "watch-bridge: --sets-status '$status' -- allowed: OPEN, IN_PROGRESS, NEEDS_INFO, BLOCKED, DONE." >&2; exit 2 ;;
  esac
  [[ "$type" =~ ^[a-z][a-z-]*$ ]] || { echo "watch-bridge: --type '$type' -- one lowercase word (task, answer, info, ack, status, request, report)." >&2; exit 2; }
  # in-reply-to: the filename of the message being answered, in THIS thread. If it is not
  # there it is usually a retyped name -- the message still goes out (a warning, no abort),
  # because on another machine the file may still be syncing.
  # The FORM is mandatory (since 10.10.2026): the value lands verbatim in the header, and a
  # line break in it would be a second header line (`x.md<LF>sets-status: DONE` would have
  # closed the thread). `basename` without `--` read a value with a leading `-` as an option
  # and wrote an empty field. A path is cut down to the file name; anything but a `.md`
  # name made of the protocol's characters is an abort.
  if [[ "$irt" != "-" ]]; then
    irt="${irt##*/}"
    if [[ ! "$irt" =~ ^[A-Za-z0-9._-]+\.md$ ]]; then
      echo "watch-bridge: --in-reply-to must be a file name from msgs/ ('<stamp>__<id>__<suffix>.md') or '-'." >&2; exit 2
    fi
    [[ -f "$dir/msgs/$irt" ]] || echo "watch-bridge: NOTE: --in-reply-to '$irt' is not in $(basename "$dir")/msgs -- retyped? (sync may still be pending)." >&2
  fi
  # First message without an owner: the fold folds on `owner==me`, so a thread without an
  # owner belongs to nobody. The fold reports it afterwards (a NOTE to every session, see
  # orphan_hint); this warns the writer, who is the one who can fix it. A warning, not a
  # refusal: notices and operational reports need no owner. `--sets-status DONE` stays
  # quiet, like the fold check.
  if [[ -z "$owner" && "$status" != DONE ]] && ! compgen -G "$dir/msgs/*.md" >/dev/null; then
    echo "watch-bridge: NOTE: first message in $(basename "$dir") without --sets-owner -- nobody folds this thread, the fold reports it to every session. Set one: --sets-owner <id>." >&2
  fi

  # Body: a file or stdin. A body that itself starts with `---` would be a second front
  # matter -- the most common shape when someone passes the whole message instead of the text.
  local body
  if [[ -n "$bodyfile" ]]; then
    [[ -r "$bodyfile" ]] || { echo "watch-bridge: --body '$bodyfile' is not readable." >&2; exit 2; }
    body="$(cat "$bodyfile"; printf x)"
  else
    if [[ -t 0 ]]; then
      echo "watch-bridge: the text comes from stdin (heredoc) or from --body <file> -- nothing arrived here." >&2; exit 2
    fi
    body="$(cat; printf x)"
  fi
  body="${body%x}"
  body="${body//$'\r'/}"
  if [[ -z "${body//[[:space:]]/}" ]]; then echo "watch-bridge: the text is empty." >&2; exit 2; fi
  case "$body" in
    ---*) echo "watch-bridge: the text starts with '---' -- the command writes the front matter; pass the text only." >&2; exit 2 ;;
  esac
  [[ "$body" == *$'\n' ]] || body+=$'\n'

  # ONE clock reading, two renderings. Exactly the spot where the recipe was retyped four
  # times and wrong four times.
  local ts rnd n
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  rnd="$(openssl rand -hex 2 2>/dev/null)" || rnd=""
  [[ "$rnd" =~ ^[0-9a-f]{4}$ ]] || rnd="$(printf '%04x' "$((RANDOM % 65536))")"
  n="$(printf %s "$ts" | tr -d :)__${from}__${rnd}.md"
  [[ -e "$dir/msgs/$n" ]] && { echo "watch-bridge: '$n' already exists -- please try again." >&2; exit 1; }

  {
    printf -- '---\n'
    printf 'from: %s\n' "$from"
    printf 'to: %s\n' "$tolist"
    [[ -n "$ccnorm" ]] && printf 'cc: %s\n' "$ccnorm"
    printf 'type: %s\n' "$type"
    printf 'date: %s\n' "$ts"
    printf 'in-reply-to: %s\n' "$irt"
    [[ -n "$owner" ]]  && printf 'sets-owner: %s\n' "$owner"
    [[ -n "$status" ]] && printf 'sets-status: %s\n' "$status"
    printf -- '---\n\n'
    printf '%s' "$body"
  } > "$dir/msgs/.$n.tmp" || { echo "watch-bridge: could not write the temp file." >&2; exit 1; }
  mv "$dir/msgs/.$n.tmp" "$dir/msgs/$n" || { rm -f "$dir/msgs/.$n.tmp"; echo "watch-bridge: mv failed." >&2; exit 1; }
  # Create first, talk afterwards (the same lesson as --new-thread).
  echo "$n"
}

# A watcher's sign of life: per id AND bridge, like the mark (a test bridge must not reassure
# production). Written by the delivering arm (see `alive_file`), read by the Stop hook.
alive_path() { # $1 = id, $2 = bridge
  printf '%s/watch-bridge-alive-%s-%s' "${TMPDIR:-/tmp}" "$1" "$(printf '%s' "$2" | cksum | tr -cd '0-9')"
}
# Sign of life of an arm that is still starting. Between its start and `alive_file` lie the
# arm lock, the inventory and the handover wait: about 10 s measured. The re-arm is the last
# step of an answer, so the hook ran in exactly that window and demanded an arm that was
# already on its way. A separate file instead of the watcher's: an arm that is about to step
# aside must not overwrite the sign of life of the one that delivers.
arming_path() { # $1 = id, $2 = bridge
  printf '%s/watch-bridge-arming-%s-%s' "${TMPDIR:-/tmp}" "$1" "$(printf '%s' "$2" | cksum | tr -cd '0-9')"
}
# An arm that steps aside writes the sign of life for the watcher that is delivering. Without
# this a predecessor without the file (started by an older version, or after the file was
# lost) would stay invisible to the Stop hook: it would demand a re-arm after every answer,
# and every re-arm would step aside again. The inventory yields the Windows PID; the hook
# checks the msys PID (`kill -0`, /proc), so translate here.
alive_adopt() { # $1 = Windows PID of the delivering script
  local b d w
  b="$(resolve_bridge 2>/dev/null; printf '%s' "$bridge")"
  [[ -n "$b" && -n "${1:-}" ]] || return 0
  # `read` instead of `$(cat ...)`: one process per /proc entry cost seconds on Windows with
  # 137 entries (the same measurement as in `session_inventory`).
  for d in /proc/[0-9]*; do
    w=""; { read -r w < "$d/winpid"; } 2>/dev/null
    [[ "$w" == "$1" ]] || continue
    alive_write "${d#/proc/}" "$(alive_path "$me" "$b")"
    return 0
  done
  return 0
}
# The sign of life, four lines:
#   <msys pid of the script>    read by the Stop hook as the first line (`head -1`)
#   shell=<Windows pid>         the msys shell of the script, its parent in /proc
#   script=<Windows pid>        the script itself
#   claude=<Windows pid>        the session that started it (`claude_pid_of`)
# Lines two and three are for readers WITHOUT /proc, such as `close-cc-sessions.ps1`
# (PowerShell). They have to know whether a live session reads what the script reports, and
# used to look for `watch-bridge.sh` in the command line of the wrapper. Since Claude Code
# may hand the command over on stdin it no longer stands there (`mark_script_readers`), and on
# the Windows side there is no edge from the script to its shell. So the script says itself
# which shell it hangs on; whether that one stands below a live claude.exe, the reader checks
# against its own process table. Without /proc (Linux, CI) both values stay empty, and the
# reader falls back to the old rule.
#
# The fourth line: readers without /proc check it first; the chain through the shell is only
# the fallback (`claude_pid_of`).
alive_write() { # $1 = msys pid of the script, $2 = file
  local s="" pp="" h="" c=""
  { read -r s < "/proc/$1/winpid"; } 2>/dev/null
  { read -r pp < "/proc/$1/ppid"; } 2>/dev/null
  if [[ "$pp" =~ ^[0-9]+$ && "$pp" -gt 1 ]]; then { read -r h < "/proc/$pp/winpid"; } 2>/dev/null; fi
  c="$(claude_pid_of "$1" /proc)"
  printf '%s\nshell=%s\nscript=%s\nclaude=%s\n' "$1" "$h" "$s" "$c" > "$2" 2>/dev/null
  return 0
}

# --- Which session started this process? -------------------------------------------------
# Claude Code hands every command of its Bash tool its own pid: `CLAUDE_PID`, a Windows pid,
# equal to the field `pid` in the session's registry entry (measured on a live session: the
# same number in both, and in the environment of its running watcher). A watcher inherits
# it. So it answers "which session reads me?" itself, and no reader has to walk the process
# chain script -> shell -> starter -> claude.exe. That chain changed its form three times,
# and each time our tools took delivering watchers for remnants.
#
# The environment of the PROCESS is read, not our own: an arm that steps aside writes the
# sign of life for its predecessor (`alive_adopt`), which may come from another session.
# Only digits count; without a value the output stays empty and every reader takes the old
# way. That is on purpose: whether the harness keeps setting the variable is not up to this
# script.
# $2 is the /proc root: `mark_script_readers` passes WATCH_BRIDGE_PROC through (tests),
# `alive_write` and the Stop hook always ask the real /proc.
claude_pid_of() { # $1 = msys pid, $2 = /proc root -> Windows pid of the session, or nothing
  local proc="${2:-/proc}" e v=""
  [[ "$proc" != 0 && -r "$proc/$1/environ" ]] || return 0
  while IFS= read -r -d '' e; do
    [[ "$e" == CLAUDE_PID=* ]] && { v=${e#CLAUDE_PID=}; break; }
  done < "$proc/$1/environ" 2>/dev/null
  [[ "$v" =~ ^[0-9]+$ ]] && printf '%s' "$v"
  return 0
}

# Is the session with this pid alive? For the Stop hook, which has no process inventory.
# Under msys the pid is a Windows pid that `kill` only knows with `-W` (0.04 s measured). If
# `kill` says no, `ps -W` is asked (0.25 s): `kill` also fails on a process it may not open,
# and that would otherwise make a live session dead. On Linux (test suite) the pid itself.
claude_lebt() { # $1 = pid from CLAUDE_PID
  if [[ -r /proc/$$/winpid ]]; then
    /usr/bin/kill -0 -W "$1" 2>/dev/null && return 0
    ps -W 2>/dev/null | awk -v p="$1" '$4==p {f=1} END {exit !f}'
  else
    kill -0 "$1" 2>/dev/null
  fi
}

# --- Stop hook: no arm, no end of the answer -------------------------------------------------
# Registered as a `Stop` hook in `~/.claude/settings.json`, per machine. Claude Code calls it
# at the end of every answer with JSON on stdin (`cwd`, `stop_hook_active`). If no watcher is
# alive for the id of that directory, it answers `decision: block`: the session may not stop
# and gets the arm command as the reason. The re-arm no longer depends on the session's memory
# -- a `--once` arm ends after every delivery, and in production one session forgot the re-arm
# twice in a row, with an up-to-date arm paragraph in its CLAUDE.md.
#
# Silent in every case of doubt (exit 0, no output): no bridge, no id for the directory, a path
# claimed by several ids, and `stop_hook_active` -- then it already blocked once in this answer,
# the fresh arm may not be visible yet, and a loop would cost more than a gap until the next
# answer. A hook that holds a session hostage is worse than one that stays quiet once.
#
# The directory comes from the session's registry entry (`session_id` from stdin against
# `sessionId` in ~/.claude/sessions/*.json), and only as a fallback from `cwd`. `cwd` is the
# CURRENT directory: a `cd` in the Bash tool moves it, and after a `cd` into another
# project's folder the hook demanded an arm for THAT project's id. Obeying it would have
# intercepted the other session's messages. The registry entry keeps the start directory
# (measured while the working directory had moved).
#
# Fast, because it runs after EVERY answer of every session: no process inventory (`--status`
# takes 15 s on a busy Windows machine), only the sign-of-life file, `kill -0` and /proc. The
# reason is ASCII: it passes a Windows code page before it reaches the session.
hook_field() { # $1 = field name, $2 = JSON -> string value, backslashes unescaped
  local v
  v="$(grep -oE "\"$1\"[[:space:]]*:[[:space:]]*\"([^\"\\\\]|\\\\.)*\"" <<<"$2" | head -1 |
       sed -E "s/^\"$1\"[[:space:]]*:[[:space:]]*\"//; s/\"\$//")"
  printf '%s' "${v//\\\\/\\}"
}

#
# A living watcher counts only while its session lives. Before, ANY living watcher of the id
# reassured the hook -- also the remnant of a session that ended in the same folder (Windows
# does not end a process's children with it). A new session that forgot its first arm then
# stayed without delivery, silently, which is exactly the case the hook exists for. The hook
# asks `CLAUDE_PID` from the watcher's environment (`claude_pid_of`): if it is this session
# (field `pid` in the registry entry), all is well without starting a process. Otherwise, and
# only then, `claude_lebt`. A watcher without `CLAUDE_PID` (started by hand, or the harness
# no longer sets the variable) counts as before: silent in doubt. So does one whose foreign
# session lives -- two live sessions with one id are a case for `--status`, and a hook that
# demands an arm after every answer that immediately steps aside would hold the session.
stop_hook() {
  local in cwd sid reg u key ids id f pid self reason mine="" cp
  in="$(cat)"
  [[ "$in" =~ \"stop_hook_active\"[[:space:]]*:[[:space:]]*true ]] && return 0
  cwd=""
  sid="$(hook_field session_id "$in")"
  if [[ "$sid" =~ ^[0-9a-f-]+$ ]]; then
    reg="$(grep -lF "\"sessionId\":\"$sid\"" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/sessions/*.json 2>/dev/null | head -1)"
    if [[ -n "$reg" ]]; then
      local regtext; regtext="$(cat "$reg" 2>/dev/null)"
      cwd="$(hook_field cwd "$regtext")"
      [[ "$regtext" =~ \"pid\":([0-9]+) ]] && mine=${BASH_REMATCH[1]}
    fi
  fi
  # Our own variable as a fallback: the hook is a child of the same claude.exe. It only saves
  # the `kill` when the registry entry is missing; a wrong value costs nothing, because the
  # liveness check comes after it.
  [[ -z "$mine" && "${CLAUDE_PID:-}" =~ ^[0-9]+$ ]] && mine=$CLAUDE_PID
  [[ -n "$cwd" ]] || cwd="$(hook_field cwd "$in")"
  [[ -n "$cwd" ]] || return 0
  bridge="$(resolve_bridge 2>/dev/null; printf '%s' "$bridge")"
  [[ -n "$bridge" && -r "$bridge/README.md" ]] || return 0
  u="$(cygpath -u "$cwd" 2>/dev/null)" || u="$cwd"
  if [[ -f "$u/.session-id" ]]; then
    id="$(head -1 "$u/.session-id" | tr -d '\r[:space:]')"
  else
    key="$(printf '%s\n' "$cwd" | path_norm)"
    ids="$(readme_pathmap "$bridge/README.md" | awk -F'\t' -v c="$key" '$2==c{print $1}' | sort -u)"
    [[ -n "$ids" && "$(wc -l <<<"$ids")" -eq 1 ]] || return 0
    id="$ids"
  fi
  [[ "$id" =~ ^[a-z0-9.-]+$ ]] || return 0
  for f in "$(alive_path "$id" "$bridge")" "$(arming_path "$id" "$bridge")"; do
    pid="$(head -1 "$f" 2>/dev/null | tr -cd '0-9')"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null &&
       tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | grep -qE "watch-bridge\.sh ${id//./\\.}( |$)"; then
      cp="$(claude_pid_of "$pid" /proc)"
      [[ -z "$cp" || "$cp" == "$mine" ]] && return 0
      claude_lebt "$cp" && return 0
      # The watcher of a session that ended: nobody reads what it reports.
    fi
  done
  self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd; })"
  reason="No bridge watcher for '$id' -- nothing is delivered to this session. Arm now:"
  reason+=" Bash tool with run_in_background: true, description \"Session bridge: new messages for $id\","
  reason+=" command: bash $self/watch-bridge.sh $id --once"
  reason+=" -- then end the answer without text (arm paragraph of your CLAUDE.md). Reported by the Stop hook."
  reason="${reason//\\/\\\\}"; reason="${reason//\"/\\\"}"
  printf '{"decision":"block","reason":"%s"}\n' "$reason"
}

case "${1:-}" in
  --stop-hook) stop_hook; exit 0 ;;
  --status|-s) status_report "${2:-}"; exit 0 ;;
  --sessions) session_inventory --alle; exit 0 ;;
  --fold|--scan) [[ -n "${2:-}" ]] || usage; fold_report "$2"; exit 0 ;;
  --numbers) numbers_report; exit 0 ;;
  --new-thread) shift; new_thread "$@"; exit 0 ;;
  --new-message) shift; new_message "$@"; exit 0 ;;
  --reap) shift; reap_spinners "$@"; exit 0 ;;
  ""|-h|--help) usage ;;
esac

me="$1"
poll=5
# `--once` deliberately stands BEHIND the id: the process inventory recognises an arm by
# `watch-bridge.sh <id>` and treats anything matching `watch-bridge.sh -...` as a one-shot
# call like `--status`. A `--once` in front of the id would drop out of the inventory -- the
# next arm would never step aside, and `--status` would report the session as unarmed.
once=0
# `--service`: this watcher belongs to NO session, it runs as a service on the machine.
# The flag is not decoration, it answers a question the whole script only knew in one
# direction: "is this watcher delivering?" meant "is there a live wrapper under the
# session binary AND a script of the same id?" everywhere -- and for a service the first
# half is never true by construction. Without the flag it therefore counts as a silent
# remnant: `--status` reports it wrongly, and the next arm cleans it up. Both measured
# before the flag existed. It sits BEHIND the id, for the same reason as `--once`.
service=0
# Whether the interval is given explicitly decides what it means (see "Shared pass" below):
# given, it is "this often over the bridge" as before; not given, the shared cadence applies.
poll_explicit=0
for a in "${@:2}"; do
  case "$a" in
    --once)    once=1 ;;
    --service) service=1 ;;
    -*)        echo "watch-bridge: unknown switch '$a'" >&2; usage ;;
    *)         poll="$a"; poll_explicit=1 ;;
  esac
done
# The interval has to be a number greater than zero. Until 2026-10-09 EVERYTHING unknown
# landed in `poll` -- a `--onc` instead of `--once` became `sleep --onc`, which fails at
# once, and the loop ran over the bridge without a pause: measured 74 passes in 3 s. A `0`
# did the same. Both are a loud failure with `usage` now, instead of a watcher that looks
# as if it were running.
if ! [[ "$poll" =~ ^[0-9]+(\.[0-9]+)?$ ]] || ! awk -v p="$poll" 'BEGIN { exit !(p > 0) }'; then
  echo "watch-bridge: poll interval must be a number greater than 0, not '$poll'" >&2
  usage
fi

# --- Shared pass per machine ----------------------------------------------------------
#
# Found on a Windows desktop with a virus scanner: the scanner process sat at about 18 % CPU
# around the clock, and the watchers looked like the cause: every watcher globbed
# `threads/*/msgs/*.md` every 5 s, and the scanner inspects file system operations.
# CORRECTION (same day, six old-style watchers switched on and off): they raised the
# scanner by about 3 % of a core on average, by about 1 % in quiet periods; most of its load
# comes from elsewhere (docs/watcher.md). The operations still drop by about 85 %.
# Measured with the I/O counter of the process itself
# (`Win32_Process.OtherOperationCount`), 130 threads, 1,779 messages:
#   - one glob pass: about 3,900 operations, i.e. 780/s per watcher; with 12 watchers about
#     9,400/s (the scanner counted 10,500/s; the numbers match, the cause does not, see above).
#   - checking only the 130 `msgs/` folders: about 3,400. Under msys, checking a folder costs
#     nearly as much as listing it; it saves 13 %.
#   - native `dir /s /b`: 2,583. Python `os.scandir`: 700, but starting Python per pass costs
#     more than it saves.
# So the pass itself can hardly be made cheaper. The lever is HOW MANY watchers make it.
#
# Therefore only ONE watcher per machine (strictly: per bridge path and TMPDIR) goes over the
# bridge folder, every `scan_interval` seconds (default 3). It stores the result locally
# (`watch-bridge-list-<key>`, temp + mv, so never half written) and then writes a beat line
# (`watch-bridge-beat-<key>`: time in microseconds, generation, PID). The others read only the
# beat line (17 operations) and read the list only when the generation has changed. They wake
# up `grace` seconds (default 0.5) after the next pass is due. Worst case until delivery:
# scan_interval + grace = 3.5 s; before it was 5 s. Slower than before was explicitly not
# acceptable.
#
# No second process, no service, no election: whoever wrote the beat line last keeps
# scanning. If it is older than scan_interval + grace, the scanner is gone, and whoever sees
# that first scans itself. If several see it at once, they scan twice once; the next time
# only the one whose PID is in the line scans. Scanning twice costs load, never a message.
#
# WHY THIS LOSES NOTHING: `seen` still only receives files that were in a COMPLETE pass. A
# stale list delays, it does not swallow -- whatever it lacks is in the next pass. And a list
# is only adopted if its pass is younger than the one already held: two scanners whose `mv`s
# overtake each other cannot throw a reader back to an older state. Every watcher takes its
# baseline from a pass of its own.
#
# If the command line names an interval (`watch-bridge.sh <id> 1`, as the tests do), it is
# taken as scan_interval -- the old behaviour stays for anyone who asks for it explicitly.
# WATCH_BRIDGE_SHARED=0 switches sharing off (every watcher scans for itself, as before).
shared=1
[[ "${WATCH_BRIDGE_SHARED:-1}" == "0" ]] && shared=0
if (( poll_explicit )); then scan_interval="$poll"; else scan_interval="${WATCH_BRIDGE_SCAN_INTERVAL:-3}"; fi
grace="${WATCH_BRIDGE_GRACE:-0.5}"
if ! [[ "$scan_interval" =~ ^[0-9]+(\.[0-9]+)?$ ]] || ! [[ "$grace" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
  echo "watch-bridge: WATCH_BRIDGE_SCAN_INTERVAL and WATCH_BRIDGE_GRACE must be numbers, not '$scan_interval' / '$grace'" >&2
  usage
fi
# Seconds as a decimal -> microseconds, without a subprocess (`10#`: leading zeros would be
# octal otherwise).
to_us() { # $1 = number, $2 = target variable
  local s="$1" i f=""
  i="${s%%.*}"
  [[ "$s" == *.* ]] && f="${s#*.}"
  f="${f}000000"
  printf -v "$2" '%d' "$(( 10#${i:-0} * 1000000 + 10#${f:0:6} ))"
}
to_us "$scan_interval" scan_interval_us
to_us "$grace" grace_us
if (( scan_interval_us <= 0 )); then
  echo "watch-bridge: WATCH_BRIDGE_SCAN_INTERVAL must be greater than 0, not '$scan_interval'" >&2
  usage
fi

# --- What is already running: step aside or clean up --------------------------
# A watcher survives the end of its session structurally (msys tears the process tree
# apart, and it is attached to no console) — `taskkill /T` never reaches it. But it
# also survives a `/clear` and KEEPS DELIVERING into the fresh context (observed by
# two sessions independently). The two cases need different answers:
#
#   still delivering -> this arm steps aside. No duplicate delivery, and above all no
#                       gap of the kind that disarming before `/clear` tears open.
#   silent remnant   -> reap it and take over.
#
# "Old" means older than 30 s: this arm's own wrapper processes are only seconds old
# and must not be counted.
# Reads the inventory for `handle_existing` -- as a function of its own, because after a
# failed handover it has to be read a SECOND time (otherwise `stale` names the pids that
# just vanished, and Windows reuses pids quickly). Bash scoping is dynamic: the
# assignments here hit the `local` variables of `handle_existing`, not globals.
_read_existing() {
  delivering=0 script_pid="" unattributable=0 wrapper_live=0
  stale=() spin=() orphans=()
  while IFS='|' read -r kind id pid age under started; do
    # An arm whose id cannot be determined: it may be the wrapper of the very process we
    # are about to end as a "silent remnant" -- and it cannot be proven either way, because
    # there is no live parent edge between wrapper and script. So it is counted, not guessed.
    if [[ "$kind" == unknown ]]; then unattributable=$((unattributable+1)); continue; fi
    # Orphaned consoles with sustained load belong to NO id -- collect them separately,
    # before any id filter. Exactly this blindness is why the incident ran for fourteen
    # hours although a reaper existed.
    if [[ "$kind" == spinner ]]; then
      [[ -n "${pid:-}" ]] && spin+=("$pid")
      continue
    fi
    [[ "$kind" == script || "$kind" == wrapper || "$kind" == service ]] || continue
    [[ "${id:-}" == "$me" ]] || continue
    # Until 2026-10-08 this read `age -gt 30 || continue`, and the filter had TWO jobs.
    # The first -- "is this me?" -- it did badly: if the own arm had waited longer for the
    # lock it was older itself and stepped aside in favour of itself. `drop_own_tree` does
    # that job now; what arrives here is foreign. The second job only became visible once
    # the filter was gone: it protected YOUNG foreign processes from being cleared -- a
    # second arm whose wrapper is up and whose script is still coming, and any shell whose
    # command line merely mentions `watch-bridge.sh <id>`. In a trial run without the
    # filter, an arm took exactly such a query shell for a "wrapper without script" and
    # killed it. So the age now applies to `stale` only: a young foreign arm counts as a
    # predecessor (then this arm steps aside), but it is never cleared.
    # A running service IS the predecessor to step aside for, and it never belongs in
    # `stale`. Exactly that happened on the first trial run: the delivery service was
    # running, the next start took it for a silent remnant and killed it. Nothing was
    # lost (the mark carries over), but every start would have killed and restarted it,
    # and in that gap nobody delivers.
    if [[ "$kind" == service ]]; then
      script_pid="$pid"; wrapper_live=1
      continue
    fi
    # An orphaned script (`mark_script_readers`: `V`) is neither the predecessor nor a
    # remnant that needs the guards below. It is not `script_pid`: next to a live wrapper it
    # made the pair "delivering", this arm stepped aside, and `alive_adopt` took the
    # orphan's pid as the sign of life. It is not in `stale` either: the age filter there
    # protects a second arm that is still starting, and an orphan is most often seconds old
    # (the `&` call and the proper arm six seconds apart).
    if [[ "$kind" == script && "$under" == V ]]; then orphans+=("$pid"); continue; fi
    [[ "$kind" == wrapper && "$under" == 1 ]] && wrapper_live=1
    [[ "$kind" == script ]] && script_pid="$pid"
    [[ "${age:-0}" -gt 30 ]] && stale+=("$pid")
  done < <(watcher_inventory)
}

handle_existing() {
  [[ -z "${WATCH_BRIDGE_NO_REAP:-}" ]] || return 0

  # Serialised: eleven arms within twelve seconds (the incident at `reap_spinners`) mean
  # eleven simultaneous full scans over a few hundred processes on four cores -- and
  # eleven consoles opened at once, each of which can stay behind as a spinner. The
  # same local mkdir lock as in `--new-thread`, and for the same reason in $TMPDIR
  # rather than in the bridge.
  #
  # Whoever does not get it carries on ANYWAY: the lock calms the rush, it is not a
  # correctness criterion. An arm that aborted here would be a gap in delivery -- and
  # that is more expensive than a duplicate scan.
  local lock="${TMPDIR:-/tmp}/watch-bridge-arm.lock" i=0 locked=0
  # Leftover of a crashed arm: cleared after two minutes.
  [[ -d "$lock" ]] && [[ -n "$(find "$lock" -maxdepth 0 -mmin +2 2>/dev/null)" ]] && rmdir "$lock" 2>/dev/null
  while [[ $i -lt 60 ]]; do
    if mkdir "$lock" 2>/dev/null; then locked=1; break; fi
    i=$((i+1)); sleep 0.5
  done

  local kind id pid age under started
  local delivering=0 script_pid="" unattributable=0 wrapper_live=0
  local -a stale=() spin=() orphans=()
  _read_existing

  # "Delivering" here means what it means in --status: a wrapper under claude.exe AND a
  # script of the same id. Until 2026-09-14 the wrapper alone was enough -- and a wrapper
  # whose script is dead delivers nothing. A session hit exactly that on 2026-09-11: the
  # first arm stepped aside with "already delivering (PID ?)", --status said "no watcher"
  # four minutes later, and the session received nothing until it was armed a second time
  # by hand.
  #
  # This is the MIRROR IMAGE of the id-less-arm case, not a repeat of it: there a live arm
  # counted as a remnant and was cleared, here a remnant counted as live. That decision is
  # untouched -- arms without a determinable id are already out via `continue` above, so
  # wrapper_live never sees them.
  #
  # The startup case (own wrapper up, own script just there) was covered by a 30-second
  # filter until 2026-10-08; now the arm does not see itself at all.
  [[ $wrapper_live -eq 1 && -n "$script_pid" ]] && delivering=1

  # ALWAYS reap spinners -- even if this arm is about to step aside. They have nothing
  # to do with delivery, and every second costs CPU time.
  if [[ ${#spin[@]} -gt 0 ]]; then
    local slist; slist=$(IFS=,; echo "${spin[*]}")
    powershell.exe -NoProfile -NonInteractive \
      -Command "Stop-Process -Id $slist -Force -ErrorAction SilentlyContinue" >/dev/null 2>&1
    echo "watch-bridge: killed ${#spin[@]} orphaned console(s) with sustained load (PID $slist)" >&2
  fi

  # Orphaned scripts of this id: ALWAYS end them, like the spinners -- also when this arm
  # steps aside, and also while an arm without a determinable id runs. Nobody reads what
  # they report, so ending one cannot cut a delivery. Leaving one is not harmless: it
  # enters each message into the mark after an `echo` into the void, and the next arm then
  # takes over a mark that already lists a message nobody was told about.
  # Why the id-less guard does not apply: that guard exists because a remnant of this id
  # might be the live script of such an arm, and nothing proves otherwise. `V` is that
  # proof: its msys parent is 1, or a known wrapper outside claude.exe. An id-less wrapper
  # is not in the inventory as a wrapper, so it cannot produce a `V`.
  # Without /proc there is no verdict, `orphans` stays empty, and nothing changes.
  if [[ ${#orphans[@]} -gt 0 ]]; then
    local olist; olist=$(IFS=,; echo "${orphans[*]}")
    powershell.exe -NoProfile -NonInteractive \
      -Command "\$ziel = @($olist); Get-CimInstance Win32_Process | Where-Object { \$ziel -contains [int]\$_.ProcessId -and \$_.CommandLine -like '*watch-bridge.sh*' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force -ErrorAction SilentlyContinue }" >/dev/null 2>&1
    echo "watch-bridge: ended orphaned script(s) of '$me' (PID $olist) -- no session read them." >&2
  fi

  # Stepping aside is only safe while the predecessor KEEPS LIVING -- and at the moment of
  # the decision this arm cannot know that. Reported from the field: an arm stepped aside
  # correctly, the predecessor was gone seconds later, and the id stood there with NO
  # watcher -- no message, no warning. Two messages addressed to that session sat in the
  # gap and were found nearly two hours late, by accident.
  #
  # The inventory cache is NOT the cause: it is keyed on `$$`, so a fresh arm always builds
  # a fresh one. This is a genuine race -- data from now, predecessor dead a second later.
  # The window grew when orphaned scripts started ending themselves instead of polling for
  # ever: before that, the remnant you stepped aside for at least kept delivering.
  #
  # So look twice, with a gap. The gap is measured against the cause: an orphaned script
  # notices its missing shell at the head of its next pass, within `poll` seconds. Only the
  # arm that was about to exit anyway pays for it.
  if [[ $delivering -eq 1 ]]; then
    local handover="${WATCH_BRIDGE_HANDOVER_WAIT:-8}"
    if [[ "$handover" != 0 ]]; then
      sleep "$handover"
      # Fresh inventory: this process's cache is warm by now and would simply repeat the
      # answer from before -- the very answer under test here.
      rm -f "${TMPDIR:-/tmp}/watch-bridge-inv.$$" 2>/dev/null
      if [[ "$(delivery_state "$me")" != delivering ]]; then
        echo "watch-bridge: the watcher this arm was about to step aside for" \
             "(PID $script_pid) disappeared within ${handover}s -- this arm takes over." >&2
        # Read the inventory AGAIN: `stale` would otherwise come from before the sleep and
        # name exactly the pids that have provably vanished -- and Windows reuses pids
        # quickly, so the `Stop-Process` below could hit a stranger.
        _read_existing
        delivering=0
      fi
    fi
  fi

  if [[ $delivering -eq 1 ]]; then
    [[ $locked -eq 1 ]] && rmdir "$lock" 2>/dev/null
    # Deliberately stdout: this is the only notification this arm produces, and it
    # explains to the fresh context why its monitor ends immediately.
    # No more ${script_pid:-?}: given the condition above the pid cannot be empty here.
    # That "?" was the only visible trace of the bug, and it sat in a sentence that gives
    # the all-clear.
    # NO ALL-CLEAR ANY MORE (2026-09-26, field report). This line used to end with "delivery
    # continues unchanged" -- a promise this arm cannot keep: it has seen the predecessor
    # alive twice (hand-over check), not into the future. Together with a house rule that arms
    # are not narrated in chat, the sentence produced the very state the push path exists to
    # prevent: a session that believes it is armed and is silent. One session read four such
    # step-asides before the repetition made it suspicious -- the message itself gave no cause.
    echo "watch-bridge: a watcher for '$me' is already delivering (PID $script_pid) —" \
         "this arm ends. Whether the predecessor keeps running, only" \
         "'watch-bridge.sh --status $me' can tell."
    alive_adopt "$script_pid"
    exit 0
  fi

  # A shell without its script. Until 2026-09-14 this was the silent step-aside above.
  # Now this arm takes over -- and says what it found, or the repair would be invisible.
  if [[ $wrapper_live -eq 1 && -z "$script_pid" ]]; then
    echo "watch-bridge: found a shell without its script for '$me' — it delivers nothing." >&2
    echo "              This arm takes over." >&2
  fi

  # Reap only when the situation is UNAMBIGUOUS. If an arm without a determinable id is
  # running, the supposed remnant may be its live script -- and this very step cut one
  # session's delivery for half an hour before the guard existed. The duplicate watcher that
  # may arise instead is VISIBLE (`--status` reports DOUBLE ARM, every message arrives
  # twice); severed delivery is not. Between visible too-much and invisible too-little we
  # choose too-much.
  if [[ ${#stale[@]} -gt 0 && $unattributable -gt 0 ]]; then
    echo "watch-bridge: $unattributable arm(s) without a determinable id are running -- the" >&2
    echo "              supposed remnant of '$me' (PID ${stale[*]}) is left untouched." >&2
    echo "              Look with: watch-bridge.sh --status" >&2
  elif [[ ${#stale[@]} -gt 0 ]]; then
    local list; list=$(IFS=,; echo "${stale[*]}")
    # Only what still carries a watch-bridge command line at the moment of ending is ended:
    # between inventory and Stop-Process a pid may have been freed and reused. Check and
    # end in the same call, no second window in between.
    powershell.exe -NoProfile -NonInteractive \
      -Command "\$ziel = @($list); Get-CimInstance Win32_Process | Where-Object { \$ziel -contains [int]\$_.ProcessId -and \$_.CommandLine -like '*watch-bridge.sh*' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force -ErrorAction SilentlyContinue }" >/dev/null 2>&1
    echo "watch-bridge: removed silent remnant of '$me' (PID $list)" >&2
  fi

  [[ $locked -eq 1 ]] && rmdir "$lock" 2>/dev/null
  return 0
}
# Before `handle_existing`, not after: its run time is the window (see `arming_path`). The
# bridge is resolved in a subshell like in `alive_adopt` -- a missing folder still fails
# further down, as before.
arming_file=""
if (( ! service )); then
  arming_file="$(b="$(resolve_bridge 2>/dev/null; printf '%s' "$bridge")"; [[ -n "$b" ]] && arming_path "$me" "$b")"
  if [[ -n "$arming_file" ]]; then
    printf '%s\n' "$$" > "$arming_file" 2>/dev/null || true
    trap '[[ "$(head -1 "$arming_file" 2>/dev/null)" == "$$" ]] && rm -f "$arming_file"' EXIT
  fi
fi
handle_existing

resolve_bridge

# `fm_field` lives further up (before `name_hint`, which needs it in the fold -- bash only
# knows a function from its definition on, and the fold runs before this point).

# Am I addressed? `to:` may be a list: `to: app, app-b`.
# Compare TOKEN-exact, never as a substring: participant ids grow prefixes of each
# other — `app` / `app-b` / `app-product` and `mail` / `mail-work` — and a substring
# test would deliver `to: mail-work` to `mail` as well.
# `all` falls through this check by itself (it is nobody's id) and therefore stays
# unpushed, including as part of a list.
addressed() { # $1=to-field
  # Split on commas ONLY; whitespace around the ids does not matter. Until 2026-10-09 this
  # read `for t in ${1//,/ }` unquoted: a `*` in the field became a glob over the watcher's
  # working directory (a file named like the id would have delivered), and spaces separated
  # as well -- against the protocol. `local -` confines `set -f` to this function.
  local -; local t; set -f
  local -a parts; IFS=',' read -r -a parts <<< "$1"
  for t in "${parts[@]}"; do
    t="${t#"${t%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
    [[ "$t" == "$me" ]] && return 0
  done
  return 1
}

# Nearly addressed: `to: alice+bob`.
#
# `addressed` splits on commas ALONE and compares token-exact -- deliberately, or a message to
# `gmail-csitte` would also reach `gmail`. A pair joined by `+` is therefore ONE token and hits
# nobody: no push, and the start scan folds on `owner`, not on `to:`. The message sits correctly
# in its thread and still reaches no one -- the quietest failure this protocol has. One such
# message lay unread for three hours until a human asked about it.
#
# MEASURED over every `to:` line in our own bridge (threads/ and archive): 2,697 single
# recipients, 557 comma lists, 8 with a `+`. All eight came from one sender, all within 48
# hours, and every one of them named two real participant ids -- there was not a single case
# where a `+` meant anything else.
#
# WHY NOT MAKE `+` A SECOND SEPARATOR (the obvious fix, and the one the reporter proposed):
# the same thing would then have two valid spellings. The protocol prescribes the comma, and
# 557 comma lists run on it without a single failure; a second accepted form makes a third one
# easier, and the next trap looks different again. So nothing is delivered here. What happens
# instead is that the situation is named -- on stdout, i.e. as a notification, because it asks
# for an action: read the thread, ask the sender for the comma form.
#
# THE LIMIT, named: a delivery service with no session (`--service`) writes its stdout to a log
# file nobody reads, so for it this stays quiet. Its cover is the recipient's own polling.
near_miss() { # $1=to-field
  local -; local t p; set -f
  local -a parts; IFS=',' read -r -a parts <<< "$1"
  for t in "${parts[@]}"; do
    # A token that carries the id only WRAPPED: joined with `+`, in brackets or quotes
    # (`[a, b]`, `"a"` -- one real case in 3,707 `to:` lines of our bridge, it hit nobody and
    # said nothing), or separated by spaces instead of commas. Strip the wrapping, test the
    # rest.
    p="${t//[][\"]/ }"; p="${p//\'/ }"; p="${p//+/ }"
    # shellcheck disable=SC2086  # word splitting is the point, globbing is off
    for p in $p; do
      [[ "$p" == "$me" ]] && return 0
    done
  done
  return 1
}

shopt -s nullglob
# `=()`, not a bare `declare -A`: under `set -u` bash 5.3 calls a declared but never
# assigned array unbound, and `${#seen[@]}` in the grace line killed the first arm on an
# empty bridge -- every new installation (26.11.2026).
declare -A seen=()
declare -A retry=()

# How often a file that is not readable yet is looked at again before the watcher
# gives up on it. A synced folder (Drive, Dropbox, a network share) can publish the
# NAME before the content has arrived; ticking such a file off on first sight loses
# the message for good -- the name sits in `seen` and is never read again. Seen in
# production exactly once, and it is invisible when it happens: the watcher ran, the
# messages before and after arrived, and the one in between was never reported.
# Generous by default, because a cold sync client can take minutes to catch up.
# What is counted is passes, what was meant is a TIME: 40 times 5 s = 200 s. With the shared
# cadence a pass comes every 3 s, so the default stays at 200 s rather than at 40 passes.
# With an explicit interval the old number applies.
if (( poll_explicit )); then
  retry_max="${WATCH_BRIDGE_RETRIES:-40}"
else
  retry_max="${WATCH_BRIDGE_RETRIES:-$(( (200000000 + scan_interval_us - 1) / scan_interval_us ))}"
fi

# --- The hook: deliver to something that is not a Claude session ---------------------
#
# A bridge participant can have an id and no session at all -- a bot reading the folder
# through a cloud connector, for instance. It gets no push, because "push" here means
# "wake a running session", and it arms nothing. The hook turns the same event into an
# arbitrary command.
#
# DELIBERATELY A COMMAND, NOT A URL: everything that makes this a delivery to one
# particular endpoint stays outside the watcher, and the addressing rule (`addressed`,
# token-exact) stays in ONE place. A second copy in another language is the expensive
# part of any other design.
#
# WHAT THE HOOK SEES: `WB_*` in its ENVIRONMENT, never on the command line -- a message
# body full of backticks and quotes on a command line is the quoting trap this protocol
# has paid for twice already.
#
# TWO PROPERTIES THAT ARE NOT NEGOTIABLE:
#   (1) It runs in the BACKGROUND. A sender that retries would otherwise hold up the
#       loop, and nothing else is delivered while it waits.
#   (2) Its output goes to /dev/null. This watcher's stdout is the wire a harness turns
#       into a notification; whatever the hook writes there would reach a session as if
#       it were a bridge message.
on_message="${WATCH_BRIDGE_ON_MESSAGE:-}"

# Does a `sets-owner: <me>` wake as well, even without being named in `to:`?
#
# OFF BY DEFAULT, and that is not a forgotten switch: for a session it would be a change
# in behaviour -- it would start receiving messages not addressed to it. Whoever needs it
# is a delivery service, and that sets it in its own start line, not in documentation
# somebody would have to read.
#
# WHY IT HAS TO EXIST: a wake-up that only reads `to:` stays silent in exactly the case
# where somebody hands a thread over correctly -- `sets-owner` set, the name not also
# written into `to:`. That is the common case, and the same finding that made the fold
# grow a stand-in mode for owners that have no session of their own.
wake_on_owner="${WATCH_BRIDGE_WAKE_ON_OWNER:-}"

# --- Local delivery -------------------------------------------------------------------
#
# A second inbox next to the bridge: if `<drop>/<id>/` holds a `*.md`, the watcher reports
# its first line like a bridge message and wakes the session. The first user was a to-do
# list: when the owner edits an entry that belongs to a session, a local service drops a
# note here, and the session hears about it without polling anything itself.
#
# Why not a bridge message: the bridge travels to every machine, but such a note is meant
# for the session that runs HERE -- on the other machine it would sit until that session's
# next start, days later. And a sender without a session has no place in the participants
# table.
#
# Write-once does not apply: the file is a note to one session, not part of the protocol.
# After reporting it moves to `delivered/` next to it (for looking back; whoever drops
# notes cleans up). Same order as for the mark: `echo` first, then `mv` -- if the watcher
# dies on the `echo`, the file is still there for the next arm. Writers must drop
# atomically (write `.<name>.tmp`, then rename); only `*.md` is read.
# `WATCH_BRIDGE_DROP=` (empty) turns it off.
drop_dir="${WATCH_BRIDGE_DROP-$HOME/.config/session-bridge/drop}"
[[ -n "$drop_dir" ]] && drop_dir="$drop_dir/$me"

# --- The mark: the watcher's state survives a re-arm ---------------------------------
#
# If the thing that runs this watcher puts a DEADLINE on it, the watcher is stopped and
# started again for as long as it is needed. In the setup this was written for, the harness
# caps every background watch at 30 minutes (asked for 60, got 30 -- measured, not assumed),
# so in one night the watcher was re-armed twelve times. The script does not end by itself;
# it is ended.
#
# That left a hole. Everything that exists when the watcher starts is baseline (below) and is
# never reported. A message that lands in the gap between "stopped" and "started again" falls
# through BOTH nets: no push, because to the new watcher it is old, and no start scan, because
# that ran hours ago. The gap is usually seconds; if the session is busy, minutes.
#
# So the watcher writes the files it has seen into a mark. If a new watcher finds a FRESH
# mark, that mark REPLACES the baseline: what is in it is old, everything else is new and gets
# reported. If the mark is older than WATCH_BRIDGE_STATE_MAX_AGE (default 3600 s) it is not
# used -- then the pause was not a re-arm but a session change or a reboot, and the start scan
# is the right tool for that. The default is twice the deadline above, so that a late re-arm
# still benefits.
#
# Why the file NAMES and not a timestamp: a sync client carries the ORIGINAL mtime across the
# machine boundary. A message written on machine A at 01:00 and visible on machine B at 01:02
# still has mtime 01:00 -- a "mtime > last run" comparison would have discarded it. The name
# is the only quantity that does not lie.
#
# The mark is keyed by id AND bridge path: a test bridge must not read the mark of a live one,
# and the other way round. WATCH_BRIDGE_STATE=0 turns it all off.
state_file=""
if [[ "${WATCH_BRIDGE_STATE:-1}" != "0" ]]; then
  state_key="$(printf '%s' "$bridge" | cksum | tr -cd '0-9')"
  state_file="${TMPDIR:-/tmp}/watch-bridge-seen-${me}-${state_key}"
  # Do not let the marks of dead ids pile up (same as for the inventory cache).
  # ... but NEVER the own one: it used to be deleted here BEFORE `state_load` could look at
  # it. After a day's pause the arm found no mark, took a silent baseline -- and the one
  # message that demands an action (ATTENTION + fold) never came. The own mark is read,
  # reports its age, and the first save replaces it; marks of dead ids are still removed.
  find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'watch-bridge-seen-*' ! -name "watch-bridge-seen-${me}-*" -mmin +1440 -delete 2>/dev/null || true
fi
# Sign of life for the Stop hook. A `--once` arm ends after every delivery, and until now the
# re-arm depended on the session's discipline alone. The mark is no sign of life: right after a
# delivery it is fresh while the watcher is already gone. Hence a file of its own with the PID,
# written only HERE, after `handle_existing`: an arm that steps aside has already ended by then
# and does not overwrite the file of the watcher that delivers. Only its owner removes it. A
# leftover after `kill -9` does no harm, `--stop-hook` checks the PID.
alive_file="$(alive_path "$me" "$bridge")"
if (( ! service )); then
  alive_write "$$" "$alive_file"
  # The final file first, then the provisional one goes: the hook always sees one of them.
  [[ -n "$arming_file" && "$(head -1 "$arming_file" 2>/dev/null)" == "$$" ]] && rm -f "$arming_file"
  trap '[[ "$(head -1 "$alive_file" 2>/dev/null)" == "$$" ]] && rm -f "$alive_file"' EXIT
fi

state_max_age="${WATCH_BRIDGE_STATE_MAX_AGE:-3600}"
# How often the mark proves it is still alive while nothing arrives (reasoning at the loop).
state_touch_every="${WATCH_BRIDGE_STATE_TOUCH:-60}"
state_touched=0
# Cold start: a sync client shows part of the folders first and loads the rest over the
# next seconds. A baseline taken in that moment is short, and whatever appears afterwards is
# "new" to this watcher -- a whole thread, delivered to a session that read it long ago; a
# `--once` arm then ends on the first of them. So the baseline waits
# `WATCH_BRIDGE_BASELINE_SETTLE` seconds (default 5, like the fold) and takes in what came
# in the meantime, at most `WATCH_BRIDGE_BASELINE_ROUNDS` times; 0 switches it off. Only
# for a real baseline (no mark adopted) -- once per session.
baseline_settle="${WATCH_BRIDGE_BASELINE_SETTLE:-5}"
baseline_rounds="${WATCH_BRIDGE_BASELINE_ROUNDS:-3}"

# The mark is unusable: this is the only situation in which a re-arm can still swallow
# something -- it falls back to baseline, so whatever arrived during the pause is old to it.
# That is why THIS message goes to stdout while the others go to stderr: the harness only
# turns stdout lines into a notification, stderr ends up in a file no session reads
# (measured 2026-09-18 -- the message used to be on stderr and was therefore wired to a
# dead line). A message that demands an ACTION belongs in the channel that reaches the
# session; the adoption message stays on stderr because it is the normal case and fires
# around a dozen times per sitting.
# Session start: at start a session arms and folds right after (see the arm paragraph), so
# the fold already covers the gap. After a night the mark is always stale, though, and until
# 2026-10-20 the start arm therefore ended after five seconds with an ATTENTION that asks for
# an action that was just taken: one extra re-arm per session per morning, for nothing. The
# start is recognised from the session registry (`~/.claude/sessions/*.json`, fields `cwd`
# and `startedAt`): if a session in a directory of this id started at most
# `WATCH_BRIDGE_START_WINDOW` seconds ago (default 600, 0 turns it off), this arm counts as
# the start arm -- a line on stderr, no exit.
# The price, named: a SECOND session in the same directory, freshly started, would make the
# re-arm of an old one whose watcher was gone for over an hour look like a start as well. The
# registry does not say which process started us (the parent chain breaks on Windows).
# Path matching as in `session_inventory`: the whole path, and a path claimed by several ids
# does not count -- report, don't guess.
start_window="${WATCH_BRIDGE_START_WINDOW:-600}"
start_arm=0
session_start_arm() {
  [[ "$start_window" =~ ^[0-9]+$ ]] && (( start_window > 0 )) || return 1
  local dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions"
  [[ -d "$dir" && -r "$bridge/README.md" ]] || return 1
  local map paths now f cwd st n
  map="$(readme_pathmap "$bridge/README.md")"
  paths="$(awk -F'\t' -v i="$me" '$1==i{print $2}' <<<"$map")"
  [[ -n "$paths" ]] || return 1
  now=$(date -u +%s)
  for f in "$dir"/*.json; do
    [[ -f "$f" ]] || continue
    cwd=$(grep -oE '"cwd":"[^"]*"' "$f" | head -1 | cut -d'"' -f4 | path_norm)
    [[ -n "$cwd" ]] || continue
    grep -qxF -- "$cwd" <<<"$paths" || continue
    n=$(awk -F'\t' -v c="$cwd" '$2==c{print $1}' <<<"$map" | sort -u | wc -l)
    (( n == 1 )) || continue
    st=$(grep -oE '"startedAt":[0-9]+' "$f" | head -1 | cut -d: -f2)
    [[ -n "$st" ]] || continue
    st=$(( now - st / 1000 ))
    if (( st >= 0 && st <= start_window )); then start_age=$st; return 0; fi
  done
  return 1
}

state_unusable() {
  if session_start_arm; then
    start_arm=1
    echo "watch-bridge: the mark for '$me' $1 -- session start detected (session up ${start_age}s)." >&2
    echo "              The start scan (--fold) covers the gap; this arm stays." >&2
    return 0
  fi
  echo "watch-bridge: ATTENTION -- the mark for '$me' $1 and was not adopted."
  echo "              Whatever arrived in the re-arm gap is baseline to this watcher."
  echo "              Fold once now: watch-bridge.sh --fold $me"
}

# Load the mark. 0 = adopted (the baseline is then skipped), 1 = not usable.
state_load() {
  [[ -n "$state_file" && -e "$state_file" ]] || return 1
  if [[ ! -r "$state_file" ]]; then
    # Present but unreadable: the same loss as an empty one -- a predecessor existed and its
    # state cannot be had. Until now a silent `return 1`, and under `--once` the arm ended
    # after the baseline without a word.
    state_unusable "is not readable"
    return 1
  fi
  local now mt age line n=0
  now=$(date -u +%s)
  mt=$(date -u -r "$state_file" +%s 2>/dev/null) || return 1
  [[ -n "$mt" ]] || return 1
  age=$(( now - mt ))
  if (( age > state_max_age )); then
    state_unusable "is ${age}s old (limit ${state_max_age}s)"
    return 1
  fi
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    seen["$line"]=1; n=$(( n + 1 ))
  done < "$state_file"
  if (( n == 0 )); then
    # The file is there but empty or unreadable: there WAS a predecessor, its state is gone.
    # Same loss as the stale case, so the same message.
    state_unusable "is empty or unreadable"
    return 1
  fi
  echo "watch-bridge: mark from ${age}s ago adopted ($n files) -- what arrived in the re-arm" >&2
  echo "              gap is reported instead of being swallowed as baseline." >&2
  return 0
}

# Write the mark: temp + mv, so a watcher starting at the same moment never reads half of it.
# Write the mark: temp + mv, so an arm starting at the same moment never reads half of it.
# And prune it to what EXISTS: the mark used to carry every file ever seen, also after its
# thread was archived -- one mark on a desktop had 1,440 lines, 613 of them paths that no
# longer existed. Now it keeps what the glob finds right now; the price is named: a thread
# brought back from `_archive/` is new to the next arm (noise, never a loss). An empty glob
# (a sync hiccup) prunes nothing -- otherwise the next arm would find an empty mark, and
# that is an ATTENTION.
state_save() {
  [[ -n "$state_file" ]] || return 0
  local tmp="$state_file.$$" f n=0
  local -A cur=()
  # The holdings of the current pass, not a glob of its own: that cost 3,900 file system
  # operations per delivery, and `list` is the same glob, at most one cycle old.
  for f in "${list[@]}"; do cur["$f"]=1; n=$(( n + 1 )); done
  if (( n > 0 )); then
    for f in "${!seen[@]}"; do [[ -n "${cur[$f]:-}" ]] && printf '%s\n' "$f"; done > "$tmp" 2>/dev/null
  else
    printf '%s\n' "${!seen[@]}" > "$tmp" 2>/dev/null
  fi
  if [[ -s "$tmp" ]]; then
    mv -f "$tmp" "$state_file" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  else
    rm -f "$tmp" 2>/dev/null
  fi
  return 0
}

# An orphaned watcher ends by itself.
#
# When a monitor expires the harness only ends the SHELL (`bash -c ...`), not the script. The
# script keeps running idle and keeps polling the bridge. With a watch that expires every 30
# minutes that leaves two remnants per session and hour. Counted on one machine after eight
# and a half hours: 159 live scripts across 7 sessions, each about 1 % of a core, together
# one and a half cores -- and every one of them polling. The arming path does not clean them
# up either, because it touches nothing while an arm without a determinable id is running,
# and on a machine with two checkouts sharing a CLAUDE.md that is the permanent state.
#
# From outside a remnant is hard to tell apart; from inside it is easy: the shell is the msys
# PARENT of the script. Measured: for a live arm `$PPID` exists, for six remnants out of six
# it does not. (At the WINDOWS level the parent chain breaks immediately -- that finding
# stands; the msys level carries.) `kill -0` is a builtin, so the check costs no process.
#
# Checked only if the parent was PROVABLY alive at startup. If `$PPID` is 1 or already gone
# (hand start from a foreign process, an exec optimisation in the shell), the old behaviour
# applies -- otherwise a healthy watcher would end itself on its first pass, and that is the
# most expensive state there is. WATCH_BRIDGE_ORPHAN_EXIT=0 turns it off.
#
# The check sits BEFORE the pass, not after: a remnant should not look at another message.
# If the shell dies IN THE MIDDLE of a pass, the safety net below still applies (the `echo`
# into a reader-less pipe ends the script before `state_save`).
parent_pid="$PPID"
parent_watch=0
if [[ "${WATCH_BRIDGE_ORPHAN_EXIT:-1}" != "0" && "${parent_pid:-0}" -gt 1 ]] \
   && kill -0 "$parent_pid" 2>/dev/null; then
  parent_watch=1
fi

# --- Shared pass: the mechanism (reasons above at `shared`) ---------------------------
declare -a list=()
list_gen=""         # generation of the holdings in `list` ("" = none yet)
list_time=0         # start (microseconds) of the pass `list` comes from
list_rejected=""    # generation rejected as older: do not read it again every cycle
role=scanner        # scanner | reader -- only decides when the next pass is due
anchor_us=0         # time of the beat line the next wake-up refers to
scan_list=""
scan_beat=""
if (( shared )); then
  scan_key="$(printf '%s' "$bridge" | cksum | tr -cd '0-9')"
  scan_list="${TMPDIR:-/tmp}/watch-bridge-list-${scan_key}"
  scan_beat="${TMPDIR:-/tmp}/watch-bridge-beat-${scan_key}"
  # Leftovers of test bridges and aborted temp files; in operation these are written every 3 s.
  find "${TMPDIR:-/tmp}" -maxdepth 1 \( -name 'watch-bridge-list-*' -o -name 'watch-bridge-beat-*' \) \
    -mmin +1440 -delete 2>/dev/null || true
fi

now_us() { local t="$EPOCHREALTIME"; printf -v "$1" '%s' "${t//[.,]/}"; }

# Go over the bridge folder ourselves and, when shared, store the result for the others.
# $1 = start (microseconds), $2 = generation currently on disk ("" = none).
own_pass() {
  local start="$1" disk="${2:-}" f new old end
  local -a l=()
  for f in "$bridge"/threads/*/msgs/*.md; do l+=("$f"); done
  local IFS=$'\n'
  new="${l[*]-}"; old="${list[*]-}"
  IFS=$' \t\n'
  role=scanner
  anchor_us="$start"
  if [[ "$new" == "$old" && -n "$list_gen" ]] && { (( ! shared )) || [[ "$disk" == "$list_gen" ]]; }; then
    :   # nothing new, and the disk already holds this state: only the beat line
  else
    list=("${l[@]}")
    list_gen="$start-$$"
    list_time="$start"
    if (( shared )); then
      local tmp="$scan_list.$$"
      if { printf '# watch-bridge-list %s %s\n' "$list_gen" "$bridge"
           (( ${#list[@]} )) && printf '%s\n' "${list[@]}"
           printf '# end %s\n' "$list_gen"; } > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$scan_list" 2>/dev/null || rm -f "$tmp" 2>/dev/null
      else
        rm -f "$tmp" 2>/dev/null
      fi
    fi
  fi
  if (( shared )); then
    # The time in the beat line is the time AFTER storing: readers wake up relative to it,
    # so the list is already there when they come.
    now_us end
    printf '%s %s %s\n' "$end" "$list_gen" "$$" > "$scan_beat" 2>/dev/null
    anchor_us="$end"
  fi
}

# Adopt the stored list. 0 = adopted or deliberately kept, 1 = unusable.
list_load() {
  local -a L=()
  local g z n now
  { mapfile -t L < "$scan_list"; } 2>/dev/null || return 1
  n=${#L[@]}
  (( n >= 2 )) || return 1
  g="${L[0]#\# watch-bridge-list }"; g="${g%% *}"
  [[ "${L[0]}" == "# watch-bridge-list $g $bridge" && "${L[n-1]}" == "# end $g" ]] || return 1
  z="${g%%-*}"
  [[ "$z" =~ ^[0-9]+$ ]] || return 1
  # Older than what we hold: keep ours. Unless what we hold lies in the FUTURE -- then the
  # clock was set back, and without this exception every new list would count as older
  # until the clock caught up again: a reader deaf for as long as the clock jumped.
  now_us now
  if (( z < list_time && list_time <= now )); then list_rejected="$g"; return 0; fi
  list=("${L[@]:1:n-2}")
  list_gen="$g"
  list_time="$z"
  return 0
}

# Get the holdings for this pass: read them if someone else scanned recently, scan otherwise.
fetch_pass() {
  local now b_time="" b_gen="" b_pid="" age
  now_us now
  if (( ! shared || baseline )); then own_pass "$now" ""; return; fi
  { read -r b_time b_gen b_pid < "$scan_beat"; } 2>/dev/null
  if ! [[ "$b_time" =~ ^[0-9]+$ && -n "$b_gen" ]]; then own_pass "$now" ""; return; fi
  age=$(( now - b_time ))
  if [[ "$b_pid" == "$$" ]] || (( age < 0 || age >= scan_interval_us + grace_us )); then
    own_pass "$now" "$b_gen"; return
  fi
  role=reader
  anchor_us="$b_time"
  if [[ "$b_gen" != "$list_gen" && "$b_gen" != "$list_rejected" ]]; then
    list_load || own_pass "$now" "$b_gen"
  fi
}

# Wait until the next pass is due: the scanner one interval after its beat line, a reader
# one grace period later. Floor 50 ms, so that an arithmetic slip never becomes a busy loop
# over the bridge folder.
pause() {
  local now d max="$(( scan_interval_us + grace_us ))" s
  now_us now
  if [[ "$role" == reader ]]; then d=$(( anchor_us + max - now )); else d=$(( anchor_us + scan_interval_us - now )); fi
  (( d < 50000 )) && d=50000
  (( d > max )) && d=$max
  printf -v s '%d.%06d' "$(( d / 1000000 ))" "$(( d % 1000000 ))"
  sleep "$s"
}

baseline=1
state_load && baseline=0
# `--once` with an unusable mark: the ATTENTION notice above asks for an action, and under
# `--once` stdout only reaches the session when the process ENDS. So end after the baseline
# pass, so the notice arrives; the session folds and re-arms.
once_exit_after_baseline=0
# Not for the start arm: its message asked for nothing, see `session_start_arm`.
(( once )) && (( ! start_arm )) && [[ $baseline -eq 1 && -n "$state_file" && -e "$state_file" ]] && once_exit_after_baseline=1
while true; do
  if (( parent_watch )) && ! kill -0 "$parent_pid" 2>/dev/null; then
    echo "watch-bridge: the shell (msys pid $parent_pid) is gone — this watcher for '$me' ends." >&2
    exit 0
  fi
  state_dirty=0
  delivered=0
  # A flag of its own for "reported, not delivered". It must NOT be called `delivered` -- nothing
  # was, and the hook deliberately does not run. It must trigger the same exit though: in
  # `--once` mode stdout reaches the session only when the process ENDS, so a warning without an
  # exit would sit in the output file and be read at the next real delivery -- exactly as quiet
  # as the failure it reports.
  reported=0
  fetch_pass
  for f in "${list[@]}"; do
    [[ -n "${seen[$f]:-}" ]] && continue
    # Baseline first, and without reading it: whatever exists at startup belongs to
    # the session's start scan, whether or not it happens to be readable right now.
    # Otherwise a cold sync client would report half the bridge as it catches up.
    if [[ $baseline -eq 1 ]]; then seen["$f"]=1; state_dirty=1; continue; fi
    slug="$(basename "$(dirname "$(dirname "$f")")")"
    if [[ "$slug" == _* ]]; then seen["$f"]=1; state_dirty=1; continue; fi
    from="$(fm_field from "$f")"
    to="$(fm_field to "$f")"
    # Not one frontmatter field readable => so far there is only the name. Do not
    # tick it off; look again next pass.
    if [[ -z "$from" && -z "$to" ]]; then
      n=$(( ${retry[$f]:-0} + 1 ))
      if [[ $n -lt $retry_max ]]; then retry["$f"]=$n; continue; fi
      # Given up -- and SAID so. Until 2026-10-09 the file went into `seen` silently here:
      # after 40 passes (200 s) a message whose header the sync client had not loaded yet
      # was done for this watcher, and one with a malformed header (`To:`, `**to:**`, as a
      # bot may write it) likewise, without anyone hearing of it. Same mark as `near_miss`:
      # in `--once` mode stdout reaches the session only when the process ends.
      echo "NOTE — file without a readable header ticked off after $n passes, NOT delivered: thread '$slug' — $(basename "$f")"
      echo "       Either the sync client is still loading it (then it is in the next fold), or its"
      echo "       header has the wrong shape ('To:', '**to:**'), or it is not a message at all (an"
      echo "       attachment belongs under artifacts/<id>/). Look at: $f"
      reported=1
      unset "retry[$f]"
    fi
    seen["$f"]=1
    state_dirty=1
    [[ "$from" == "$me" ]] && continue
    # The REASON, not just whether. The hook gets it as `WB_REASON`: a sender that does
    # not know why it was woken cannot tell the recipient either, and being addressed and
    # being handed the ball are two different situations.
    reason=""
    addressed "$to" && reason="to"
    if [[ -n "$wake_on_owner" ]]; then
      so="$(fm_field sets-owner "$f")"
      [[ "$so" == "$me" ]] && reason="${reason:+${reason}+}owner"
    fi
    if [[ -z "$reason" ]]; then
      # Not addressed -- but perhaps meant? Reasoning at `near_miss`.
      if near_miss "$to"; then
        echo "NOTE -- nearly addressed to '$me', NOT delivered: thread '$slug', from '$from' -- $(basename "$f")"
        echo "        to: $to   --   only commas separate, and ids stand bare; '$me' sits inside a token with a '+', brackets, quotes or spaces."
        echo "        The message is in the thread. Ask the sender for 'to: a, b' next time."
        reported=1
      fi
      continue
    fi
    # Name the co-recipients: the session should know the others got the same
    # message — otherwise everyone answers a group message with the same thing.
    # Who holds the ball is still said by `sets-owner`.
    others=""
    # shellcheck disable=SC2086  # deliberate word splitting, as in addressed()
    for t in ${to//,/ }; do
      [[ "$t" == "$me" ]] || others+="${others:+, }$t"
    done
    # Two situations, two sentences. On a pure hand-over `me` is NOT in `to:` -- then
    # "also to: x" would simply be false: x is addressed, the thread was handed to me.
    # Whoever reads the line should know why it reached them.
    if [[ "$reason" == "owner" ]]; then
      echo "Bridge message for '$me' (as new owner, addressed to: ${to:--}):" \
           "thread '$slug', from '$from' — $(basename "$f")"
    else
      echo "Bridge message for '$me'${others:+ (also to: $others)}:" \
           "thread '$slug', from '$from' — $(basename "$f")"
    fi
    # AFTER the `echo`, BEFORE `state_save` -- the order below is the safety net and the
    # hook must not push itself between them. Environment instead of command line,
    # background instead of waiting, output to /dev/null instead of into the notification
    # wire: the reasons are at `on_message` above.
    if [[ -n "$on_message" ]]; then
      WB_FILE="$f" WB_SLUG="$slug" WB_FROM="$from" WB_TO="$to" WB_ID="$me" \
      WB_TYPE="$(fm_field type "$f")" WB_SETS_OWNER="$(fm_field sets-owner "$f")" \
      WB_SETS_STATUS="$(fm_field sets-status "$f")" WB_REASON="$reason" \
        bash -c "$on_message" >/dev/null 2>&1 &
    fi
    delivered=1
  done
  # Local delivery (reasons at `drop_dir` above). Also on the baseline pass: a file here is
  # not history the fold takes care of, it is a note just dropped for this session.
  if [[ -n "$drop_dir" && -d "$drop_dir" ]]; then
    for f in "$drop_dir"/*.md; do
      [[ -f "$f" ]] || continue
      target="$drop_dir/delivered/$(basename "$f")"
      shown="$target"
      command -v cygpath >/dev/null 2>&1 && shown="$(cygpath -m "$target")"
      head_line="$(head -1 "$f" 2>/dev/null | tr -d '\r')"
      head_line="${head_line#\# }"
      echo "Local delivery for '$me': ${head_line:-$(basename "$f")} — file: $shown"
      mkdir -p "$drop_dir/delivered" 2>/dev/null
      mv -f "$f" "$target" 2>/dev/null || rm -f "$f"
      delivered=1
    done
  fi
  if (( baseline )); then
    baseline=0
    # Cold-start grace (reason at `baseline_settle` above).
    if (( baseline_settle > 0 )); then
      echo "watch-bridge: baseline taken (${#seen[@]} files) -- waiting ${baseline_settle}s in case the drive is still loading." >&2
      runde=0
      while (( runde < baseline_rounds )); do
        sleep "$baseline_settle"
        nachgezogen=0
        for f in "$bridge"/threads/*/msgs/*.md; do
          [[ -n "${seen[$f]:-}" ]] && continue
          seen["$f"]=1; state_dirty=1; nachgezogen=$(( nachgezogen + 1 ))
        done
        (( nachgezogen )) || break
        echo "watch-bridge: baseline caught up -- $nachgezogen more files after ${baseline_settle}s (drive still loading)." >&2
        runde=$(( runde + 1 ))
      done
    fi
  fi
  # CAREFUL, THIS ORDER *IS* THE SAFETY NET. The `echo` above must come before `state_save`.
  # A watcher whose monitor was killed keeps running while the bridge is quiet — it only
  # touches the mark. When a message finally arrives, the `echo` hits a pipe with no reader,
  # so the watcher DIES before recording the file as seen; the next arm sees it as new and
  # delivers it. The cost is delay, never a lost message. Measured with a FIFO whose reader
  # was killed: watcher survives the idle phase, dies on the message, file NOT in the mark;
  # control run with a live reader: delivered and recorded.
  # Two innocent-looking changes would remove this protection SILENTLY:
  #   (1) moving `state_save` before the `echo` — the message would count as seen although it
  #       never arrived, and the fresh mark also suppresses the gap warning.
  #   (2) redirecting stdout to a FILE instead of a pipe (launcher, logging, diagnostics) —
  #       then the `echo` into the void succeeds, the watcher does not die, and (1) follows.
  # Check with `ls -l /proc/<pid>/fd`: fd 1 must be a pipe.
  # Only write on change: the mark changes rarely, and one write per cycle would be
  # work without a return.
  if (( state_dirty )); then
    # `printf '%(%s)T'` instead of `date`: no subprocess per cycle.
    state_save; printf -v state_touched '%(%s)T' -1
  else
    # ... but the mtime still has to move. At the next arm it answers "how long was there no
    # watcher here?" -- and if it only advances when a message arrives, it answers "when did
    # the last message arrive?" instead. On a quiet bridge that is hours, and then EVERY
    # re-arm reports a gap that never existed. Measured in production right after the
    # not-adopted notice was added: four of five marks on the machine were 3800s old while
    # their watchers had been running the whole time -- each of those sessions would have
    # been told to run a full scan for nothing. A false alarm in normal operation costs more
    # than no message at all: it trains you to skip the real one, and the scan it asks for is
    # the slowest thing this tool does.
    #
    # So touch while idle, but not on every cycle: the interval is large against the poll and
    # small against the age limit.
    printf -v now '%(%s)T' -1
    if (( now - state_touched >= state_touch_every )); then
      [[ -n "$state_file" && -e "$state_file" ]] && touch "$state_file" 2>/dev/null
      state_touched=$now
    fi
  fi
  # `--once`: armed as a BACKGROUND COMMAND, not as a monitor. There stdout is not an event
  # stream -- the session only learns of the END of the process. So end after the pass that
  # delivered something; the mark is written by then (order `echo` -> `state_save` as above),
  # and the next arm adopts it.
  # CAREFUL: the warning box above applies here with force -- under a background command
  # stdout may be a FILE, and then the `echo` never fails. What carries the protection here
  # is the orphan check at the top of the loop, not the reader-less pipe.
  if (( once )) && (( delivered || reported || once_exit_after_baseline )); then
    exit 0
  fi
  pause
done
