#!/usr/bin/env bash
#
# tests/run.sh — test suite for the bridge watcher and the installer.
#
# Runs entirely against a throw-away bridge in a temp directory. Two safety rails,
# because the watcher is a program that kills processes:
#
#   SESSION_BRIDGE_DIR   is always set, so nothing can reach a real bridge.
#   WATCH_BRIDGE_NO_REAP is forced to 1, so the tests can never terminate a watcher
#                        that belongs to a live session — yours included.
#
# Both are asserted, not just set (see check_safety). A test suite that reaps the
# adopter's watchers would be the worst possible first contact with this repository.
#
# Usage:  bash tests/run.sh          # all
#         bash tests/run.sh watcher  # only the watcher tests
#         bash tests/run.sh shared   # only the shared-pass tests
#         bash tests/run.sh install  # only the installer tests
#         bash tests/run.sh newthread # only the --new-thread tests
#         bash tests/run.sh coverage  # only the coverage tests
#
# Requires: bash, sed, awk, grep. `node` only for the allow-rule test (skipped if absent).
# No PowerShell needed: without it the watcher simply skips the process inventory, which
# is why the delivery core is testable on Linux too.

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WATCHER="$ROOT/bridge/watch-bridge.sh"
INSTALLER="$ROOT/bridge/install-watcher.sh"
# The baseline's cold-start grace (5 s by default) would add seconds to every arm in this
# suite; the one case that needs it sets it itself (test_markrules).
export WATCH_BRIDGE_BASELINE_SETTLE=0

export WATCH_BRIDGE_NO_REAP=1

pass=0; fail=0
ok()   { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; [[ $# -gt 1 ]] && printf '       %s\n' "$2"; }
head_() { printf '\n== %s\n' "$1"; }

check_safety() {
  [[ "${WATCH_BRIDGE_NO_REAP:-}" == 1 ]] || { echo "REFUSING: WATCH_BRIDGE_NO_REAP is not 1" >&2; exit 2; }
  [[ -n "${SESSION_BRIDGE_DIR:-}" ]]     || { echo "REFUSING: SESSION_BRIDGE_DIR is not set" >&2; exit 2; }
  case "${SESSION_BRIDGE_DIR:-}" in
    "$TMPROOT"*) : ;;
    *) echo "REFUSING: SESSION_BRIDGE_DIR points outside the temp dir" >&2; exit 2 ;;
  esac
  case "${TMPDIR:-}" in
    "$TMPROOT"*) : ;;
    *) echo "REFUSING: TMPDIR points outside the temp dir" >&2; exit 2 ;;
  esac
}

TMPROOT="$(mktemp -d)"
trap 'rm -rf "$TMPROOT"' EXIT

# Every watcher keeps its state in ${TMPDIR:-/tmp}: the mark, the alive file the stop hook and
# the dashboard read, the arming file, the shared list of the one-pass scan. A case that does
# not set TMPDIR itself used to write all of that into the REAL temp dir and leave it there --
# 100 files from test ids `app` and `shared` piled up on one machine in two weeks, and one of
# them put a session `app` that did not exist into a real `--status`. So the whole suite runs
# with TMPDIR inside TMPROOT; the cases that need their own TMPDIR still set one.
export TMPDIR="$TMPROOT/tmp"
mkdir -p "$TMPDIR"

# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------

# slug_of — the profile-directory name Claude Code derives from a working directory, the way
# link-memory.sh derives it: **canonicalise first** (`cd … && pwd -P`), then the Windows form,
# then every non-alphanumeric character becomes '-'.
#
# The canonicalisation is the whole point. Taking `cygpath -w` of the raw path instead looked
# identical on one machine and diverged on CI: there `mktemp -d` returns a path under `/tmp`
# whose Windows form carries the 8.3 SHORT name of the user directory, while `pwd -P` yields
# the long one. The fixture then created the profile under `C--Users-RUNNER-1-…` while the
# script looked under `C--Users-runneradmin-…` — 28 tests failed against a script that was
# working correctly, and a real migration on the same platform had already proven it.
# A fixture that computes a value differently from the code under test does not test it.
# winpath_of — the Windows spelling of a directory, canonicalised first. A participant table
# written from the raw path can carry the 8.3 short name while the script resolves the long
# one; the fixture must describe the same reality the code under test sees.
winpath_of() { local p; p="$(cd "$1" 2>/dev/null && pwd -P)" || p="$1"; cygpath -w "$p" 2>/dev/null || printf '%s' "$p"; }

slug_of() { # $1 = directory (must exist)
  local p; p="$(cd "$1" 2>/dev/null && pwd -P)" || p="$1"
  printf '%s' "$(cygpath -w "$p" 2>/dev/null || printf '%s' "$p")" | sed 's/[^A-Za-z0-9]/-/g'
}

new_bridge() { # -> path of a fresh bridge with one thread
  # mktemp, not $RANDOM: with 64 bridges per run a repeated number reused an earlier
  # test's bridge, and its leftover thread failed an unrelated fold check.
  local b; b="$(mktemp -d "$TMPROOT/bridge.XXXXXX")"
  mkdir -p "$b/threads/001-test/msgs" "$b/threads/_hidden/msgs"
  printf '%s' "$b"
}

post() { # $1=bridge $2=name $3=from $4=to [$5=thread]
  local thread="${5:-001-test}"
  printf -- '---\nfrom: %s\nto: %s\ntype: fyi\ndate: 2026-01-01T00:00:00Z\n---\n\nbody\n' \
    "$3" "$4" > "$1/threads/$thread/msgs/$2.md"
}

post_state() { # $1=bridge $2=thread $3=name $4=from $5=sets-owner $6=sets-status
  mkdir -p "$1/threads/$2/msgs"
  printf -- '---\nfrom: %s\nto: someone\ntype: reply\ndate: 2026-01-01T00:00:00Z\nsets-owner: %s\nsets-status: %s\n---\n\nbody\n' \
    "$4" "$5" "$6" > "$1/threads/$2/msgs/$3.md"
}
# A filename stamp N days in the past. Fixtures for anything that compares against the
# CURRENT date must be relative, or the test passes today and fails in three months -- the
# first version of the fold-age tests used fixed January dates and went red the same day.
daysago() { # $1 = days back -> YYYY-MM-DDTHHMMSSZ
  date -u -d "$1 days ago" +%Y-%m-%dT%H%M%SZ 2>/dev/null     || date -u -v-"$1"d +%Y-%m-%dT%H%M%SZ 2>/dev/null
}

post_status_only() { # $1=bridge $2=thread $3=name $4=sets-status ('' = no sets-* at all)
  mkdir -p "$1/threads/$2/msgs"
  {
    echo "---"
    echo "from: someone"
    echo "to: anyone"
    echo "type: fyi"
    echo "date: 2026-01-01T00:00:00Z"
    [ -n "$4" ] && echo "sets-status: $4"
    echo "---"
    echo
    echo "body"
  } > "$1/threads/$2/msgs/$3.md"
}

wait_for_lines() { # $1=file $2=count $3=timeout-seconds -> 0 if reached
  local i=0 n
  while [[ $i -lt $(( $3 * 4 )) ]]; do
    # NOTE: `grep -c` exits 1 on zero matches, so a `|| echo 0` fallback would print
    # a SECOND number. Count with wc instead.
    n="$(wc -l < "$1" 2>/dev/null)" || n=0
    [[ "${n:-0}" -ge "$2" ]] && return 0
    sleep 0.25; i=$((i+1))
  done
  return 1
}

# Runs the watcher for one id against $1, posting the messages created by the
# callback $3 after the baseline pass. Prints the reported message file names.
watch_run() { # $1=bridge $2=id $3=poster-fn $4=expected-line-count
  local bridge="$1" id="$2" poster="$3" want="$4"
  local out="$TMPROOT/out.$id.$RANDOM"
  SESSION_BRIDGE_DIR="$bridge" bash "$WATCHER" "$id" 1 > "$out" 2>/dev/null &
  local pid=$!
  sleep 2                      # let the baseline pass complete
  "$poster" "$bridge"
  wait_for_lines "$out" "$want" 8
  sleep 0.5                    # catch a surplus line that should not be there
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  # sorted, space-separated, no trailing blank
  grep -oE '[A-Za-z0-9_-]+\.md' "$out" | sort | paste -sd' ' -
}

assert_eq() { # $1=label $2=want $3=got
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "want [$2]  got [$3]"; fi
}

# --------------------------------------------------------------------------
# watcher
# --------------------------------------------------------------------------

test_watcher() {
  head_ "watcher: addressing"

  local b; b="$(new_bridge)"
  export SESSION_BRIDGE_DIR="$b"; check_safety

  # Present before the watcher starts -> belongs to the start scan, must stay silent.
  post "$b" 000-baseline other "app"
  # In a _ directory -> never reported.
  post "$b" 000-hidden other "app" _hidden

  posts() {
    local b="$1"
    post "$b" 100-single    other       "app"
    post "$b" 110-list      other       "app, app-b"
    post "$b" 120-tight     other       "app-b,app-product"
    post "$b" 130-prefix    other       "app-product"
    post "$b" 140-mailwork  other       "mail-work"
    post "$b" 150-all       other       "all"
    post "$b" 160-all-list  other       "all, app"
    post "$b" 170-self      app         "app, app-b"
    post "$b" 180-spaces    other       "  app-b ,  mail "
  }

  assert_eq "app: single, list, all-in-list — not app-b/app-product/mail-work, not own post" \
    "100-single.md 110-list.md 160-all-list.md" \
    "$(watch_run "$b" app posts 3)"

  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  post "$b" 000-baseline other "app-b"
  # 170-self is from `app`, so for app-b it is a perfectly normal message — only the
  # sender itself skips it (proven by the app case above).
  assert_eq "app-b: list, tight list, whitespace, and app's message to the group" \
    "110-list.md 120-tight.md 170-self.md 180-spaces.md" \
    "$(watch_run "$b" app-b posts 4)"

  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  assert_eq "app-product: only its own, never via the 'app' prefix" \
    "120-tight.md 130-prefix.md" \
    "$(watch_run "$b" app-product posts 2)"

  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  assert_eq "mail: never gets mail-work's message (substring trap)" \
    "180-spaces.md" \
    "$(watch_run "$b" mail posts 1)"

  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  assert_eq "mail-work: its own only" \
    "140-mailwork.md" \
    "$(watch_run "$b" mail-work posts 1)"

  # Nearly addressed: `to: app+app-b` is ONE token to `addressed`, so it hits nobody -- no
  # push, and the start scan folds on owner, not on `to:`. That used to be entirely silent;
  # in our own bridge eight messages were addressed that way inside 48 hours, one of them
  # lying unread for three hours. The watcher of the id that was MEANT is the one process that
  # can notice, so it says so -- and it must NOT look like a delivery: the hook stays unrun.
  #
  # Raw output, not watch_run: the note names the file too, so a filename harvest cannot tell
  # the two apart. The point of this case is the wording.
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  local nmout nmpid
  nmout="$TMPROOT/nearmiss.$RANDOM"
  SESSION_BRIDGE_DIR="$b" bash "$WATCHER" app 1 > "$nmout" 2>/dev/null &
  nmpid=$!
  sleep 2
  post "$b" 300-plus other "app+app-b"
  wait_for_lines "$nmout" 1 8
  sleep 0.5
  kill "$nmpid" 2>/dev/null; wait "$nmpid" 2>/dev/null
  if grep -q "nearly addressed to 'app'" "$nmout" && grep -q 'NOT delivered' "$nmout"; then
    ok "to: app+app-b is reported as a near miss instead of vanishing"
  else bad "to: app+app-b is reported as a near miss instead of vanishing" "$(cat "$nmout")"; fi
  if grep -q "Bridge message for 'app'" "$nmout"; then
    bad "... and it is not dressed up as a delivery" "$(cat "$nmout")"
  else ok "... and it is not dressed up as a delivery"; fi
  if grep -q 'to: app+app-b' "$nmout"; then ok "... and it quotes the offending line"
  else bad "... and it quotes the offending line" "$(cat "$nmout")"; fi

  # Wrapped ids -- `[app, app-b]`, `"app"`, `app-b app`: one real case in 3,707 `to:` lines
  # of our bridge (`to: [xorino-product, csitte]`, 2026-08-16) hit nobody and said nothing.
  # Same answer as for `+`: report, do not deliver (no second grammar). And a bare `*` must
  # not glob: the watcher runs in a directory holding a file named `app`, which the old
  # unquoted `for t in ${1//,/ }` expanded into exactly this id -- a delivery out of thin air.
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  nmout="$TMPROOT/nearmiss3.$RANDOM"
  local gdir="$TMPROOT/globdir.$RANDOM"; mkdir -p "$gdir"; : > "$gdir/app"
  ( cd "$gdir" && exec bash "$WATCHER" app 1 ) > "$nmout" 2>/dev/null &
  nmpid=$!
  sleep 2
  post "$b" 320-bracket other "[app, app-b]"
  post "$b" 330-quoted  other '"app"'
  post "$b" 340-spaces  other "app-b app"
  post "$b" 350-glob    other "*"
  wait_for_lines "$nmout" 9 8
  sleep 1
  kill "$nmpid" 2>/dev/null; wait "$nmpid" 2>/dev/null
  assert_eq "bracket, quoted and space-separated forms are three near misses" \
    "3" "$(grep -c "nearly addressed to 'app'" "$nmout")"
  if grep -q "Bridge message for 'app'" "$nmout"; then
    bad "... and none of them is delivered -- nor is '*' via a file named app" "$(cat "$nmout")"
  else ok "... and none of them is delivered -- nor is '*' via a file named app"; fi
  if grep -q '350-glob' "$nmout"; then
    bad "a bare '*' is neither delivered nor reported" "$(cat "$nmout")"
  else ok "a bare '*' is neither delivered nor reported"; fi

  # A `+` that has nothing to do with this id stays silent -- otherwise every session on the
  # bridge would warn about every plus-addressed message, and a warning everybody gets is one
  # nobody acts on.
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  nmout="$TMPROOT/nearmiss2.$RANDOM"
  SESSION_BRIDGE_DIR="$b" bash "$WATCHER" app 1 > "$nmout" 2>/dev/null &
  nmpid=$!
  sleep 2
  post "$b" 310-other-plus other "mail+mail-work"
  sleep 3
  kill "$nmpid" 2>/dev/null; wait "$nmpid" 2>/dev/null
  if [[ ! -s "$nmout" ]]; then ok "a '+' between two other ids leaves this watcher silent"
  else bad "a '+' between two other ids leaves this watcher silent" "$(cat "$nmout")"; fi

  head_ "watcher: co-recipients in the notification"
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  only_list() { post "$1" 200-group other "app, app-b, mail"; }
  local out="$TMPROOT/out.group"
  SESSION_BRIDGE_DIR="$b" bash "$WATCHER" app 1 > "$out" 2>/dev/null &
  local pid=$!; sleep 2; only_list "$b"; wait_for_lines "$out" 1 8; kill $pid 2>/dev/null; wait $pid 2>/dev/null
  if grep -q "also to: app-b, mail" "$out"; then ok "names the other recipients"
  else bad "names the other recipients" "$(cat "$out")"; fi
  if grep -qv "also to:.*\ball\b" "$out"; then ok "does not invent recipients"; fi

  head_ "watcher: a name that arrives before its content"
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  # A synced folder can publish the file NAME first and its content a moment later.
  # The watcher has to look at such a file again instead of ticking it off unread:
  # once its name is in `seen` it is never read again, so the message is lost for
  # good -- and nothing anywhere reports that it happened. The junk file in the same
  # pass guards the other side: a file that never gains frontmatter is not a message
  # and must not be delivered just because it is looked at repeatedly.
  posts_late() {
    local b="$1"
    : > "$b/threads/001-test/msgs/200-late.md"                 # name only, no content
    printf 'not a message at all\n' > "$b/threads/001-test/msgs/220-junk.md"
    sleep 2                                                    # at least one pass sees both
    post "$b" 200-late   other "app"                           # content arrives now
    post "$b" 210-normal other "app"
  }
  assert_eq "empty on first sight is read again; a file without frontmatter never is delivered" \
    "200-late.md 210-normal.md" \
    "$(watch_run "$b" app posts_late 2)"

  # Giving up is SAID, not done silently. Until 2026-10-09 a file whose header never became
  # readable went into `seen` after the retries without a word -- a message the sync
  # client had not loaded in time, or one with a malformed header, was simply gone for
  # this watcher. Now it is a NOTE on stdout, and in `--once` mode the arm ends on it, so
  # the session actually reads it. Retries cut to 3 so the test takes seconds, not minutes.
  local gout="$TMPROOT/giveup.$RANDOM" gpid grc
  ( export SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_RETRIES=3 WATCH_BRIDGE_STATE=0
    timeout 20 bash "$WATCHER" app 1 --once ) > "$gout" 2>/dev/null &
  gpid=$!
  sleep 2                                             # baseline pass
  printf 'To: app\nnot a frontmatter\n' > "$b/threads/001-test/msgs/230-malformed.md"
  wait "$gpid"; grc=$?
  assert_eq "a file whose header never becomes readable ends the --once arm (not 124)" "0" "$grc"
  if grep -q '^NOTE — file without a readable header.*230-malformed.md' "$gout"; then
    ok "... and says which file it gave up on"
  else bad "... and says which file it gave up on" "$(cat "$gout")"; fi
  if grep -q 'NOT delivered' "$gout"; then ok "... and that nothing was delivered"; else bad "... and that nothing was delivered" "$(cat "$gout")"; fi
  rm -f "$b/threads/001-test/msgs/230-malformed.md"

  head_ "watcher: bridge path resolution"
  SESSION_BRIDGE_DIR="$TMPROOT/does-not-exist" bash "$WATCHER" app 1 >/dev/null 2>&1
  assert_eq "invalid SESSION_BRIDGE_DIR aborts (no silent fallback)" "1" "$?"
  bash "$WATCHER" >/dev/null 2>&1
  assert_eq "no arguments -> usage, exit 64" "64" "$?"
  # A mistyped switch or a zero interval used to land in `poll` and become `sleep --onc` /
  # `sleep 0`: the loop then ran over the bridge without a pause (74 passes in 3 s,
  # measured). The `timeout` is the other half of the proof -- before the fix these calls
  # never returned and would come back as 124.
  SESSION_BRIDGE_DIR="$b" timeout 10 bash "$WATCHER" app --onc >/dev/null 2>&1
  assert_eq "a mistyped switch is usage, exit 64 -- not a loop without a pause" "64" "$?"
  SESSION_BRIDGE_DIR="$b" timeout 10 bash "$WATCHER" app 0 >/dev/null 2>&1
  assert_eq "a zero interval is usage, exit 64"                                 "64" "$?"
  SESSION_BRIDGE_DIR="$b" timeout 10 bash "$WATCHER" app 5x >/dev/null 2>&1
  assert_eq "a non-numeric interval is usage, exit 64"                          "64" "$?"
  SESSION_BRIDGE_DIR="$b" timeout 3 bash "$WATCHER" app 0.5 >/dev/null 2>&1
  assert_eq "a fractional interval is still accepted (the loop runs until timeout)" "124" "$?"
  SESSION_BRIDGE_DIR="$b" bash "$WATCHER" --status app >/dev/null 2>&1
  assert_eq "--status exits 0 even with nothing running" "0" "$?"

  # A second arm of the same id is `starting`, not a duplicate, until it is older than
  # the grace period — the survivor is the OLDER process, so a false "duplicate" invites
  # killing the wrong one. Needs the process inventory, hence PowerShell only; both
  # branches are forced through the grace value instead of waiting.
  if command -v powershell.exe >/dev/null 2>&1; then
    SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_NO_REAP=1 bash "$WATCHER" t156 2 >/dev/null 2>&1 &
    p1=$!
    SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_NO_REAP=1 bash "$WATCHER" t156 2 >/dev/null 2>&1 &
    p2=$!
    st="$(bash "$WATCHER" --status t156 2>/dev/null)"
    if printf '%s
' "$st" | grep -q '^t156 .*starting'        && printf '%s
' "$st" | grep -q '^note:.*t156.*re-check'        && ! printf '%s
' "$st" | grep -q 'DUPLICATE'; then
      ok "--status: a young second arm is 'starting' with a note, not a duplicate"
    else bad "--status: a young second arm is 'starting' with a note, not a duplicate" "$st"; fi
    st="$(WATCH_BRIDGE_START_GRACE=-1 bash "$WATCHER" --status t156 2>/dev/null)"
    if [[ "$(printf '%s
' "$st" | grep -c '^t156 ')" == 2 ]]        && printf '%s
' "$st" | grep -q "^DUPLICATE: 't156' has 2"        && ! printf '%s
' "$st" | grep -q 'starting'; then
      ok "--status: two arms past the grace period are a DUPLICATE"
    else bad "--status: two arms past the grace period are a DUPLICATE" "$st"; fi
    kill "$p1" "$p2" 2>/dev/null; wait "$p1" "$p2" 2>/dev/null
  else
    printf '  skip no process inventory without PowerShell — --status branches not testable here
'
  fi

  head_ "watcher: start scan (--fold)"
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  export WATCH_BRIDGE_SETTLE=0     # no need to wait for a sync client in a temp dir

  # 001-open : handed to app, still open                    -> listed for app
  post_state "$b" 001-open  100-a other app   OPEN
  # a later message WITHOUT sets-* must move the "last message" column but not the state
  post "$b" 900-late other "app" 001-open
  # 002-moved: app had it, then handed it on                -> listed for other, not app
  post_state "$b" 002-moved 100-a other app   OPEN
  post_state "$b" 002-moved 200-b app   other OPEN
  # 003-done : app owns it, but the thread is closed        -> listed for nobody
  post_state "$b" 003-done  100-a other app   OPEN
  post_state "$b" 003-done  200-b other app   DONE
  # _hidden  : underscore directories are never folded
  post_state "$b" _hidden   100-a other app   OPEN

  local fold
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  assert_eq "--fold: only open threads owned by the id (not handed on, not DONE, not _)" \
    "001-open" \
    "$(printf '%s\n' "$fold" | awk '/^[0-9]/ {print $1}' | sort | paste -sd' ' -)"
  if printf '%s\n' "$fold" | grep -qE '^001-open +OPEN +900-late\.md'; then
    ok "--fold shows the youngest message, state unchanged by a message without sets-*"
  else bad "--fold shows the youngest message, state unchanged by a message without sets-*" "$fold"; fi

  assert_eq "--fold follows a handoff to the new owner" \
    "002-moved" \
    "$(bash "$WATCHER" --fold other 2>/dev/null | awk '/^[0-9]/ {print $1}' | sort | paste -sd' ' -)"

  bash "$WATCHER" --fold nobody 2>/dev/null | grep -q "no open thread with owner 'nobody'" \
    && ok "--fold says so plainly when nothing is owned" \
    || bad "--fold says so plainly when nothing is owned"
  bash "$WATCHER" --fold nobody >/dev/null 2>&1
  assert_eq "--fold exits 0 on an empty result" "0" "$?"
  bash "$WATCHER" --fold >/dev/null 2>&1
  assert_eq "--fold without an id -> usage, exit 64" "64" "$?"

  # An INDEX slug with no directory means the sync client has not finished fetching.
  printf '# Index\n\n| thread | status |\n|---|---|\n| `001-open` | OPEN |\n| `999-missing` | OPEN |\n' \
    > "$b/INDEX.md"
  bash "$WATCHER" --fold app 2>/dev/null | grep -q 'WARNING.*999-missing' \
    && ok "--fold warns about an INDEX slug that has not arrived" \
    || bad "--fold warns about an INDEX slug that has not arrived"
  # The header names the index's age, so a count below the directory count reads as "older",
  # not as a finding.
  touch -d '2026-01-02 03:04:00 UTC' "$b/INDEX.md"
  local idxhead
  idxhead="$(bash "$WATCHER" --fold app 2>/dev/null | head -1)"
  [[ "$idxhead" == *"(INDEX as of 2026-01-02 03:04 UTC lists 2)"* ]]     && ok "--fold header names the INDEX's age with its count"     || bad "--fold header names the INDEX's age with its count" "$idxhead"
  rm -f "$b/INDEX.md"

  # The arming reminder is the last line — and platform-dependent by design: without a
  # process inventory (no PowerShell) the state is `unknown` and nothing is printed.
  # Both branches are asserted, so neither platform silently skips the check.
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if command -v powershell.exe >/dev/null 2>&1; then
    if printf '%s\n' "$fold" | tail -2 | grep -q "ATTENTION.*'app'"; then
      ok "--fold reminds you to arm when nothing delivers (last line)"
    else bad "--fold reminds you to arm when nothing delivers (last line)" "$fold"; fi
  else
    if printf '%s\n' "$fold" | grep -q 'ATTENTION'; then
      bad "--fold stays quiet without a process inventory" "$fold"
    else ok "--fold stays quiet without a process inventory"; fi
  fi
  # Whatever the platform, the reminder must not disturb the payload: the thread list is
  # still parseable and the exit code is unchanged.
  assert_eq "--fold: the reminder does not disturb the thread list" \
    "001-open" \
    "$(printf '%s\n' "$fold" | awk '/^[0-9]/ {print $1}' | sort | paste -sd' ' -)"
  bash "$WATCHER" --fold app >/dev/null 2>&1
  assert_eq "--fold still exits 0 with the reminder printed" "0" "$?"

  head_ "watcher: threads without an owner (invisible to every fold)"
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  export WATCH_BRIDGE_SETTLE=0
  # 001-mine    : owned and open                          -> in the thread list, not in the note
  post_state "$b" 001-mine 100-a other app OPEN
  # 010-nostate : no sets-* field at all (the field case)  -> reported, status '?'
  post_status_only "$b" 010-nostate 100-a ""
  # 011-open    : has a status, but never an owner        -> reported
  post_status_only "$b" 011-open    100-a OPEN
  # 012-done    : ownerless but DONE                      -> NOT reported, housekeeping takes it
  post_status_only "$b" 012-done    100-a DONE
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  assert_eq "--fold reports ownerless threads that are not DONE" \
    "010-nostate 011-open" \
    "$(printf '%s\n' "$fold" | sed -n 's/^ *\(01[0-9]-[a-z]*\) *status:.*/\1/p' | sort | paste -sd' ' -)"
  if printf '%s\n' "$fold" | grep -q "^NOTE: 2 thread(s) without a 'sets-owner'"; then
    ok "--fold names the count under its own keyword"
  else bad "--fold names the count under its own keyword" "$fold"; fi
  if printf '%s\n' "$fold" | grep -qE '^ +012-done'; then   # anchored: the name check lists fixture PATHS (threads/012-done/msgs/…), the owner note lists SLUGS
    bad "--fold stays quiet about an ownerless DONE thread" "$fold"
  else ok "--fold stays quiet about an ownerless DONE thread"; fi
  if printf '%s\n' "$fold" | grep -qE '^ +010-nostate +status: \?$'; then
    ok "a thread without any sets-* field shows status '?'"
  else bad "a thread without any sets-* field shows status '?'" "$fold"; fi
  assert_eq "--fold: the owner check does not disturb the thread list" \
    "001-mine" \
    "$(printf '%s\n' "$fold" | awk '/^[0-9]/ {print $1}' | sort | paste -sd' ' -)"
  bash "$WATCHER" --fold app >/dev/null 2>&1
  assert_eq "--fold still exits 0 with the owner note printed" "0" "$?"
  # ... and it stays silent when every thread has an owner
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  post_state "$b" 001-mine 100-a other app OPEN
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q 'NOTE:'; then
    bad "--fold prints no owner note when there is nothing to report"
  else ok "--fold prints no owner note when there is nothing to report"; fi

  # --- Threads owned by a participant who has no session of their own ---------
  # The fold folds on `owner == me`. Anyone without a session never folds, so their
  # threads fall through every net — no push (not running), no fold (never folds) — while
  # the owner field makes it look as if somebody is on it. In the bridge this was written
  # for, six such threads existed and four had been sitting for a week.
  head_ "watcher: --fold can stand in for a participant with no session"
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  export WATCH_BRIDGE_SETTLE=0
  # Relative dates -- the age is computed against today (see daysago).
  post_state "$b" 001-mine   "$(daysago 1)__other__a1" other app   OPEN
  post_state "$b" 002-human  "$(daysago 9)__app__b1"   app   human OPEN
  post       "$b" "$(daysago 2)__other__b2" other human 002-human
  post_state "$b" 003-human  "$(daysago 4)__app__c1"   app   human OPEN
  post_state "$b" 004-closed "$(daysago 6)__app__d1"   app   human DONE
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -q 'WAITING ON\|WARTET AUF'; then
    bad "no proxy block without the variable" "$fold"
  else ok "no proxy block without the variable"; fi

  fold="$(WATCH_BRIDGE_VERTRITT=human bash "$WATCHER" --fold app 2>/dev/null)"
  assert_eq "the proxy block lists the open threads of that participant, oldest first" \
    "002-human 003-human" \
    "$(printf '%s\n' "$fold" | sed -n 's/^  \(00[0-9]-human\) .*/\1/p' | paste -sd' ' -)"
  if printf '%s\n' "$fold" | grep -qE '^  004-closed'; then
    bad "a DONE thread of that participant is not listed" "$fold"
  else ok "a DONE thread of that participant is not listed"; fi
  # The age is that of the HANDOVER, not of the last message: 002-human was handed over 9
  # days ago and last written to 2 days ago. Reporting the newer date would make a thread
  # look fresher every time somebody comments on it without acting on it.
  if printf '%s\n' "$fold" | grep -qE '^  002-human +9 d'; then
    ok "the age is measured from the handover, not the last message"
  else bad "the age is measured from the handover, not the last message" "$fold"; fi
  if printf '%s\n' "$fold" | grep -qE '^  002-human .*other'; then
    ok "... and the last writer is named"
  else bad "... and the last writer is named" "$fold"; fi
  assert_eq "the proxy block leaves the thread list alone" "001-mine" \
    "$(printf '%s\n' "$fold" | awk '/^[0-9]/ {print $1}' | paste -sd' ' -)"

  # --- Threads I write in but do not own --------------------------------------
  # Same blind spot from the other side: a thread I work in, that is not mine, is invisible
  # in my fold even when six messages have arrived since I last wrote.
  head_ "watcher: --fold points at threads I participate in but do not own"
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  post_state "$b" 001-mine "$(daysago 1)__other__a1" other app OPEN
  # 005-joined: app wrote 3 days ago, then two others did.
  post_state "$b" 005-joined "$(daysago 9)__other__e1" other other OPEN
  post       "$b" "$(daysago 3)__app__e2"   app   other 005-joined
  post       "$b" "$(daysago 2)__other__e3" other other 005-joined
  post       "$b" "$(daysago 1)__third__e4" third other 005-joined
  # 006-stale: app wrote long ago; the age filter must drop this one.
  post_state "$b" 006-stale "$(daysago 45)__other__f1" other other OPEN
  post       "$b" "$(daysago 40)__app__f2"  app   other 006-stale
  post       "$b" "$(daysago 1)__other__f3" other other 006-stale
  # 007-quiet: app wrote last — nothing new from anyone else.
  post_state "$b" 007-quiet "$(daysago 9)__other__g1" other other OPEN
  post       "$b" "$(daysago 1)__app__g2" app other 007-quiet
  fold="$(WATCH_BRIDGE_TEILNAHME_TAGE=7 bash "$WATCHER" --fold app 2>/dev/null)"
  assert_eq "only threads I wrote in recently, with newer messages from others" \
    "005-joined" \
    "$(printf '%s\n' "$fold" | sed -n 's/^  \(00[0-9]-[a-z]*\) .*new.*/\1/p' | paste -sd' ' -)"
  if printf '%s\n' "$fold" | grep -qE '^  005-joined +2 '; then
    ok "... and counts only the messages that are not mine"
  else bad "... and counts only the messages that are not mine" "$fold"; fi
  fold="$(WATCH_BRIDGE_TEILNAHME_TAGE=0 bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -q 'MITGESCHRIEBEN\|PARTICIPATED'; then
    bad "0 switches the participation check off" "$fold"
  else ok "0 switches the participation check off"; fi

  head_ "watcher: filenames that do not sort (the name is what folds)"
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  # 001-mine: handed to app on the 1st, closed by app on the 3rd ...
  post_state "$b" 001-mine 2026-01-01T000000Z__other__a1 other app   OPEN
  post_state "$b" 001-mine 2026-01-03T000000Z__app__b2   app   other DONE
  # ... but a message from the 2nd with a compact stamp (dashes forgotten) sorts
  # AFTER the 3rd ('-' < '0') and re-opens the thread in every fold — the field case.
  post_state "$b" 001-mine 20260102T000000Z__other__c3   other app   OPEN
  # a temp leftover next to its finished message: sorts first, never wins, not a message
  post_state "$b" 001-mine .tmp-other-c3                 other app   OPEN
  # an archived thread is checked too (a wrong name comes back on reactivation) ...
  mkdir -p "$b/_archiv/000-old/msgs"
  printf -- '---\nfrom: x\nto: y\ntype: fyi\ndate: 2026-01-01T00:00:00Z\nsets-status: DONE\n---\n\nbody\n' \
    > "$b/_archiv/000-old/msgs/badname.md"
  # ... an underscore directory under threads/ is not (never folded either)
  post "$b" badname app other _hidden
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -q '^Name check: 3 file(s)'; then
    ok "--fold counts the files whose name does not start with the timestamp pattern"
  else bad "--fold counts the files whose name does not start with the timestamp pattern" "$fold"; fi
  assert_eq "--fold names them with their path (compact stamp, temp leftover, archived)" \
    "_archiv/000-old/msgs/badname.md threads/001-mine/msgs/.tmp-other-c3.md threads/001-mine/msgs/20260102T000000Z__other__c3.md" \
    "$(printf '%s\n' "$fold" | sed -n 's/^ \{12\}\([^ ]*msgs\/[^ ]*\)$/\1/p' | sort | paste -sd' ' -)"
  if printf '%s\n' "$fold" | grep -q '_hidden'; then
    bad "--fold: the name check skips underscore directories under threads/" "$fold"
  else ok "--fold: the name check skips underscore directories under threads/"; fi
  # the reason the check exists: the wrong name has flipped the state the list shows
  if printf '%s\n' "$fold" | grep -qE '^001-mine +OPEN +20260102T000000Z__other__c3\.md'; then
    ok "a compact stamp wins the fold over a younger, well-formed DONE (the defect)"
  else bad "a compact stamp wins the fold over a younger, well-formed DONE (the defect)" "$fold"; fi
  nc="$(printf '%s\n' "$fold" | grep -n '^Name check:' | cut -d: -f1)"
  tl="$(printf '%s\n' "$fold" | grep -n '^001-mine' | cut -d: -f1)"
  if [[ -n "$nc" && -n "$tl" && "$nc" -lt "$tl" ]]; then
    ok "--fold prints the name check ABOVE the thread list"
  else bad "--fold prints the name check ABOVE the thread list" "$fold"; fi
  bash "$WATCHER" --fold app >/dev/null 2>&1
  assert_eq "--fold still exits 0 with the name check printed" "0" "$?"
  # the repair is a rename, content unchanged — and it heals the fold
  mv "$b/threads/001-mine/msgs/20260102T000000Z__other__c3.md" "$b/threads/001-mine/msgs/2026-01-02T000000Z__other__c3.md"
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -q "no open thread with owner 'app'"; then
    ok "after the rename the younger DONE wins again"
  else bad "after the rename the younger DONE wins again" "$fold"; fi
  if printf '%s\n' "$fold" | grep -q '^Name check: 2 file(s)'; then
    ok "the renamed file drops out of the name check, the other two stay"
  else bad "the renamed file drops out of the name check, the other two stay" "$fold"; fi
  # ... and silence when every name is well-formed (the random suffix is free-form)
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  post_state "$b" 001-mine 2026-01-01T000000Z__other__k4n7 other app OPEN
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q 'Name check'; then
    bad "--fold prints no name check when every name is well-formed"
  else ok "--fold prints no name check when every name is well-formed"; fi

  # --- NO HEADER: an attachment in msgs/ must not get the mv advice -------------------
  # In the field a bot put two review reports (no front matter) next to its messages; the
  # name check told every session to rename them, which would turn them into messages
  # without a header. Mixed fixture: one wrong name WITH a header, one attachment.
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  rm -rf "$b/threads/001-test"
  post_state "$b" 001-mine 2026-01-01T000000Z__other__h1 other app OPEN
  printf -- '---\nfrom: other\nto: app\ntype: fyi\ndate: 2026-01-01T01:00:00Z\n---\n\nbody\n' \
    > "$b/threads/001-mine/msgs/20260101T010000Z__other__h2.md"
  printf '# Code review\n\nno front matter here\n' > "$b/threads/001-mine/msgs/review-abc.md"
  fold="$(bash "$WATCHER" --fold app 2>&1)"
  if printf '%s\n' "$fold" | grep -qE '^ {12}threads/001-mine/msgs/review-abc\.md +NO HEADER$'; then
    ok "the name check marks a file without a header as NO HEADER"
  else bad "the name check marks a file without a header as NO HEADER" "$fold"; fi
  # the counter-test that caught a real defect while building: a file WITH a header must not
  # carry the mark (with the header reader defined below the fold, every file got it)
  if printf '%s\n' "$fold" | grep -qE '20260101T010000Z__other__h2\.md +NO HEADER'; then
    bad "a wrong name WITH a header is not marked NO HEADER" "$fold"
  else ok "a wrong name WITH a header is not marked NO HEADER"; fi
  if printf '%s\n' "$fold" | grep -q 'command not found'; then
    bad "the name check runs without 'command not found'" "$fold"
  else ok "the name check runs without 'command not found'"; fi
  if printf '%s\n' "$fold" | grep -q "Do NOT rename anything marked 'NO HEADER'" \
     && printf '%s\n' "$fold" | grep -q 'Repair: mv'; then
    ok "mixed list: both pieces of advice appear"
  else bad "mixed list: both pieces of advice appear" "$fold"; fi
  # attachment alone: the mv advice must not appear at all
  rm "$b/threads/001-mine/msgs/20260101T010000Z__other__h2.md"
  fold="$(bash "$WATCHER" --fold app 2>&1)"
  if printf '%s\n' "$fold" | grep -q 'Repair: mv'; then
    bad "only attachments: no mv advice" "$fold"
  else ok "only attachments: no mv advice"; fi
  if printf '%s\n' "$fold" | grep -q "Do NOT rename anything marked 'NO HEADER'"; then
    ok "only attachments: the NO HEADER advice appears"
  else bad "only attachments: the NO HEADER advice appears" "$fold"; fi

  # --- Placement: a message outside msgs/ reaches nobody ------------------------------
  # In the field a bot put its message straight into threads/<topic>/, without msgs/ and
  # without thread.md; for two days no tool saw it. Fixture: that case, a typo folder
  # (msg/), an attachment without a header next to thread.md (allowed), and the two places
  # that are never folded (threads/_*, _archiv/).
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  post_state "$b" 001-mine 2026-01-01T000000Z__other__p1 other app OPEN
  mkdir -p "$b/threads/002-loose" "$b/threads/003-typo/msg" "$b/threads/_template" "$b/_archiv/009-old"
  printf -- '---\ntitle: t\ncreated: 2026-01-01\n---\n' > "$b/threads/003-typo/thread.md"
  msg_='---\nfrom: other\nto: app\ntype: request\nsets-owner: app\nsets-status: OPEN\ndate: 2026-01-01T01:00:00Z\n---\n\nbody\n'
  printf -- "$msg_" > "$b/threads/002-loose/2026-01-01T010000Z__other__p2.md"
  printf -- "$msg_" > "$b/threads/003-typo/msg/answer.md"
  printf -- "$msg_" > "$b/threads/_template/2026-01-01T010000Z__other__p3.md"
  printf -- "$msg_" > "$b/_archiv/009-old/2026-01-01T010000Z__other__p4.md"
  printf '# Evaluation\n\nno front matter here\n' > "$b/threads/001-mine/evaluation.md"
  # a message-shaped name without a header (a sync placeholder, still empty) counts too
  : > "$b/threads/001-mine/2026-01-01T020000Z__other__p5.md"
  fold="$(bash "$WATCHER" --fold app 2>&1)"
  if printf '%s\n' "$fold" | grep -qE '^ {12}threads/001-mine/2026-01-01T020000Z__other__p5\.md( |$)'; then
    ok "the placement check names a message-shaped file even without a header"
  else bad "the placement check names a message-shaped file even without a header" "$fold"; fi
  rm "$b/threads/001-mine/2026-01-01T020000Z__other__p5.md"
  fold="$(bash "$WATCHER" --fold app 2>&1)"
  if printf '%s\n' "$fold" | grep -q '^Placement: 2 message(s) outside msgs/'; then
    ok "--fold counts the messages outside msgs/"
  else bad "--fold counts the messages outside msgs/" "$fold"; fi
  if printf '%s\n' "$fold" | grep -qE '^ {12}threads/002-loose/2026-01-01T010000Z__other__p2\.md +\(msgs/ missing, thread\.md missing\)$'; then
    ok "the placement check names a loose message and what its folder lacks"
  else bad "the placement check names a loose message and what its folder lacks" "$fold"; fi
  if printf '%s\n' "$fold" | grep -qE '^ {12}threads/003-typo/msg/answer\.md +\(msgs/ missing\)$'; then
    ok "the placement check finds a message in a mistyped folder"
  else bad "the placement check finds a message in a mistyped folder" "$fold"; fi
  if printf '%s\n' "$fold" | grep -qE 'evaluation\.md|_template|_archiv/009'; then
    bad "attachments without a header, threads/_* and _archiv/ stay silent" "$fold"
  else ok "attachments without a header, threads/_* and _archiv/ stay silent"; fi
  pc="$(printf '%s\n' "$fold" | grep -n '^Placement:' | cut -d: -f1)"
  tl="$(printf '%s\n' "$fold" | grep -n '^001-mine' | cut -d: -f1)"
  if [[ -n "$pc" && -n "$tl" && "$pc" -lt "$tl" ]]; then
    ok "--fold prints the placement check ABOVE the thread list"
  else bad "--fold prints the placement check ABOVE the thread list" "$fold"; fi
  # the repair: mkdir + mv, name unchanged -- the check falls silent for that file
  mkdir "$b/threads/002-loose/msgs"
  mv "$b/threads/002-loose/2026-01-01T010000Z__other__p2.md" "$b/threads/002-loose/msgs/"
  fold="$(bash "$WATCHER" --fold app 2>&1)"
  if printf '%s\n' "$fold" | grep -q '^Placement: 1 message(s)' \
     && printf '%s\n' "$fold" | grep -qE '^002-loose +OPEN'; then
    ok "after the mv the message is folded and drops out of the placement check"
  else bad "after the mv the message is folded and drops out of the placement check" "$fold"; fi
  rm -rf "$b/threads/003-typo/msg"
  if bash "$WATCHER" --fold app 2>&1 | grep -q 'Placement'; then
    bad "--fold prints no placement check when every message is in msgs/"
  else ok "--fold prints no placement check when every message is in msgs/"; fi

  # --- stamp check: right form, wrong value (the name lies ahead of the write time) ---
  # the defect: a message stamped in the future beats a younger, well-formed DONE
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  post_state "$b" 001-mine 2026-01-02T000000Z__other__f1 other app OPEN     # stamped 02T00:00 ...
  touch -d '2026-01-01T20:00:00Z' "$b/threads/001-mine/msgs/2026-01-02T000000Z__other__f1.md"  # ... written 01T20:00
  post_state "$b" 001-mine 2026-01-01T210000Z__app__d1 app other DONE       # younger, correct, sets DONE
  touch -d '2026-01-01T21:00:00Z' "$b/threads/001-mine/msgs/2026-01-01T210000Z__app__d1.md"
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -qE '^001-mine +OPEN +2026-01-02T000000Z__other__f1\.md'; then
    ok "a stamp from the future wins the fold over a younger, well-formed DONE (the defect)"
  else bad "a stamp from the future wins the fold over a younger, well-formed DONE (the defect)" "$fold"; fi
  if printf '%s\n' "$fold" | grep -q '^Stamp check: 1 file(s)'; then
    ok "--fold counts the file whose name lies ahead of its mtime"
  else bad "--fold counts the file whose name lies ahead of its mtime" "$fold"; fi
  if printf '%s\n' "$fold" | grep -qF 'threads/001-mine/msgs/2026-01-02T000000Z__other__f1.md  (+4.0 h, written 2026-01-01T200000Z)'; then
    ok "--fold names the file with its lead and the name it should have had"
  else bad "--fold names the file with its lead and the name it should have had" "$fold"; fi
  # An OPEN thread carries no expiry -- somebody has to act on it.
  if printf '%s\n' "$fold" | grep -q 'archive-ripe'; then
    bad "an open thread gets no archive date (it needs a person, not time)" "$fold"
  else ok "an open thread gets no archive date (it needs a person, not time)"; fi
  # ... and a DONE one does: the line then says it expires instead of standing forever.
  # Filtering DONE away would have swallowed this check's own founding case, so it is
  # annotated, not hidden. Own fixture on purpose: adding a message to the bridge above
  # would change which file decides the fold and quietly invalidate the assertions before
  # it -- that mistake was made once already today.
  local bd="$(new_bridge)"
  ( export SESSION_BRIDGE_DIR="$bd"; check_safety
    # the shape seen in the field: the future-stamped message is itself the one setting DONE
    post_state "$bd" 001-done 2026-01-02T000000Z__other__q1 other app DONE
    touch -d '2026-01-01T20:00:00Z' "$bd/threads/001-done/msgs/2026-01-02T000000Z__other__q1.md"
    bash "$WATCHER" --fold app 2>/dev/null ) > "$TMPROOT/donefold.txt"
  if grep -q 'DONE -- archive-ripe from 09.01.' "$TMPROOT/donefold.txt"; then
    ok "a DONE thread's line carries its archive date (last message + 7 days)"
  else bad "a DONE thread's line carries its archive date (last message + 7 days)" "$(cat "$TMPROOT/donefold.txt")"; fi
  export SESSION_BRIDGE_DIR="$b"
  sc="$(printf '%s\n' "$fold" | grep -n '^Stamp check:' | cut -d: -f1)"
  tl="$(printf '%s\n' "$fold" | grep -n '^001-mine' | cut -d: -f1)"
  if [[ -n "$sc" && -n "$tl" && "$sc" -lt "$tl" ]]; then
    ok "--fold prints the stamp check ABOVE the thread list"
  else bad "--fold prints the stamp check ABOVE the thread list" "$fold"; fi
  bash "$WATCHER" --fold app >/dev/null 2>&1
  assert_eq "--fold still exits 0 with the stamp check printed" "0" "$?"
  # the repair is a rename to the name derived from the write time — and it heals the fold
  mv "$b/threads/001-mine/msgs/2026-01-02T000000Z__other__f1.md" "$b/threads/001-mine/msgs/2026-01-01T200000Z__other__f1.md"
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -q "no open thread with owner 'app'"; then
    ok "after the rename the younger DONE wins again"
  else bad "after the rename the younger DONE wins again" "$fold"; fi
  if printf '%s\n' "$fold" | grep -q 'Stamp check'; then
    bad "the renamed file drops out of the stamp check" "$fold"
  else ok "the renamed file drops out of the stamp check"; fi
  # a superseded file (younger sets-owner AND sets-status behind it) decides nothing — not reported
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  post_state "$b" 001-mine 2026-01-02T000000Z__other__f1 other app OPEN
  touch -d '2026-01-01T20:00:00Z' "$b/threads/001-mine/msgs/2026-01-02T000000Z__other__f1.md"
  post_state "$b" 001-mine 2026-01-03T000000Z__app__d2 app other DONE
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q 'Stamp check'; then
    bad "a file superseded by a younger message with sets-* is not reported"
  else ok "a file superseded by a younger message with sets-* is not reported"; fi
  # ... but it IS reported while it still supplies the folded owner (younger message sets status only)
  post_status_only "$b" 001-mine 2026-01-04T000000Z__app__d3 OPEN
  rm "$b/threads/001-mine/msgs/2026-01-03T000000Z__app__d2.md"
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q '^Stamp check: 1 file(s)'; then
    ok "a file that still supplies the folded owner is reported although it is not the last one"
  else bad "a file that still supplies the folded owner is reported although it is not the last one"; fi
  # a synced copy carries a LATER mtime at most (download time): never a hit
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  post_state "$b" 001-mine 2026-01-01T000000Z__other__k4n7 other app OPEN   # mtime = now, long after the stamp
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q 'Stamp check'; then
    bad "an mtime later than the stamp (synced copy) is not a finding"
  else ok "an mtime later than the stamp (synced copy) is not a finding"; fi
  # _archiv/ is not folded any more — not checked
  mkdir -p "$b/_archiv/000-old/msgs"
  printf -- '---\nfrom: other\nto: app\ntype: fyi\ndate: 2026-01-01T00:00:00Z\n---\n\nbody\n' > "$b/_archiv/000-old/msgs/2026-01-02T000000Z__other__a1.md"
  touch -d '2026-01-01T20:00:00Z' "$b/_archiv/000-old/msgs/2026-01-02T000000Z__other__a1.md"
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q 'Stamp check'; then
    bad "the stamp check skips _archiv/"
  else ok "the stamp check skips _archiv/"; fi
  # threads/_* (templates and the like) is not folded either. Since the check reads the
  # mtime of the deciding files only, the header reader's list feeds it, and that list does
  # include threads/_*: the exclusion is a line of its own now and needs a case of its own
  # (a mutation removing it stayed green until this one).
  ( b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
    post_state "$b" _template 2026-01-02T000000Z__other__t1 other app OPEN
    touch -d '2026-01-01T20:00:00Z' "$b/threads/_template/msgs/2026-01-02T000000Z__other__t1.md"
    bash "$WATCHER" --fold app 2>/dev/null ) > "$TMPROOT/stamptemplate.txt"
  if grep -q 'Stamp check' "$TMPROOT/stamptemplate.txt"; then
    bad "the stamp check skips threads/_*" "$(cat "$TMPROOT/stamptemplate.txt")"
  else ok "the stamp check skips threads/_*"; fi
  # A name in the wrong form is the name check's finding, not this one's -- even when its
  # first 17 characters parse as a stamp that lies ahead of the write time. Without the
  # form filter the same file would be reported twice, with two different repairs.
  ( b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
    post_state "$b" 001-mine 2026-01-02T000000Z-other-w1 other app OPEN
    touch -d '2026-01-01T20:00:00Z' "$b/threads/001-mine/msgs/2026-01-02T000000Z-other-w1.md"
    bash "$WATCHER" --fold app 2>/dev/null ) > "$TMPROOT/stampform.txt"
  if grep -q 'Stamp check' "$TMPROOT/stampform.txt"; then
    bad "a name in the wrong form is left to the name check" "$(cat "$TMPROOT/stampform.txt")"
  elif grep -q '2026-01-02T000000Z-other-w1' "$TMPROOT/stampform.txt"; then
    ok "a name in the wrong form is left to the name check"
  else bad "a name in the wrong form is left to the name check (the name check must list it)" "$(cat "$TMPROOT/stampform.txt")"; fi
  # The header reader runs parallel readers of 300 files each (WATCH_BRIDGE_KOPF_JOBS,
  # default 8). 700 messages make three of them; the fold must see every one, in any
  # order, and say the same as one reader does. A torn line (two readers writing into
  # one) loses its owner and changes the count.
  ( b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
    for i in $(seq 100 799); do
      st=OPEN; (( i % 7 == 0 )) && st=DONE
      post_state "$b" "$i-t" "2026-01-01T000000Z__other__p$i" other app "$st"
    done
    bash "$WATCHER" --fold app 2>/dev/null > "$TMPROOT/kopfpar.txt"
    WATCH_BRIDGE_KOPF_JOBS=1 bash "$WATCHER" --fold app 2>/dev/null > "$TMPROOT/kopfseq.txt"
    WATCH_BRIDGE_KOPF_JOBS=x bash "$WATCHER" --fold app 2>/dev/null > "$TMPROOT/kopfbad.txt" )
  assert_eq "parallel header readers: the fold lists all 600 open threads of 700" "600" \
    "$(grep -cE '^[0-9]{3}-t +OPEN' "$TMPROOT/kopfpar.txt")"
  if cmp -s "$TMPROOT/kopfpar.txt" "$TMPROOT/kopfseq.txt"; then
    ok "parallel header readers: the fold is byte-identical to one reader"
  else bad "parallel header readers: the fold is byte-identical to one reader" "$(diff "$TMPROOT/kopfseq.txt" "$TMPROOT/kopfpar.txt" | head -5)"; fi
  if cmp -s "$TMPROOT/kopfbad.txt" "$TMPROOT/kopfseq.txt"; then
    ok "WATCH_BRIDGE_KOPF_JOBS that is not a number falls back to one reader"
  else bad "WATCH_BRIDGE_KOPF_JOBS that is not a number falls back to one reader" "$(diff "$TMPROOT/kopfseq.txt" "$TMPROOT/kopfbad.txt" | head -5)"; fi
  # the threshold: 5 min by default, WATCH_BRIDGE_STAMP_SLACK (seconds) overrides
  post_state "$b" 001-mine 2026-01-01T000200Z__other__s1 other app OPEN     # 2 min ahead of its write time
  touch -d '2026-01-01T00:00:00Z' "$b/threads/001-mine/msgs/2026-01-01T000200Z__other__s1.md"
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q 'Stamp check'; then
    bad "a lead under the 5-minute threshold is not reported"
  else ok "a lead under the 5-minute threshold is not reported"; fi
  if WATCH_BRIDGE_STAMP_SLACK=60 bash "$WATCHER" --fold app 2>/dev/null | grep -q '^Stamp check: 1 file(s)'; then
    ok "WATCH_BRIDGE_STAMP_SLACK lowers the threshold"
  else bad "WATCH_BRIDGE_STAMP_SLACK lowers the threshold"; fi

  # --- REFERENCED: the repair advice has a condition ---------------------------
  # An `mv` is harmless only while nobody has replied to the file. Once another message
  # names it in `in-reply-to`, repairing it trades order for references, irreversibly.
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  rm -rf "$b/threads/001-test"
  # a typed stamp that still decides the fold, and a reply pointing at it
  post_state "$b" 001-mine 2026-01-02T000000Z__other__r1 other app OPEN
  touch -d '2026-01-01T20:00:00Z' "$b/threads/001-mine/msgs/2026-01-02T000000Z__other__r1.md"
  printf -- '---\nfrom: app\nto: other\ntype: reply\ndate: 2026-01-01T00:00:00Z\nin-reply-to: 2026-01-02T000000Z__other__r1.md\n---\n\nbody\n' \
    > "$b/threads/001-mine/msgs/2026-01-01T210000Z__app__r2.md"
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -q 'REFERENCED'; then
    ok "the stamp check marks a file that a reply points at"
  else bad "the stamp check marks a file that a reply points at" "$fold"; fi
  if printf '%s\n' "$fold" | grep -q 'Do NOT rename anything marked'; then
    ok "... and the advice against renaming follows"
  else bad "... and the advice against renaming follows" "$fold"; fi
  # the same for the name check, which gives the same advice
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  rm -rf "$b/threads/001-test"
  post_state "$b" 001-mine 2026-01-01T000000Z__other__ok1 other app OPEN
  mkdir -p "$b/threads/001-mine/msgs"
  printf -- '---\nfrom: other\nto: app\ntype: fyi\ndate: 2026-01-01T00:00:00Z\n---\n\nbody\n' \
    > "$b/threads/001-mine/msgs/20260101T000000Z__other__c1.md"
  printf -- '---\nfrom: app\nto: other\ntype: reply\ndate: 2026-01-01T00:00:00Z\nin-reply-to: 20260101T000000Z__other__c1.md\n---\n\nbody\n' \
    > "$b/threads/001-mine/msgs/2026-01-01T010000Z__app__c2.md"
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -q 'REFERENCED'; then
    ok "the name check marks a referenced file too"
  else bad "the name check marks a referenced file too" "$fold"; fi
  # THE COUNTER-TEST: with nothing referenced the addition must not appear at all. A handle
  # that names a condition nobody met reads as if it applied -- that mistake has been made.
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  rm -rf "$b/threads/001-test"
  post_state "$b" 001-mine 2026-01-02T000000Z__other__n1 other app OPEN
  touch -d '2026-01-01T20:00:00Z' "$b/threads/001-mine/msgs/2026-01-02T000000Z__other__n1.md"
  printf -- '---\nfrom: other\nto: app\ntype: fyi\ndate: 2026-01-01T00:00:00Z\n---\n\nbody\n' \
    > "$b/threads/001-mine/msgs/20260101T000000Z__other__n2.md"
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -qE 'Stamp check|Name check'; then
    ok "the fixture without references still produces both findings"
  else bad "the fixture without references still produces both findings" "$fold"; fi
  if printf '%s\n' "$fold" | grep -qE 'REFERENCED|Do NOT rename'; then
    bad "nothing referenced: neither the mark nor the addition appears" "$fold"
  else ok "nothing referenced: neither the mark nor the addition appears"; fi
  # a bare `-` and a quoted value are not references -- they were 4 of 20 dead pointers
  printf -- '---\nfrom: app\nto: other\ntype: reply\ndate: 2026-01-01T00:00:00Z\nin-reply-to: -\n---\n\nbody\n' \
    > "$b/threads/001-mine/msgs/2026-01-01T020000Z__app__n3.md"
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q 'REFERENCED'; then
    bad "an in-reply-to of '-' references nothing"
  else ok "an in-reply-to of '-' references nothing"; fi
  # the comparison is whole-name, never a substring (the long-standing trap here)
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  rm -rf "$b/threads/001-test"
  post_state "$b" 001-mine 2026-01-02T000000Z__other__s9 other app OPEN
  touch -d '2026-01-01T20:00:00Z' "$b/threads/001-mine/msgs/2026-01-02T000000Z__other__s9.md"
  printf -- '---\nfrom: app\nto: other\ntype: reply\ndate: 2026-01-01T00:00:00Z\nin-reply-to: 2026-01-02T000000Z__other__s9.md.bak\n---\n\nbody\n' \
    > "$b/threads/001-mine/msgs/2026-01-01T210000Z__app__s8.md"
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q 'REFERENCED'; then
    bad "a longer name containing this one is not a reference"
  else ok "a longer name containing this one is not a reference"; fi

  # --- duplicate thread numbers: reported only while two of them are still open ---
  # new_bridge ships a `001-test`; it has to go here, or the fixture itself carries a
  # duplicate number and the silence assertions below can never hold. (It did on the first
  # run -- the detector was right and the fixture was wrong.)
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  rm -rf "$b/threads/001-test"
  post_state "$b" 001-mine 2026-01-01T000000Z__other__a1 other app OPEN
  # two folders sharing a number, both open -> reported
  post_state "$b" 200-alpha 2026-01-01T000000Z__x__b1 x someone OPEN
  post_state "$b" 200-beta  2026-01-02T000000Z__y__b2 y someone OPEN
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -q '^Thread number: handed out twice'; then
    ok "--fold reports a number used by two open threads"
  else bad "--fold reports a number used by two open threads" "$fold"; fi
  assert_eq "--fold names both folders with their oldest message" "200-alpha 200-beta" \
    "$(printf '%s\n' "$fold" | sed -n 's/^ \{14\}\(200-[a-z]*\) .*/\1/p' | LC_ALL=C sort | paste -sd' ' -)"
  if printf '%s\n' "$fold" | grep -q 'oldest message: 2026-01-01T000000Z__x__b1'; then
    ok "... so the later one is recognisable"
  else bad "... so the later one is recognisable" "$fold"; fi
  nc="$(printf '%s\n' "$fold" | grep -n '^Thread number:' | cut -d: -f1)"
  tl="$(printf '%s\n' "$fold" | grep -n '^001-mine' | cut -d: -f1)"
  if [[ -n "$nc" && -n "$tl" && "$nc" -lt "$tl" ]]; then
    ok "--fold prints the number check ABOVE the thread list"
  else bad "--fold prints the number check ABOVE the thread list" "$fold"; fi
  # one of the two closed -> the number is unambiguous enough, no line
  post_state "$b" 200-beta 2026-01-03T000000Z__y__b3 y someone DONE
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q '^Thread number:'; then
    bad "a duplicate number with only one open thread is not reported"
  else ok "a duplicate number with only one open thread is not reported"; fi
  # a duplicate that lives in _archiv/ is history, not a finding
  mkdir -p "$b/_archiv/200-old/msgs"
  printf -- '---\nfrom: z\nto: app\ntype: fyi\ndate: 2026-01-01T00:00:00Z\n---\n\nbody\n' > "$b/_archiv/200-old/msgs/2026-01-01T000000Z__z__c1.md"
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q '^Thread number:'; then
    bad "an archived duplicate is not reported"
  else ok "an archived duplicate is not reported"; fi
  # no duplicates at all -> silent
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  rm -rf "$b/threads/001-test"
  post_state "$b" 001-mine 2026-01-01T000000Z__other__a1 other app OPEN
  if bash "$WATCHER" --fold app 2>/dev/null | grep -q '^Thread number:'; then
    bad "--fold stays silent when every number is unique"
  else ok "--fold stays silent when every number is unique"; fi

  unset WATCH_BRIDGE_SETTLE
}

# --------------------------------------------------------------------------
# watcher: the mark across a re-arm
# --------------------------------------------------------------------------

# One watcher run in its OWN TMPDIR, so the mark cannot leak between cases -- and so a real
# watcher on the machine running the suite is never touched. Returns the path of the stdout
# log; stderr is kept NEXT TO IT as "<log>.err" and never merged.
#
# Keeping them apart is not tidiness, it is the point: only stdout becomes a notification in
# the harness this runs under, so "the watcher says X" is only true if X is on stdout. While
# this helper merged the two with 2>&1, the stale-mark case below asserted its message and
# passed -- with the message sitting in the channel nobody reads.
mark_run() { # $1=bridge $2=tmpdir $3=id $4=seconds $5=extra env assignments (may be empty)
  local b="$1" td="$2" id="$3" secs="$4" envs="${5:-}"
  local out="$TMPROOT/mark.$id.$RANDOM"
  mkdir -p "$td"
  ( [[ -n "$envs" ]] && eval "export $envs"
    export TMPDIR="$td" SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_NO_REAP=1
    bash "$WATCHER" "$id" 1 > "$out" 2> "$out.err" &
    local pid=$!
    sleep "$secs"
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null ) >/dev/null 2>&1
  printf '%s' "$out"
}
mark_reported() { # $1=log -> number of reported messages
  grep -c 'Bridge message' "$1" 2>/dev/null || true
}

# --- orphan check and --once -------------------------------------------------
# The case: when a watch expires the harness ends the SHELL, not the script below it. The
# script keeps polling for ever -- 159 of them piled up on one machine in a day.
#
# ⚠ THE TRAP IN THIS SETUP, and it cost a wrong green: `bash -c "one command"` does not fork
# -- bash execs the command and there is NO shell left, only the script, with PPID 1. The
# orphan check deliberately does nothing at PPID 1 (see the script), so the whole scenario
# never arises: killing "the shell" then kills the script itself, the first assertion passes,
# and it passes for the wrong reason. The trailing `; :` is what forces a real fork. It was
# the counter-test below -- "with the check off the remnant must SURVIVE" -- that exposed it.
orphan_start() { # $1=bridge $2=tmpdir $3=id $4=out  -> prints the shell pid
  local b="$1" td="$2" id="$3" out="$4"
  mkdir -p "$td"
  TMPDIR="$td" SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_NO_REAP=1 \
    bash -c "bash '$WATCHER' '$id' 1; :" > "$out" 2> "$out.err" &
  printf '%s' "$!"
}
orphan_script_pid() { # $1=shell pid -> pid of the script below it, or empty
  ps -ef 2>/dev/null | awk -v pp="$1" '$3==pp {print $2; exit}'
}
# A plain `kill` on the shell leaves the child running -- measured on msys (child alive after
# the shell was gone, both via `kill` and via `taskkill` on its Windows pid) and the ordinary
# behaviour on Linux. No group signal is involved, so no special case is needed.
orphan_kill_shell() { # $1=shell pid -- end the shell ALONE, leaving the child
  kill "$1" 2>/dev/null
}

# An arm that TAKES OVER goes on to poll, and with `--once` it only ends once it has
# delivered something. Until 2026-10-10 the hand-over groups let such an arm run into
# `timeout` (12 s / 25 s) -- which made every take-over case cost the full timeout, and
# worse, made the budget a property of the machine: the inventory stub spawns a handful of
# processes per ancestor, and on msys every process costs ~0.1 s. Measured on a notebook:
# one arm 5.8 s alone, 18.8 s with six arms at once. Under load the arm was killed BEFORE
# its decision, and three cases passed on the empty output of a killed arm.
#
# So the take-over gets a deterministic end: a fresh mark naming message A (adopted, so
# there is no baseline), and message B lying there unseen -- an arm that takes over
# delivers B within seconds and exits 0; an arm that steps aside never reaches the mark.
# `timeout` stays, but only as a guard against a hang.
takeover_fixture() { # $1=bridge  $2=TMPDIR of the arm  -- posts A and B once, writes the mark
  [[ -f "$1/threads/001-test/msgs/2026-01-01T000000Z__other__a1.md" ]] || {
    post "$1" 2026-01-01T000000Z__other__a1 other app
    post "$1" 2026-01-01T000100Z__other__b2 other app; }
  printf '%s\n' "$1/threads/001-test/msgs/2026-01-01T000000Z__other__a1.md" \
    > "$2/watch-bridge-seen-app-$(printf '%s' "$1" | cksum | tr -cd '0-9')"
}
took_over() { printf '%s\n' "$1" | grep -q "^Bridge message for 'app'.*b2\.md"; }

# --- stepping aside is only safe while the predecessor lives -------------------------
# Reported from the field: an arm stepped aside, the predecessor was gone seconds later,
# and the id stood there with no watcher at all -- silently. Two messages sat in that gap.
#
# The stub counts its calls: the first ones show the predecessor, later ones do not. That
# is the race, without having to kill a real process at the right microsecond.
handover_stub() { # $1=workdir  $2=counter file
  cat > "$1/bin/powershell.exe" <<STUB
#!/usr/bin/env bash
n=\$(wc -l < '$2' 2>/dev/null | tr -d ' ')
echo x >> '$2'
if printf '%s' "\$*" | grep -q 'Stop-Process'; then exit 0; fi
if [ "\${n:-0}" -lt 1 ]; then
  echo 'wrapper|app|1001|300|1|09-01 10:00'
  echo 'script|app|1002|300|0|09-01 10:00'
fi
echo 'claudepid|-|40|0|0|'
STUB
  chmod +x "$1/bin/powershell.exe"
}

test_handover() {
  head_ "watcher: an arm does not step aside for a predecessor that is already dying"
  local b; b="$(new_bridge)"
  export SESSION_BRIDGE_DIR="$b"; check_safety
  local w="$TMPROOT/handover.$RANDOM"
  mkdir -p "$w/bin" "$w/tmp"
  local zaehler="$w/calls" out rc

  handover_stub "$w" "$zaehler"
  local found; found="$(PATH="$w/bin:$PATH" command -v powershell.exe)"
  if [[ "$found" != "$w/bin/powershell.exe" ]]; then
    bad "the powershell stub takes precedence on PATH" "found: $found"; return 0
  fi
  ok "the powershell stub takes precedence on PATH"

  lauf() { # $1 = handover wait
    : > "$zaehler"
    rm -f "$w"/tmp/watch-bridge-seen-* 2>/dev/null
    takeover_fixture "$b" "$w/tmp"
    ( export PATH="$w/bin:$PATH" TMPDIR="$w/tmp" SESSION_BRIDGE_DIR="$b" \
             WATCH_BRIDGE_HANDOVER_WAIT="$1"
      # The suite forces WATCH_BRIDGE_NO_REAP=1 as a safety rail -- and that makes
      # `handle_existing` return at once, so the branch under test is never reached.
      # Lifted only here, and only with the stub in place: it swallows every
      # `Stop-Process`, so no real watcher can be touched. Same pattern as the
      # unattributable-arm group.
      unset WATCH_BRIDGE_NO_REAP
      timeout 60 bash "$WATCHER" app 1 --once 2>&1 )
  }

  # Without the check -- the behaviour that lost the messages. The arm steps aside and the
  # id is left unarmed. This half is what makes the other half provable.
  out="$(lauf 0)"
  if printf '%s\n' "$out" | grep -q 'already delivering'; then
    ok "with the check off, the arm steps aside for the dying predecessor (the old bug)"
  else bad "with the check off, the arm steps aside for the dying predecessor" "$out"; fi

  # With the check: the second look finds the predecessor gone, and the arm takes over.
  out="$(lauf 2)"
  if printf '%s\n' "$out" | grep -q 'disappeared within'; then
    ok "with the check on, the arm notices and takes over"
  else bad "with the check on, the arm notices and takes over" "$out"; fi
  if took_over "$out"; then ok "... and goes on to deliver"
  else bad "... and goes on to deliver" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'already delivering'; then
    bad "... and does not also claim the predecessor is still delivering" "$out"
  else ok "... and does not also claim the predecessor is still delivering"; fi

  # The normal case must not change: a predecessor that KEEPS living is still honoured,
  # otherwise every re-arm would produce a second watcher and double delivery.
  cat > "$w/bin/powershell.exe" <<'STUB2'
#!/usr/bin/env bash
if printf '%s' "$*" | grep -q 'Stop-Process'; then exit 0; fi
echo 'wrapper|app|1001|300|1|09-01 10:00'
echo 'script|app|1002|300|0|09-01 10:00'
echo 'claudepid|-|40|0|0|'
STUB2
  chmod +x "$w/bin/powershell.exe"
  out="$(lauf 2)"
  if printf '%s\n' "$out" | grep -q 'already delivering'; then
    ok "a predecessor that stays alive is still honoured -- no double watcher"
  else bad "a predecessor that stays alive is still honoured" "$out"; fi
}

# --- an arm must not take itself for its predecessor ----------------------------------
# Found in a review of the whole system: every stub so far listed only FOREIGN processes,
# while the real inventory also lists the arm itself -- its wrapper, its script, and the
# forked children of the script (they carry the same command line). That is why the two
# worst watcher bugs stayed green: the handover check always found "a predecessor" (the
# arm itself), and an arm older than 30 s stepped aside in favour of itself.
#
# This stub therefore walks up its own process chain and reports what it finds: every
# ancestor running watch-bridge.sh as `script`, the parent of the topmost one as the
# `wrapper`, and a `winpar` edge for each, keyed by winpid where msys has one (that is
# what Win32_Process would show) and by pid elsewhere.
selftree_stub() { # $1=workdir
  cat > "$1/bin/powershell.exe" <<'STUB'
#!/usr/bin/env bash
if printf '%s' "$*" | grep -q 'Stop-Process'; then
  printf '%s\n' "$*" >> "$STUB_DIR/stops"; exit 0
fi
n=$(wc -l < "$STUB_DIR/calls" 2>/dev/null | tr -d ' ')
echo x >> "$STUB_DIR/calls"
key() { local w=""; { read -r w < "/proc/$1/winpid"; } 2>/dev/null; echo "${w:-$1}"; }
parent() {
  local pp="" rest
  if { read -r pp < "/proc/$1/ppid"; } 2>/dev/null; then echo "$pp"; return; fi
  { read -r rest < "/proc/$1/stat"; } 2>/dev/null || return
  rest=${rest##*) }; set -- $rest; echo "$2"
}
p=$PPID; top=""
while [ -n "$p" ] && [ "$p" -gt 1 ]; do
  if tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'watch-bridge.sh'; then
    pp=$(parent "$p")
    echo "script|app|$(key "$p")|${STUB_AGE:-300}|0|09-01 10:00"
    echo "winpar|-|$(key "$p")|${STUB_AGE:-300}|$(key "$pp")|"
    top=$p
  fi
  p=$(parent "$p")
done
if [ -n "$top" ]; then
  w=$(parent "$top"); ww=$(parent "$w")
  echo "wrapper|app|$(key "$w")|${STUB_AGE:-300}|${STUB_UNDER:-1}|09-01 10:00"
  echo "winpar|-|$(key "$w")|${STUB_AGE:-300}|$(key "$ww")|"
fi
case "${STUB_MODE:-}" in
  dying)  # a predecessor that is there on the first look and gone on the second
    if [ "${n:-0}" -lt 1 ]; then
      echo 'wrapper|app|1001|300|1|09-01 10:00'
      echo 'script|app|1002|300|0|09-01 10:00'
    fi ;;
  young)  # a foreign wrapper seconds old, its script not yet there (or a shell that
          # only mentions `watch-bridge.sh app` on its command line)
    echo 'wrapper|app|1003|5|1|09-01 10:00' ;;
  living) # a predecessor that stays
    echo "wrapper|app|1001|${STUB_PRED_AGE:-300}|1|09-01 10:00"
    echo "script|app|1002|${STUB_PRED_AGE:-300}|0|09-01 10:00" ;;
esac
echo 'claudepid|-|40|0|0|'
STUB
  chmod +x "$1/bin/powershell.exe"
}

test_selftree() {
  head_ "watcher: an arm does not take itself for its predecessor"
  if [[ ! -r /proc/$$/cmdline ]]; then
    printf '  skip %s\n' "no /proc on this system -- the own process tree cannot be read"; return 0
  fi
  local b; b="$(new_bridge)"
  export SESSION_BRIDGE_DIR="$b"; check_safety
  local w="$TMPROOT/selftree.$RANDOM" out
  mkdir -p "$w/bin" "$w/tmp"
  selftree_stub "$w"

  run_() { # $1=mode  $2=handover wait  [$3=wrapper under-claude]  [$4=predecessor age]
    : > "$w/calls"; : > "$w/stops"
    rm -f "$w"/tmp/watch-bridge-* 2>/dev/null; rmdir "$w/tmp/watch-bridge-arm.lock" 2>/dev/null
    takeover_fixture "$b" "$w/tmp"
    ( export PATH="$w/bin:$PATH" TMPDIR="$w/tmp" SESSION_BRIDGE_DIR="$b" STUB_DIR="$w" \
             STUB_MODE="$1" WATCH_BRIDGE_HANDOVER_WAIT="$2" STUB_UNDER="${3:-1}" \
             STUB_PRED_AGE="${4:-300}"
      # Lifted only here, with the stub in place: it records every `Stop-Process` instead
      # of running it, so no real process can be touched (same as the handover group).
      unset WATCH_BRIDGE_NO_REAP
      timeout 60 bash "$WATCHER" app 1 --once 2>&1 )
  }

  # The predecessor dies during the handover wait; on the second look only the arm itself
  # is left. Before the fix that answer was "delivering", and the arm stepped aside.
  out="$(run_ dying 1)"
  if printf '%s\n' "$out" | grep -q 'disappeared within'; then
    ok "a predecessor that dies during the handover wait is noticed although the arm sees itself"
  else bad "a predecessor that dies during the handover wait is noticed although the arm sees itself" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'already delivering'; then
    bad "... and the arm does not step aside for itself" "$out"
  elif ! took_over "$out"; then
    bad "... and the arm does not step aside for itself" "no delivery either: $out"
  else ok "... and the arm does not step aside for itself"; fi
  # After taking over, the dead predecessor's pids are not ended: they come from the
  # inventory before the wait, and Windows reuses pids.
  if [[ -s "$w/stops" ]]; then
    bad "... and no pid from before the wait is ended" "$(cat "$w/stops")"
  else ok "... and no pid from before the wait is ended"; fi

  # Only the arm itself, older than 30 s (a long wait for the lock in a mass start).
  out="$(run_ none 1)"
  if printf '%s\n' "$out" | grep -q 'already delivering'; then
    bad "an arm older than 30 s does not step aside in favour of itself" "$out"
  elif ! took_over "$out"; then
    bad "an arm older than 30 s does not step aside in favour of itself" "no delivery either: $out"
  else ok "an arm older than 30 s does not step aside in favour of itself"; fi
  # Same, started by hand (no session binary above it): before the fix the arm was its own
  # "silent remnant" and ended itself.
  out="$(run_ none 1 0)"
  if [[ -s "$w/stops" ]]; then
    bad "an arm started by hand does not end its own processes" "$(cat "$w/stops")"
  elif ! took_over "$out"; then
    bad "an arm started by hand does not end its own processes" "no delivery either: $out"
  else ok "an arm started by hand does not end its own processes"; fi

  # A young foreign wrapper is never cleared -- the second job of the old age filter.
  out="$(run_ young 1)"
  if grep -q '1003' "$w/stops" 2>/dev/null; then
    bad "a foreign wrapper seconds old is not cleared" "$(cat "$w/stops")"
  elif ! took_over "$out"; then
    bad "a foreign wrapper seconds old is not cleared" "no delivery either: $out"
  else ok "a foreign wrapper seconds old is not cleared"; fi

  # The normal case must not change: a living predecessor is honoured -- also when the arm
  # sees itself next to it.
  out="$(run_ living 1)"
  if printf '%s\n' "$out" | grep -q 'already delivering (PID 1002)'; then
    ok "a living predecessor is still honoured, and named correctly"
  else bad "a living predecessor is still honoured, and named correctly" "$out"; fi
  # A young predecessor counts too: two arms starting together end up as one, not two.
  out="$(run_ living 1 1 5)"
  if printf '%s\n' "$out" | grep -q 'already delivering (PID 1002)'; then
    ok "a living predecessor counts even when everything is seconds old"
  else bad "a living predecessor counts even when everything is seconds old" "$out"; fi
}

# --- local delivery: a note in <drop>/<id>/ wakes the session --------------------------
test_drop() {
  head_ "local delivery"
  local b td out d rc p
  b="$(new_bridge)"; d="$TMPROOT/drop.$RANDOM"; mkdir -p "$d/app"
  # 1. A note that is already there when the arm starts is delivered at once.
  printf '# The owner changed #9 (note): Probe

body
' > "$d/app/20260301T000000Z-9.md"
  printf 'half' > "$d/app/.20260301T000001Z-9.md.tmp"
  td="$TMPROOT/droptmp.$RANDOM"; out="$TMPROOT/drop.out.$RANDOM"; mkdir -p "$td"
  ( TMPDIR="$td" SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_NO_REAP=1 WATCH_BRIDGE_DROP="$d"       timeout 20 bash "$WATCHER" app 1 --once > "$out" 2>"$out.err" ); rc=$?
  assert_eq "a note present at arm time ends the --once arm" "0" "$rc"
  if grep -q "^Local delivery for 'app': The owner changed #9 (note): Probe" "$out"; then
    ok "... and the line carries the note's first line"
  else bad "... and the line carries the note's first line" "$(cat "$out" "$out.err")"; fi
  if [[ -f "$d/app/delivered/20260301T000000Z-9.md" && ! -f "$d/app/20260301T000000Z-9.md" ]]; then
    ok "... and the note moved to delivered/"
  else bad "... and the note moved to delivered/" "$(find "$d" -type f)"; fi
  if grep -q "delivered/20260301T000000Z-9.md" "$out"; then ok "... and the line names where it is now"
  else bad "... and the line names where it is now" "$(cat "$out")"; fi
  if [[ -f "$d/app/.20260301T000001Z-9.md.tmp" ]] && ! grep -q '\.tmp' "$out"; then
    ok "a half-written .tmp is neither reported nor moved"
  else bad "a half-written .tmp is neither reported nor moved" "$(cat "$out"; find "$d" -type f)"; fi

  # 2. A note that arrives while the arm is waiting wakes it.
  td="$TMPROOT/droptmp2.$RANDOM"; out="$TMPROOT/drop2.out.$RANDOM"; mkdir -p "$td"
  ( TMPDIR="$td" SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_NO_REAP=1 WATCH_BRIDGE_DROP="$d"       timeout 20 bash "$WATCHER" app 1 --once > "$out" 2>"$out.err" ) &
  p=$!
  sleep 3
  printf '# Second note
' > "$d/app/20260301T000100Z-9.md"
  wait "$p"; rc=$?
  assert_eq "a note dropped after the arm wakes it" "0" "$rc"
  if grep -q "^Local delivery for 'app': Second note" "$out"; then ok "... with its first line"
  else bad "... with its first line" "$(cat "$out" "$out.err")"; fi

  # 3. Another id's note is not ours, and WATCH_BRIDGE_DROP= turns the inbox off. Without
  #    the second half, the first would pass even if the inbox read every directory.
  mkdir -p "$d/app-b"; printf '# for app-b
' > "$d/app-b/x.md"
  printf '# off
' > "$d/app/y.md"
  td="$TMPROOT/droptmp3.$RANDOM"; out="$TMPROOT/drop3.out.$RANDOM"; mkdir -p "$td"
  ( TMPDIR="$td" SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_NO_REAP=1 WATCH_BRIDGE_DROP=       timeout 6 bash "$WATCHER" app 1 --once > "$out" 2>"$out.err" ); rc=$?
  assert_eq "WATCH_BRIDGE_DROP= turns local delivery off (timeout, not delivery)" "124" "$rc"
  if [[ -f "$d/app/y.md" ]]; then ok "... and the note stays where it was"
  else bad "... and the note stays where it was" "$(find "$d" -type f)"; fi
  rm -f "$d/app/y.md"
  td="$TMPROOT/droptmp4.$RANDOM"; out="$TMPROOT/drop4.out.$RANDOM"; mkdir -p "$td"
  ( TMPDIR="$td" SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_NO_REAP=1 WATCH_BRIDGE_DROP="$d"       timeout 6 bash "$WATCHER" app 1 --once > "$out" 2>"$out.err" ); rc=$?
  assert_eq "a note for another id does not wake 'app'" "124" "$rc"
  if [[ -f "$d/app-b/x.md" ]]; then ok "... and app-b's note is untouched"
  else bad "... and app-b's note is untouched" "$(find "$d" -type f)"; fi
}

test_hook() {
  head_ "watcher: the hook, and waking on a hand-over that does not name you in to:"
  local b; b="$(new_bridge)"
  export SESSION_BRIDGE_DIR="$b"; check_safety
  local td out hookout hook rc

  # A hook that records its environment. Nothing else: what the watcher hands over is the
  # whole contract, and a hook that needs more than `WB_*` would prove the contract wrong.
  hook="$TMPROOT/hook.$RANDOM.sh"
  hookout="$TMPROOT/hookout.$RANDOM"
  # The hook runs in the BACKGROUND -- that is deliberate, or a sender that retries would
  # hold up the delivery loop. So it can still be writing when the watcher has long since
  # ended, and a test reading straight after `wait` measures a race instead of behaviour.
  # Seen on the first run of this group: the assertions failed, the file appeared a moment
  # later, and the NEXT case then found the previous case's output in it.
  hook_settle() { local i; for i in 1 2 3 4 5 6 7 8 9 10; do
                    [ -s "$hookout" ] && return 0; sleep 0.5; done; return 0; }
  cat > "$hook" <<EOF
#!/usr/bin/env bash
{
  echo "file=\$(basename "\${WB_FILE:-}")"
  echo "slug=\${WB_SLUG:-}"
  echo "from=\${WB_FROM:-}"
  echo "to=\${WB_TO:-}"
  echo "id=\${WB_ID:-}"
  echo "reason=\${WB_REASON:-}"
  echo "owner=\${WB_SETS_OWNER:-}"
} >> "$hookout"
echo "this must never reach the watcher's stdout"
EOF

  # 1. A normal delivery runs the hook and hands it the fields.
  td="$TMPROOT/hooktmp.$RANDOM"; out="$TMPROOT/hook.$RANDOM"; mkdir -p "$td"
  ( TMPDIR="$td" SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_NO_REAP=1 \
      WATCH_BRIDGE_ON_MESSAGE="bash '$hook'" \
      timeout 20 bash "$WATCHER" app 1 --once > "$out" 2>"$out.err" ) &
  local p=$!
  sleep 3
  post "$b" 2026-03-01T000000Z__other__h1 other app
  wait "$p"; rc=$?
  hook_settle
  assert_eq "the hook runs on a normal delivery" "0" "$rc"
  if grep -q '^reason=to$' "$hookout" 2>/dev/null; then ok "... and the reason is 'to'"
  else bad "... and the reason is 'to'" "$(cat "$hookout" 2>&1)"; fi
  if grep -q '^id=app$' "$hookout" 2>/dev/null && grep -q '^from=other$' "$hookout"; then
    ok "... and it sees the id and the sender"
  else bad "... and it sees the id and the sender" "$(cat "$hookout" 2>&1)"; fi
  # The hook's own output must not surface as a bridge message: stdout is the wire a
  # harness turns into a notification.
  if ! grep -q 'must never reach' "$out"; then ok "the hook's output stays out of the notification wire"
  else bad "the hook's output stays out of the notification wire" "$(cat "$out")"; fi

  # 2. A hand-over WITHOUT being named in `to:` must not wake by default. Without this half
  #    the case below would prove nothing -- it would pass even if the switch did nothing.
  : > "$hookout"
  td="$TMPROOT/hooktmp2.$RANDOM"; out="$TMPROOT/hook2.$RANDOM"; mkdir -p "$td"
  ( TMPDIR="$td" SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_NO_REAP=1 \
      WATCH_BRIDGE_ON_MESSAGE="bash '$hook'" \
      timeout 8 bash "$WATCHER" app 1 --once > "$out" 2>"$out.err" ) &
  p=$!
  sleep 3
  post_state "$b" 001-test 2026-03-01T000100Z__other__h2 other app OPEN
  wait "$p"; rc=$?
  sleep 2          # kein hook_settle: hier ist LEER das erwartete Ergebnis, und ein
                   # verspaeteter Schreibvorgang soll auffallen, nicht uebersehen werden
  assert_eq "a hand-over alone does not wake by default (timeout, not delivery)" "124" "$rc"
  if [[ ! -s "$hookout" ]]; then ok "... and the hook was not called"
  else bad "... and the hook was not called" "$(cat "$hookout")"; fi

  # 3. With the switch on, the same message wakes -- and says why.
  : > "$hookout"
  td="$TMPROOT/hooktmp3.$RANDOM"; out="$TMPROOT/hook3.$RANDOM"; mkdir -p "$td"
  local b2; b2="$(new_bridge)"
  ( TMPDIR="$td" SESSION_BRIDGE_DIR="$b2" WATCH_BRIDGE_NO_REAP=1 \
      WATCH_BRIDGE_WAKE_ON_OWNER=1 WATCH_BRIDGE_ON_MESSAGE="bash '$hook'" \
      timeout 20 bash "$WATCHER" app 1 --once > "$out" 2>"$out.err" ) &
  p=$!
  sleep 3
  post_state "$b2" 001-test 2026-03-01T000200Z__other__h3 other app OPEN
  wait "$p"; rc=$?
  hook_settle
  assert_eq "WATCH_BRIDGE_WAKE_ON_OWNER=1: the hand-over wakes" "0" "$rc"
  if grep -q '^reason=owner$' "$hookout" 2>/dev/null; then ok "... with reason 'owner'"
  else bad "... with reason 'owner'" "$(cat "$hookout" 2>&1)"; fi
  # The line has to be honest: on a pure hand-over the recipient is NOT in `to:`, so
  # "also to: someone" would say the opposite of what happened.
  if grep -q 'as new owner' "$out" 2>/dev/null; then ok "... and the line says it arrived as the new owner"
  else bad "... and the line says it arrived as the new owner" "$(cat "$out" 2>&1)"; fi

  # The delivery service must survive "close all sessions". It carries `--service` and
  # hangs under no claude.exe, so the live-wrapper check in close-cc-sessions.ps1 does
  # NOT spare it: without an explicit guard that script kills the one process a
  # session-less participant depends on, and nothing restarts it (bridge-push.sh has no
  # restart loop, it execs the watcher). Checked structurally, not by running it -- the
  # suite runs on Linux too, where a PowerShell script cannot be executed at all; and a
  # guard that sits AFTER the kill would be no guard, hence the line comparison.
  local closeps guard kill_ forced
  closeps="$ROOT/launcher/close-cc-sessions.ps1"
  guard="$(grep -n "CommandLine -like '\*--service\*'" "$closeps" | head -1 | cut -d: -f1)"
  kill_="$(grep -n 'Stop-Target -Target $u.Pid' "$closeps" | head -1 | cut -d: -f1)"
  if [[ -n "$guard" && -n "$kill_" && "$guard" -lt "$kill_" ]]; then
    ok "close-cc-sessions spares a --service watcher before it would kill it"
  else
    bad "close-cc-sessions spares a --service watcher before it would kill it" "guard=$guard kill=$kill_"
  fi
  # The `.session-id` arm form carries no id in the wrapper's command line; the id is in a
  # file in the session's working directory, and only the session registry knows that
  # directory. The registry lookup must sit before the kill, and an unresolvable wrapper must
  # hold the kill back rather than let a guess through. Structural again (PowerShell).
  local reg hold oneoff
  reg="$(grep -n 'sessions' "$closeps" | grep -n 'claude' | head -1 | cut -d: -f2)"
  hold="$(grep -n 'undetermined -gt 0' "$closeps" | head -1 | cut -d: -f1)"
  oneoff="$(grep -n "one-off call, not an arm" "$closeps" | head -1 | cut -d: -f1)"
  if [[ -n "$reg" && -n "$hold" && "$reg" -lt "$kill_" && "$hold" -lt "$kill_" ]]; then
    ok "close-cc-sessions resolves the .session-id arm form via the registry, and holds back when it cannot"
  else
    bad "close-cc-sessions resolves the .session-id arm form via the registry, and holds back when it cannot" "registry=$reg hold=$hold kill=$kill_"
  fi
  if [[ -n "$oneoff" && "$oneoff" -lt "$kill_" ]] && grep -q 'switch\]\$WatcherCheck' "$closeps"; then
    ok "... a one-off call is no arm, and -WatcherCheck shows the verdicts without killing"
  else
    bad "... a one-off call is no arm, and -WatcherCheck shows the verdicts without killing" "oneoff=$oneoff"
  fi

  # The kill used to read 'taskkill /PID $w.ProcessId /F' here. It now goes through
  # Stop-Target, and this line had to follow -- a structural test greps for a spelling, so
  # every rename of the thing it greps for is a new input for it. Left as an exact match on
  # the current spelling on purpose: a pattern loose enough to accept both forms would stay
  # green if someone put the unchecked kill back.
  #
  # Why the kill moved into a function at all: every forcing call used to end in
  # '| Out-Null'. That swallows stdout ALONE -- the error from taskkill travels on stderr,
  # walks past the script onto the screen, and the exit code was never read. A kill that
  # failed looked exactly like one that worked, and the script still printed "Done." while
  # the process was still in the table. Stop-Target looks again afterwards.
  forced="$(grep -c 'taskkill /PID .*/F | Out-Null' "$closeps" || true)"
  if [[ "$forced" == "0" ]]; then
    ok "no forced kill is piped to Out-Null any more"
  else
    bad "no forced kill is piped to Out-Null any more" "still $forced occurrence(s)"
  fi

  # ... and what survived the kill is named again at the end, instead of a bare "Done."
  if grep -q 'script:Failures.Count -gt 0' "$closeps" && grep -q 'could NOT be terminated' "$closeps"; then
    ok "what could not be terminated is collected and repeated at the end"
  else
    bad "what could not be terminated is collected and repeated at the end" "$(grep -n 'Failures' "$closeps" | head -3)"
  fi

  # --- the config file: what its reader accepts, and what it must never log -------------
  #
  # Measured against an echo receiver before this was written, because the first guess was
  # wrong: a CR at the end of a line does NOT break delivery (the reader strips it), and
  # neither do trailing spaces. The one mistyping that passes a presence check and then
  # fails silently is a value wrapped in quotes -- so that is what is rejected, and the
  # forms that work are deliberately NOT rejected: a false alarm here refuses to start a
  # service that would have worked.
  local wn cfg checkout_ secret
  wn="$ROOT/bridge/webhook-notify.sh"
  secret="crsr_do_not_log_this_0123456789"

  cfg="$TMPROOT/conf.ok.$RANDOM.webhook"
  printf 'url=https://example.invalid/hook
key=%s
' "$secret" > "$cfg"
  if bash "$wn" --check "$cfg" >/dev/null 2>&1; then ok "--check accepts a well-formed config"
  else bad "--check accepts a well-formed config" "$(bash "$wn" --check "$cfg" 2>&1)"; fi

  cfg="$TMPROOT/conf.cr.$RANDOM.webhook"
  printf 'url=https://example.invalid/hook\r\nkey=%s\r\n' "$secret" > "$cfg"
  if bash "$wn" --check "$cfg" >/dev/null 2>&1; then ok "... and CRLF line endings are not an error"
  else bad "... and CRLF line endings are not an error" "$(bash "$wn" --check "$cfg" 2>&1)"; fi

  cfg="$TMPROOT/conf.quoted.$RANDOM.webhook"
  printf 'url="https://example.invalid/hook"
key=%s
' "$secret" > "$cfg"
  checkout_="$(bash "$wn" --check "$cfg" 2>&1)"; rc=$?
  if [[ "$rc" == "78" ]] && printf '%s' "$checkout_" | grep -qi 'quotes'; then
    ok "... but a value wrapped in quotes is refused, and the message says why"
  else bad "... but a value wrapped in quotes is refused, and the message says why" "rc=$rc $checkout_"; fi

  # The security-relevant one. The old line read `${key:+key ok}${key:-key missing}` -- a
  # ternary was meant, but what it does when the key IS set is append its value. A config
  # with a key and no url wrote the whole secret into the log next to it.
  cfg="$TMPROOT/conf.nourl.$RANDOM.webhook"
  printf 'key=%s
' "$secret" > "$cfg"
  checkout_="$(WEBHOOK_NOTIFY_LOG="$cfg.log" WB_FILE="$cfg" bash "$wn" "$cfg" 2>&1)"
  if printf '%s' "$checkout_" | grep -qF "$secret" || { [ -f "$cfg.log" ] && grep -qF "$secret" "$cfg.log"; }; then
    bad "a half-filled config never puts the key in the message or the log" "the secret was written out"
  else ok "a half-filled config never puts the key in the message or the log"; fi
  if printf '%s' "$checkout_" | grep -qi 'url missing'; then ok "... and it still says which half is missing"
  else bad "... and it still says which half is missing" "$checkout_"; fi

  # bridge-push.sh must not start on an unusable config: a service that runs and never
  # delivers looks healthy from the outside.
  cfg="$TMPROOT/conf.bad.$RANDOM.webhook"
  printf 'url="https://example.invalid/hook"
key=%s
' "$secret" > "$cfg"
  # `timeout` is not belt and braces: if the guard is gone, this call does not fail -- it
  # STARTS, and bridge-push.sh is a daemon that polls forever. The first mutation run of
  # this case hung instead of going red, and a check that hangs is worse than one that
  # fails: it looks like a slow suite. With the guard in place the call exits at once.
  checkout_="$(BRIDGE_PUSH_CONF="$cfg" BRIDGE_PUSH_LOG="$cfg.svc.log" timeout 10 bash "$ROOT/bridge/bridge-push.sh" probe 2>&1)"; rc=$?
  if [[ "$rc" == "78" ]] && printf '%s' "$checkout_" | grep -q 'NOT started'; then
    ok "bridge-push refuses to start on an unusable config"
  else bad "bridge-push refuses to start on an unusable config" "rc=$rc $checkout_"; fi

  # --- the response body: the run id, and the cause of a failure ----------------------
  #
  # Measured at the real endpoint on 2026-09-27, while the recipient's usage quota was
  # exhausted: it answered HTTP 200 and {"success":true,"runUuid":"..."} for every single
  # call, and the bot did nothing. So the status code is a proxy for "the recipient works"
  # and it is blind. What the body is good for is the other two things: the run id is the
  # only trail to the run itself (the endpoint has its own query for it), and on a failure
  # the body carries the cause that the code only hints at.
  local rport rbody rsrv rcfg rmsg
  rport="$TMPROOT/port.$RANDOM"
  rmsg="$TMPROOT/msg.$RANDOM.md"
  printf -- '---\nfrom: someone\nto: probe\ntype: fyi\ndate: 2026-09-27T10:00:00Z\n---\n\n# Probe\n\nText.\n' > "$rmsg"

  # A receiver on a port the OS picks -- a fixed port collides in CI, where jobs share a
  # machine. It serves every request until it is killed.
  _receiver() {  # $1 = status code, $2 = body, $3 = port file, [$4 = file for Authorization]
    python - "$1" "$2" "$3" "${4:-}" <<'PY' &
import http.server, sys
code, body, portfile = int(sys.argv[1]), sys.argv[2].encode("utf-8"), sys.argv[3]
authfile = sys.argv[4] if len(sys.argv) > 4 else ""


class H(http.server.BaseHTTPRequestHandler):
    def do_POST(s):
        s.rfile.read(int(s.headers.get("Content-Length") or 0))
        if authfile:
            with open(authfile, "a", encoding="utf-8") as f:
                f.write((s.headers.get("Authorization") or "") + "\n")
        s.send_response(code)
        s.send_header("Content-Length", str(len(body)))
        s.end_headers()
        s.wfile.write(body)

    def log_message(s, *a):
        pass


srv = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(portfile, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY
    rsrv=$!
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do [ -s "$3" ] && return 0; sleep 0.5; done
    return 1
  }

  rm -f "$rport"
  if _receiver 200 '{"success":true,"runUuid":"testrun-12345678"}' "$rport"; then
    rcfg="$TMPROOT/conf.run.$RANDOM.webhook"
    printf 'url=http://127.0.0.1:%s/hook\nkey=k\n' "$(cat "$rport")" > "$rcfg"
    WEBHOOK_NOTIFY_LOG="$rcfg.log" WB_FILE="$rmsg" WB_TO=probe WB_FROM=someone \
      WB_SLUG=440-x WB_ID=probe WB_REASON=to bash "$wn" "$rcfg" >/dev/null 2>&1
    if grep -q 'run=testrun-12345678' "$rcfg.log" 2>/dev/null; then
      ok "a delivery logs the run id from the response"
    else bad "a delivery logs the run id from the response" "$(cat "$rcfg.log" 2>&1)"; fi
    kill "$rsrv" 2>/dev/null
  else
    printf '  skip no local receiver could be started here\n'
    kill "$rsrv" 2>/dev/null
  fi

  rm -f "$rport"
  if _receiver 400 '{"error":"quota exceeded, resets in 4 days"}' "$rport"; then
    rcfg="$TMPROOT/conf.err.$RANDOM.webhook"
    printf 'url=http://127.0.0.1:%s/hook\nkey=k\n' "$(cat "$rport")" > "$rcfg"
    WEBHOOK_NOTIFY_RETRY=1 WEBHOOK_NOTIFY_LOG="$rcfg.log" WB_FILE="$rmsg" WB_TO=probe \
      WB_FROM=someone WB_SLUG=440-x WB_ID=probe WB_REASON=to bash "$wn" "$rcfg" >/dev/null 2>&1
    if grep -q 'quota exceeded' "$rcfg.log" 2>/dev/null; then
      ok "... and a failure logs the endpoint's own reason, not just the code"
    else bad "... and a failure logs the endpoint's own reason, not just the code" "$(cat "$rcfg.log" 2>&1)"; fi
    kill "$rsrv" 2>/dev/null
  else
    printf '  skip no local receiver could be started here\n'
    kill "$rsrv" 2>/dev/null
  fi

  # 7. The key reaches the endpoint byte for byte -- also with `"` and `\` in it. The key
  # travels in a curl config file, and inside its quotes a `"` ends the value silently and
  # a `\` starts an escape: measured with curl 8.21, a key `ab"cd\ef` arrived as `ab`, with
  # HTTP 200 from the receiver and nothing in the log. The script escapes both now.
  rm -f "$rport"
  local rauth; rauth="$TMPROOT/auth.$RANDOM"
  if _receiver 200 '{"success":true}' "$rport" "$rauth"; then
    rcfg="$TMPROOT/conf.key.$RANDOM.webhook"
    printf 'url=http://127.0.0.1:%s/hook\nkey=ab"cd\\ef-ALNUM_09.x\n' "$(cat "$rport")" > "$rcfg"
    WEBHOOK_NOTIFY_LOG="$rcfg.log" WB_FILE="$rmsg" WB_TO=probe WB_FROM=someone \
      WB_SLUG=440-x WB_ID=probe WB_REASON=to bash "$wn" "$rcfg" >/dev/null 2>&1
    sleep 0.3
    if grep -qxF 'Bearer ab"cd\ef-ALNUM_09.x' "$rauth" 2>/dev/null; then
      ok "a key with a quote and a backslash reaches the endpoint unchanged"
    else bad "a key with a quote and a backslash reaches the endpoint unchanged" "$(cat "$rauth" 2>&1)"; fi
    kill "$rsrv" 2>/dev/null
  else
    printf '  skip no local receiver could be started here\n'
    kill "$rsrv" 2>/dev/null
  fi

  rm -f "$hook" "$hookout" "$rmsg" "$rport" "$rauth"
}

test_markrules() {
  head_ "watcher: the mark is pruned, survives a day, and the baseline waits for a loading drive"
  local b td log mark

  # Pruning. The mark lists what has been seen; what no longer exists is dropped on the next
  # save, so the file mirrors the bridge instead of growing with its history (one mark on a
  # desktop had 1,440 lines, 613 of them paths that no longer existed).
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  td="$TMPROOT/markrules1.$RANDOM"
  post "$b" 2026-01-01T000000Z__other__p1 other app
  log="$(mark_run "$b" "$td" app 4)"
  mark="$(ls "$td"/watch-bridge-seen-app-* 2>/dev/null | head -1)"
  if [[ -n "$mark" ]]; then
    printf '%s\n' "$b/threads/001-test/msgs/2025-12-31T000000Z__other__gone.md" >> "$mark"
    post "$b" 2026-01-02T000000Z__other__p2 other app
    log="$(mark_run "$b" "$td" app 4)"
    assert_eq "pruning: the new message is still delivered" "1" "$(mark_reported "$log")"
    if ! grep -q 'gone.md' "$mark" && grep -q 'p2.md' "$mark" && grep -q 'p1.md' "$mark"; then
      ok "... and the saved mark drops the path that no longer exists and keeps the live ones"
    else bad "... and the saved mark drops the path that no longer exists and keeps the live ones" "$(cat "$mark")"; fi
  else bad "pruning: no mark was written" "$(ls -A "$td")"; fi

  # A day-old mark used to be DELETED before it could speak: the next arm found nothing, took
  # a silent baseline, and the only message that demands an action (ATTENTION + fold) never
  # came. Other ids' stale marks are still cleaned up.
  local b2 td2; b2="$(new_bridge)"; td2="$TMPROOT/markrules2.$RANDOM"
  post "$b2" 2026-01-01T000000Z__other__q1 other app
  log="$(mark_run "$b2" "$td2" app 4)"
  touch -d '25 hours ago' "$td2"/watch-bridge-seen-app-* 2>/dev/null
  post "$b2" 2026-01-02T000000Z__other__q2 other app
  log="$(mark_run "$b2" "$td2" app 4)"
  if grep -q 'ATTENTION' "$log"; then ok "a day-old own mark is not deleted before it can speak: ATTENTION on stdout"
  else bad "a day-old own mark is not deleted before it can speak" "stdout=[$(cat "$log")] stderr=[$(cat "$log.err")]"; fi
  local other="$td2/watch-bridge-seen-zzz-123"
  : > "$other"; touch -d '25 hours ago' "$other"
  log="$(mark_run "$b2" "$td2" app 3)"
  if [[ ! -e "$other" ]]; then ok "... while a day-old mark of ANOTHER id is still removed"
  else bad "... while a day-old mark of ANOTHER id is still removed"; fi

  # A mark that is there but cannot be read is the same loss as an empty one -- and used to
  # be a silent baseline (under --once: the arm ended after it without a word).
  local b3 td3; b3="$(new_bridge)"; td3="$TMPROOT/markrules3.$RANDOM"
  post "$b3" 2026-01-01T000000Z__other__r1 other app
  log="$(mark_run "$b3" "$td3" app 4)"
  chmod 000 "$td3"/watch-bridge-seen-app-* 2>/dev/null
  if [[ -r "$(ls "$td3"/watch-bridge-seen-app-* 2>/dev/null | head -1)" ]]; then
    printf '  skip an unreadable mark cannot be produced here (chmod has no effect)\n'
  else
    post "$b3" 2026-01-02T000000Z__other__r2 other app
    log="$(mark_run "$b3" "$td3" app 4)"
    if grep -q 'ATTENTION' "$log" && grep -q 'not readable' "$log"; then ok "an unreadable mark is announced on stdout, not a silent baseline"
    else bad "an unreadable mark is announced on stdout" "stdout=[$(cat "$log")] stderr=[$(cat "$log.err")]"; fi
    chmod 644 "$td3"/watch-bridge-seen-app-* 2>/dev/null
  fi

  # Cold start. A sync client shows part of the folders first and loads the rest over the
  # next seconds; a baseline taken then is short, and what appears afterwards is "new" -- a
  # whole thread delivered to a session that read it long ago, and a --once arm ending on the
  # first of them. The baseline now waits and takes in what appears while the drive loads.
  local b4 td4 out4 p4 rc4 i; b4="$(new_bridge)"; td4="$TMPROOT/markrules4.$RANDOM"; mkdir -p "$td4"
  out4="$TMPROOT/markrules4.$RANDOM.log"
  post "$b4" 2026-01-01T000000Z__other__s0 other app
  ( export TMPDIR="$td4" SESSION_BRIDGE_DIR="$b4" WATCH_BRIDGE_NO_REAP=1 \
           WATCH_BRIDGE_BASELINE_SETTLE=3 WATCH_BRIDGE_BASELINE_ROUNDS=3
    timeout 90 bash "$WATCHER" app 1 --once > "$out4" 2> "$out4.err" ) &
  p4=$!
  for i in $(seq 1 80); do grep -q 'baseline taken' "$out4.err" 2>/dev/null && break; sleep 0.5; done
  post "$b4" 2026-01-01T000100Z__other__s1 other app      # lands in the settle window
  sleep 8                                                  # both rounds are over by now
  post "$b4" 2026-01-01T000200Z__other__s2 other app      # a real new message
  wait "$p4"; rc4=$?
  assert_eq "cold start: the --once arm ends on the message after the grace, rc 0" "0" "$rc4"
  if grep -q 's2.md' "$out4" && ! grep -q 's1.md' "$out4"; then
    ok "... delivering s2 only: s1 appeared while the drive was still loading, so it is baseline"
  else bad "... delivering s2 only" "stdout=[$(cat "$out4")] stderr=[$(cat "$out4.err")]"; fi
  if grep -q 'baseline caught up' "$out4.err"; then ok "... and stderr says the baseline caught up"
  else bad "... and stderr says the baseline caught up" "$(cat "$out4.err")"; fi

  # Empty bridge. A new user arms before anyone has written a single message. The grace
  # line counted the seen files with `${#seen[@]}`, and under `set -u` bash 5.3 calls an
  # empty `declare -A` unbound: the first arm of every new installation died at once
  # (found 26.11.2026 with an empty probe bridge). The suite missed it because it runs
  # with the grace switched off.
  local b5 td5 out5 p5 rc5; b5="$(new_bridge)"; td5="$TMPROOT/markrules5.$RANDOM"; mkdir -p "$td5"
  out5="$TMPROOT/markrules5.$RANDOM.log"
  ( export TMPDIR="$td5" SESSION_BRIDGE_DIR="$b5" WATCH_BRIDGE_NO_REAP=1 \
           WATCH_BRIDGE_BASELINE_SETTLE=1 WATCH_BRIDGE_BASELINE_ROUNDS=1
    timeout 60 bash "$WATCHER" app 1 --once > "$out5" 2> "$out5.err" ) &
  p5=$!
  for i in $(seq 1 60); do grep -q 'baseline taken' "$out5.err" 2>/dev/null && break; sleep 0.5; done
  sleep 3                                                  # the grace is over by now
  post "$b5" 2026-01-01T000000Z__other__e1 other app
  wait "$p5"; rc5=$?
  if grep -q 'baseline taken (0 files)' "$out5.err"; then ok "empty bridge: the grace line counts 0 files"
  else bad "empty bridge: the grace line counts 0 files" "stderr=[$(cat "$out5.err")]"; fi
  if [[ "$rc5" == 0 ]] && grep -q 'e1.md' "$out5"; then
    ok "... and the first arm lives on and delivers the first message"
  else bad "... and the first arm lives on and delivers the first message" "rc=$rc5 stdout=[$(cat "$out5")] stderr=[$(cat "$out5.err")]"; fi
}

test_orphan() {
  head_ "watcher: an orphaned watcher ends by itself, and --once ends after delivering"
  local b; b="$(new_bridge)"
  export SESSION_BRIDGE_DIR="$b"; check_safety
  local td out shell script rc

  # 1. The orphan check itself.
  td="$TMPROOT/orphantmp.$RANDOM"; out="$TMPROOT/orphan.$RANDOM"
  shell="$(orphan_start "$b" "$td" app "$out")"
  sleep 3
  script="$(orphan_script_pid "$shell")"
  if [[ -z "$script" ]]; then
    printf '  skip the script below the shell cannot be located here\n'
    kill "$shell" 2>/dev/null
    return 0
  fi
  ok "the watcher script is running below its own shell"
  orphan_kill_shell "$shell"
  sleep 5
  if ! kill -0 "$script" 2>/dev/null; then ok "with the shell gone, the script ends by itself"
  else bad "with the shell gone, the script ends by itself" "still alive: $script"; kill -9 "$script" 2>/dev/null; fi
  if grep -q 'the shell' "$out.err" 2>/dev/null; then ok "... and it says why, on stderr"
  else bad "... and it says why, on stderr" "$(tail -3 "$out.err" 2>&1)"; fi

  # 2. The switch, and the reason the case above can go red: with the check off the remnant
  #    survives exactly as it used to. Without this half, a check that never fires passes too.
  td="$TMPROOT/orphantmp2.$RANDOM"; out="$TMPROOT/orphan2.$RANDOM"
  shell="$(WATCH_BRIDGE_ORPHAN_EXIT=0 orphan_start "$b" "$td" app "$out")"
  sleep 3
  script="$(orphan_script_pid "$shell")"
  orphan_kill_shell "$shell"
  sleep 5
  if [[ -n "$script" ]] && kill -0 "$script" 2>/dev/null; then
    ok "WATCH_BRIDGE_ORPHAN_EXIT=0 turns it off -- the remnant survives as before"
    kill -9 "$script" 2>/dev/null
  else bad "WATCH_BRIDGE_ORPHAN_EXIT=0 turns it off -- the remnant survives as before" "script=$script gone"; fi

  # 3. --once ends after the pass that delivered, so a background command tells the session
  #    by ENDING. The message has to arrive AFTER the start -- anything present at startup is
  #    baseline and belongs to the start scan, so posting first would test nothing.
  td="$TMPROOT/oncetmp.$RANDOM"; out="$TMPROOT/once.$RANDOM"; mkdir -p "$td"
  ( TMPDIR="$td" SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_NO_REAP=1 \
      timeout 20 bash "$WATCHER" app 1 --once > "$out" 2>"$out.err" ) &
  local oncepid=$!
  sleep 3
  post "$b" 2026-03-01T000000Z__other__o1 other app
  wait "$oncepid"; rc=$?
  assert_eq "--once: the process ends on its own after delivering" "0" "$rc"
  assert_eq "--once: and it delivered exactly one message" "1" "$(mark_reported "$out")"

  # 4. Without a message it must NOT end -- otherwise the session would re-arm in a tight
  #    loop. 124 is the exit code of `timeout`.
  td="$TMPROOT/oncetmp2.$RANDOM"; out="$TMPROOT/once2.$RANDOM"; mkdir -p "$td"
  ( TMPDIR="$td" SESSION_BRIDGE_DIR="$(new_bridge)" WATCH_BRIDGE_NO_REAP=1 \
      timeout 6 bash "$WATCHER" app 1 --once > "$out" 2>"$out.err" )
  assert_eq "--once: with nothing to deliver it keeps waiting" "124" "$?"

  # 5. --once stands BEHIND the id on purpose: in front of it the arm would look like a
  #    one-shot call to the inventory, no later arm would step aside, and --status would call
  #    the session unarmed. The usage has to say so, because that is where it is read.
  if grep -qF 'watch-bridge.sh <session-id> [poll-seconds] [--once]' "$WATCHER"; then
    ok "--once is documented behind the id in the usage"
  else bad "--once is documented behind the id in the usage" "$(grep -n 'usage: watch-bridge' "$WATCHER")"; fi
}

# --------------------------------------------------------------------------
# Stop hook: a session without a living watcher may not end its answer
# --------------------------------------------------------------------------
# A `--once` arm ends after every delivery. The re-arm used to depend on the session alone,
# and in production a session forgot it twice in a row. `--stop-hook` checks a sign-of-life
# file the delivering arm writes, and blocks with the arm command when nobody is alive.
test_stophook() {
  head_ "stop hook: a missing arm blocks the end of the answer"

  local r="$TMPROOT/stophook.$RANDOM"
  local sb="$r/bridge" proj="$r/proj" tdir="$r/tmp" other="$r/other" twin="$r/twin"
  mkdir -p "$sb/threads/001-test/msgs" "$proj" "$tdir" "$other" "$twin"
  printf '| Id | Role | Path |\n|---|---|---|\n| `app` | probe | `%s` |\n| `t1` | twin | `%s` |\n| `t2` | twin | `%s` |\n' \
    "$proj" "$twin" "$twin" > "$sb/README.md"
  post "$sb" 2026-01-01T000000Z__other__h1 other app

  # CLAUDE_PID is emptied: the hook takes its own as a fallback for "this session", and the
  # suite may run inside a Claude Code session, or inside one of the watchers below.
  hook() { # $1=cwd $2=stop_hook_active -> hook stdout
    printf '{"session_id":"s","cwd":"%s","stop_hook_active":%s}' "$1" "$2" |
      CLAUDE_PID= TMPDIR="$tdir" SESSION_BRIDGE_DIR="$sb" bash "$WATCHER" --stop-hook 2>/dev/null
  }

  local out
  out="$(hook "$proj" false)"
  if grep -q '"decision":"block"' <<<"$out" && grep -q -- "watch-bridge.sh app --once" <<<"$out"; then
    ok "no watcher: the hook blocks, and the reason carries the arm command"
  else bad "no watcher: the hook blocks with the arm command" "[$out]"; fi
  if python3 -c 'import json,sys; json.loads(sys.argv[1])' "$out" 2>/dev/null || python -c 'import json,sys; json.loads(sys.argv[1])' "$out" 2>/dev/null; then
    ok "... and its output is valid JSON (quotes in the reason are escaped)"
  else bad "... and its output is valid JSON" "[$out]"; fi
  assert_eq "stop_hook_active: silent, so the hook can never loop" "" "$(hook "$proj" true)"
  assert_eq "a directory without an id: silent" "" "$(hook "$other" false)"
  assert_eq "a path claimed by two ids: silent (no guessing)" "" "$(hook "$twin" false)"

  # `cwd` is the CURRENT directory and moves with a `cd` in the Bash tool; the registry entry
  # keeps the start directory. Started in proj, now standing in other: the hook must still
  # ask for `app`, not fall silent or name another id. Without a registry match, `cwd` holds.
  local cfg="$r/cfg"; mkdir -p "$cfg/sessions"
  printf '{"pid":1,"sessionId":"abc-123","cwd":"%s","status":"busy"}' "$proj" > "$cfg/sessions/1.json"
  out="$(printf '{"session_id":"abc-123","cwd":"%s","stop_hook_active":false}' "$other" |
         TMPDIR="$tdir" SESSION_BRIDGE_DIR="$sb" CLAUDE_CONFIG_DIR="$cfg" bash "$WATCHER" --stop-hook 2>/dev/null)"
  if grep -q -- "watch-bridge.sh app --once" <<<"$out"; then
    ok "moved working directory: the id comes from the registry's start directory"
  else bad "moved working directory: the id comes from the registry's start directory" "[$out]"; fi
  out="$(printf '{"session_id":"fff-999","cwd":"%s","stop_hook_active":false}' "$other" |
         TMPDIR="$tdir" SESSION_BRIDGE_DIR="$sb" CLAUDE_CONFIG_DIR="$cfg" bash "$WATCHER" --stop-hook 2>/dev/null)"
  assert_eq "... no registry match: cwd decides as before (here: no id, silent)" "" "$out"

  # A living watcher writes its PID; the hook stays silent while it runs.
  ( export TMPDIR="$tdir" SESSION_BRIDGE_DIR="$sb" WATCH_BRIDGE_NO_REAP=1 WATCH_BRIDGE_START_WINDOW=0
    bash "$WATCHER" app 1 --once > "$r/out" 2> "$r/err" & local pid=$!
    sleep 3
    printf '%s' "$(hook "$proj" false)" > "$r/during"
    cat "$tdir"/watch-bridge-alive-app-* > "$r/alive" 2>/dev/null
    { read -r wp < "/proc/$(head -1 "$r/alive")/winpid"; } 2>/dev/null; printf '%s' "${wp:-}" > "$r/alivewin"
    post "$sb" 2026-01-02T000000Z__other__h2 other app
    sleep 3
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null ) >/dev/null 2>&1
  if [[ -f "$r/during" && ! -s "$r/during" ]]; then ok "a living watcher: the hook stays silent"
  else bad "a living watcher: the hook stays silent" "during=[$(cat "$r/during" 2>&1)] err=[$(cat "$r/err")]"; fi
  if grep -q 'h2' "$r/out"; then ok "... the watcher delivered and ended (--once)"; else bad "... the watcher delivered and ended" "[$(cat "$r/out")]"; fi
  if ! ls "$tdir"/watch-bridge-alive-app-* >/dev/null 2>&1; then ok "... and its exit removed the sign of life"
  else bad "... and its exit removed the sign of life" "$(ls "$tdir")"; fi
  # The sign of life has four lines: the msys pid for the hook, then the shell and the
  # script as Windows pids for readers without /proc (`close-cc-sessions.ps1`), then the
  # session from CLAUDE_PID. Where msys is not underneath (Linux) shell and script stay
  # empty, as does claude= without the variable -- the lines are there all the same.
  assert_eq "sign of life: four lines -- pid, shell=, script=, claude=" "4 shell= script= claude=" \
    "$(wc -l < "$r/alive" | tr -d ' ') $(sed -n '2p' "$r/alive" | grep -o '^shell=') $(sed -n '3p' "$r/alive" | grep -o '^script=') $(sed -n '4p' "$r/alive" | grep -o '^claude=')"
  if [[ -s "$r/alivewin" ]]; then
    assert_eq "sign of life: script= is the Windows pid of the watcher" "script=$(cat "$r/alivewin")" "$(sed -n '3p' "$r/alive")"
    if sed -n '2p' "$r/alive" | grep -qE '^shell=[0-9]+$'; then ok "sign of life: shell= names a Windows pid"
    else bad "sign of life: shell= names a Windows pid" "$(cat "$r/alive")"; fi
  else
    printf '  skip no msys /proc -- the Windows pids of the sign of life cannot be checked here\n'
  fi
  if ! ls "$tdir"/watch-bridge-arming-app-* >/dev/null 2>&1; then ok "... and no provisional sign of life is left behind"
  else bad "... and no provisional sign of life is left behind" "$(ls "$tdir")"; fi

  # An arm that is still starting (lock, inventory, handover wait: 11 s measured) has no
  # sign of life yet. The answer ends right after the re-arm, so the hook ran in exactly
  # that window and demanded an arm that was already on its way. A held arm lock keeps the
  # new arm in its startup phase for the length of the test. The safety rail
  # WATCH_BRIDGE_NO_REAP=1 would skip that phase entirely, so it is lifted here -- and only
  # here is that harmless: the lock wait lasts 30 s, `timeout 6` ends the arm long before it
  # could reach the inventory, let alone stop a process.
  mkdir -p "$tdir/watch-bridge-arm.lock"
  ( export TMPDIR="$tdir" SESSION_BRIDGE_DIR="$sb" WATCH_BRIDGE_START_WINDOW=0
    unset WATCH_BRIDGE_NO_REAP
    timeout 6 bash "$WATCHER" app 1 --once > "$r/out2" 2> "$r/err2" & local pid=$!
    sleep 2
    printf '%s' "$(hook "$proj" false)" > "$r/starting"
    ls "$tdir"/watch-bridge-alive-app-* > "$r/alive2" 2>/dev/null
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null ) >/dev/null 2>&1
  rmdir "$tdir/watch-bridge-arm.lock" 2>/dev/null
  if [[ -f "$r/starting" && ! -s "$r/starting" && ! -s "$r/alive2" ]]; then
    ok "an arm still starting (no sign of life yet): the hook stays silent"
  else bad "an arm still starting: the hook stays silent" "starting=[$(cat "$r/starting" 2>&1)] alive=[$(cat "$r/alive2" 2>&1)] err=[$(cat "$r/err2")]"; fi
  out="$(hook "$proj" false)"
  if grep -q '"decision":"block"' <<<"$out"; then ok "... and once that arm is gone, the hook blocks again"
  else bad "... and once that arm is gone, the hook blocks again" "[$out]"; fi
  rm -f "$tdir"/watch-bridge-arming-app-*
  out="$(hook "$proj" false)"
  if grep -q '"decision":"block"' <<<"$out"; then ok "after the delivery: the hook demands the re-arm (the case it exists for)"
  else bad "after the delivery: the hook demands the re-arm" "[$out]"; fi

  # A leftover file whose PID is gone (kill -9, reboot) must not reassure the hook.
  local f; f="$(ls "$tdir"/watch-bridge-seen-app-* 2>/dev/null | head -1)"
  f="${f/watch-bridge-seen-/watch-bridge-alive-}"
  ( sleep 0 ) & local dead=$!; wait "$dead"
  printf '%s\n' "$dead" > "$f"
  out="$(hook "$proj" false)"
  if grep -q '"decision":"block"' <<<"$out"; then ok "a leftover file with a dead PID: still blocks"
  else bad "a leftover file with a dead PID: still blocks" "file=[$f] [$out]"; fi
  # A living PID that is not a watcher of this id (PID reuse) must not reassure it either.
  printf '%s\n' "$$" > "$f"
  out="$(hook "$proj" false)"
  if grep -q '"decision":"block"' <<<"$out"; then ok "a living PID that is not this id's watcher: still blocks"
  else bad "a living PID that is not this id's watcher: still blocks" "[$out]"; fi
  rm -f "$f"

  # A living watcher of a session that ENDED must not reassure the hook either. Windows does
  # not end a process's children with it, so the watcher of a closed session can outlive it
  # in the same folder; a new session that forgot its first arm then stayed undelivered,
  # silently. The watcher names its session in `CLAUDE_PID`, which Claude Code hands every
  # command. A pid that cannot exist stands for the ended session: on Windows no pid is odd,
  # on Linux a reaped child. The living one is this shell.
  local deadc livec
  if [[ -r /proc/$$/winpid ]]; then deadc=999999; read -r livec < "/proc/$$/winpid"
  else ( : ) & deadc=$!; wait "$deadc"; livec=$$; fi
  local cfg2="$r/cfg2"; mkdir -p "$cfg2/sessions"
  printf '{"pid":%s,"sessionId":"dead-1","cwd":"%s","status":"busy"}' "$deadc" "$proj" > "$cfg2/sessions/$deadc.json"
  ( export TMPDIR="$tdir" SESSION_BRIDGE_DIR="$sb" WATCH_BRIDGE_NO_REAP=1 WATCH_BRIDGE_START_WINDOW=0 CLAUDE_PID="$deadc"
    bash "$WATCHER" app 1 --once > "$r/out3" 2> "$r/err3" & local pid=$!
    sleep 3
    cat "$tdir"/watch-bridge-alive-app-* > "$r/alive3" 2>/dev/null
    printf '%s' "$(hook "$proj" false)" > "$r/deadsess"
    printf '{"session_id":"dead-1","cwd":"%s","stop_hook_active":false}' "$proj" |
      CLAUDE_PID= TMPDIR="$tdir" SESSION_BRIDGE_DIR="$sb" CLAUDE_CONFIG_DIR="$cfg2" bash "$WATCHER" --stop-hook > "$r/ownsess" 2>/dev/null
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null ) >/dev/null 2>&1
  rm -f "$tdir"/watch-bridge-alive-app-* "$tdir"/watch-bridge-arming-app-*
  assert_eq "sign of life: claude= names the session from CLAUDE_PID" "claude=$deadc" "$(sed -n '4p' "$r/alive3")"
  if grep -q '"decision":"block"' "$r/deadsess" && grep -q -- "watch-bridge.sh app --once" "$r/deadsess"; then
    ok "a living watcher of a session that ended: the hook blocks with the arm command"
  else bad "a living watcher of a session that ended: the hook blocks" "hook=[$(cat "$r/deadsess")] alive=[$(cat "$r/alive3")] err=[$(cat "$r/err3")]"; fi
  # The same watcher seen from the session it names (the registry entry carries that pid):
  # it is this session's own watcher, and no liveness check is asked at all.
  if [[ -f "$r/ownsess" && ! -s "$r/ownsess" ]]; then ok "... seen from the session it names: silent (its own watcher)"
  else bad "... seen from the session it names: silent" "[$(cat "$r/ownsess" 2>&1)]"; fi
  ( export TMPDIR="$tdir" SESSION_BRIDGE_DIR="$sb" WATCH_BRIDGE_NO_REAP=1 WATCH_BRIDGE_START_WINDOW=0 CLAUDE_PID="$livec"
    bash "$WATCHER" app 1 --once > "$r/out4" 2> "$r/err4" & local pid=$!
    sleep 3
    printf '%s' "$(hook "$proj" false)" > "$r/livesess"
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null ) >/dev/null 2>&1
  rm -f "$tdir"/watch-bridge-alive-app-* "$tdir"/watch-bridge-arming-app-*
  if [[ -f "$r/livesess" && ! -s "$r/livesess" ]]; then
    ok "a living watcher of another LIVE session: silent (two live sessions are a case for --status)"
  else bad "a living watcher of another live session: silent" "[$(cat "$r/livesess" 2>&1)] err=[$(cat "$r/err4")]"; fi

  # A shared checkout names its id in `.session-id`; that wins over the README path.
  printf 'other-id\n' > "$twin/.session-id"
  out="$(hook "$twin" false)"
  if grep -q "watch-bridge.sh other-id --once" <<<"$out"; then ok "a .session-id file names the id (shared checkout)"
  else bad "a .session-id file names the id" "[$out]"; fi

  # install-watcher --stop-hook: registers the Stop hook in the user profile, once.
  local cfg="$r/cfg"; mkdir -p "$cfg"
  printf '{\n  "model": "x",\n  "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "echo other"}]}]}\n}\n' > "$cfg/settings.json"
  local iw; iw="$(dirname "$WATCHER")/install-watcher.sh"
  CLAUDE_CONFIG_DIR="$cfg" bash "$iw" --stop-hook -c >/dev/null 2>&1
  assert_eq "install --stop-hook -c on a profile without it: exit 1" "1" "$?"
  CLAUDE_CONFIG_DIR="$cfg" bash "$iw" --stop-hook >/dev/null 2>&1
  CLAUDE_CONFIG_DIR="$cfg" bash "$iw" --stop-hook >/dev/null 2>&1
  assert_eq "... registered exactly once, even when run twice" "1" "$(grep -c -- '--stop-hook' "$cfg/settings.json")"
  if grep -q 'echo other' "$cfg/settings.json" && grep -q '"model": "x"' "$cfg/settings.json"; then ok "... and the other hook and keys are kept"
  else bad "... and the other hook and keys are kept" "$(cat "$cfg/settings.json")"; fi
  CLAUDE_CONFIG_DIR="$cfg" bash "$iw" --stop-hook -c >/dev/null 2>&1
  assert_eq "... -c now reports it current: exit 0" "0" "$?"

  unset -f hook
}

test_shared() {
  # One pass over the bridge folder per machine instead of one per watcher. Every other case
  # in this suite names an interval (`app 1`), and an explicit interval keeps the old
  # meaning -- so without this group the mode that every real arm runs in would be untested.
  head_ "watcher: one shared pass per machine"
  local b td r pa pb bf b1 b2 surv other n gen fb now i
  local -A pids=() gens=()
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  td="$TMPROOT/shared.$RANDOM"; r="$TMPROOT/sharedout.$RANDOM"; mkdir -p "$td" "$r"
  ( export TMPDIR="$td" WATCH_BRIDGE_SCAN_INTERVAL=1 WATCH_BRIDGE_GRACE=0.3
    exec bash "$WATCHER" app ) > "$r/app" 2> "$r/app.err" & pa=$!
  # Half a second apart: started together, two scanners run in near lockstep (60 ms apart in
  # the mutation run), and a sampled PID then hits the same one nearly every time.
  sleep 0.5
  ( export TMPDIR="$td" WATCH_BRIDGE_SCAN_INTERVAL=1 WATCH_BRIDGE_GRACE=0.3
    exec bash "$WATCHER" app-b ) > "$r/app-b" 2> "$r/app-b.err" & pb=$!
  sleep 3
  post "$b" 400-both other "app, app-b"
  wait_for_lines "$r/app" 1 8; wait_for_lines "$r/app-b" 1 8
  if grep -q "400-both" "$r/app" && grep -q "400-both" "$r/app-b"; then
    ok "two watchers without an interval both deliver"
  else bad "two watchers without an interval both deliver" "app: $(cat "$r/app" "$r/app.err") | app-b: $(cat "$r/app-b" "$r/app-b.err")"; fi

  local ng; ng="$(shopt -p nullglob)"; shopt -s nullglob
  bf=("$td"/watch-bridge-beat-*)
  assert_eq "they share ONE beat file" "1" "${#bf[@]}"
  # Sampled over three seconds, not read twice: if both scanned, two reads could still hit
  # the same writer by chance, and the case would guard nothing.
  for (( i = 0; i < 10; i++ )); do
    read -r _ gen n < "${bf[0]}" 2>/dev/null && [[ -n "$n" ]] && { pids["$n"]=1; gens["$gen"]=1; }
    sleep 0.3
  done
  assert_eq "only one of them scans (one PID in the beat line over 3 s)" "1" "${#pids[@]}"
  # The sharper check: with no new message the generation must not move. Two scanners each
  # find the other's generation on disk and publish their own -- it changes every pass.
  assert_eq "... and the list is not rewritten while nothing changes (one generation)" "1" "${#gens[@]}"
  b1="${!pids[*]}"
  if [[ "$b1" == "$pa" || "$b1" == "$pb" ]]; then ok "... and it is one of the two watchers"
  else bad "... and it is one of the two watchers" "beat PID $b1, watchers $pa $pb"; fi

  # The scanner dies: the other one must notice the stale beat line and scan itself.
  if [[ "$b1" == "$pa" ]]; then kill "$pa"; wait "$pa" 2>/dev/null; surv="$pb"; other=app-b
  else kill "$pb"; wait "$pb" 2>/dev/null; surv="$pa"; other=app; fi
  post "$b" 410-after other "$other"
  wait_for_lines "$r/$other" 2 8
  if grep -q "410-after" "$r/$other"; then ok "when the scanning watcher dies, the other one still delivers"
  else bad "when the scanning watcher dies, the other one still delivers" "$(cat "$r/$other" "$r/$other.err")"; fi
  read -r _ _ b2 < "${bf[0]}" 2>/dev/null
  assert_eq "... because it now scans itself" "$surv" "$b2"

  # A list that belongs to ANOTHER bridge path must not be adopted, even with a fresh beat
  # line pointing at it: it would deliver a message from outside this bridge.
  fb="$(new_bridge)"
  post "$fb" 420-foreign other "$other"
  now="$EPOCHREALTIME"; now="${now//[.,]/}"; gen="$now-1"
  { printf '# watch-bridge-list %s %s\n' "$gen" "$fb"
    printf '%s\n' "$fb/threads/001-test/msgs/420-foreign.md"
    printf '# end %s\n' "$gen"; } > "$td/watch-bridge-list-forged"
  mv -f "$td/watch-bridge-list-forged" "$(printf '%s' "${bf[0]}" | sed 's/-beat-/-list-/')"
  printf '%s %s %s\n' "$now" "$gen" 1 > "${bf[0]}"
  sleep 3
  if grep -q "420-foreign" "$r/$other"; then
    bad "a list written for another bridge path is not adopted" "$(cat "$r/$other")"
  else ok "a list written for another bridge path is not adopted"; fi
  post "$b" 430-still other "$other"
  wait_for_lines "$r/$other" 3 8
  if grep -q "430-still" "$r/$other"; then ok "... and the watcher keeps delivering after it"
  else bad "... and the watcher keeps delivering after it" "$(cat "$r/$other" "$r/$other.err")"; fi
  kill "$surv" 2>/dev/null; wait "$surv" 2>/dev/null

  # WATCH_BRIDGE_SHARED=0: every watcher scans for itself and leaves no shared files.
  local td2="$TMPROOT/shared0.$RANDOM"; mkdir -p "$td2"
  ( export TMPDIR="$td2" WATCH_BRIDGE_SHARED=0 WATCH_BRIDGE_SCAN_INTERVAL=1
    exec bash "$WATCHER" app ) > "$r/off" 2>&1 & pa=$!
  sleep 2; kill "$pa" 2>/dev/null; wait "$pa" 2>/dev/null
  bf=("$td2"/watch-bridge-beat-* "$td2"/watch-bridge-list-*)
  eval "$ng"
  assert_eq "WATCH_BRIDGE_SHARED=0 leaves no shared files" "0" "${#bf[@]}"
}

test_mark() {
  head_ "watcher: the mark closes the re-arm gap"

  local b; b="$(new_bridge)"
  export SESSION_BRIDGE_DIR="$b"; check_safety
  local td="$TMPROOT/marktmp.$RANDOM" log

  # Old message: present before the watcher starts, so it belongs to the start scan.
  post "$b" 2026-01-01T000000Z__other__a1 other app
  log="$(mark_run "$b" "$td" app 4)"
  assert_eq "run 1: what was already there stays silent" "0" "$(mark_reported "$log")"
  if ls "$td"/watch-bridge-seen-app-* >/dev/null 2>&1; then ok "... and a mark was written"; else bad "... and a mark was written" "$(ls -A "$td")"; fi

  # THE GAP: no watcher is running, a message arrives, then the watcher is armed again.
  # This is what a deadline on the watch produces, over and over.
  post "$b" 2026-01-02T000000Z__other__a2 other app
  log="$(mark_run "$b" "$td" app 4)"
  assert_eq "run 2: the message from the gap IS reported" "1" "$(mark_reported "$log")"
  if grep -q 'a2' "$log"; then ok "... and it is the right one"; else bad "... and it is the right one" "$(cat "$log")"; fi
  if grep -q 'mark from' "$log.err"; then ok "... the run says it adopted a mark (on stderr: normal case, no action)"; else bad "... the run says it adopted a mark" "$(cat "$log.err")"; fi
  if [[ -f "$log" ]] && ! grep -q 'ATTENTION' "$log"; then ok "... and it does NOT shout on the notification channel"; else bad "... and it does NOT shout on the notification channel" "$(cat "$log" 2>&1)"; fi

  # The defect itself, held as a test: without the mark the gap message is swallowed in
  # silence -- no push (to the new watcher it is old) and no start scan (that ran long ago).
  # Without this case a regression would look like a passing suite.
  local b2; b2="$(new_bridge)"
  local td2="$TMPROOT/marktmp2.$RANDOM"
  post "$b2" 2026-01-01T000000Z__other__b1 other app
  log="$(mark_run "$b2" "$td2" app 4 "WATCH_BRIDGE_STATE=0")"
  assert_eq "mark off, run 1: silent" "0" "$(mark_reported "$log")"
  post "$b2" 2026-01-02T000000Z__other__b2 other app
  log="$(mark_run "$b2" "$td2" app 4 "WATCH_BRIDGE_STATE=0")"
  assert_eq "mark off, run 2: the gap message is LOST (the old behaviour)" "0" "$(mark_reported "$log")"

  # A mark older than the limit is not adopted: then the pause was not a re-arm but a
  # session change or a reboot, and for that the start scan is the right tool. Silence here
  # is correct -- but it has to SAY so, otherwise nobody knows which tool to reach for.
  local b3; b3="$(new_bridge)"
  local td3="$TMPROOT/marktmp3.$RANDOM"
  post "$b3" 2026-01-01T000000Z__other__c1 other app
  log="$(mark_run "$b3" "$td3" app 4)"
  assert_eq "stale mark, run 1: silent" "0" "$(mark_reported "$log")"
  post "$b3" 2026-01-02T000000Z__other__c2 other app
  log="$(mark_run "$b3" "$td3" app 4 "WATCH_BRIDGE_STATE_MAX_AGE=0")"
  assert_eq "a mark over the age limit is not adopted" "0" "$(mark_reported "$log")"
  # The channel is the assertion. This message is the ONLY one the watcher emits that
  # demands an action, and a message that demands an action has to reach the session --
  # here that means stdout. On stderr it was wired to a dead line: silent baseline, and the
  # advice in a file nobody opens. Asserting only the words is what let that ship.
  if grep -q 'ATTENTION' "$log" && grep -q -- '--fold' "$log"; then ok "... and it names the start scan ON STDOUT, where it becomes a notification"; else bad "... and it names the start scan ON STDOUT" "stdout=[$(cat "$log")] stderr=[$(cat "$log.err")]"; fi
  if [[ -f "$log.err" ]] && ! grep -q 'ATTENTION' "$log.err"; then ok "... and not only on stderr"; else bad "... and not only on stderr" "$(cat "$log.err" 2>&1)"; fi

  # A mark that is there but empty is the same loss: a predecessor existed, its state is
  # gone. Found while testing the stale case -- it used to fall back to baseline in silence.
  local b5; b5="$(new_bridge)"
  local td5="$TMPROOT/marktmp5.$RANDOM"
  post "$b5" 2026-01-01T000000Z__other__e1 other app
  log="$(mark_run "$b5" "$td5" app 4)"
  assert_eq "empty mark, run 1: silent" "0" "$(mark_reported "$log")"
  : > "$td5"/watch-bridge-seen-app-*
  post "$b5" 2026-01-02T000000Z__other__e2 other app
  log="$(mark_run "$b5" "$td5" app 4)"
  if grep -q 'ATTENTION' "$log"; then ok "an empty mark is announced on stdout too, not swallowed"; else bad "an empty mark is announced on stdout too" "stdout=[$(cat "$log")] stderr=[$(cat "$log.err")]"; fi

  # A QUIET bridge must not raise the alarm. The mark is only written when something
  # changes, so on a quiet bridge its mtime stops moving -- and then it no longer answers
  # "how long was there no watcher?" but "when did the last message arrive?". Every re-arm
  # after a quiet hour would report a gap that never existed, and ask for a full scan.
  # Found in production, not here: four of five marks on the machine were 3800s old with
  # their watchers running the whole time.
  local b6; b6="$(new_bridge)"
  local td6="$TMPROOT/marktmp6.$RANDOM"
  post "$b6" 2026-01-01T000000Z__other__f1 other app
  log="$(mark_run "$b6" "$td6" app 5 "WATCH_BRIDGE_STATE_MAX_AGE=3 WATCH_BRIDGE_STATE_TOUCH=1")"
  assert_eq "quiet bridge, run 1: silent" "0" "$(mark_reported "$log")"
  log="$(mark_run "$b6" "$td6" app 4 "WATCH_BRIDGE_STATE_MAX_AGE=3 WATCH_BRIDGE_STATE_TOUCH=1")"
  if [[ -f "$log" ]] && ! grep -q 'ATTENTION' "$log"; then ok "a quiet bridge does not fake a gap: the mark keeps proving it is alive"; else bad "a quiet bridge does not fake a gap" "stdout=[$(cat "$log" 2>&1)]"; fi

  # ... and the check can go red: with the idle touch effectively off, the same run alarms.
  # Without this the case above would pass on a tool that never touches at all.
  local b7; b7="$(new_bridge)"
  local td7="$TMPROOT/marktmp7.$RANDOM"
  post "$b7" 2026-01-01T000000Z__other__g1 other app
  log="$(mark_run "$b7" "$td7" app 5 "WATCH_BRIDGE_STATE_MAX_AGE=3 WATCH_BRIDGE_STATE_TOUCH=99999")"
  assert_eq "quiet bridge, no idle touch, run 1: silent" "0" "$(mark_reported "$log")"
  log="$(mark_run "$b7" "$td7" app 4 "WATCH_BRIDGE_STATE_MAX_AGE=3 WATCH_BRIDGE_STATE_TOUCH=99999")"
  if grep -q 'ATTENTION' "$log"; then ok "... and without the idle touch it DOES alarm (the defect, held)"; else bad "... and without the idle touch it DOES alarm" "stdout=[$(cat "$log" 2>&1)]"; fi

  # Keyed by bridge path, not only by id: a second bridge with the SAME id must not adopt
  # the first one's mark -- it would report that bridge's whole backlog as new.
  local b4; b4="$(new_bridge)"
  post "$b4" 2026-01-01T000000Z__other__d1 other app
  post "$b4" 2026-01-02T000000Z__other__d2 other app
  log="$(mark_run "$b4" "$td" app 4)"     # $td already holds the mark of bridge $b
  assert_eq "another bridge, same id: its own baseline, not the foreign mark" "0" "$(mark_reported "$log")"
  if ls "$td"/watch-bridge-seen-app-* 2>/dev/null | wc -l | grep -q '2'; then ok "... two marks side by side, one per bridge"; else bad "... two marks side by side, one per bridge" "$(ls "$td")"; fi

  # The START arm: a stale mark is the normal case after a night, and the session folds in
  # the same turn anyway. If the session registry shows a session of this id that started
  # moments ago, the --once arm must NOT end on the ATTENTION -- it stays and delivers.
  # The counter-case (same setup, session two hours old) must still end with ATTENTION,
  # otherwise the first assertion would pass on a watcher that never ends at all.
  start_case() { # $1=session age in s -> prints the run dir (out, err)
    local r="$TMPROOT/start.$RANDOM" age="$1"
    local sb="$r/bridge" proj="$r/proj" cfg="$r/cfg" tdir="$r/tmp"
    mkdir -p "$sb/threads/001-test/msgs" "$proj" "$cfg/sessions" "$tdir"
    printf '| Id | Role | Path |\n|---|---|---|\n| `app` | probe | `%s` |\n' "$proj" > "$sb/README.md"
    post "$sb" 2026-01-01T000000Z__other__s1 other app
    printf '{"pid":1,"cwd":"%s","startedAt":%s}\n' "$proj" "$(( ($(date -u +%s) - age) * 1000 ))" > "$cfg/sessions/1.json"
    ( export TMPDIR="$tdir" SESSION_BRIDGE_DIR="$sb" WATCH_BRIDGE_NO_REAP=1 CLAUDE_CONFIG_DIR="$cfg" WATCH_BRIDGE_START_WINDOW=0
      bash "$WATCHER" app 1 >/dev/null 2>&1 & local pid=$!; sleep 3; kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null ) >/dev/null 2>&1
    ( export TMPDIR="$tdir" SESSION_BRIDGE_DIR="$sb" WATCH_BRIDGE_NO_REAP=1 CLAUDE_CONFIG_DIR="$cfg" WATCH_BRIDGE_STATE_MAX_AGE=0
      sleep 1
      bash "$WATCHER" app 1 --once > "$r/out" 2> "$r/err" & local pid=$!
      sleep 3
      if kill -0 "$pid" 2>/dev/null; then echo alive > "$r/alive"; fi
      post "$sb" 2026-01-02T000000Z__other__s2 other app
      sleep 3
      kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null ) >/dev/null 2>&1
    printf '%s' "$r"
  }
  local r
  r="$(start_case 30)"
  if [[ -f "$r/alive" ]]; then ok "start arm (session 30 s old): a stale mark does not end the --once arm"; else bad "start arm: a stale mark does not end the --once arm" "stdout=[$(cat "$r/out")] stderr=[$(cat "$r/err")]"; fi
  if ! grep -q 'ATTENTION' "$r/out" && grep -q 'session start detected' "$r/err"; then ok "... it says so on stderr, and nothing on the notification channel"; else bad "... it says so on stderr only" "stdout=[$(cat "$r/out")] stderr=[$(cat "$r/err")]"; fi
  if grep -q 's2' "$r/out"; then ok "... and it delivers what arrives afterwards"; else bad "... and it delivers what arrives afterwards" "stdout=[$(cat "$r/out")]"; fi
  r="$(start_case 7200)"
  if [[ ! -f "$r/alive" ]] && grep -q 'ATTENTION' "$r/out"; then ok "an old session (2 h): the stale mark still ends the arm with ATTENTION (the counter-case)"; else bad "an old session: the stale mark still ends the arm with ATTENTION" "alive=$([[ -f "$r/alive" ]] && echo y) stdout=[$(cat "$r/out")]"; fi

  unset SESSION_BRIDGE_DIR
}

# --------------------------------------------------------------------------
# installer
# --------------------------------------------------------------------------

new_proj() { # $1=optional "bridge-section" -> path
  local p="$TMPROOT/proj.$RANDOM"; mkdir -p "$p"
  if [[ "${1:-}" == "bridge-section" ]]; then
    printf '# Demo\n\nText.\n\n## Bridge\n\nScan at start.\n\n## Other\n\nTail.\n' > "$p/CLAUDE.md"
  else
    printf '# Demo\n\nText only.\n' > "$p/CLAUDE.md"
  fi
  printf '%s' "$p"
}

test_install() {
  head_ "installer: placement and idempotence"
  local b; b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety

  local p; p="$(new_proj bridge-section)"
  bash "$INSTALLER" app "$p" >/dev/null 2>&1
  if [[ "$(grep -c 'Bridge push (watcher)' "$p/CLAUDE.md")" == 1 ]]; then ok "paragraph inserted once"
  else bad "paragraph inserted once"; fi
  # must land inside the Bridge section, i.e. before "## Other"
  local para other
  para="$(grep -n 'Bridge push (watcher)' "$p/CLAUDE.md" | cut -d: -f1)"
  other="$(grep -n '^## Other' "$p/CLAUDE.md" | cut -d: -f1)"
  if [[ "$para" -lt "$other" ]]; then ok "inserted at the end of the bridge section"
  else bad "inserted at the end of the bridge section" "paragraph $para, ## Other $other"; fi

  local before; before="$(md5sum < "$p/CLAUDE.md")"
  bash "$INSTALLER" app "$p" >/dev/null 2>&1
  if [[ "$before" == "$(md5sum < "$p/CLAUDE.md")" ]]; then ok "second run changes nothing"
  else bad "second run changes nothing"; fi

  p="$(new_proj)"
  bash "$INSTALLER" app "$p" >/dev/null 2>&1
  if grep -q 'Bridge push (watcher)' "$p/CLAUDE.md"; then ok "file without a bridge section: appended"
  else bad "file without a bridge section: appended"; fi

  head_ "installer: a paragraph without its closing line ends at the next heading"
  # The paragraph lost its last line (a paraphrase, a truncated copy). Below it: a heading, a
  # foreign rule, and a line that happens to mention watcher.md. Until now the end of the
  # paragraph was "the first line mentioning watcher.md from the marker on" -- here the one
  # under the foreign heading -- and `-u` replaced the heading and the rule with it, silently.
  p="$(new_proj bridge-section)"
  bash "$INSTALLER" app "$p" >/dev/null 2>&1
  local lastln
  lastln="$(awk -v s="$(grep -n -m1 -F '**Bridge push (watcher):**' "$p/CLAUDE.md" | cut -d: -f1)" \
              'NR>=s && /[Ww]atcher\.md/ {print NR; exit}' "$p/CLAUDE.md")"
  sed -i "${lastln}d" "$p/CLAUDE.md"
  printf '\n## Foreign rules\n\nRule A: keep me.\nSee also watcher.md for the arm.\n' >> "$p/CLAUDE.md"
  local nout
  nout="$(bash "$INSTALLER" -n -u app "$p" 2>&1)"
  if printf '%s' "$nout" | grep -q 'guessed the end' && printf '%s' "$nout" | grep -q '^ *< \*\*Bridge push'; then
    ok "-n warns and shows the lines a guessed end would replace"
  else bad "-n warns and shows the lines a guessed end would replace" "$nout"; fi
  if ! printf '%s' "$nout" | grep -q '< Rule A: keep me'; then ok "... and the foreign rule is not among them"
  else bad "... and the foreign rule is not among them"; fi
  bash "$INSTALLER" -u app "$p" >/dev/null 2>&1
  if grep -q '^## Foreign rules' "$p/CLAUDE.md" && grep -q '^Rule A: keep me' "$p/CLAUDE.md"; then
    ok "-u leaves the heading and the foreign rule below the paragraph alone"
  else bad "-u leaves the heading and the foreign rule below the paragraph alone" "$(cat "$p/CLAUDE.md")"; fi
  if [[ "$(grep -c 'Bridge push (watcher)' "$p/CLAUDE.md")" == 1 ]]; then ok "... and the paragraph is there once"
  else bad "... and the paragraph is there once"; fi
  bash "$INSTALLER" --check app "$p" >/dev/null 2>&1 && ok "... and is current afterwards" \
    || bad "... and is current afterwards" "$(bash "$INSTALLER" --check app "$p" 2>&1)"

  head_ "installer: dry-run and update"
  p="$(new_proj bridge-section)"
  before="$(md5sum < "$p/CLAUDE.md")"
  bash "$INSTALLER" -n app "$p" >/dev/null 2>&1
  if [[ "$before" == "$(md5sum < "$p/CLAUDE.md")" ]]; then ok "-n leaves the file untouched"
  else bad "-n leaves the file untouched"; fi

  bash "$INSTALLER" app "$p" >/dev/null 2>&1
  # Mark the paragraph's own first line, so this stays valid when the wording changes.
  sed -i '/^\*\*Bridge push (watcher):\*\*/s/$/ OUTDATED/' "$p/CLAUDE.md"
  bash "$INSTALLER" app "$p" 2>&1 | grep -q 'differs from the current wording' \
    && ok "outdated paragraph is detected, not silently replaced" \
    || bad "outdated paragraph is detected, not silently replaced"
  bash "$INSTALLER" -u app "$p" >/dev/null 2>&1
  if ! grep -q OUTDATED "$p/CLAUDE.md" && [[ "$(grep -c 'Bridge push (watcher)' "$p/CLAUDE.md")" == 1 ]]; then
    ok "-u replaces it, no duplicate"
  else bad "-u replaces it, no duplicate"; fi

  # Additions written BELOW the paragraph must survive an update.
  printf '\nOur own note below the paragraph.\n' >> "$p/CLAUDE.md"
  bash "$INSTALLER" -u app "$p" >/dev/null 2>&1
  grep -q 'Our own note below the paragraph.' "$p/CLAUDE.md" \
    && ok "-u keeps additions below the paragraph" \
    || bad "-u keeps additions below the paragraph"

  head_ "installer: --check gives one machine-readable verdict and touches nothing"
  # A rollout writes into a WORKING TREE, and working trees do not travel: a count of
  # "all N files updated" is true for the machine it ran on. So the state has to be
  # measurable per machine. The verdict must not be classified from prose -- both prose
  # sentences contain the word "current", and a reviewer who grepped for it inverted the
  # result on five files.
  local out rc
  p="$(new_proj bridge-section)"
  bash "$INSTALLER" app "$p" >/dev/null 2>&1
  before="$(md5sum < "$p/CLAUDE.md")"
  out="$(bash "$INSTALLER" --check app "$p" 2>&1)"; rc=$?
  if [[ $rc -eq 0 && "$out" == CURRENT* ]]; then ok "--check: CURRENT with exit 0"
  else bad "--check: CURRENT with exit 0" "rc=$rc out=$out"; fi
  if [[ "$before" == "$(md5sum < "$p/CLAUDE.md")" ]]; then ok "--check leaves the file untouched"
  else bad "--check leaves the file untouched"; fi
  # It must not edit settings either: a measuring tool that writes is not one.
  local q; q="$(new_proj bridge-section)"
  bash "$INSTALLER" --check app "$q" >/dev/null 2>&1
  [[ -e "$q/.claude/settings.local.json" ]] \
    && bad "--check does not add allow rules" \
    || ok "--check does not add allow rules"
  sed -i '/^\*\*Bridge push (watcher):\*\*/s/$/ OUTDATED/' "$p/CLAUDE.md"
  out="$(bash "$INSTALLER" --check app "$p" 2>&1)"; rc=$?
  if [[ $rc -eq 4 && "$out" == STALE* ]]; then ok "--check: STALE with exit 4"
  else bad "--check: STALE with exit 4" "rc=$rc out=$out"; fi
  # The verdict names the repair command, because whoever reads it is about to act.
  printf '%s' "$out" | grep -q -- '-u app' \
    && ok "--check names the repair command" \
    || bad "--check names the repair command" "$out"
  # The word "current" appears in BOTH prose verdicts -- so it must not be the feature.
  printf '%s' "$out" | grep -qi 'current' \
    && bad "--check: the stale verdict must not contain the word current" "$out" \
    || ok "--check: the stale verdict must not contain the word current"
  p="$(new_proj bridge-section)"
  out="$(bash "$INSTALLER" --check app "$p" 2>&1)"; rc=$?
  if [[ $rc -eq 5 && "$out" == MISSING* ]]; then ok "--check: MISSING with exit 5"
  else bad "--check: MISSING with exit 5" "rc=$rc out=$out"; fi
  printf '\nSee watch-bridge.sh for the arming ritual.\n' >> "$p/CLAUDE.md"
  out="$(bash "$INSTALLER" --check app "$p" 2>&1)"; rc=$?
  if [[ $rc -eq 3 && "$out" == NO-MARKER* ]]; then ok "--check: NO-MARKER with exit 3"
  else bad "--check: NO-MARKER with exit 3" "rc=$rc out=$out"; fi

  head_ "installer: a paragraph without the marker is reported, not doubled"
  # A hand-written arming paragraph has no marker, so idempotence cannot see it: during a
  # real rollout the installer inserted -- correctly -- and the file then held two sets of
  # instructions, the stale one on top (found by grep afterwards, 18.09.2026). The one thing
  # a paraphrase cannot leave out is the script name.
  p="$(new_proj bridge-section)"
  printf '\nAt start, arm the monitor with `bash /x/watch-bridge.sh app`.\n' >> "$p/CLAUDE.md"
  before="$(md5sum < "$p/CLAUDE.md")"
  out="$(bash "$INSTALLER" app "$p" 2>&1)"; rc=$?
  assert_eq "no marker but the script name: exit 3" "3" "$rc"
  if [[ "$before" == "$(md5sum < "$p/CLAUDE.md")" ]]; then ok "the file is left untouched"
  else bad "the file is left untouched"; fi
  assert_eq "no second paragraph" "0" "$(grep -c 'Bridge push (watcher)' "$p/CLAUDE.md")"
  printf '%s\n' "$out" | grep -q 'WITHOUT the marker' \
    && ok "the message names the cause" || bad "the message names the cause" "$out"
  printf '%s\n' "$out" | grep -qi 'watcher\.md' \
    && ok "the message names the way out" || bad "the message names the way out" "$out"
  if printf '%s\n' "$out" | grep -q 'Done for'; then bad "no 'Done' after a refusal" "$out"
  else ok "no 'Done' after a refusal"; fi
  bash "$INSTALLER" -u app "$p" >/dev/null 2>&1
  assert_eq "-u does not slip past it" "3" "$?"
  bash "$INSTALLER" -n app "$p" >/dev/null 2>&1
  assert_eq "-n reports the same" "3" "$?"
  # The documented way out: one line carrying marker and watcher.md, then -u.
  sed -i 's|^At start, arm .*$|**Bridge push (watcher):** placeholder watcher.md|' "$p/CLAUDE.md"
  bash "$INSTALLER" -u app "$p" >/dev/null 2>&1
  assert_eq "placeholder line + -u: exit 0" "0" "$?"
  assert_eq "placeholder line + -u: exactly one paragraph" "1" "$(grep -c 'Bridge push (watcher)' "$p/CLAUDE.md")"
  if grep -q placeholder "$p/CLAUDE.md"; then bad "placeholder replaced"; else ok "placeholder replaced"; fi
  # A file WITH the marker that also mentions the script elsewhere is not affected.
  p="$(new_proj bridge-section)"
  bash "$INSTALLER" app "$p" >/dev/null 2>&1
  printf '\nSee also `watch-bridge.sh --status`.\n' >> "$p/CLAUDE.md"
  bash "$INSTALLER" app "$p" 2>&1 | grep -q 'is current' \
    && ok "with the marker present, extra mentions do not trigger it" \
    || bad "with the marker present, extra mentions do not trigger it"

  head_ "installer: the template survives the shell"
  # The paragraph is a double-quoted bash string, so every backtick in it must be escaped.
  # One that is not becomes a command substitution: the shell runs the words inside it,
  # the result is empty, and the written paragraph keeps its sentence shape with the
  # condition missing -- "Only if it prints  is the gap open". Nothing fails; only
  # "command not found" on stderr, buried in rollout noise (found by a reader during the
  # first real rollout, 18.09.2026). The count of backticks written must equal the count in
  # the template source: a swallowed pair is two fewer.
  p="$(new_proj bridge-section)"
  local tpl_ticks pre_ticks post_ticks err
  tpl_ticks="$(awk '/^block="/{f=1} f{print} f&&/"$/{exit}' "$INSTALLER" | tr -cd '`' | wc -c)"
  pre_ticks="$(tr -cd '`' < "$p/CLAUDE.md" | wc -c)"
  err="$(bash "$INSTALLER" app "$p" 2>&1 >/dev/null)"
  post_ticks="$(tr -cd '`' < "$p/CLAUDE.md" | wc -c)"
  assert_eq "every backtick of the template reaches the file" "$tpl_ticks" "$((post_ticks - pre_ticks))"
  if ! grep -q 'command not found' <<<"$err"; then ok "no command substitution ran while rendering"
  else bad "no command substitution ran while rendering" "$err"; fi
  grep -qF '`ATTENTION -- the mark ... was not adopted`' "$p/CLAUDE.md" \
    && ok "the mark condition is written verbatim" \
    || bad "the mark condition is written verbatim" "$(grep 'Only if it prints' -A1 "$p/CLAUDE.md")"

  # These three replace the checks on the old `persistent` switch. That switch existed
  # because a Monitor has a deadline; since arming happens as a background command with
  # `--once`, nothing waits on a deadline and the whole branch is moot. The old assertions
  # went red on the day the template changed -- which is the point of having them: a new
  # wording is a new input for every tool that reads it.
  if grep -qF -- '--once' "$p/CLAUDE.md" && grep -q 'background shell command' "$p/CLAUDE.md"; then
    ok "the written paragraph arms as a background command with --once"
  else bad "the written paragraph arms as a background command with --once" "$(grep -n 'arm first' -A3 "$p/CLAUDE.md")"; fi
  # `--once` must stand AFTER the id: in front of it the process inventory reads the arm as
  # a one-shot call and later cleans up the live watcher as a remnant.
  if grep -qE 'watch-bridge\.sh [^ ]+ --once' "$p/CLAUDE.md"; then
    ok "... with --once after the id, not in front of it"
  else bad "... with --once after the id, not in front of it" "$(grep -n -- '--once' "$p/CLAUDE.md")"; fi
  # The silence rule has to cover the whole TURN, not just the wording. A session that only
  # avoids the phrase "re-armed" and then writes a closing pleasantry produces exactly the
  # noise the rule was written against -- measured at about 176 such blocks a night.
  if grep -q 'turn ends with NO text' "$p/CLAUDE.md"; then
    ok "the silence rule covers the whole turn, not just the wording"
  else bad "the silence rule covers the whole turn, not just the wording" "$(grep -n 'narrate any arm' -A4 "$p/CLAUDE.md")"; fi
  # The price of --once is that a forgotten re-arm is silent. A paragraph that drops the
  # Monitor without naming that trade teaches half the lesson.
  if grep -q 'forgotten re-arm is' "$p/CLAUDE.md"; then
    ok "... and the price of --once (a silent forgotten re-arm) is named"
  else bad "... and the price of --once (a silent forgotten re-arm) is named"; fi

  head_ "installer: CRLF files keep their line endings"
  p="$(new_proj bridge-section)"
  sed -i 's/$/\r/' "$p/CLAUDE.md"
  bash "$INSTALLER" app "$p" >/dev/null 2>&1
  if grep -qU $'\r' "$p/CLAUDE.md" && ! grep -qU $'[^\r]$' "$p/CLAUDE.md"; then
    ok "every line still ends with CR"
  else
    bad "every line still ends with CR" "$(grep -cU $'[^\r]$' "$p/CLAUDE.md") line(s) without CR"
  fi
  bash "$INSTALLER" app "$p" 2>&1 | grep -q 'is current' \
    && ok "CRLF paragraph is recognised as current (no endless rewrite)" \
    || bad "CRLF paragraph is recognised as current (no endless rewrite)"

  head_ "installer: unknown session id"
  printf '# Bridge\n\n| id | session |\n|---|---|\n| `app` | demo |\n' > "$b/README.md"
  p="$(new_proj)"
  bash "$INSTALLER" nosuchid "$p" >/dev/null 2>&1
  assert_eq "unknown id aborts (typo protection)" "1" "$?"
  bash "$INSTALLER" -f nosuchid "$p" >/dev/null 2>&1
  assert_eq "-f forces it through" "0" "$?"
  rm -f "$b/README.md"

  head_ "installer: shared CLAUDE.md (several checkouts, one file)"
  d="$TMPROOT/shared.$RANDOM"; mkdir -p "$d"
  printf '# P\n\n## Bridge\n\nx\n' > "$d/CLAUDE.md"

  bash "$INSTALLER" -f -s app "$d" >/dev/null 2>&1
  if grep -qF 'watch-bridge.sh $(head -1 .session-id)' "$d/CLAUDE.md"; then
    ok "-s writes the .session-id expression instead of the id"
  else bad "-s writes the .session-id expression instead of the id" "$(sed -n '1,30p' "$d/CLAUDE.md")"; fi
  if grep -qE 'watch-bridge\.sh app( |$)' "$d/CLAUDE.md"; then
    bad "-s leaves no fixed id as a command argument" "$(grep -n 'watch-bridge.sh app' "$d/CLAUDE.md")"
  else ok "-s leaves no fixed id as a command argument"; fi

  # The point of the whole exercise: a plain -u must not undo it.
  out="$(bash "$INSTALLER" -f -u app "$d" 2>&1)"
  if printf '%s\n' "$out" | grep -q 'keeping the shared variant'; then
    ok "-u without -s recognises the shared variant"
  else bad "-u without -s recognises the shared variant" "$out"; fi
  if grep -qF 'watch-bridge.sh $(head -1 .session-id)' "$d/CLAUDE.md"; then
    ok "-u without -s does NOT write the fixed id back"
  else bad "-u without -s does NOT write the fixed id back" "$(sed -n '1,30p' "$d/CLAUDE.md")"; fi
  if printf '%s\n' "$out" | grep -q 'is current — unchanged'; then
    ok "the shared paragraph is idempotent"
  else bad "the shared paragraph is idempotent" "$out"; fi

  head_ "installer: a stand-in list in the fold survives -u"
  d3="$TMPROOT/standin.$RANDOM"; mkdir -p "$d3"
  printf '# P

## Bridge

x
' > "$d3/CLAUDE.md"
  bash "$INSTALLER" -f -v alice,bot app "$d3" >/dev/null 2>&1
  if grep -qF 'WATCH_BRIDGE_VERTRITT=alice,bot bash' "$d3/CLAUDE.md"; then
    ok "-v puts the assignment in front of bash, not behind it"
  else bad "-v puts the assignment in front of bash, not behind it"        "$(grep -n 'fold' "$d3/CLAUDE.md" | head -4)"; fi
  if [[ "$(grep -c 'WATCH_BRIDGE_VERTRITT=alice,bot bash' "$d3/CLAUDE.md")" == "2" ]]; then
    ok "-v covers both machine paths"
  else bad "-v covers both machine paths"        "$(grep -c 'WATCH_BRIDGE_VERTRITT=alice,bot bash' "$d3/CLAUDE.md")"; fi

  # The point: a plain -u must not silently drop it. Losing it is invisible -- the fold
  # simply stops reporting the threads held for a participant that has no session.
  out="$(bash "$INSTALLER" -f -u app "$d3" 2>&1)"
  if printf '%s
' "$out" | grep -q "stands in for 'alice,bot'"; then
    ok "-u without -v recognises the stand-in list"
  else bad "-u without -v recognises the stand-in list" "$out"; fi
  if grep -qF 'WATCH_BRIDGE_VERTRITT=alice,bot bash' "$d3/CLAUDE.md"; then
    ok "-u without -v keeps the stand-in list"
  else bad "-u without -v keeps the stand-in list" "$(grep -n 'fold' "$d3/CLAUDE.md" | head -4)"; fi
  if printf '%s
' "$out" | grep -q 'is current — unchanged'; then
    ok "the stand-in paragraph is idempotent"
  else bad "the stand-in paragraph is idempotent" "$out"; fi

  # And the counter-check: a session without a stand-in must not gain the variable.
  d4="$TMPROOT/nostandin.$RANDOM"; mkdir -p "$d4"
  printf '# P

## Bridge

x
' > "$d4/CLAUDE.md"
  bash "$INSTALLER" -f app "$d4" >/dev/null 2>&1
  if grep -q 'WATCH_BRIDGE_VERTRITT' "$d4/CLAUDE.md"; then
    bad "a session without a stand-in gains nothing" "$(grep -n 'WATCH_BRIDGE_VERTRITT' "$d4/CLAUDE.md")"
  else ok "a session without a stand-in gains nothing"; fi

  # Converting an existing fixed paragraph, and the fixed form staying idempotent.
  d2="$TMPROOT/fixed.$RANDOM"; mkdir -p "$d2"
  printf '# P\n\n## Bridge\n\nx\n' > "$d2/CLAUDE.md"
  bash "$INSTALLER" -f app "$d2" >/dev/null 2>&1
  out="$(bash "$INSTALLER" -f -u app "$d2" 2>&1)"
  if printf '%s\n' "$out" | grep -q 'is current — unchanged'; then
    ok "the fixed paragraph stays idempotent"
  else bad "the fixed paragraph stays idempotent" "$out"; fi
  bash "$INSTALLER" -f -s -u app "$d2" >/dev/null 2>&1
  if grep -qF 'watch-bridge.sh $(head -1 .session-id)' "$d2/CLAUDE.md"; then
    ok "-s -u converts a fixed paragraph to the shared form"
  else bad "-s -u converts a fixed paragraph to the shared form" "$(sed -n '1,30p' "$d2/CLAUDE.md")"; fi
  if [[ "$(grep -c 'Bridge push (watcher)' "$d2/CLAUDE.md")" == "1" ]]; then
    ok "conversion replaces the paragraph, it does not add a second one"
  else bad "conversion replaces the paragraph, it does not add a second one" \
       "$(grep -c 'Bridge push (watcher)' "$d2/CLAUDE.md")"; fi

  head_ "installer: allow-rules"
  if command -v node >/dev/null 2>&1; then
    p="$(new_proj)"
    bash "$INSTALLER" app "$p" >/dev/null 2>&1
    if [[ -f "$p/.claude/settings.local.json" ]] \
       && grep -q 'watch-bridge.sh:\*' "$p/.claude/settings.local.json"; then
      ok "allow-rules written"
    else bad "allow-rules written"; fi
    local n; n="$(grep -c 'watch-bridge.sh:\*' "$p/.claude/settings.local.json")"
    bash "$INSTALLER" app "$p" >/dev/null 2>&1
    assert_eq "allow-rules are not duplicated" "$n" "$(grep -c 'watch-bridge.sh:\*' "$p/.claude/settings.local.json")"
  else
    printf '  skip node not available — allow-rule tests skipped\n'
  fi
}

# --------------------------------------------------------------------------
# number assignment (--numbers)
# --------------------------------------------------------------------------

# --numbers reads the AUTHOR out of the file name, so these messages need real ones:
# <timestamp>__<author>__<rand>.md
post_named() { # $1=bridge $2=area(threads|_archiv) $3=slug $4=timestamp $5=author
  mkdir -p "$1/$2/$3/msgs"
  printf -- '---\nfrom: %s\nto: someone\ntype: fyi\ndate: 2026-01-01T00:00:00Z\n---\n\nbody\n' \
    "$5" > "$1/$2/$3/msgs/$4__$5__ab12.md"
}

test_new_thread() {
  head_ "watcher: handing out a thread number (--new-thread)"
  local b; b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  mkdir -p "$b/_archiv/151-archived/msgs" "$b/threads/069-fanout-a/msgs"

  # The archived thread carries the highest number. A scan that reads threads/ only
  # hands out a number that is already taken -- that is how most collisions in the
  # live bridge happened, not by two sessions racing.
  assert_eq "next free number counts the archive too" "152-demo" \
    "$(WATCH_BRIDGE_SETTLE=0 bash "$WATCHER" --new-thread demo --title "A demo thread")"
  assert_eq "the thread folder is created with msgs/" "yes" \
    "$([[ -d "$b/threads/152-demo/msgs" ]] && echo yes || echo no)"

  # --- the cover sheet -------------------------------------------------------
  # 64 of 102 threads in a live bridge had none, because writing it was a prose step
  # after the command. Now the command writes it: only what it knows (title, created),
  # deliberately no participants: field.
  assert_eq "the cover sheet is written with the title" "title: A demo thread" \
    "$(grep '^title:' "$b/threads/152-demo/thread.md")"
  assert_eq "the cover sheet carries created: as a UTC date" "yes" \
    "$(grep -Eq '^created: [0-9]{4}-[0-9]{2}-[0-9]{2}$' "$b/threads/152-demo/thread.md" && echo yes || echo no)"
  assert_eq "the cover sheet is a closed front-matter block" "---" \
    "$(tail -n 1 "$b/threads/152-demo/thread.md")"
  if grep -q 'participants' "$b/threads/152-demo/thread.md"; then
    bad "no participants: field -- the command cannot know them" "$(cat "$b/threads/152-demo/thread.md")"
  else ok "no participants: field -- the command cannot know them"; fi

  # A deliberate series (a fan-out to several recipients under one number) has to stay
  # possible, and 069 must not be read as octal. The number stays positional; the
  # title may come as --title=… as well, and in any order.
  assert_eq "a forced number creates a second thread under it" "069-fanout-b" \
    "$(WATCH_BRIDGE_SETTLE=0 bash "$WATCHER" --new-thread fanout-b --title="Fan-out, part b" 69 2>/dev/null)"
  assert_eq "--title may precede the slug" "153-title-first" \
    "$(WATCH_BRIDGE_SETTLE=0 bash "$WATCHER" --new-thread --title "Title first" title-first 2>/dev/null)"
  assert_eq "surrounding whitespace and CR are stripped from the title" "title: Trimmed" \
    "$(WATCH_BRIDGE_SETTLE=0 bash "$WATCHER" --new-thread trimmed --title $'  Trimmed \r' >/dev/null 2>&1; grep '^title:' "$b/threads/154-trimmed/thread.md")"

  WATCH_BRIDGE_SETTLE=0 bash "$WATCHER" --new-thread 007-wrong --title "x" >/dev/null 2>&1
  assert_eq "a slug that already carries a number is refused" "2" "$?"

  bash "$WATCHER" --new-thread >/dev/null 2>&1
  assert_eq "--new-thread without a slug -> usage, exit 64" "64" "$?"
  bash "$WATCHER" --new-thread --title "no slug" >/dev/null 2>&1
  assert_eq "--new-thread with a title but no slug -> usage, exit 64" "64" "$?"

  # --- the title is mandatory, and the failure is loud --------------------------
  # The signature was chosen for the STALE READER: somebody who still follows an old
  # document and types the fan-out form `--new-thread <slug> 069`. With the title as
  # a second positional argument, 069 would silently become the title and the fan-out
  # would be broken exactly where the number is the whole point. With --title the
  # command refuses, creates nothing, and prints the new form with the caller's own
  # arguments -- one step instead of three documents.
  local before; before="$(ls -d "$b"/threads/*/ | wc -l | tr -d ' ')"
  out="$(WATCH_BRIDGE_SETTLE=0 bash "$WATCHER" --new-thread watcher-arm 069 2>&1)"; rc=$?
  assert_eq "the old fan-out form without a title -> usage, exit 64" "64" "$rc"
  if printf '%s\n' "$out" | grep -qF -- '--new-thread watcher-arm --title "<title>" 069'; then
    ok "the message shows the new form with the caller's slug and number"
  else bad "the message shows the new form with the caller's slug and number" "$out"; fi
  assert_eq "nothing is created when the title is missing" "no" \
    "$(ls -d "$b"/threads/*watcher-arm* >/dev/null 2>&1 && echo yes || echo no)"

  # The positional form `<slug> "<title>"` from an old proposal: the title is there,
  # in the wrong place. Hand it back in the right place.
  out="$(WATCH_BRIDGE_SETTLE=0 bash "$WATCHER" --new-thread positional "My title" 2>&1)"; rc=$?
  assert_eq "a positional title -> usage, exit 64" "64" "$rc"
  if printf '%s\n' "$out" | grep -qF -- '--new-thread positional --title "My title"'; then
    ok "the message moves the positional title behind --title"
  else bad "the message moves the positional title behind --title" "$out"; fi

  WATCH_BRIDGE_SETTLE=0 bash "$WATCHER" --new-thread blank --title "   " >/dev/null 2>&1
  assert_eq "a whitespace-only title is refused (exit 64)" "64" "$?"
  WATCH_BRIDGE_SETTLE=0 bash "$WATCHER" --new-thread twolines --title $'two\nlines' >/dev/null 2>&1
  assert_eq "a multi-line title is refused (exit 2)" "2" "$?"
  WATCH_BRIDGE_SETTLE=0 bash "$WATCHER" --new-thread unknown --nr 5 --title "x" >/dev/null 2>&1
  assert_eq "an unknown option -> usage, exit 64" "64" "$?"
  WATCH_BRIDGE_SETTLE=0 bash "$WATCHER" --new-thread nan --title "x" 12a >/dev/null 2>&1
  assert_eq "a non-numeric number with a title present is refused (exit 2)" "2" "$?"
  assert_eq "none of the refused calls created a folder" "$before" \
    "$(ls -d "$b"/threads/*/ | wc -l | tr -d ' ')"
  # --- the fan-out note, and the order it is printed in ---------------------
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  export WATCH_BRIDGE_SETTLE=0
  mkdir -p "$b/threads/007-first/msgs"

  out="$(bash "$WATCHER" --new-thread second --title "second" 007 2>&1)"
  if printf '%s\n' "$out" | grep -q 'NOTE: series 007 now spans 2 threads'; then
    ok "a series prints the sibling-threads note with the right count"
  else bad "a series prints the sibling-threads note with the right count" "$out"; fi

  out="$(bash "$WATCHER" --new-thread third --title "third" 007 2>&1)"
  if printf '%s\n' "$out" | grep -q 'spans 3 threads'; then
    ok "the count grows with the series"
  else bad "the count grows with the series" "$out"; fi

  out="$(bash "$WATCHER" --new-thread solo --title "solo" 2>&1)"
  if printf '%s\n' "$out" | grep -q 'NOTE: series'; then
    bad "an ordinary thread gets no series note" "$out"
  else ok "an ordinary thread gets no series note"; fi

  # The note is three lines on stderr. Printed BEFORE the mkdir, a caller truncating
  # the output closes the pipe and SIGPIPE kills the script before the directory
  # exists -- that happened during development, silently. Whether SIGPIPE actually
  # lands is a race, though: a runtime test for it stayed green with the order broken,
  # so it guarded nothing. We assert the ORDER IN THE SOURCE instead -- structural
  # rather than behavioural, and said out loud rather than dressed up.
  if awk '/^  mkdir -p "\$dir\/msgs"/ {m=NR} /NOTE: series/ {n=NR}
          END {exit !(m && n && m < n)}' "$WATCHER"; then
    ok "the mkdir comes before the series note (creating precedes reporting)"
  else bad "the mkdir comes before the series note (creating precedes reporting)"; fi
  # The cover sheet belongs to creating, not to reporting: mkdir, thread.md, then talk.
  if awk '/^  mkdir -p "\$dir\/msgs"/ {m=NR} /> "\$dir\/thread.md"/ {t=NR} /NOTE: series/ {n=NR}
          END {exit !(m && t && n && m < t && t < n)}' "$WATCHER"; then
    ok "the cover sheet is written after the mkdir and before the series note"
  else bad "the cover sheet is written after the mkdir and before the series note"; fi

  # --- numbers have three digits until they have four (10.10.2026) ---------------------------
  # Every place that matched `[0-9][0-9][0-9]-` would have stopped recognising threads at
  # 1000 and handed out "001" again -- with a message blaming the sync client.
  local b4; b4="$TMPROOT/nt4.$RANDOM"; mkdir -p "$b4/threads/999-last/msgs" "$b4/_archiv/1000-first-four/msgs"
  export SESSION_BRIDGE_DIR="$b4"
  assert_eq "a four-digit number in the archive is the maximum, the next is 1001" "1001-next" \
    "$(bash "$WATCHER" --new-thread next --title "next" 2>/dev/null)"
  bash "$WATCHER" --new-thread 1002-typed --title "typed" >/dev/null 2>&1
  assert_eq "a four-digit number passed in the slug is refused like a three-digit one" "2" "$?"
  post_named "$b4" threads 1001-next 20260101T000000Z app
  post_named "$b4" threads 1001-twin 20260102T000000Z site
  bash "$WATCHER" --numbers 2>/dev/null | grep -qE '^1001 +COLLISION' \
    && ok "--numbers sees a four-digit collision" \
    || bad "--numbers sees a four-digit collision"

  unset WATCH_BRIDGE_SETTLE
  unset SESSION_BRIDGE_DIR
}

test_new_message() {
  head_ "watcher: writing a message without hand-building the name (--new-message)"
  local b; b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  mkdir -p "$b/threads/440-demo/msgs"
  # A participant table, in the README's own shape: the command checks ids against it.
  printf '# README\n\n| Id | Role | Path |\n|---|---|---|\n| `session-a` | one | `/x/a` |\n| `session-b` | two | `/x/b` |\n| `bot-c` | bot | — |\n' > "$b/README.md"
  post "$b" "2026-01-01T000000Z__session-b__0001" session-b session-a 440-demo
  local out rc n

  # --- the happy path: one clock reading, front matter from options, body from stdin -------
  n="$(printf '# Title\n\nBody with `ticks` and $dollar.\n' | bash "$WATCHER" --new-message 440 \
        --from session-a --to "session-b, bot-c" --type answer \
        --in-reply-to 2026-01-01T000000Z__session-b__0001.md --sets-owner session-b --sets-status OPEN --cc someone)"
  rc=$?
  assert_eq "exit 0 on the happy path" "0" "$rc"
  if [[ "$n" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z__session-a__[0-9a-f]{4}\.md$ ]]; then
    ok "the printed name has the protocol's form (dashes kept, colons dropped, 4 hex)"
  else bad "the printed name has the protocol's form" "$n"; fi
  local f="$b/threads/440-demo/msgs/$n"
  assert_eq "a number resolves to the one thread that carries it" "yes" "$([[ -f "$f" ]] && echo yes || echo no)"
  assert_eq "date: is the same clock reading as the name" "${n%%__*}" \
    "$(grep '^date:' "$f" | sed 's/^date: //; s/://g')"
  assert_eq "to: is a comma list, normalised" "to: session-b, bot-c" "$(grep '^to:' "$f")"
  assert_eq "cc: is written" "cc: someone" "$(grep '^cc:' "$f")"
  assert_eq "type, in-reply-to, sets-owner, sets-status are written" "4" \
    "$(grep -cE '^(type: answer|in-reply-to: 2026-01-01T000000Z__session-b__0001\.md|sets-owner: session-b|sets-status: OPEN)$' "$f")"
  assert_eq "the body follows the closed front matter, untouched" "yes" \
    "$(grep -qF 'Body with `ticks` and $dollar.' "$f" && [[ "$(sed -n '1p' "$f")" == "---" ]] && echo yes || echo no)"
  assert_eq "no temp file is left behind" "0" "$(ls -1a "$b/threads/440-demo/msgs" | grep -c '^\.' | awk '{print $1-2}')"

  # --- what it refuses, and that nothing is created then --------------------------------
  local before; before="$(ls -1 "$b/threads/440-demo/msgs" | wc -l | tr -d ' ')"
  out="$(echo x | bash "$WATCHER" --new-message 440-demo --from session-a --to "session-b+bot-c" 2>&1)"; rc=$?
  assert_eq "a + inside a to: token is refused (it reaches nobody)" "2" "$rc"
  if printf '%s' "$out" | grep -qF -- "--to 'session-b, bot-c'"; then
    ok "... and the message shows the comma form with the caller's ids"
  else bad "... and the message shows the comma form" "$out"; fi
  out="$(echo x | bash "$WATCHER" --new-message 440-demo --from session-a --to nobody 2>&1)"; rc=$?
  assert_eq "an id missing from the participant table is refused" "2" "$rc"
  echo x | bash "$WATCHER" --new-message 440-demo --from session-a --to nobody --force >/dev/null 2>&1
  assert_eq "--force lets an unknown id through" "0" "$?"
  out="$(echo x | bash "$WATCHER" --new-message 440-demo --from typo-id --to session-b 2>&1)"; rc=$?
  assert_eq "an unknown sender is refused too" "2" "$rc"
  printf -- '---\nfrom: x\n---\n' | bash "$WATCHER" --new-message 440-demo --from session-a --to session-b >/dev/null 2>&1
  assert_eq "a body that starts with --- (a second front matter) is refused" "2" "$?"
  echo x | bash "$WATCHER" --new-message 440-demo --from session-a --to session-b --sets-status FINISHED >/dev/null 2>&1
  assert_eq "a status outside the five protocol values is refused" "2" "$?"
  echo x | bash "$WATCHER" --new-message 440-demo --from session-a >/dev/null 2>&1
  assert_eq "no --to -> usage, exit 64" "64" "$?"
  echo x | bash "$WATCHER" --new-message 440-demo --to session-b >/dev/null 2>&1
  assert_eq "no --from -> usage, exit 64" "64" "$?"
  echo x | bash "$WATCHER" --new-message 999 --from session-a --to session-b >/dev/null 2>&1
  assert_eq "a thread that does not exist is refused" "2" "$?"
  printf '  \n' | bash "$WATCHER" --new-message 440-demo --from session-a --to session-b >/dev/null 2>&1
  assert_eq "an empty body is refused" "2" "$?"
  assert_eq "the refusals created exactly the one --force file, nothing else" "$((before + 1))" \
    "$(ls -1 "$b/threads/440-demo/msgs" | wc -l | tr -d ' ')"

  # --- warnings that do not abort ------------------------------------------------------------
  out="$(echo x | bash "$WATCHER" --new-message 440-demo --from session-a --to session-b --in-reply-to retyped.md 2>&1 >/dev/null)"; rc=$?
  assert_eq "a missing in-reply-to file warns but does not abort (sync may be pending)" "0" "$rc"
  if printf '%s' "$out" | grep -q "retyped.md"; then ok "... and names the file"; else bad "... and names the file" "$out"; fi
  out="$(echo x | bash "$WATCHER" --new-message 440-demo --from session-a --to all 2>&1 >/dev/null)"; rc=$?
  assert_eq "to: all is allowed" "0" "$rc"
  if printf '%s' "$out" | grep -qi "notice"; then ok "... but named as a notice, not a delivery path"; else bad "... but named as a notice" "$out"; fi
  # The first message of a thread without an owner warns (nobody would fold it); with an
  # owner, with DONE, or as a later message it stays quiet.
  mkdir -p "$b/threads/441-fresh/msgs" "$b/threads/442-owned/msgs" "$b/threads/443-closed/msgs"
  out="$(echo x | bash "$WATCHER" --new-message 441 --from session-a --to session-b 2>&1 >/dev/null)"; rc=$?
  assert_eq "a first message without an owner is written (a warning, not a refusal)" "0" "$rc"
  if printf '%s' "$out" | grep -q "without --sets-owner"; then ok "... and warns that nobody folds the thread"
  else bad "... and warns that nobody folds the thread" "$out"; fi
  out="$(echo x | bash "$WATCHER" --new-message 441 --from session-a --to session-b 2>&1 >/dev/null)"
  assert_eq "a later message without an owner stays quiet" "" "$(printf '%s' "$out" | grep "without --sets-owner")"
  out="$(echo x | bash "$WATCHER" --new-message 442 --from session-a --to session-b --sets-owner session-b 2>&1 >/dev/null)"
  assert_eq "a first message with an owner stays quiet" "" "$(printf '%s' "$out" | grep "without --sets-owner")"
  out="$(echo x | bash "$WATCHER" --new-message 443 --from session-a --to session-b --sets-status DONE 2>&1 >/dev/null)"
  assert_eq "a first message that closes the thread stays quiet" "" "$(printf '%s' "$out" | grep "without --sets-owner")"

  # --- the body may come from a file, and CR is stripped ------------------------------------
  printf '# From file\r\n\r\nline\r\n' > "$TMPROOT/body.txt"
  n="$(bash "$WATCHER" --new-message 440-demo --from session-a --to session-b --body "$TMPROOT/body.txt" 2>/dev/null)"
  # Counted in bytes, not with grep: msys grep matches a CR pattern on every line of a text
  # file (hits == line count is the tell-tale) -- the first version of this line was red
  # with 11 hits on a file that had none.
  assert_eq "--body <file> works and CR is dropped" "0" "$(tr -cd '\r' < "$b/threads/440-demo/msgs/$n" | wc -c | tr -d ' ')"

  # --- without a README, only the form of an id is checked ----------------------------------
  rm -f "$b/README.md"
  echo x | bash "$WATCHER" --new-message 440-demo --from anyone --to whoever >/dev/null 2>&1
  assert_eq "without a participant table, unknown ids are not refused" "0" "$?"
  echo x | bash "$WATCHER" --new-message 440-demo --from "Bad Id" --to whoever >/dev/null 2>&1
  assert_eq "... but a malformed id still is" "2" "$?"

  # --- the header is written from the options, so every option that lands there is checked
  # (10.10.2026). `--in-reply-to` used to go in verbatim: a line break in it was a second
  # header line, and `x.md<LF>sets-status: DONE` closed the thread. `basename` without `--`
  # turned a leading `-` into an option and wrote an empty field.
  local before after
  before="$(ls "$b/threads/440-demo/msgs" | wc -l | tr -d ' ')"
  echo x | bash "$WATCHER" --new-message 440-demo --from session-a --to session-b \
      --in-reply-to $'x.md\nsets-status: DONE' >/dev/null 2>&1
  assert_eq "in-reply-to with a line break is refused (a second header line)" "2" "$?"
  echo x | bash "$WATCHER" --new-message 440-demo --from session-a --to session-b \
      --in-reply-to 'not a file' >/dev/null 2>&1
  assert_eq "in-reply-to that is not a .md name is refused" "2" "$?"
  after="$(ls "$b/threads/440-demo/msgs" | wc -l | tr -d ' ')"
  assert_eq "... and nothing was written" "$before" "$after"
  n="$(echo x | bash "$WATCHER" --new-message 440-demo --from session-a --to session-b \
        --in-reply-to -dash.md 2>/dev/null)"
  assert_eq "a name with a leading dash is kept, not read as an option" "in-reply-to: -dash.md" \
    "$(grep '^in-reply-to:' "$b/threads/440-demo/msgs/$n")"
  n="$(echo x | bash "$WATCHER" --new-message 440-demo --from session-a --to session-b \
        --in-reply-to "/some/where/msgs/2026-01-01T000000Z__session-b__0001.md" 2>/dev/null)"
  assert_eq "a path is cut down to the file name" "in-reply-to: 2026-01-01T000000Z__session-b__0001.md" \
    "$(grep '^in-reply-to:' "$b/threads/440-demo/msgs/$n")"
  echo x | bash "$WATCHER" --new-message 440-demo --from session-a --to session-b --cc 'x;y' >/dev/null 2>&1
  assert_eq "--cc gets the same form check as --to" "2" "$?"

  # --- the slug without its number resolves, when it is unique (10.10.2026) -----------------
  n="$(echo x | bash "$WATCHER" --new-message demo --from session-a --to session-b 2>/dev/null)"
  assert_eq "the name part alone ('demo') finds 440-demo" "yes" \
    "$([[ -f "$b/threads/440-demo/msgs/$n" ]] && echo yes || echo no)"
  mkdir -p "$b/threads/441-demo/msgs"
  echo x | bash "$WATCHER" --new-message demo --from session-a --to session-b >/dev/null 2>&1
  assert_eq "... but not when two folders carry that name" "2" "$?"
}

test_numbers() {
  head_ "watcher: duplicate thread numbers (--numbers)"
  local b="$TMPROOT/numbers.$RANDOM"
  mkdir -p "$b/threads" "$b/_archiv"
  export SESSION_BRIDGE_DIR="$b"; check_safety

  # A quiet bridge: one number, one thread.
  post_named "$b" threads 010-quiet 20260101T000000Z app
  bash "$WATCHER" --numbers 2>/dev/null | grep -q 'no number used twice' \
    && ok "--numbers says so plainly when nothing is duplicated" \
    || bad "--numbers says so plainly when nothing is duplicated"

  # A deliberate fan-out: same number, same author, seconds apart -> SERIES, not a defect.
  post_named "$b" threads 020-fanout-app  20260102T090000Z app
  post_named "$b" threads 020-fanout-site 20260102T090003Z app
  local out; out="$(bash "$WATCHER" --numbers 2>/dev/null)"
  if printf '%s\n' "$out" | grep -qE '^020  SERIES .*2 threads, 1 author'; then
    ok "--numbers calls a one-author fan-out a SERIES"
  else bad "--numbers calls a one-author fan-out a SERIES" "$out"; fi

  # A real collision, with one of the two already archived: the number stays taken.
  post_named "$b" threads 030-first  20260103T080000Z app
  post_named "$b" _archiv 030-second 20260103T140000Z site
  out="$(bash "$WATCHER" --numbers 2>/dev/null)"
  if printf '%s\n' "$out" | grep -qE '^030  COLLISION .*2 threads, 2 author'; then
    ok "--numbers finds a collision across threads/ and _archiv/"
  else bad "--numbers finds a collision across threads/ and _archiv/" "$out"; fi
  if printf '%s\n' "$out" | grep -q '2 numbers used more than once: 1 collision(s), 1 pure series'; then
    ok "--numbers counts collisions and series separately"
  else bad "--numbers counts collisions and series separately" "$out"; fi

  bash "$WATCHER" --numbers >/dev/null 2>&1
  assert_eq "--numbers exits 0" "0" "$?"
  unset SESSION_BRIDGE_DIR
}

# --------------------------------------------------------------------------
# header: the fold reads the header only, and says what it cannot read
# --------------------------------------------------------------------------
# Until 10.10.2026 the fold took `sets-*` from anywhere in a message and from
# `thread.md`, while the watcher read 15 lines: two readers, two truths. The field
# bridge had no case in 3,700 messages -- these fixtures are the cases it would have
# misread. The second half is the eighth check: a value the fold cannot compare
# (`RESOLVED`, an owner with a comment) used to fall through silently.
test_header() {
  head_ "watcher: the fold's header reader and the 'Header field' line"
  local b fold
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  export WATCH_BRIDGE_SETTLE=0

  # a body line `sets-status: DONE` at column 0 must not close the thread ...
  post_state "$b" 010-body 100-a other app OPEN
  printf -- '---\nfrom: other\nto: app\ntype: fyi\ndate: 2026-01-01T00:00:00Z\n---\n\nIf this were done I would write\nsets-status: DONE\nbut it is not.\n' \
    > "$b/threads/010-body/msgs/200-b.md"
  # ... nor a cover sheet carrying sets-* (it sorts after every timestamp and would win)
  post_state "$b" 020-cover 100-a other app OPEN
  printf -- '---\ntitle: cover\ncreated: 2026-01-01\nsets-status: DONE\nsets-owner: other\n---\n' \
    > "$b/threads/020-cover/thread.md"
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  assert_eq "a body line 'sets-status: DONE' and a thread.md with sets-* do not close the thread" \
    "010-body 020-cover" "$(printf '%s\n' "$fold" | awk '/^[0-9]/ {print $1}' | sort | paste -sd' ' -)"
  if printf '%s\n' "$fold" | grep -q '^Header field:'; then
    bad "clean headers: no 'Header field' line" "$fold"
  else ok "clean headers: no 'Header field' line"; fi
  # the stamp check's "still deciding" filter reads the same stream: a body line must not
  # make a superseded file look deciding (it is the lexically LAST file here, so it decides
  # anyway -- the point is that the run does not fail on the shared reader)
  bash "$WATCHER" --fold app >/dev/null 2>&1
  assert_eq "--fold exits 0 with the shared header stream" "0" "$?"

  # --- the eighth check -------------------------------------------------------------------
  post_state "$b" 030-status 100-a other app RESOLVED
  mkdir -p "$b/threads/040-comment/msgs"
  printf -- '---\nfrom: other\nto: app\ntype: reply\ndate: 2026-01-01T00:00:00Z\nsets-owner: app   # by Friday\nsets-status: OPEN\n---\n\nbody\n' \
    > "$b/threads/040-comment/msgs/100-a.md"
  post_state "$b" 050-healed 100-a other app RESOLVED     # superseded below: decides nothing
  post_state "$b" 050-healed 200-b other app OPEN
  post_state "$b" 060-closed 100-a other "app # x" DONE   # closed: nothing to do
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -q '^Header field: 2 value'; then
    ok "two deciding values are reported; the superseded and the closed one are not"
  else bad "two deciding values are reported; the superseded and the closed one are not" "$fold"; fi
  if printf '%s\n' "$fold" | grep -qF "030-status  sets-status 'RESOLVED' (100-a.md) -- counts as open"; then
    ok "the status line names thread, value and file, and says the thread counts as open"
  else bad "the status line names thread, value and file" "$fold"; fi
  if printf '%s\n' "$fold" | grep -qF "040-comment  sets-owner 'app   # by Friday' (100-a.md) -- not an id"; then
    ok "an owner with an inline comment is named as 'not an id'"
  else bad "an owner with an inline comment is named as 'not an id'" "$fold"; fi
  if printf '%s\n' "$fold" | grep -qE '^040-comment '; then
    bad "the commented owner folds nowhere -- the line replaces the silent drop" "$fold"
  else ok "the commented owner folds nowhere -- the line replaces the silent drop"; fi
  if printf '%s\n' "$fold" | grep -q 'new message with a clean field'; then
    ok "the line names the repair (a new message, write-once)"
  else bad "the line names the repair" "$fold"; fi

  # an owner outside the participant table: reported only when there is a table
  post_state "$b" 070-stranger 100-a other aqp OPEN
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  # Matched on the finding's own wording: the fixture names are not timestamps, so the
  # name check lists the file too, and a bare slug grep hit THAT line first.
  if printf '%s\n' "$fold" | grep -q '070-stranger  sets-owner'; then
    bad "without a README an unknown owner is not a finding (form only)" "$fold"
  else ok "without a README an unknown owner is not a finding (form only)"; fi
  printf '# README\n\n| Id | Role | Path |\n|---|---|---|\n| `app` | one | `/x/a` |\n| `other` | two | `/x/b` |\n' > "$b/README.md"
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -qF "070-stranger  sets-owner 'aqp' (100-a.md) -- not in the participant table"; then
    ok "with a README an owner that is not a participant is a finding (a typo folds nowhere)"
  else bad "with a README an owner that is not a participant is a finding" "$fold"; fi

  # --- duplicate numbers: `DONE ` with trailing whitespace is DONE ------------------------
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  post_state "$b" 080-one 100-a other app OPEN
  mkdir -p "$b/threads/080-two/msgs"
  printf -- '---\nfrom: other\nto: app\ntype: status\ndate: 2026-01-01T00:00:00Z\nsets-owner: other\nsets-status: DONE \n---\n\nbody\n' \
    > "$b/threads/080-two/msgs/100-a.md"
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -q '^Thread number:'; then
    bad "'DONE ' with trailing whitespace closes a thread for the duplicate-number check" "$fold"
  else ok "'DONE ' with trailing whitespace closes a thread for the duplicate-number check"; fi
  post_state "$b" 080-two 200-b other other OPEN
  fold="$(bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$fold" | grep -q '^Thread number:'; then
    ok "... and two open threads on one number are still reported"
  else bad "... and two open threads on one number are still reported" "$fold"; fi

  # --- the stand-in list tolerates ', ' -- the fold header prints it that way itself ------
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  post_state "$b" 090-human 100-a other human OPEN
  fold="$(WATCH_BRIDGE_VERTRITT='bot, human' bash "$WATCHER" --fold app 2>/dev/null)"
  # The stand-in block's own line form (two spaces, slug) -- a bare slug grep hit the name
  # check's line instead and stayed green with the fix removed (mutation run, 10.10.2026).
  if printf '%s\n' "$fold" | grep -qE '^  090-human '; then
    ok "WATCH_BRIDGE_VERTRITT with a space after the comma still stands in"
  else bad "WATCH_BRIDGE_VERTRITT with a space after the comma still stands in" "$fold"; fi

  # --- the delivery path stops at the header too ---------------------------------------
  # The header here has NO `to:` at all, the body has one within the first 15 lines. With the
  # bound removed, `fm_field` finds the body line and delivers; a fixture with a `to:` in the
  # header cannot tell the two apart, because the first hit wins either way (the first
  # version of this case stayed green under the mutation).
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  bodyto() {
    printf -- '---\nfrom: other\ntype: fyi\ndate: 2026-01-01T00:00:00Z\n---\n\nto: app\n' \
      > "$1/threads/001-test/msgs/300-bodyto.md"
    post "$1" 310-real other app
  }
  assert_eq "delivery: a 'to: app' line in the body (within 15 lines) does not address app" \
    "310-real.md" "$(watch_run "$b" app bodyto 1)"

  unset WATCH_BRIDGE_SETTLE
  unset SESSION_BRIDGE_DIR
}

# --------------------------------------------------------------------------

# --------------------------------------------------------------------------
# coverage: a running session with no watcher
# --------------------------------------------------------------------------
# Two branches that must be tested separately, because the check is deliberately
# platform-dependent: with a process inventory it reports, without one it has to
# stay silent (it cannot know whether a watcher runs, so every session would look
# unarmed). The silent branch is the one CI on Linux exercises; the reporting
# branch needs PowerShell and is skipped elsewhere — stated, not swallowed.

has_inventory() { command -v powershell.exe >/dev/null 2>&1; }

# A README with a participant table, which is what the cwd is matched against.
# $2 optionally prefixes the paths with a real directory, for the tests that
# actually chdir into them: the script compares RESOLVED paths, so the table has
# to carry the same spelling the shell reports from inside (on Windows that is
# the drive-letter form, not the msys one).
write_readme() { # $1=bridge [$2=real base directory]
  local pre=""
  [[ -n "${2:-}" ]] && pre="$(cd "$2" && { pwd -W 2>/dev/null || pwd; })"
  cat > "$1/README.md" <<MD
# example bridge

| id | session | repo / working dir |
|---|---|---|
| \`app-product\` | product side | \`$pre/repos/app-product\` (\`main\`) |
| \`app\` | the application | \`$pre/repos/app\` (\`main\`) |
| \`mail\` | inbox | \`$pre/repos/mail\` |
MD
}

# One session entry, shaped like the real registry (JSON, escaped backslashes
# allowed — both spellings must normalise to the same path).
# $5 = file name, default the pid. Several sessions that must share one usable pid
# need distinct files, or each write replaces the one before.
write_session() { # $1=registry-dir $2=pid $3=cwd $4=name [$5=file]
  mkdir -p "$1/sessions"
  printf '{"pid":%s,"sessionId":"t","cwd":"%s","name":"%s","kind":"interactive","status":"shell"}\n' \
    "$2" "$3" "$4" > "$1/sessions/${5:-$2}.json"
}

# A pid the check will accept as alive: on a machine with running claude
# processes it has to be one of them, otherwise the liveness filter is skipped
# anyway and any number does.
usable_pid() {
  local p=""
  has_inventory && p="$(powershell.exe -NoProfile -NonInteractive -Command \
    '(Get-Process -Name claude -ErrorAction SilentlyContinue).Id' 2>/dev/null | tr -d '\r' | head -1)"
  printf '%s' "${p:-4242}"
}

test_coverage() {
  local b reg out pid
  head_ "watcher: coverage (running session without a watcher)"
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  write_readme "$b"
  reg="$TMPROOT/cfg.$RANDOM"
  pid="$(usable_pid)"

  if has_inventory; then
    write_session "$reg" "$pid" '/repos/app' 'Some Window Name'
    out="$(CLAUDE_CONFIG_DIR="$reg" bash "$WATCHER" --status 2>/dev/null)"
    if printf '%s\n' "$out" | grep -q '^UNARMED: 1 running session'; then
      ok "a running session with no watcher is reported"
    else bad "a running session with no watcher is reported" "$out"; fi
    if printf '%s\n' "$out" | grep -q 'app .*window "Some Window Name"'; then
      ok "the report names the participant id and the window"
    else bad "the report names the participant id and the window" "$out"; fi

    # The whole path is compared: '/repos/app' must not match the row of
    # 'app-product', whose path merely starts with it. The table lists
    # 'app-product' FIRST on purpose — that is what makes this test able to fail.
    # With the shorter id first, any prefix match would still land on the right
    # row by accident and the test would guard nothing (it did, until a mutation
    # run showed it staying green while the comparison was broken).
    if printf '%s\n' "$out" | grep -q 'app-product'; then
      bad "paths are matched whole, not as a substring" "$out"
    else ok "paths are matched whole, not as a substring"; fi

    # --- a path claimed by TWO ids: report it, and do not attribute the session ---
    # The lookup used to take the first hit and answer with the wrong id, silently. It is
    # the coverage report that is built on that answer, which is why the case lives here.
    if printf '%s\n' "$out" | grep -q '^NOTE:'; then
      bad "a clean table says nothing about duplicates (no false alarm)" "$out"
    else ok "a clean table says nothing about duplicates (no false alarm)"; fi

    local b2 reg2 out2
    b2="$(new_bridge)"
    {
      printf '%s\n' '| Id | Purpose | Path |'
      printf '%s\n' '|---|---|---|'
      printf '%s\n' '| `alpha` | shares a path | `/repos/shared` |'
      printf '%s\n' '| `beta` | shares the same path | `/repos/shared` |'
      printf '%s\n' '| `gamma` | own path | `/repos/own` |'
      printf '%s\n' '| `delta` | names one path twice | `/repos/twice` and again `/repos/twice` |'
    } > "$b2/README.md"
    reg2="$TMPROOT/cfg2.$RANDOM"
    write_session "$reg2" "$pid" '/repos/shared' 'Ambiguous Window' s1
    write_session "$reg2" "$pid" '/repos/own' 'Clear Window' s2
    out2="$(SESSION_BRIDGE_DIR="$b2" CLAUDE_CONFIG_DIR="$reg2" bash "$WATCHER" --status 2>/dev/null)"
    if printf '%s\n' "$out2" | grep -q '^NOTE: 1 path'; then
      ok "a path claimed by two ids is reported, on stdout"
    else bad "a path claimed by two ids is reported, on stdout" "$out2"; fi
    if printf '%s\n' "$out2" | grep -qE '/repos/shared +-> +alpha beta'; then
      ok "... naming the path and BOTH ids"
    else bad "... naming the path and BOTH ids" "$out2"; fi
    # the false-alarm guard: one id naming one path twice is not a conflict
    if printf '%s\n' "$out2" | grep -q '/repos/twice'; then
      bad "the same id naming one path twice is not a duplicate" "$out2"
    else ok "the same id naming one path twice is not a duplicate"; fi
    # and the point of the whole thing: no guessed attribution
    if printf '%s\n' "$out2" | grep -qE '^ +(alpha|beta) '; then
      bad "the ambiguous session is skipped, not attributed to a guessed id" "$out2"
    else ok "the ambiguous session is skipped, not attributed to a guessed id"; fi
    if printf '%s\n' "$out2" | grep -q 'gamma'; then
      ok "... while an unambiguous session is still reported"
    else bad "... while an unambiguous session is still reported" "$out2"; fi

    # --sessions: the same inventory for scripts, and it leaves nobody out. The ambiguous
    # session appears as `!`, a session outside the table as `-`, each with its path.
    write_session "$reg2" "$pid" '/repos/elsewhere' 'Stranger Window' s3
    local sx
    sx="$(SESSION_BRIDGE_DIR="$b2" CLAUDE_CONFIG_DIR="$reg2" bash "$WATCHER" --sessions 2>/dev/null)"
    if printf '%s\n' "$sx" | grep -qx "gamma|Clear Window|$pid|shell|/repos/own"; then
      ok "--sessions: id|name|pid|status|path for an attributed session"
    else bad "--sessions: id|name|pid|status|path for an attributed session" "$sx"; fi
    if printf '%s\n' "$sx" | grep -qx "!|Ambiguous Window|$pid|shell|/repos/shared"; then
      ok "--sessions: a path claimed by two ids is listed as '!', not guessed"
    else bad "--sessions: a path claimed by two ids is listed as '!', not guessed" "$sx"; fi
    if printf '%s\n' "$sx" | grep -qx -- "-|Stranger Window|$pid|shell|/repos/elsewhere"; then
      ok "--sessions: a session outside the table is listed as '-'"
    else bad "--sessions: a session outside the table is listed as '-'" "$sx"; fi

    # Escaped backslashes normalise to the same path as forward slashes.
    rm -rf "$reg"
    write_session "$reg" "$pid" '\\repos\\app' 'Backslash Window'
    out="$(CLAUDE_CONFIG_DIR="$reg" bash "$WATCHER" --status 2>/dev/null)"
    if printf '%s\n' "$out" | grep -q '^UNARMED'; then
      ok "a backslash cwd normalises to the same path"
    else bad "a backslash cwd normalises to the same path" "$out"; fi

    # A directory the README does not list is not a participant.
    rm -rf "$reg"
    write_session "$reg" "$pid" '/repos/something-else' 'Stranger'
    out="$(CLAUDE_CONFIG_DIR="$reg" bash "$WATCHER" --status 2>/dev/null)"
    if printf '%s\n' "$out" | grep -q 'UNARMED'; then
      bad "a session outside the participant table raises no alarm" "$out"
    else ok "a session outside the participant table raises no alarm"; fi
    # No README, no check — adding one later switches the check on, exactly like
    # the id validation in install-watcher.sh.
    rm -rf "$reg"; write_session "$reg" "$pid" '/repos/app' 'App'
    rm -f "$b/README.md"
    out="$(CLAUDE_CONFIG_DIR="$reg" bash "$WATCHER" --status 2>/dev/null)"
    if printf '%s\n' "$out" | grep -q 'UNARMED'; then
      bad "without a README the check stays off" "$out"
    else ok "without a README the check stays off"; fi
    write_readme "$b"
  else
    printf '  skip %s\n' "reporting branch needs a process inventory (PowerShell)"
  fi

  # The silent branch: no process inventory means no statement, even though the
  # registry clearly shows a running session. PATH is emptied of PowerShell to
  # reach this branch on a machine that has one.
  rm -rf "$reg"; write_session "$reg" "$pid" '/repos/app' 'App'
  out="$(PATH=/usr/bin:/bin CLAUDE_CONFIG_DIR="$reg" bash "$WATCHER" --status 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q 'UNARMED'; then
    bad "without a process inventory the check says nothing" "$out"
  else ok "without a process inventory the check says nothing"; fi

  # A SHELL WITHOUT ITS SCRIPT is not coverage. The arm and delivery_state have asked for
  # shell AND script since 2026-09-14; --status still took the shell alone, so a session
  # whose script had died showed neither a row nor UNARMED -- silence, while nothing was
  # delivered (found in a review of the whole system, 2026-10-07). The stub replaces the
  # inventory, so this half runs on every platform.
  local sbin="$TMPROOT/covbin.$RANDOM"; mkdir -p "$sbin"
  cat > "$sbin/powershell.exe" <<'STUB'
#!/usr/bin/env bash
if printf '%s' "$*" | grep -q 'Stop-Process'; then exit 0; fi
echo 'wrapper|app|112|500|1|09-01 10:00'
echo 'claudepid|-|4242|0|0|'
STUB
  chmod +x "$sbin/powershell.exe"
  rm -rf "$reg"; write_session "$reg" 4242 '/repos/app' 'App'
  out="$(PATH="$sbin:$PATH" WATCH_BRIDGE_INV_TTL=0 CLAUDE_CONFIG_DIR="$reg" bash "$WATCHER" --status 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q '^app .*SHELL without its script'; then
    ok "a shell without its script is shown as such"
  else bad "a shell without its script is shown as such" "$out"; fi
  if printf '%s\n' "$out" | grep -q '^UNARMED: 1 running session'; then
    ok "... and the running session behind it counts as unarmed"
  else bad "... and the running session behind it counts as unarmed" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'delivering'; then
    bad "... and nothing is called delivering" "$out"
  else ok "... and nothing is called delivering"; fi
  # The control: shell AND script of the same id is delivering, as before.
  printf 'echo %s\n' "'script|app|113|500|0|09-01 10:00'" >> "$sbin/powershell.exe"
  out="$(PATH="$sbin:$PATH" WATCH_BRIDGE_INV_TTL=0 CLAUDE_CONFIG_DIR="$reg" bash "$WATCHER" --status 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q '^app .*delivering$' && ! printf '%s\n' "$out" | grep -q 'UNARMED'; then
    ok "shell plus script is still delivering and covered"
  else bad "shell plus script is still delivering and covered" "$out"; fi

  # --sessions reads the whole registry in ONE awk (it used to start about 14 processes per
  # entry). Each rule of the old loop gets a file of its own, and the stub's claudepid 4242 is
  # the only live session, so the liveness filter is on. The files are read in name order.
  local reg3="$TMPROOT/cfg3.$RANDOM" sx3
  mkdir -p "$reg3/sessions"
  write_session "$reg3" 4242 '\\REPOS\\App\\' 'Upper Backslash' a     # normalised to /repos/app
  write_session "$reg3" 777 '/repos/mail' 'Dead Pid' b                 # pid not alive: left out
  printf '{"sessionId":"t","cwd":"/repos/mail","name":"No Pid"}\n' > "$reg3/sessions/c.json"
  : > "$reg3/sessions/d.json"                                          # empty file: nothing, and
  printf '{"pid":4242,"cwd":"/repos/mail"}' > "$reg3/sessions/e.json"  # no newline, no name/status
  printf '{"pid":4242,"sessionId":"t","name":"No Cwd","status":"busy"}\n' > "$reg3/sessions/f.json"
  write_session "$reg3" 4242 '/repos//elsewhere/' 'Outside' g          # no README row: '-'
  sx3="$(PATH="$sbin:$PATH" WATCH_BRIDGE_INV_TTL=0 CLAUDE_CONFIG_DIR="$reg3" bash "$WATCHER" --sessions 2>/dev/null)"
  assert_eq "--sessions: one pass over the registry keeps every rule of the per-file loop" \
    "$(printf '%s\n' 'app|Upper Backslash|4242|shell|/repos/app' 'mail|?|4242|?|/repos/mail' '-|Outside|4242|shell|/repos/elsewhere')" \
    "$sx3"

  CLAUDE_CONFIG_DIR="$reg" bash "$WATCHER" --status >/dev/null 2>&1
  assert_eq "--status still exits 0 with the coverage check in place" "0" "$?"
  unset SESSION_BRIDGE_DIR
}

# --------------------------------------------------------------------------

# --------------------------------------------------------------------------
# the id against the working directory
# --------------------------------------------------------------------------
# The failure this guards against is invisible from every angle but this one:
# a session in a second checkout arms under the main checkout's id, its arm
# steps aside because that id is already served, and `--status` reports the id
# as delivering while the session gets nothing.

test_checkout() {
  local b out here
  head_ "watcher: id against working directory"
  b="$(new_bridge)"; export SESSION_BRIDGE_DIR="$b"; check_safety
  export WATCH_BRIDGE_SETTLE=0
  here="$TMPROOT/wt.$RANDOM"
  mkdir -p "$here/repos/app" "$here/repos/app-bgd" "$here/repos/app-product" "$here/elsewhere"
  write_readme "$b" "$here"  # app-product before app — the ordering that matters

  # A directory registered for the id: silent.
  out="$(cd "$here/repos/app" && SESSION_BRIDGE_DIR="$b" bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q 'SUSPECT'; then
    bad "no note when the id matches its registered directory" "$out"
  else ok "no note when the id matches its registered directory"; fi

  # A subdirectory of it: still silent.
  mkdir -p "$here/repos/app/src/deep"
  out="$(cd "$here/repos/app/src/deep" && SESSION_BRIDGE_DIR="$b" bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q 'SUSPECT'; then
    bad "no note from a subdirectory of the registered path" "$out"
  else ok "no note from a subdirectory of the registered path"; fi

  # The incident: a sibling checkout whose name merely starts with the id.
  out="$(cd "$here/repos/app-bgd" && SESSION_BRIDGE_DIR="$b" bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q "^SUSPECT: id 'app'"; then
    ok "a sibling checkout starting with the id is flagged"
  else bad "a sibling checkout starting with the id is flagged" "$out"; fi
  if printf '%s\n' "$out" | grep -q "mean 'app-bgd'"; then
    ok "the note proposes the directory name as the likely id"
  else bad "the note proposes the directory name as the likely id" "$out"; fi

  # The note must come BEFORE the thread list, or it is read too late.
  post_state "$b" 001-test 100-a other app OPEN
  out="$(cd "$here/repos/app-bgd" && SESSION_BRIDGE_DIR="$b" bash "$WATCHER" --fold app 2>/dev/null)"
  if [[ "$(printf '%s\n' "$out" | grep -n 'SUSPECT' | head -1 | cut -d: -f1)" \
        -lt "$(printf '%s\n' "$out" | grep -n '^THREAD' | head -1 | cut -d: -f1)" ]]; then
    ok "the note is printed above the thread list"
  else bad "the note is printed above the thread list" "$out"; fi

  # A directory registered for ANOTHER participant: name that participant.
  out="$(cd "$here/repos/app-product" && SESSION_BRIDGE_DIR="$b" bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q "maps it to 'app-product'"; then
    ok "a directory owned by another participant names that participant"
  else bad "a directory owned by another participant names that participant" "$out"; fi

  # An id that is not in the table at all: no statement.
  out="$(cd "$here/elsewhere" && SESSION_BRIDGE_DIR="$b" bash "$WATCHER" --fold not-a-participant 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q 'SUSPECT'; then
    bad "an unregistered id produces no statement" "$out"
  else ok "an unregistered id produces no statement"; fi

  # .session-id wins over the table and is checked in both halves.
  printf 'app\n%s\n' "$here/elsewhere" > "$here/elsewhere/.session-id"
  out="$(cd "$here/elsewhere" && SESSION_BRIDGE_DIR="$b" bash "$WATCHER" --fold mail 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q "says 'app'"; then
    ok ".session-id naming a different id is flagged"
  else bad ".session-id naming a different id is flagged" "$out"; fi

  printf 'app\n%s\n' "$here/repos/app" > "$here/elsewhere/.session-id"
  out="$(cd "$here/elsewhere" && SESSION_BRIDGE_DIR="$b" bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q 'copied working tree'; then
    ok ".session-id issued for another tree is flagged (the copy case)"
  else bad ".session-id issued for another tree is flagged (the copy case)" "$out"; fi

  printf 'app\n%s\n' "$here/elsewhere" > "$here/elsewhere/.session-id"
  out="$(cd "$here/elsewhere" && SESSION_BRIDGE_DIR="$b" bash "$WATCHER" --fold app 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q 'SUSPECT'; then
    bad "a consistent .session-id silences the table check" "$out"
  else ok "a consistent .session-id silences the table check"; fi

  # Standing INSIDE the bridge the check has no basis -- the working directory is not a
  # project tree at all. It used to fire there and send the reader off to have a `msgs`
  # folder added to the participant table: work created for a third party who cannot
  # resolve it. And it hits exactly the timestamp repairs, which are done in `msgs/`.
  out="$(cd "$b/threads/001-test/msgs" && SESSION_BRIDGE_DIR="$b" bash "$WATCHER" --fold app 2>&1)"
  if printf '%s\n' "$out" | grep -q 'SUSPECT'; then
    bad "inside the bridge the id check stays quiet" "$out"
  else ok "inside the bridge the id check stays quiet"; fi
  if printf '%s\n' "$out" | grep -q 'you are inside the bridge'; then
    ok "... and says why instead of staying silent"
  else bad "... and says why instead of staying silent" "$out"; fi
  if printf '%s\n' "$out" | grep -qi 'participant table'; then
    bad "... and sends nobody to the registry for a msgs folder" "$out"
  else ok "... and sends nobody to the registry for a msgs folder"; fi

  unset WATCH_BRIDGE_SETTLE SESSION_BRIDGE_DIR
}

# --------------------------------------------------------------------------
# launcher
# --------------------------------------------------------------------------

test_launcher() {
  head_ "launcher: is a session already running? (registry, exact match, live pid only)"
  local cfg="$TMPROOT/cfg.$RANDOM"; mkdir -p "$cfg/sessions"
  reg() { # $1=file $2=pid ('' = no pid field) $3=cwd tail under D:\work $4=name
    if [[ -n "$2" ]]; then
      printf '{"pid":%s,"cwd":"D:\\\\work\\\\%s","name":"%s","status":"idle"}' "$2" "$3" "$4"
    else
      printf '{"cwd":"D:\\\\work\\\\%s","name":"%s","status":"idle"}' "$3" "$4"
    fi > "$cfg/sessions/$1.json"
  }
  reg dead  4242 deadproj deadproj      # pid not alive: a leftover from a reboot
  reg live  1717 liveproj liveproj      # alive
  reg nopid ''   nopid    nopid         # no pid field at all
  reg pfx   1717 app      appx          # prefix traps: cwd D:\work\app, name appx
  local out
  run() { # $1=name $2=dir [$3=CC_LIVE_PIDS override] [$4=config dir override]
    ( export CLAUDE_CONFIG_DIR="${4-$cfg}" CC_LIVE_PIDS="${3-1717}"
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      cc_session_running "$1" "$2" && echo running || echo not )
  }
  assert_eq "a live entry matched by name counts as running"        "running" "$(run liveproj /d/work/liveproj)"
  assert_eq "a live entry matched by cwd alone counts as running"    "running" "$(run other /d/work/liveproj)"
  assert_eq "a dead pid is a leftover and does not count"            "not"     "$(run deadproj /d/work/deadproj)"
  assert_eq "an entry without a pid field does not count"            "not"     "$(run nopid /d/work/nopid)"
  assert_eq "cwd is matched whole: app does not cover app-product"   "not"     "$(run app /d/work/app-product)"
  assert_eq "name is matched whole: app does not cover appx"         "not"     "$(run app /d/work/somewhere)"
  assert_eq "after a reboot (no claude alive) nothing counts"        "not"     "$(run liveproj /d/work/liveproj '')"
  assert_eq "the injected pid list decides, not the file"            "running" "$(run deadproj /d/work/deadproj 4242)"
  assert_eq "no registry at all -> not running (start proceeds)"     "not"     "$(run liveproj /d/work/liveproj 1717 "$TMPROOT/none.$RANDOM")"

  # WHO blocks is named, not just THAT something does. Real case: a desktop-app chat opened
  # in the project folder, under a name of its own, held the lock -- "already running" with
  # no terminal window in sight read as a false alarm.
  printf '{"pid":2323,"cwd":"D:\\\\work\\\\deskproj","name":"Folder comparison deskproj","entrypoint":"claude-desktop","startedAt":1797184289726}' \
    > "$cfg/sessions/desk.json"
  who() { # $1=name $2=dir [$3 $4 = a second query in the same shell] -> CC_RUNNING_WHO, time masked
    ( export CLAUDE_CONFIG_DIR="$cfg" CC_LIVE_PIDS=$'1717\n2323'
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      cc_session_running "$1" "$2"
      [[ -n "${3:-}" ]] && cc_session_running "$3" "$4"
      printf '%s' "$CC_RUNNING_WHO" | sed -E 's/, since [0-9-]+ [0-9:]+/, since T/' )
  }
  assert_eq "the blocker is named: label, origin, pid, start, reason" \
    'session "Folder comparison deskproj" (desktop app, pid 2323, since T), same folder' \
    "$(who deskproj /d/work/deskproj)"
  assert_eq "an entry without entrypoint and start still names name and pid" \
    'session "liveproj" (pid 1717), same name' "$(who liveproj /d/work/elsewhere)"
  assert_eq "no match leaves it empty"                               "" "$(who other /d/work/none)"
  assert_eq "a miss after a hit clears the previous answer"          "" "$(who liveproj /d/work/liveproj other /d/work/none)"
  local existing="$TMPROOT/blk.$RANDOM"; mkdir -p "$existing"
  assert_eq "cc_launch prints the blocker next to [running]" "1" \
    "$( ( export CLAUDE_CONFIG_DIR="$cfg" CC_LIVE_PIDS=1717 CC_NO_PULL=1 CC_FORCE=0
          # shellcheck source=/dev/null
          source "$ROOT/launcher/_lib.sh"
          cc_launch "liveproj|$existing" 2>&1 >/dev/null ) | grep -c 'Blocked by session "liveproj" (pid 1717), same name' )"
}

# --------------------------------------------------------------------------
# launcher: resume only when there is something to resume
# --------------------------------------------------------------------------

test_resume() {
  head_ "launcher: --continue only with a transcript, --fresh, and the session name"
  local cfg="$TMPROOT/rscfg.$RANDOM" bin="$TMPROOT/rsbin.$RANDOM"
  local withtx="$TMPROOT/rswith.$RANDOM" without="$TMPROOT/rswithout.$RANDOM"
  mkdir -p "$cfg/sessions" "$bin" "$withtx" "$without"
  mkdir -p "$cfg/projects/$(slug_of "$withtx")"
  : > "$cfg/projects/$(slug_of "$withtx")/session.jsonl"

  has() { # $1 = directory -> yes/no
    ( export CLAUDE_CONFIG_DIR="$cfg"
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      cc_has_transcript "$1" && echo yes || echo no )
  }
  assert_eq "a directory holding a .jsonl is resumable"     "yes" "$(has "$withtx")"
  assert_eq "a directory without one is not"                "no"  "$(has "$without")"
  assert_eq "a directory that does not exist is not"        "no"  "$(has "$TMPROOT/rsgone.$RANDOM")"

  # What cc_launch really puts on the command line. mintty is replaced by a stub on PATH;
  # `wait` inside the subshell makes the background start deterministic -- without it this
  # would be a race and the test would pass or fail by timing.
  cat > "$bin/mintty" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$MINTTY_LOG"
STUB
  chmod +x "$bin/mintty"

  launch() { # $1 = directory [$2 = CC_FRESH] -> the command line mintty was called with
    local log="$TMPROOT/rslog.$RANDOM"
    ( export CLAUDE_CONFIG_DIR="$cfg" PATH="$bin:$PATH" MINTTY_LOG="$log"
      export CC_LIVE_PIDS='' CC_NO_PULL=1 CC_FRESH="${2:-0}" CC_FORCE=0
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      cc_launch "proj|$1" >/dev/null 2>&1
      wait )
    cat "$log" 2>/dev/null
  }
  # `--` before the pattern: it starts with a dash, and grep would read it as an option.
  assert_eq "a resumable directory is started with --continue" "1" "$(launch "$withtx"   | grep -c -- '--continue')"
  assert_eq "no transcript -> --continue is left out"          "0" "$(launch "$without"  | grep -c -- '--continue')"
  assert_eq "--fresh drops it even with a transcript"          "0" "$(launch "$withtx" 1 | grep -c -- '--continue')"
  # Not cosmetic: cc_session_running compares the registry `name` field, and without
  # --name that comparison can never match -- only the cwd branch would carry the guard.
  assert_eq "the session is always given its config name"      "1" "$(launch "$without"  | grep -c -- '--name "proj"')"
  # The check must be able to go red, or it guards nothing: a stub that records nothing
  # must not look like a pass.
  assert_eq "an empty recording is not mistaken for a match"   "0" "$(printf '' | grep -c -- '--continue')"
}

# --------------------------------------------------------------------------
# launcher: pull before the start
# --------------------------------------------------------------------------

test_pull() {
  head_ "launcher: pull from 'vps' before the start (fast-forward only, never fatal)"
  local root="$TMPROOT/pull.$RANDOM"; mkdir -p "$root"
  local G="git -c user.name=t -c user.email=t@t -c init.defaultBranch=main"
  $G init -q --bare "$root/bare.git"   # $G: the bare HEAD must name the same default branch
  $G init -q "$root/a"
  ( cd "$root/a" && echo one > f && $G add f && $G commit -qm one && git remote add vps "$root/bare.git" && git push -q vps HEAD:main )
  git clone -q "$root/bare.git" "$root/b"; ( cd "$root/b" && git remote rename origin vps )
  ( cd "$root/a" && echo two > f && $G commit -qam two && git push -q vps HEAD:main )
  pull() { # $1=dir [$2=CC_NO_PULL] [$3=CC_PULL_REMOTE] -> stderr lines + "rc=N"
    ( export CC_NO_PULL="${2:-0}" CC_PULL_REMOTE="${3:-}"
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      cc_pull_before_start proj "$1" 2>&1; echo "rc=$?" )
  }
  local out
  out="$(pull "$root/b")"
  assert_eq "a fast-forward pull catches up" "two" "$(cat "$root/b/f")"
  if printf '%s\n' "$out" | grep -q 'caught up'; then ok "... and says so"; else bad "... and says so" "$out"; fi
  out="$(pull "$root/b")"
  if printf '%s\n' "$out" | grep -q '^\[pull\]'; then bad "nothing to pull -> silent" "$out"; else ok "nothing to pull -> silent"; fi
  # local changes in the way: reported, not fatal, tree untouched
  ( cd "$root/a" && echo three > f && $G commit -qam three && git push -q vps HEAD:main )
  echo local > "$root/b/f"
  out="$(pull "$root/b")"
  assert_eq "a pull that would overwrite local changes leaves the tree alone" "local" "$(cat "$root/b/f")"
  if printf '%s\n' "$out" | grep -q 'NOT pulled'; then ok "... and reports it"; else bad "... and reports it" "$out"; fi
  if printf '%s\n' "$out" | grep -q '^rc=0$'; then ok "... and returns 0 (the pull never decides about the start)"; else bad "... and returns 0" "$out"; fi
  git -C "$root/b" checkout -q -- f
  out="$(pull "$root/b" 1)"
  assert_eq "CC_NO_PULL=1 skips the pull" "two" "$(cat "$root/b/f")"
  assert_eq "... silently" "rc=0" "$out"
  # a clone with an upstream but no CC_PULL_REMOTE: the upstream is used
  git clone -q "$root/bare.git" "$root/c"
  ( cd "$root/a" && echo four > f && $G commit -qam four && git push -q vps HEAD:main )
  pull "$root/c" >/dev/null
  assert_eq "without CC_PULL_REMOTE the upstream is used" "four" "$(cat "$root/c/f")"
  # CC_PULL_REMOTE wins where it exists, and is ignored where it does not
  ( cd "$root/a" && echo five > f && $G commit -qam five && git push -q vps HEAD:main )
  pull "$root/b" 0 vps >/dev/null
  assert_eq "CC_PULL_REMOTE names the remote to use" "five" "$(cat "$root/b/f")"
  ( cd "$root/a" && echo six > f && $G commit -qam six && git push -q vps HEAD:main )
  pull "$root/c" 0 nosuch >/dev/null
  assert_eq "an unknown CC_PULL_REMOTE falls back to the upstream" "six" "$(cat "$root/c/f")"
  # neither: said, not pulled
  $G init -q "$root/d"; ( cd "$root/d" && echo x > f && $G add f && $G commit -qm x )
  out="$(pull "$root/d")"
  if printf '%s\n' "$out" | grep -q 'no upstream'; then ok "no upstream and no CC_PULL_REMOTE -> said, not pulled"; else bad "no upstream and no CC_PULL_REMOTE -> said, not pulled" "$out"; fi
  # not a repo: silent
  mkdir -p "$root/e"
  assert_eq "not a repo -> silent, rc 0" "rc=0" "$(pull "$root/e")"
}

# --------------------------------------------------------------------------
# launcher: the autostart selection is local
# --------------------------------------------------------------------------

# A copy of the launcher scripts in a scratch directory: _lib.sh derives CC_SCRIPT_DIR from
# its own location, so the config, the selection file and the scripts have to sit together.
# The mintty call is REPLACED IN THE COPY rather than stubbed on PATH -- `bash -lc` re-reads
# the profile and resets PATH, so a PATH stub does not reach a child login shell; a test
# relying on it once opened thirteen real windows. The copy is checked afterwards: if a
# real `mintty` call survived the rewrite, the test refuses to run.
launcher_copy() { # $1 = target dir -> writes _lib.sh + start-cc-sessions.sh + start-one.sh + a mintty stub
  local d="$1"
  mkdir -p "$d/bin"
  cp "$ROOT/launcher/_lib.sh" "$ROOT/launcher/start-cc-sessions.sh" "$ROOT/launcher/start-one.sh" "$d/"
  # link-commands.sh travels with the copy: cc_check_commands only prints its "not linked"
  # line when the tool is actually next to it, so without this the line is untestable.
  cp "$ROOT/launcher/link-commands.sh" "$d/" 2>/dev/null || true
  sed -i 's|^  mintty -o ConfirmExit=no|  "$CC_TEST_MINTTY" -o ConfirmExit=no|' "$d/_lib.sh"
  grep -q 'CC_TEST_MINTTY' "$d/_lib.sh" || { echo "REFUSING: mintty call not replaced in the copy" >&2; exit 2; }
  grep -q '^  mintty ' "$d/_lib.sh" && { echo "REFUSING: a real mintty call is left in the copy" >&2; exit 2; }
  # The stub records the project name (after --Title) and the WHOLE command line: only
  # the latter can show whether a text reached the start prompt.
  cat > "$d/bin/mintty-stub" <<'STUB'
#!/usr/bin/env bash
prev=""; for a in "$@"; do [[ "$prev" == "--Title" ]] && echo "$a" >> "$CC_TEST_MARKER"; prev="$a"; done
printf '%s\n' "$*" >> "$CC_TEST_MARKER.args"
exit 0
STUB
  chmod +x "$d/bin/mintty-stub"
  # The manager stub records that the fleet start wanted to open the session manager
  # (the fallback without a local selection). Without CC_TEST_MANAGER the real
  # cc_open_manager would try cmd.exe -- never in a test.
  printf '#!/usr/bin/env bash\necho MANAGER >> "$CC_TEST_MARKER.mgr"\n' > "$d/bin/manager-stub"
  chmod +x "$d/bin/manager-stub"
}

# fleet_start — runs the copied start-cc-sessions.sh and waits for the stub to have
# recorded $2 starts. cc_launch backgrounds the window and the starter disowns it, so
# the stub outlives the script; waiting on the CONDITION rather than a clock keeps the
# test deterministic.
fleet_start() { # $1 = launcher copy dir, $2 = expected starts, $3 = marker, [$4 = extra env]
  : > "$3"; : > "$3.args"
  ( export CC_TEST_MINTTY="$1/bin/mintty-stub" CC_TEST_MANAGER="$1/bin/manager-stub" CC_TEST_MARKER="$3" HOSTNAME=testhost
    export CC_NO_PULL=1 CC_LIVE_PIDS='' CLAUDE_CONFIG_DIR="$1/profile"
    [[ -n "${4:-}" ]] && export "$4"
    cd "$1" && bash ./start-cc-sessions.sh >"$1/out.txt" 2>&1 </dev/null )
  FLEET_RC=$?
  local i=0
  while [[ "$(wc -l < "$3")" -lt "$2" && $i -lt 100 ]]; do sleep 0.05; i=$((i+1)); done
  return 0
}

test_autostart() {
  head_ "launcher: the autostart selection is local; the config is only the list"
  local W="$TMPROOT/as.$RANDOM"; mkdir -p "$W/profile/sessions" "$W/p/alpha" "$W/p/beta" "$W/p/gamma" "$W/p/delta"
  launcher_copy "$W"
  cat > "$W/projects.testhost.conf" <<CONF
# header comment
projects=(
  "alpha|$W/p/alpha|--add-dir \"/x y\""
  "beta|$W/p/beta"
  "gamma|$W/p/gamma||instructions=g"
  "delta|$W/p/delta"
)
CONF
  local cfg="$W/projects.testhost.conf" sel="$W/autostart.testhost.local"

  lib() { # runs a snippet with the copied _lib.sh sourced
    ( export HOSTNAME=testhost CC_TEST_MANAGER="$W/bin/manager-stub" CC_TEST_MARKER="$W/lib"
      # shellcheck source=/dev/null
      source "$W/_lib.sh"; eval "$1" )
  }
  assert_eq "cc_resolve_autostart derives the local file from the config name" "$sel" "$(lib "cc_resolve_autostart '$cfg'")"

  local all; all="$(lib "cc_all_entries '$cfg' 2>/dev/null")"
  assert_eq "cc_all_entries sees every entry, in file order" \
    "alpha beta gamma delta" "$(printf '%s\n' "$all" | cut -d'|' -f1 | paste -sd' ' -)"
  assert_eq "... with the extra args intact"   "alpha|$W/p/alpha|--add-dir \"/x y\"" "$(printf '%s\n' "$all" | sed -n 1p)"
  assert_eq "... and the fourth field intact"  "gamma|$W/p/gamma||instructions=g"    "$(printf '%s\n' "$all" | sed -n 3p)"
  assert_eq "... which is exactly what sourcing the array gives (the parser cannot drift)" \
    "$(lib "projects=(); source '$cfg'; printf '%s\n' \"\${projects[@]}\"")" "$all"
  assert_eq "... and a clean config produces no warning" "" "$(lib "cc_all_entries '$cfg' 2>&1 >/dev/null")"

  # --- no local file: a state of its own, no seeding ------------------------------
  [[ -f "$sel" ]] && bad "no selection file before the first run" || ok "no selection file before the first run"
  lib "cc_autostart_names '$cfg' >/dev/null 2>&1"
  assert_eq "cc_autostart_names without the file returns 3 (not 'empty selection')" "3" "$?"
  [[ -f "$sel" ]] && bad "... and does NOT create the file (no seed left)" || ok "... and does NOT create the file (no seed left)"

  fleet_start "$W" 0 "$W/m0"
  [[ -s "$W/m0" ]] && bad "the fleet start without a selection file starts nothing" "$(cat "$W/m0")" || ok "the fleet start without a selection file starts nothing"
  if grep -q 'no autostart selection on this machine' "$W/out.txt"; then ok "... and says so loudly"; else bad "... and says so loudly" "$(cat "$W/out.txt")"; fi
  assert_eq "... and opens the session manager (once)" "1" "$(grep -c MANAGER "$W/m0.mgr" 2>/dev/null || echo 0)"
  [[ -f "$sel" ]] && bad "... without creating the file" || ok "... without creating the file"
  [[ "$FLEET_RC" -ne 0 ]] && ok "... with a non-zero exit, so the starter console stays open" || bad "... with a non-zero exit" "rc=$FLEET_RC"

  # --- the local file is the selection -------------------------------------------
  local before; before="$(md5sum < "$cfg")"
  printf 'alpha\ngamma\r\n\n# just a comment\n   \n' > "$sel"
  assert_eq "names in the local file are selected (CRLF, blanks and comments tolerated)" \
    "alpha gamma" "$(lib "cc_autostart_names '$cfg' 2>/dev/null" | paste -sd' ' -)"
  assert_eq "... and the config is untouched" "$before" "$(md5sum < "$cfg")"

  fleet_start "$W" 2 "$W/m1"
  assert_eq "the fleet start starts exactly the selection"  "alpha gamma" "$(sort "$W/m1" | paste -sd' ' -)"
  [[ -f "$W/m1.mgr" ]] && bad "... and does not open the manager" || ok "... and does not open the manager"
  assert_eq "... and the summary names the selection" "1" "$(grep -c 'selection: 2 of 4' "$W/out.txt")"

  printf 'beta\n' >> "$sel"
  fleet_start "$W" 3 "$W/m2"
  assert_eq "a name added to the selection starts too, in FILE order" "alpha beta gamma" "$(paste -sd' ' - < "$W/m2")"

  : > "$sel"
  fleet_start "$W" 0 "$W/m3"
  [[ -s "$W/m3" ]] && bad "an empty selection starts nothing" "$(cat "$W/m3")" || ok "an empty selection starts nothing"
  if grep -q 'no project is selected' "$W/out.txt"; then ok "... and says so loudly"; else bad "... and says so loudly" "$(cat "$W/out.txt")"; fi
  [[ -f "$W/m3.mgr" ]] && bad "... an EMPTY selection is not a MISSING one: no manager" || ok "... an EMPTY selection is not a MISSING one: no manager"
  [[ "$FLEET_RC" -ne 0 ]] && ok "... with a non-zero exit, so the starter console stays open" || bad "... with a non-zero exit" "rc=$FLEET_RC"

  # --- a stale #off line: reported, never read, never swallowed ------------------
  # To bash the line is a comment; the entry would vanish silently from every reader.
  printf '  #off "omega|%s/p/omega"\n)\n' "$W" > "$W/tail"; sed -i '$d' "$cfg"; cat "$W/tail" >> "$cfg"
  assert_eq "cc_stale_off_lines names the stale entry" "omega" "$(lib "cc_stale_off_lines '$cfg'")"
  assert_eq "cc_all_entries does not read it" "alpha beta gamma delta" "$(lib "cc_all_entries '$cfg' 2>/dev/null" | cut -d'|' -f1 | paste -sd' ' -)"
  if lib "cc_all_entries '$cfg' 2>&1 >/dev/null" | grep -q "stale '#off' line(s) in projects.testhost.conf: omega"; then
    ok "... but warns and names it"; else bad "... but warns and names it"; fi
  local one; one="$(cd "$W" && HOSTNAME=testhost CC_NO_PULL=1 bash ./start-one.sh omega 2>&1)"; local rc=$?
  assert_eq "start-one.sh refuses a name that only stands in a stale line (exit 1)" "1" "$rc"
  if printf '%s\n' "$one" | grep -q "only stands in a stale '#off' line"; then ok "... and says why"; else bad "... and says why" "$one"; fi
  one="$(cd "$W" && HOSTNAME=testhost CC_NO_PULL=1 bash ./start-one.sh nowhere 2>&1)"; rc=$?
  assert_eq "start-one.sh on an unknown name: exit 1" "1" "$rc"
  if printf '%s\n' "$one" | grep -q "not found in projects.testhost.conf"; then ok "... with the plain not-found message"; else bad "... with the plain not-found message" "$one"; fi
  printf 'alpha\n' > "$sel"
  fleet_start "$W" 1 "$W/m4"
  if grep -q "stale '#off'" "$W/out.txt"; then ok "the fleet start reports the stale line too"; else bad "the fleet start reports the stale line too" "$(cat "$W/out.txt")"; fi
  assert_eq "... and still starts the selection" "alpha" "$(paste -sd' ' - < "$W/m4")"
  if grep -q '#off' "$cfg"; then ok "... and never rewrites the config"; else bad "... and never rewrites the config"; fi

  # The .gitignore keeps the selection out of the repository -- an ignore rule that
  # silently does nothing looks exactly like one that works, so ask git.
  if git -C "$ROOT" check-ignore -q launcher/autostart.testhost.local 2>/dev/null; then
    ok "launcher/autostart.<host>.local is ignored by git"
  else bad "launcher/autostart.<host>.local is ignored by git"; fi
}

# --------------------------------------------------------------------------
# launcher: --add-dir repos are pulled too
# --------------------------------------------------------------------------

test_addedrepos() {
  head_ "launcher: directories passed with --add-dir are pulled before the start"
  local root="$TMPROOT/ar.$RANDOM"; mkdir -p "$root/plain" "$root/with space"
  local G="git -c user.name=t -c user.email=t@t -c init.defaultBranch=main"
  $G init -q --bare "$root/bare.git"
  $G init -q "$root/author"
  ( cd "$root/author" && echo v1 > f && $G add f && $G commit -qm v1 && git remote add origin "$root/bare.git" && git push -q origin HEAD:main )
  git clone -q "$root/bare.git" "$root/sibling"
  ( cd "$root/author" && echo v2 > f && $G commit -qam v2 && git push -q origin HEAD:main )

  behind() { git -C "$1" fetch -q origin 2>/dev/null; git -C "$1" rev-list --count HEAD..origin/main 2>/dev/null; }
  added() { # $1 = extra field [$2 = CC_NO_PULL] -> stderr + rc
    ( export CC_NO_PULL="${2:-0}"
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      cc_pull_added_repos proj "$1" 2>&1; echo "rc=$?" )
  }
  assert_eq "fixture: the sibling repo is one commit behind" "1" "$(behind "$root/sibling")"

  local out; out="$(added "--add-dir $root/sibling")"
  assert_eq "--add-dir on a repo: it is pulled"           "0"  "$(behind "$root/sibling")"
  assert_eq "... and the file is current"                 "v2" "$(cat "$root/sibling/f")"
  if printf '%s\n' "$out" | grep -q 'proj:sibling.*caught up'; then ok "... reported under the project name and the repo"; else bad "... reported under the project name and the repo" "$out"; fi

  assert_eq "--add-dir on a plain folder: silent, rc 0" "rc=0" "$(added "--add-dir $root/plain")"
  assert_eq "a quoted path with a space is split correctly" "rc=0" "$(added "--add-dir \"$root/with space\"")"

  git -C "$root/sibling" reset -q --hard HEAD~1
  added "--add-dir \"$root/with space\" --add-dir $root/sibling --add-dir $root/plain" >/dev/null
  assert_eq "several --add-dir, mixed: the repo among them is caught" "0" "$(behind "$root/sibling")"

  git -C "$root/sibling" reset -q --hard HEAD~1
  assert_eq "CC_NO_PULL=1: silent"        "rc=0" "$(added "--add-dir $root/sibling" 1)"
  assert_eq "... and nothing pulled"       "1"    "$(behind "$root/sibling")"

  assert_eq "no extra field: silent, rc 0" "rc=0" "$(added "")"
  # A syntax error inside `eval` tears down the enclosing shell before `|| return 0` can
  # act -- called directly the function returned 0, in a command substitution 1. The
  # check therefore has to run in $( ), or it tests nothing.
  assert_eq "a broken extra field (unbalanced quote): silent, rc 0" "rc=0" "$(added '--add-dir "unbalanced')"

  git -C "$root/sibling" reset -q --hard HEAD~1 2>/dev/null || true
  added "--add-dir=$root/sibling" >/dev/null
  assert_eq "the --add-dir=<path> form is caught too" "0" "$(behind "$root/sibling")"

  # Through cc_launch: the function is only worth anything if the launcher calls it. A
  # mutation that drops the call leaves every direct test above green.
  local W="$TMPROOT/are.$RANDOM"; mkdir -p "$W/profile/sessions" "$W/p/alpha"
  launcher_copy "$W"
  cat > "$W/projects.testhost.conf" <<CONF
projects=(
  "alpha|$W/p/alpha|--add-dir $root/sibling"
)
CONF
  printf 'alpha\n' > "$W/autostart.testhost.local"   # the selection is local, no seed any more
  git -C "$root/sibling" reset -q --hard HEAD~1
  assert_eq "fixture: behind again" "1" "$(behind "$root/sibling")"
  ( export CC_TEST_MINTTY="$W/bin/mintty-stub" CC_TEST_MANAGER="$W/bin/manager-stub" CC_TEST_MARKER="$W/m" HOSTNAME=testhost
    export CC_LIVE_PIDS='' CLAUDE_CONFIG_DIR="$W/profile"
    cd "$W" && bash ./start-cc-sessions.sh >"$W/out.txt" 2>&1 </dev/null )
  assert_eq "cc_launch pulls the --add-dir repo before the start" "0" "$(behind "$root/sibling")"
  if grep -q 'alpha:sibling.*caught up' "$W/out.txt"; then ok "... and the start log says so"; else bad "... and the start log says so" "$(cat "$W/out.txt")"; fi
}

# --------------------------------------------------------------------------
# launcher: instructions kept outside the project repo
# --------------------------------------------------------------------------

# A real repo pair (bare + author + clone), because the whole point is the HISTORY: the
# baseline asks whether the working-tree file matches any version the clone has ever seen.
instructions_fixture() { # $1 = root -> author clone at $1/author, launcher clone at $1/clone
  local r="$1" G="git -c user.name=t -c user.email=t@t -c init.defaultBranch=main"
  mkdir -p "$r"
  $G init -q --bare "$r/bare.git"
  git clone -q "$r/bare.git" "$r/author" 2>/dev/null
  mkdir -p "$r/author/proj"; printf 'INSTRUCTIONS v1\n' > "$r/author/proj/CLAUDE.md"
  ( cd "$r/author" && $G add -A && $G commit -qm v1 && git push -q origin HEAD:main )
  git clone -q "$r/bare.git" "$r/clone" 2>/dev/null
}
instructions_publish() { # $1 = root $2 = content -> new version in author, pushed, clone caught up
  local r="$1" G="git -c user.name=t -c user.email=t@t"
  printf '%s\n' "$2" > "$r/author/proj/CLAUDE.md"
  ( cd "$r/author" && $G commit -qam next && git push -q origin HEAD:main )
  git -C "$r/clone" pull -q --ff-only origin main
}
instructions_conflict() { # $1 = clone -> leaves proj/CLAUDE.md in a merge conflict
  local c="$1" G="git -c user.name=t -c user.email=t@t"
  git -C "$c" checkout -q -b local
  printf 'LOCAL\n' > "$c/proj/CLAUDE.md"; ( cd "$c" && $G commit -qam local )
  git -C "$c" checkout -q main
  printf 'OTHER\n' > "$c/proj/CLAUDE.md"; ( cd "$c" && $G commit -qam other )
  # `merge` wants a committer identity BEFORE it finds the conflict -- without one it dies
  # with "Committer identity unknown" and leaves no conflict behind. A developer's global
  # gitconfig hides that; CI has none, and 17 cases went red there.
  ( cd "$c" && $G merge local >/dev/null 2>&1 ) || true
}

test_instructions() {
  head_ "launcher: instructions from a clone -- baseline from the history, conflict becomes a task"
  local r="$TMPROOT/in.$RANDOM"; instructions_fixture "$r"; mkdir -p "$r/tree"
  ins() { # $1 = key -> stderr + rc, against $r/tree
    ( export CC_INSTRUCTIONS_DIR="$r/clone" CC_NO_PULL=1
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      cc_instructions_before_start proj "$r/tree" "$1" 2>&1; echo "rc=$?" )
  }
  local out
  out="$(ins proj)"
  if printf '%s\n' "$out" | grep -q 'copied in'; then ok "file missing in the tree -> copied in"; else bad "file missing in the tree -> copied in" "$out"; fi
  assert_eq "... with the clone's content"  "INSTRUCTIONS v1" "$(cat "$r/tree/CLAUDE.md")"
  assert_eq "there and equal -> silent, rc 0" "rc=0" "$(ins proj)"

  # THE case: merely outdated is caught up, not reported as a conflict.
  instructions_publish "$r" "INSTRUCTIONS v2"
  out="$(ins proj)"
  if printf '%s\n' "$out" | grep -q 'caught up'; then ok "merely outdated -> caught up"; else bad "merely outdated -> caught up" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'differ'; then bad "... and NOT reported as a conflict" "$out"; else ok "... and NOT reported as a conflict"; fi
  assert_eq "... the tree is on v2" "INSTRUCTIONS v2" "$(cat "$r/tree/CLAUDE.md")"

  # Real divergence: the tree holds something the history has never seen.
  printf 'CHANGED LOCALLY, never committed\n' > "$r/tree/CLAUDE.md"
  instructions_publish "$r" "INSTRUCTIONS v3"
  out="$(ins proj)"
  if printf '%s\n' "$out" | grep -q 'NO version of the history'; then ok "a local change the history does not know -> reported"; else bad "a local change the history does not know -> reported" "$out"; fi
  assert_eq "... and the tree is left alone" "CHANGED LOCALLY, never committed" "$(cat "$r/tree/CLAUDE.md")"
  if printf '%s\n' "$out" | grep -q '^rc=0$'; then ok "... rc 0: the start goes on"; else bad "... rc 0" "$out"; fi

  # An OLD version still counts as known -- the history, not just HEAD~1.
  printf 'INSTRUCTIONS v1\n' > "$r/tree/CLAUDE.md"
  out="$(ins proj)"
  if printf '%s\n' "$out" | grep -q 'caught up'; then ok "an older version from the history is caught up too"; else bad "an older version from the history is caught up too" "$out"; fi
  assert_eq "... to the current one" "INSTRUCTIONS v3" "$(cat "$r/tree/CLAUDE.md")"

  out="$(ins nosuchkey)"
  if printf '%s\n' "$out" | grep -q 'is not in the clone'; then ok "an unknown key is reported, the start goes on"; else bad "an unknown key is reported, the start goes on" "$out"; fi
  assert_eq "no key at all -> silent, rc 0" "rc=0" "$(ins "")"
  assert_eq "CC_NO_INSTRUCTIONS=1 -> silent, rc 0" "rc=0" "$( ( export CC_INSTRUCTIONS_DIR="$r/clone" CC_NO_INSTRUCTIONS=1
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"; cc_instructions_before_start proj "$r/tree" proj 2>&1; echo "rc=$?" ) )"
  out="$( ( export CC_INSTRUCTIONS_DIR="$r/nowhere"
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"; cc_instructions_before_start proj "$r/tree" proj 2>&1; echo "rc=$?" ) )"
  if printf '%s\n' "$out" | grep -q 'no clone under'; then ok "no clone -> said, the start goes on"; else bad "no clone -> said" "$out"; fi

  # Merge conflict in the clone: nothing copied, the start goes on, and the SESSION gets
  # the task. NOT in $( ) -- that would be a subshell and CC_INSTRUCTIONS_NOTE would never
  # reach the caller; cc_launch calls the function directly for the same reason.
  instructions_conflict "$r/clone"
  [[ -n "$(git -C "$r/clone" ls-files -u)" ]] && ok "fixture: the clone is in a merge conflict" || bad "fixture: the clone is in a merge conflict"
  cp "$r/tree/CLAUDE.md" "$r/before.md"
  local note rc
  note="$( ( export CC_INSTRUCTIONS_DIR="$r/clone" CC_NO_PULL=1
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      CC_INSTRUCTIONS_NOTE=""
      cc_instructions_before_start proj "$r/tree" proj 2>"$r/err.txt"; rc=$?
      printf 'rc=%s\n%s' "$rc" "${CC_INSTRUCTIONS_NOTE:-}" ) )"
  rc="$(printf '%s\n' "$note" | sed -n 1p)"; note="$(printf '%s\n' "$note" | sed 1d)"
  assert_eq "conflict in the own key: rc 0, no abort" "rc=0" "$rc"
  if grep -q 'MERGE CONFLICT' "$r/err.txt"; then ok "... named on stderr"; else bad "... named on stderr" "$(cat "$r/err.txt")"; fi
  cmp -s "$r/tree/CLAUDE.md" "$r/before.md" && ok "... nothing copied in" || bad "... nothing copied in"
  # A claim about an empty string passes always -- check it is set BEFORE checking its shape.
  [[ -n "$note" ]] && ok "... the task for the session is set" || bad "... the task for the session is set"
  if printf '%s' "$note" | grep -q -- "$r/clone"; then ok "... it names the clone"; else bad "... it names the clone" "$note"; fi
  if printf '%s' "$note" | grep -q 'NEXT session start'; then ok "... and warns that the fix takes effect at the next start"; else bad "... and warns about the next start" "$note"; fi
  if [[ -n "$note" ]] && ! printf '%s' "$note" | grep -q '[$`]'; then ok "... without backtick or dollar (it travels through bash -lc)"; else bad "... without backtick or dollar" "$note"; fi
  note="$( ( export CC_INSTRUCTIONS_DIR="$r/clone" CC_NO_PULL=1
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      CC_INSTRUCTIONS_NOTE=""; cc_instructions_before_start proj "$r/tree" otherkey 2>/dev/null; printf '%s' "${CC_INSTRUCTIONS_NOTE:-}" ) )"
  assert_eq "conflict in ANOTHER project's file: no task for this session" "" "$note"

  # The four SILENT cases. Each of them starts a session WITHOUT its instructions (or with an
  # outdated copy), and each one used to say so only on stderr -- into a console that nobody
  # inside the session reads. The case was real: on a freshly set up machine the instructions
  # clone was simply missing; the project ran without its rules and noticed only because it
  # went looking for the file itself.
  ins_note() { # $1 = instructions root, $2 = working tree, $3 = key -> the note, or empty
    ( export CC_INSTRUCTIONS_DIR="$1" CC_NO_PULL=1
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      CC_INSTRUCTIONS_NOTE=""
      cc_instructions_before_start proj "$2" "$3" 2>/dev/null
      printf '%s' "${CC_INSTRUCTIONS_NOTE:-}" )
  }
  local r3="$TMPROOT/in3.$RANDOM" notes=""
  instructions_fixture "$r3"
  mkdir -p "$r3/nogit" "$r3/empty-tree" "$r3/old-tree"
  printf 'OLD LOCAL RULES\n' > "$r3/old-tree/CLAUDE.md"

  note="$(ins_note "$r3/nogit" "$r3/empty-tree" proj)"; notes="$notes$note"
  [[ -n "$note" ]] && ok "no clone on this machine: the session is told" || bad "no clone on this machine: the session is told"
  if printf '%s' "$note" | grep -q 'NO CLAUDE.md'; then ok "... and that it has no instructions at all"; else bad "... and that it has no instructions at all" "$note"; fi
  if printf '%s' "$note" | grep -q -- "$r3/nogit"; then ok "... it names the place the clone belongs"; else bad "... it names the place the clone belongs" "$note"; fi

  # Same branch, different state -- and therefore a different job for the session. A file in
  # the tree is not nothing: it may be an older version that still works.
  note="$(ins_note "$r3/nogit" "$r3/old-tree" proj)"; notes="$notes$note"
  if printf '%s' "$note" | grep -q 'may be outdated'; then ok "no clone, but a file in the tree: outdated, not missing"; else bad "no clone, but a file in the tree: outdated, not missing" "$note"; fi
  if printf '%s' "$note" | grep -q 'NO CLAUDE.md'; then bad "... and NOT reported as missing" "$note"; else ok "... and NOT reported as missing"; fi

  note="$(ins_note "$r3/clone" "$r3/empty-tree" nosuchkey)"; notes="$notes$note"
  [[ -n "$note" ]] && ok "key not in the clone: the session is told" || bad "key not in the clone: the session is told"
  if printf '%s' "$note" | grep -q 'nosuchkey/CLAUDE.md'; then ok "... naming the file that was looked for"; else bad "... naming the file that was looked for" "$note"; fi

  # Copy failure: a target directory that does not exist makes `cp` fail without a chmod dance.
  note="$(ins_note "$r3/clone" "$r3/gone" proj)"; notes="$notes$note"
  [[ -n "$note" ]] && ok "copying in fails: the session is told" || bad "copying in fails: the session is told"

  # All four travel the same way as the conflict task: through a double-quoted bash -lc line.
  if [[ -n "$notes" ]] && ! printf '%s' "$notes" | grep -q '[$`]'; then ok "all four without backtick or dollar"; else bad "all four without backtick or dollar" "$notes"; fi
  # Counted, not grepped: a claim about the CONCATENATION is true as soon as ONE note carries
  # the sentence, and would stay green if three of them lost it.
  assert_eq "each of the four says the copy takes effect at the next start" "4" \
    "$(printf '%s' "$notes" | grep -o 'NEXT session start' | wc -l | tr -d ' ')"

  # End to end: the entry's fourth field reaches the function, and the task reaches the
  # START PROMPT -- the log is read by nobody inside the session.
  local W="$TMPROOT/ine.$RANDOM"; mkdir -p "$W/profile/sessions" "$W/p/alpha" "$W/p/beta"
  launcher_copy "$W"
  printf 'ARM-RITUAL-PLACEHOLDER\n' > "$W/session-startprompt.txt"
  local r2="$TMPROOT/in2.$RANDOM"; instructions_fixture "$r2"
  mkdir -p "$r2/author/alpha"; printf 'A v1\n' > "$r2/author/alpha/CLAUDE.md"
  ( cd "$r2/author" && git -c user.name=t -c user.email=t@t add -A && git -c user.name=t -c user.email=t@t commit -qm alpha && git push -q origin HEAD:main )
  git -C "$r2/clone" pull -q --ff-only origin main
  cat > "$W/projects.testhost.conf" <<CONF
projects=(
  "alpha|$W/p/alpha||instructions=alpha"
  "beta|$W/p/beta|--add-dir \"/tmp\"|instructions=nosuch"
)
CONF
  printf 'alpha\nbeta\n' > "$W/autostart.testhost.local"   # the selection is local, no seed any more
  fleet_start "$W" 2 "$W/m1" "CC_INSTRUCTIONS_DIR=$r2/clone"
  assert_eq "e2e: both entries start"                       "alpha beta" "$(sort "$W/m1" | paste -sd' ' -)"
  assert_eq "e2e: the key from the fourth field is used"    "A v1" "$(cat "$W/p/alpha/CLAUDE.md" 2>/dev/null)"
  if grep -q "'nosuch/CLAUDE.md' is not in the clone" "$W/out.txt"; then ok "e2e: a missing key is reported, the session starts anyway"; else bad "e2e: a missing key is reported" "$(cat "$W/out.txt")"; fi
  # The old prefix cut would have handed `--add-dir "/tmp"|instructions=nosuch` to claude.
  if grep -q -- '--add-dir "/tmp" --add-dir\|--add-dir "/tmp"|' "$W/m1.args" || grep -q 'instructions=' "$W/m1.args"; then
    bad "e2e: the fourth field does not leak into the claude command line" "$(cat "$W/m1.args")"
  else ok "e2e: the fourth field does not leak into the claude command line"; fi
  if grep -q 'Merge conflict\|merge conflict' "$W/m1.args"; then bad "e2e: no task in the prompt while the clone is clean"; else ok "e2e: no task in the prompt while the clone is clean"; fi

  instructions_conflict "$r2/clone"   # conflicts proj/, not alpha/ -- another project's file
  fleet_start "$W" 2 "$W/m2" "CC_INSTRUCTIONS_DIR=$r2/clone"
  assert_eq "e2e: a conflict in another project's file does not stop the start" "alpha beta" "$(sort "$W/m2" | paste -sd' ' -)"
  if grep -q 'ANOTHER project' "$W/out.txt"; then ok "... and is attributed to its owner"; else bad "... and is attributed to its owner" "$(cat "$W/out.txt")"; fi

  # Now alpha's own file in conflict: start on the local state, task in the prompt.
  git -C "$r2/clone" merge --abort >/dev/null 2>&1 || git -C "$r2/clone" reset -q --hard
  git -C "$r2/clone" checkout -q main 2>/dev/null
  git -C "$r2/clone" checkout -q -b alocal
  printf 'A local\n' > "$r2/clone/alpha/CLAUDE.md"; ( cd "$r2/clone" && git -c user.name=t -c user.email=t@t commit -qam alocal )
  git -C "$r2/clone" checkout -q main
  printf 'A other\n' > "$r2/clone/alpha/CLAUDE.md"; ( cd "$r2/clone" && git -c user.name=t -c user.email=t@t commit -qam aother )
  ( cd "$r2/clone" && git -c user.name=t -c user.email=t@t merge alocal >/dev/null 2>&1 ) || true   # identity, see instructions_conflict
  [[ -n "$(git -C "$r2/clone" ls-files -u -- alpha/CLAUDE.md)" ]] && ok "fixture: alpha/CLAUDE.md is in conflict" || bad "fixture: alpha/CLAUDE.md is in conflict"
  fleet_start "$W" 2 "$W/m3" "CC_INSTRUCTIONS_DIR=$r2/clone"
  assert_eq "e2e: the session STARTS despite the conflict"  "alpha beta" "$(sort "$W/m3" | paste -sd' ' -)"
  assert_eq "e2e: nothing was copied in"                     "A v1" "$(cat "$W/p/alpha/CLAUDE.md")"
  if grep -q 'merge conflict' "$W/m3.args"; then ok "e2e: the task is in the START PROMPT, not only in the log"; else bad "e2e: the task is in the start prompt" "$(cat "$W/m3.args")"; fi
  if grep -q -- "$r2/clone" "$W/m3.args"; then ok "... naming the clone"; else bad "... naming the clone" "$(cat "$W/m3.args")"; fi
  # The ritual is read by the window's shell (`$(cat …)`), so the recording holds the
  # reference, not the text: both must be in the SAME argument for the prompt to carry both.
  if tr '\n' ' ' < "$W/m3.args" | grep -q "session-startprompt.txt') *Note from the launcher"; then ok "... next to the arming ritual, which is kept (same argument)"; else bad "... next to the arming ritual" "$(cat "$W/m3.args")"; fi
  assert_eq "... only the session whose key is in conflict gets it" "1" "$(grep -c 'merge conflict' "$W/m3.args")"

  # Without a start prompt file the task still travels -- a missing file used to swallow it.
  rm -f "$W/session-startprompt.txt"
  fleet_start "$W" 2 "$W/m4" "CC_INSTRUCTIONS_DIR=$r2/clone"
  if grep -q 'merge conflict' "$W/m4.args"; then ok "e2e: the task is passed even without a start prompt file"; else bad "e2e: the task is passed even without a start prompt file" "$(cat "$W/m4.args")"; fi

  fleet_start "$W" 2 "$W/m5" "CC_NO_INSTRUCTIONS=1"
  assert_eq "e2e: CC_NO_INSTRUCTIONS=1 starts everything and touches nothing" "alpha beta" "$(sort "$W/m5" | paste -sd' ' -)"
  if grep -q '\[instructions\]' "$W/out.txt"; then bad "... silently" "$(cat "$W/out.txt")"; else ok "... silently"; fi
}

# --------------------------------------------------------------------------
# launcher: instructions-sync.sh, the write path
# --------------------------------------------------------------------------

test_isync() {
  head_ "launcher: instructions-sync.sh mirrors the working-tree CLAUDE.md into the clone"
  local S="$ROOT/launcher/instructions-sync.sh" r="$TMPROOT/is.$RANDOM"
  instructions_fixture "$r"
  mkdir -p "$r/proj"; printf 'PROJECT INSTRUCTIONS v1\n' > "$r/proj/CLAUDE.md"
  sync() { # $@ = args -> stdout+stderr + rc
    ( export CC_INSTRUCTIONS_DIR="$r/clone" GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
      bash "$S" "$@" 2>&1; echo "rc=$?" )
  }
  local out
  out="$(sync -n other "$r/proj")"
  if printf '%s\n' "$out" | grep -q 'would mirror'; then ok "dry run says what it would do"; else bad "dry run says what it would do" "$out"; fi
  [[ -e "$r/clone/other/CLAUDE.md" ]] && bad "... and changes nothing" || ok "... and changes nothing"

  out="$(sync other "$r/proj")"
  if printf '%s\n' "$out" | grep -q 'mirrored and pushed'; then ok "first sync: committed and pushed"; else bad "first sync: committed and pushed" "$out"; fi
  assert_eq "... the clone holds the file"  "PROJECT INSTRUCTIONS v1" "$(cat "$r/clone/other/CLAUDE.md")"
  git -C "$r/bare.git" cat-file -e main:other/CLAUDE.md 2>/dev/null && ok "... and so does the remote" || bad "... and so does the remote"

  local before; before="$(git -C "$r/clone" rev-parse HEAD)"
  out="$(sync other "$r/proj")"
  if printf '%s\n' "$out" | grep -q 'unchanged'; then ok "second sync without a change: says unchanged"; else bad "second sync without a change: says unchanged" "$out"; fi
  assert_eq "... and makes no commit" "$before" "$(git -C "$r/clone" rev-parse HEAD)"

  printf 'PROJECT INSTRUCTIONS v2\n' > "$r/proj/CLAUDE.md"
  sync other "$r/proj" >/dev/null
  assert_eq "a change is mirrored to the remote" "PROJECT INSTRUCTIONS v2" "$(git -C "$r/bare.git" show main:other/CLAUDE.md)"

  out="$(sync other "$r/nowhere")"
  if printf '%s\n' "$out" | grep -q 'no readable CLAUDE.md' && printf '%s\n' "$out" | grep -q '^rc=1$'; then ok "missing CLAUDE.md -> error, named, rc 1"; else bad "missing CLAUDE.md -> error, named, rc 1" "$out"; fi
  out="$(sync)"
  if printf '%s\n' "$out" | grep -q '^usage:' && printf '%s\n' "$out" | grep -q '^rc=1$'; then ok "no key -> usage, rc 1"; else bad "no key -> usage, rc 1" "$out"; fi

  instructions_conflict "$r/clone"
  printf 'PROJECT INSTRUCTIONS v3\n' > "$r/proj/CLAUDE.md"
  out="$(sync other "$r/proj")"
  if printf '%s\n' "$out" | grep -q 'MERGE CONFLICT' && printf '%s\n' "$out" | grep -q '^rc=1$'; then ok "a clone in conflict is not written to"; else bad "a clone in conflict is not written to" "$out"; fi
  assert_eq "... the file in the clone is left as it was" "PROJECT INSTRUCTIONS v2" "$(cat "$r/clone/other/CLAUDE.md")"
}

# --------------------------------------------------------------------------
# watcher: orphaned consoles (--reap)
# --------------------------------------------------------------------------

# Two halves. The bash side -- what --status, --reap and the arm do with the inventory
# lines -- is tested everywhere through a powershell.exe STUB on PATH that returns a fixed
# inventory and records every Stop-Process instead of executing it. The PowerShell side --
# which conhost is classified as spinner, zombie or neither -- is tested on Windows only,
# by running the classification block from the script against a synthetic process table.
test_reap() {
  head_ "watcher: orphaned consoles -- --reap, and what --status and the arm make of them"
  local W="$TMPROOT/reap.$RANDOM"; mkdir -p "$W/bin"
  local log="$W/stop.log"; : > "$log"
  # The stub answers the inventory call with a fixed table and logs Stop-Process calls.
  cat > "$W/bin/powershell.exe" <<STUB
#!/usr/bin/env bash
if printf '%s' "\$*" | grep -q 'Stop-Process'; then
  printf '%s\n' "\$*" | grep -oE -- '-Id [0-9,]+|@\\([0-9,]+\\)' | sed -E 's/^@\\((.*)\\)\$/-Id \\1/' >> '$log'
  exit 0
fi
cat <<'INV'
script|app|111|500|0|09-01 10:00
wrapper|app|112|500|1|09-01 10:00
spinner|-|900|7200|33|09-01 08:00
zombie|-|901|90000|0|08-31 09:00
claudepid|-|4242|0|0|
INV
STUB
  chmod +x "$W/bin/powershell.exe"

  # Safety rail before anything armed runs: the stub MUST be the powershell.exe that is
  # found, or `--reap` below would kill real processes on the machine running the tests.
  local found; found="$(PATH="$W/bin:$PATH" command -v powershell.exe)"
  if [[ "$found" != "$W/bin/powershell.exe" ]]; then
    bad "the powershell stub takes precedence on PATH" "found: $found"; return 0
  fi
  ok "the powershell stub takes precedence on PATH"
  local B; B="$(new_bridge)"
  wb() { ( export PATH="$W/bin:$PATH" WATCH_BRIDGE_INV_TTL=0 SESSION_BRIDGE_DIR="$B"; bash "$WATCHER" "$@" 2>&1; echo "rc=$?" ); }

  local out
  out="$(wb --status)"
  assert_eq "--status: exactly one watcher row (the id), none for the orphans" "1" "$(printf '%s\n' "$out" | grep -c '^app ')"
  if printf '%s\n' "$out" | grep -q '^-  *\|^- '; then bad "--status: no row with id '-'" "$out"; else ok "--status: no row with id '-'"; fi
  if printf '%s\n' "$out" | grep -q 'claudepid'; then bad "--status: claudepid lines are consumed, not shown" "$out"; else ok "--status: claudepid lines are consumed, not shown"; fi
  if printf '%s\n' "$out" | grep -q '^WARNING: 1 orphaned console' && printf '%s\n' "$out" | grep -q 'PID 900 '; then ok "--status: the spinner is reported as WARNING with its pid"; else bad "--status: the spinner is reported as WARNING with its pid" "$out"; fi
  if printf '%s\n' "$out" | grep -q '^note: 1 orphaned console.*without load'; then ok "--status: the idle leftover is a note"; else bad "--status: the idle leftover is a note" "$out"; fi
  out="$(wb --status app)"
  if printf '%s\n' "$out" | grep -q '^WARNING: 1 orphaned console'; then ok "--status <id>: the spinner is reported regardless of the id filter"; else bad "--status <id>: the spinner is reported regardless of the id filter" "$out"; fi

  out="$(wb --reap --dry-run)"
  if printf '%s\n' "$out" | grep -q '^spinner  900 ' && ! printf '%s\n' "$out" | grep -q '^zombie'; then ok "--reap --dry-run lists the spinner and not the idle leftover"; else bad "--reap --dry-run lists the spinner and not the idle leftover" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'nothing killed'; then ok "... and says it killed nothing"; else bad "... and says it killed nothing" "$out"; fi
  out="$(wb --reap --dry-run --all)"
  if printf '%s\n' "$out" | grep -q '^zombie   901 '; then ok "--reap --dry-run --all lists the idle leftover too"; else bad "--reap --dry-run --all lists the idle leftover too" "$out"; fi
  assert_eq "no dry run has issued a Stop-Process" "" "$(cat "$log")"

  out="$(wb --reap)"
  assert_eq "--reap kills the spinner only"        "-Id 900" "$(cat "$log")"
  if printf '%s\n' "$out" | grep -q '1 orphaned console(s) killed (PID 900)'; then ok "... and reports it"; else bad "... and reports it" "$out"; fi
  : > "$log"
  wb --reap --all >/dev/null
  assert_eq "--reap --all kills spinner and idle leftover" "-Id 900,901" "$(cat "$log")"
  out="$(wb --reap --bogus)"
  if printf '%s\n' "$out" | grep -q '^rc=64$'; then ok "an unknown --reap option is refused with 64"; else bad "an unknown --reap option is refused with 64" "$out"; fi

  # The arm reaps spinners even when it steps aside, and never mistakes them for its kind.
  : > "$log"
  out="$( ( export PATH="$W/bin:$PATH" WATCH_BRIDGE_INV_TTL=0 SESSION_BRIDGE_DIR="$(new_bridge)"
           unset WATCH_BRIDGE_NO_REAP; timeout 20 bash "$WATCHER" app 1 2>&1; echo "rc=$?" ) )"
  if printf '%s\n' "$out" | grep -q 'already delivering'; then ok "arm: a delivering watcher for the id makes the new arm step aside"; else bad "arm: steps aside" "$out"; fi
  assert_eq "arm: the spinner is killed anyway, the watcher pids are not" "-Id 900" "$(cat "$log")"
  if printf '%s\n' "$out" | grep -q 'killed 1 orphaned console'; then ok "... and the arm says so"; else bad "... and the arm says so" "$out"; fi
  # Same fixture minus the live wrapper: the script row is a silent remnant and is reaped,
  # the spinner too, the zombie never (that needs --all, by hand).
  sed -i '/^wrapper|/d' "$W/bin/powershell.exe"; : > "$log"
  out="$( ( export PATH="$W/bin:$PATH" WATCH_BRIDGE_INV_TTL=0 SESSION_BRIDGE_DIR="$(new_bridge)"
           unset WATCH_BRIDGE_NO_REAP; timeout 3 bash "$WATCHER" app 1 2>&1 ) )"
  assert_eq "arm: silent remnant and spinner reaped, the idle leftover left alone" "-Id 900
-Id 111" "$(cat "$log")"

  # A SHELL WITHOUT ITS SCRIPT -- the mirror image of the case above, reported from the
  # field on 2026-09-11. A wrapper under claude.exe whose script is gone delivers nothing,
  # yet both safety nets used to read it as "fine", and for the same reason: they asked
  # for the wrapper alone.
  #   * the arm stepped aside with "already delivering (PID ?)" -- the session then sat
  #     there receiving nothing until someone armed a second time by hand;
  #   * delivery_state answered "delivering", so arm_hint -- the one reminder every
  #     session reads at startup -- stayed silent in exactly the case it exists for.
  # The question both must ask is the one --status already asked: wrapper AND script.
  cat > "$W/bin/powershell.exe" <<STUB
#!/usr/bin/env bash
if printf '%s' "\$*" | grep -q 'Stop-Process'; then
  printf '%s\n' "\$*" | grep -oE -- '-Id [0-9,]+|@\\([0-9,]+\\)' | sed -E 's/^@\\((.*)\\)\$/-Id \\1/' >> '$log'
  exit 0
fi
cat <<'INV'
wrapper|app|112|500|1|09-01 10:00
claudepid|-|4242|0|0|
INV
STUB
  chmod +x "$W/bin/powershell.exe"; : > "$log"
  out="$( ( export PATH="$W/bin:$PATH" WATCH_BRIDGE_INV_TTL=0 SESSION_BRIDGE_DIR="$(new_bridge)"
           unset WATCH_BRIDGE_NO_REAP; timeout 3 bash "$WATCHER" app 1 2>&1 ) )"
  if printf '%s\n' "$out" | grep -q 'already delivering'; then
    bad "arm: a shell without its script does NOT count as delivering" "$out"
  else ok "arm: a shell without its script does NOT count as delivering"; fi
  if printf '%s\n' "$out" | grep -qi 'shell without'; then ok "... and the arm says what it found"; else bad "... and the arm says what it found" "$out"; fi
  assert_eq "arm: the dead shell is reaped" "-Id 112" "$(cat "$log")"

  out="$( ( export PATH="$W/bin:$PATH" WATCH_BRIDGE_INV_TTL=0 SESSION_BRIDGE_DIR="$(new_bridge)"
           bash "$WATCHER" --fold app 2>&1 ) )"
  if printf '%s\n' "$out" | grep -q 'ACHTUNG\|ATTENTION'; then ok "--fold: the arm reminder fires for a shell without its script"; else bad "--fold: the arm reminder fires for a shell without its script" "$out"; fi

  # Every consumer of the inventory filters on script/wrapper explicitly -- a structural
  # check, because a missing filter shows only when the new kinds actually occur.
  local body missing=""
  for fn in delivery_state status_report handle_existing; do
    body="$(awk -v f="$fn" '$0 ~ "^"f"\\(\\)" {p=1} p {print} p && /^}/ {exit}' "$WATCHER")"
    printf '%s' "$body" | grep -q 'script || .*wrapper\|spinner' || missing+="$fn "
  done
  assert_eq "every inventory consumer handles the new line kinds" "" "$missing"

  # PowerShell half: the classification itself, against a synthetic process table.
  if ! has_inventory; then
    printf '  skip no PowerShell -- the conhost classification cannot be exercised here\n'
    return 0
  fi
  local block
  block="$(awk '/^# --- Orphaned ConPTY hosts/ {p=1} /^# --- Live claude.exe/ {p=0} p' "$WATCHER")"
  if [[ -z "$block" ]]; then bad "the classification block is found in the script"; return 0; fi
  ok "the classification block is found in the script"
  printf '%s\n' "$block" > "$W/classify.ps1"
  # The fixture: pid|parent|age-seconds|cpu-seconds|name. A live parent is any pid in the table.
  out="$(powershell.exe -NoProfile -NonInteractive -Command "
    \$now = Get-Date
    \$all = @{}
    function P(\$pid_, \$parent, \$age, \$cpu, \$name) {
      \$all[[int]\$pid_] = [pscustomobject]@{ Name=\$name; ProcessId=\$pid_; ParentProcessId=\$parent;
        CreationDate=\$now.AddSeconds(-\$age); KernelModeTime=[long](\$cpu*10000000); UserModeTime=0 }
    }
    P 10 1 100000 5 'bash.exe'
    P 20 10 100000 3000 'conhost.exe'      # live parent, heavy load: a window, never touched
    P 30 999 30    10   'conhost.exe'      # orphan, 30 s, 33 %: too young
    P 31 999 180   60   'conhost.exe'      # orphan, 3 min, 33 %: spinner
    P 32 999 3600  1    'conhost.exe'      # orphan, 1 h, idle: a fresh terminal -- not a zombie yet
    P 33 999 90000 1    'conhost.exe'      # orphan, 25 h, idle: zombie
    P 34 999 90000 30000 'conhost.exe'     # orphan, 25 h, 33 %: spinner
    P 40 999 90000 0    'claude.exe'
    P 50 999 100000 0     'mintty.exe'     # a live terminal, open for 28 h
    P 51 999 99999.9 1    'conhost.exe'    # its console, 0.1 s after it: idle and old, but protected
    P 52 999 99999.8 33000 'conhost.exe'   # 0.2 s after it, 33 %: protected even as a spinner
    P 53 999 99995  1     'conhost.exe'    # 5 s after it: outside the window -- zombie
    . '$(cygpath -w "$W/classify.ps1" 2>/dev/null || printf '%s' "$W/classify.ps1")'
  " 2>&1 | tr -d '\r' | sed 's/|[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]$//' | sort | paste -sd' ' -)"
  # Expected: the 3-minute spinner, the day-old spinner, the day-old idle orphans -- and
  # neither the window with a live parent, nor the 30-second one, nor the 1-hour idle one,
  # nor the two consoles that started right after a live mintty.
  assert_eq "classification: only the two spinners and the day-old idle orphans" \
    "spinner|-|31|180|33 spinner|-|34|90000|33 zombie|-|33|90000|0 zombie|-|53|99995|0" "$out"
}

# --------------------------------------------------------------------------
# arms whose id cannot be determined (the shared-checkout form)
# --------------------------------------------------------------------------

# Two checkouts sharing one CLAUDE.md have to pass the id as `$(head -1 .session-id)` --
# the only device-independent way to write it, since an absolute path would be wrong on the
# other machine. In the wrapper's command line that stands unexpanded and without a path, so
# the inventory cannot attribute the arm to a session. Until this was handled such an arm
# fell out of the inventory entirely: `--status` then called a delivering session "unarmed",
# and the next arm reaped its live script. Measured in the field: half an hour of lost
# delivery. The id is deliberately not guessed -- reading a relative `.session-id` would
# resolve it against the wrong working directory and could attribute a FOREIGN id.
test_unknownarm() {
  head_ "watcher: unattributable arms are reported, and nothing is reaped around them"
  local W="$TMPROOT/unk.$RANDOM"; mkdir -p "$W/bin"
  local log="$W/stop.log"; : > "$log"
  local B; B="$(new_bridge)"
  local out
  mk_stub() { # $1 = the extra inventory line
    cat > "$W/bin/powershell.exe" <<STUB
#!/usr/bin/env bash
if printf '%s' "\$*" | grep -q 'Stop-Process'; then
  printf '%s\n' "\$*" | grep -oE -- '-Id [0-9,]+|@\\([0-9,]+\\)' | sed -E 's/^@\\((.*)\\)\$/-Id \\1/' >> '$log'
  exit 0
fi
cat <<'INV'
script|app|111|500|0|09-01 10:00
$1
INV
STUB
    chmod +x "$W/bin/powershell.exe"
  }
  wb() { ( export PATH="$W/bin:$PATH" WATCH_BRIDGE_INV_TTL=0 SESSION_BRIDGE_DIR="$B"; bash "$WATCHER" "$@" 2>&1 ); }
  arm() { ( export PATH="$W/bin:$PATH" WATCH_BRIDGE_INV_TTL=0 SESSION_BRIDGE_DIR="$B"
            unset WATCH_BRIDGE_NO_REAP; timeout 3 bash "$WATCHER" app 1 2>&1 ); }

  mk_stub 'unknown|-|222|400|0|09-01 10:05'
  local found; found="$(PATH="$W/bin:$PATH" command -v powershell.exe)"
  if [[ "$found" != "$W/bin/powershell.exe" ]]; then
    bad "the powershell stub takes precedence on PATH" "found: $found"; return 0
  fi
  ok "the powershell stub takes precedence on PATH"

  out="$(wb --status)"
  assert_eq "--status: still exactly one watcher row" "1" "$(printf '%s\n' "$out" | grep -c '^app ')"
  if printf '%s\n' "$out" | grep -q 'without a determinable session id'; then
    ok "--status: the unattributable arm is named"
  else bad "--status: the unattributable arm is named" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'PID 222 '; then ok "... with its pid"; else bad "... with its pid" "$out"; fi
  if printf '%s\n' "$out" | grep -qE '^- +[0-9]'; then
    bad "--status: it is not shown as a watcher row with id '-'" "$out"
  else ok "--status: it is not shown as a watcher row with id '-'"; fi

  # The half that prevents the damage: with such an arm present, nothing is reaped.
  : > "$log"
  out="$(arm)"
  assert_eq "arm: nothing is killed while an arm is unattributable" "" "$(cat "$log")"
  if printf '%s\n' "$out" | grep -q 'left untouched'; then ok "arm: and it says why"; else bad "arm: and it says why" "$out"; fi

  # Control, and the reason this test can go red: the SAME fixture without that one line
  # reaps the remnant exactly as before. Without this half, a guard that never reaps would
  # pass too.
  mk_stub 'claudepid|-|4242|0|0|'
  : > "$log"
  arm >/dev/null
  assert_eq "control: without it the silent remnant is reaped as before" "-Id 111" "$(cat "$log")"

  # --- resolving along the msys parent edge ---------------------------------------
  # A fixture /proc: the wrapper (Windows pid 222) is msys pid 9001, and its one child
  # carries the id expanded. `under-claude` is 1, as the inventory now reports it.
  mkproc() { # $1=msys pid  $2=winpid  $3=ppid  $4..=argv
    local d="$W/proc/$1"; mkdir -p "$d"
    printf '%s\n' "$2" > "$d/winpid"; printf '%s\n' "$3" > "$d/ppid"
    shift 3; : > "$d/cmdline"; local a; for a in "$@"; do printf '%s\0' "$a" >> "$d/cmdline"; done
  }
  rm -rf "$W/proc"; mkdir -p "$W/proc"
  mkproc 9001 222 1    bash -c "eval 'bash /x/watch-bridge.sh \$(head -1 .session-id)'"
  mkproc 9002 333 9001 bash /x/watch-bridge.sh shared
  mk_stub "$(printf 'script|shared|333|400|0|09-01 10:05\nunknown|40|222|400|1|09-01 10:05\nclaudepid|-|40|0|0|')"

  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status)"
  if printf '%s\n' "$out" | grep -q 'without a determinable session id'; then
    bad "resolve: an arm whose one child carries the id is no longer reported as unattributable" "$out"
  else ok "resolve: an arm whose one child carries the id is no longer reported as unattributable"; fi
  if printf '%s\n' "$out" | grep -qE '^shared .*delivering'; then ok "resolve: ... and its session counts as delivering"
  else bad "resolve: ... and its session counts as delivering" "$out"; fi

  # The switch, and the reason the case above can go red: same fixture, resolving off.
  out="$(WATCH_BRIDGE_PROC=0 wb --status)"
  if printf '%s\n' "$out" | grep -q 'without a determinable session id'; then ok "resolve: WATCH_BRIDGE_PROC=0 switches it off -- the arm is reported as before"
  else bad "resolve: WATCH_BRIDGE_PROC=0 switches it off -- the arm is reported as before" "$out"; fi
  if printf '%s\n' "$out" | grep -qE 'PID 222 '; then ok "resolve: ... with its own pid, not the parent pid carried in the id field"
  else bad "resolve: ... with its own pid, not the parent pid carried in the id field" "$out"; fi

  # Nothing is guessed: two different ids below one wrapper leave it unattributable.
  mkproc 9003 334 9001 bash /x/watch-bridge.sh other
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status)"
  if printf '%s\n' "$out" | grep -q 'without a determinable session id'; then ok "resolve: two ids below one wrapper -- it stays unattributable"
  else bad "resolve: two ids below one wrapper -- it stays unattributable" "$out"; fi
  rm -rf "$W/proc/9003"

  # A one-shot call below the wrapper is not an id.
  rm -rf "$W/proc/9002"; mkproc 9002 333 9001 bash /x/watch-bridge.sh --status
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status)"
  if printf '%s\n' "$out" | grep -q 'without a determinable session id'; then ok "resolve: an option after the script name is not taken for an id"
  else bad "resolve: an option after the script name is not taken for an id" "$out"; fi
  rm -rf "$W/proc/9002"; mkproc 9002 333 9001 bash /x/watch-bridge.sh shared

  # One arm is TWO bash.exe at the Windows level: the starter (221, under claude) and the
  # msys shell (222, child of 221). /proc knows only 222 -- the starter inherits the id.
  mk_stub "$(printf 'script|shared|333|400|0|09-01 10:05\nunknown|40|221|400|1|09-01 10:05\nunknown|221|222|400|1|09-01 10:05\nclaudepid|-|40|0|0|')"
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status)"
  if printf '%s\n' "$out" | grep -q 'without a determinable session id'; then
    bad "resolve: the starter process inherits the id of the msys shell below it" "$out"
  else ok "resolve: the starter process inherits the id of the msys shell below it"; fi

  # What this buys: with the foreign arm attributed, a silent remnant of the OWN id is
  # reaped again -- the arming path used to touch nothing as long as such an arm ran.
  mk_stub "$(printf 'unknown|40|222|400|1|09-01 10:05\nscript|shared|333|400|0|09-01 10:05\nclaudepid|-|40|0|0|')"
  : > "$log"
  WATCH_BRIDGE_PROC="$W/proc" arm >/dev/null
  assert_eq "resolve: with the arm attributed, the own silent remnant is reaped again" "-Id 111" "$(cat "$log")"
  : > "$log"
  WATCH_BRIDGE_PROC=0 arm >/dev/null
  assert_eq "resolve: control -- unresolved, nothing is touched" "" "$(cat "$log")"

  # --- orphaned scripts: running, but nobody reads them -----------------------------
  # Seen in the field: a session armed once with `... --once > /dev/null &` in a foreground
  # call and properly six seconds later. `--status` reported a DUPLICATE ("every message
  # arrives that many times") although the first one wrote into the void. 9001/333 is the
  # real arm (wrapper under claude); 9010/444 is the literal-id orphan (msys parent 1);
  # 9021/556 the orphan below a surviving forked subshell (9020/555) whose Windows chain
  # is broken, so the inventory reports that wrapper with under-claude 0.
  rm -rf "$W/proc"; mkdir -p "$W/proc"
  mkproc 9001 222 1    bash -c "eval 'bash /x/watch-bridge.sh shared'"
  mkproc 9002 333 9001 bash /x/watch-bridge.sh shared
  mkproc 9010 444 1    bash /x/watch-bridge.sh shared
  mkproc 9020 555 1    bash -c "cd /x && bash /x/watch-bridge.sh shared &"
  mkproc 9021 556 9020 bash /x/watch-bridge.sh shared
  local inv_real inv_lit inv_sub
  inv_real=$'script|shared|333|400|0|09-01 10:05\nwrapper|shared|222|400|1|09-01 10:05'
  inv_lit=$'script|shared|444|400|0|09-01 10:05'
  inv_sub=$'script|shared|556|400|0|09-01 10:05\nwrapper|shared|555|400|0|09-01 10:05'

  mk_stub "$inv_real"$'\n'"$inv_lit"$'\n'"$inv_sub"$'\nclaudepid|-|40|0|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +333 .*delivering'; then ok "orphan: the real arm still delivers"
  else bad "orphan: the real arm still delivers" "$out"; fi
  if printf '%s\n' "$out" | grep -qE '^shared +444 .*ORPHANED'; then ok "orphan: a literal-id script without a parent is ORPHANED"
  else bad "orphan: a literal-id script without a parent is ORPHANED" "$out"; fi
  if printf '%s\n' "$out" | grep -qE '^shared +556 .*ORPHANED'; then ok "orphan: a script below a wrapper outside claude.exe is ORPHANED"
  else bad "orphan: a script below a wrapper outside claude.exe is ORPHANED" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'DUPLICATE'; then bad "orphan: orphans are no half of a DUPLICATE" "$out"
  else ok "orphan: orphans are no half of a DUPLICATE"; fi
  if printf '%s\n' "$out" | grep -qE '^ORPHANED: PID .*(444|556)'; then ok "orphan: the summary line names them"
  else bad "orphan: the summary line names them" "$out"; fi

  # Control, and the reason the cases above can go red: same processes, no /proc -- the
  # verdict cannot be made, and the old picture comes back.
  out="$(WATCH_BRIDGE_PROC=0 wb --status shared)"
  if printf '%s\n' "$out" | grep -q 'DUPLICATE'; then ok "orphan: control -- without /proc it is a DUPLICATE as before"
  else bad "orphan: control -- without /proc it is a DUPLICATE as before" "$out"; fi

  # An orphan alone is no delivery: the id has no delivering row.
  mk_stub "$inv_lit"$'\nclaudepid|-|40|0|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -q 'delivering'; then bad "orphan: an orphan alone does not count as delivering" "$out"
  else ok "orphan: an orphan alone does not count as delivering"; fi

  # --- arming ends orphans of its own id ------------------------------------------
  # Same processes. `--status` names an orphan; the next arm now ends it -- always: also
  # when it steps aside, also when the orphan is seconds old, also while an id-less arm
  # runs. Each case below fails against the arm that only knew `stale`.
  arm_as() { ( export PATH="$W/bin:$PATH" WATCH_BRIDGE_INV_TTL=0 SESSION_BRIDGE_DIR="$B" \
                      WATCH_BRIDGE_HANDOVER_WAIT=0 WATCH_BRIDGE_PROC="$W/proc"
               unset WATCH_BRIDGE_NO_REAP; timeout 3 bash "$WATCHER" "$1" 1 2>&1 ); }

  mk_stub "$inv_real"$'\n'"$inv_lit"$'\n'"$inv_sub"$'\nclaudepid|-|40|0|0|'
  : > "$log"
  out="$(arm_as shared)"
  if printf '%s\n' "$out" | grep -q 'already delivering (PID 333)'; then
    ok "orphan arm: steps aside for the real arm, and names its pid, not an orphan's"
  else bad "orphan arm: steps aside for the real arm, and names its pid, not an orphan's" "$out"; fi
  assert_eq "orphan arm: ... and ends both orphans before it goes" "-Id 444,556" "$(cat "$log")"

  local inv_young=$'script|shared|444|5|0|09-01 10:05'
  mk_stub "$inv_young"$'\nclaudepid|-|40|0|0|'
  : > "$log"
  out="$(arm_as shared)"
  assert_eq "orphan arm: an orphan five seconds old is ended too (the age filter guards arms, not orphans)" "-Id 444" "$(cat "$log")"
  if printf '%s\n' "$out" | grep -q 'ended orphaned script'; then ok "orphan arm: ... and it says so"
  else bad "orphan arm: ... and it says so" "$out"; fi

  mk_stub "$inv_young"$'\nunknown|-|777|400|0|09-01 10:05\nclaudepid|-|40|0|0|'
  : > "$log"
  arm_as shared >/dev/null
  assert_eq "orphan arm: an id-less arm does not protect an orphan -- V is the proof the guard lacks" "-Id 444" "$(cat "$log")"

  # Control: without /proc there is no verdict, and the young script is left alone as before.
  mk_stub "$inv_young"$'\nclaudepid|-|40|0|0|'
  : > "$log"
  ( export PATH="$W/bin:$PATH" WATCH_BRIDGE_INV_TTL=0 SESSION_BRIDGE_DIR="$B" WATCH_BRIDGE_PROC=0
    unset WATCH_BRIDGE_NO_REAP; timeout 3 bash "$WATCHER" shared 1 >/dev/null 2>&1 )
  assert_eq "orphan arm: control -- without /proc nothing is ended" "" "$(cat "$log")"

  # The fold's arm hint: a live wrapper next to an orphan used to read as "delivering", so
  # the one reminder every session reads at startup stayed silent.
  mk_stub $'wrapper|shared|222|400|1|09-01 10:05\n'"$inv_lit"$'\nclaudepid|-|40|0|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --fold shared)"
  if printf '%s\n' "$out" | grep -q 'only a silent watcher remnant'; then
    ok "orphan fold: a wrapper next to an orphan is a remnant, not a delivery"
  else bad "orphan fold: a wrapper next to an orphan is a remnant, not a delivery" "$out"; fi

  # --- the wrapper whose command line does not name its command --------------------
  # Claude Code may start the shell of a Bash call ahead of time and hand the command over
  # on stdin. The command line of that shell holds no `watch-bridge.sh`, so the inventory
  # yields the script alone -- and in the field `--status` called six delivering sessions
  # unarmed. The verdict now follows the process chain: script -> msys parent (/proc) ->
  # starter -> claude.exe (`winpar` rows). 9101/601 is such a shell below starter 600 below
  # claude.exe 40; 9102/602 the script.
  rm -rf "$W/proc"; mkdir -p "$W/proc"
  mkproc 9101 601 1    bash -c '(( BASH_VERSINFO[0] * 100 )) && read -r -N 5 x'
  mkproc 9102 602 9101 bash /x/watch-bridge.sh shared --once
  local inv_std=$'script|shared|602|400|0|09-01 10:05'
  local chain=$'winpar|-|602|400|999|\nwinpar|-|601|401|600|\nwinpar|-|600|401|40|'

  mk_stub "$inv_std"$'\n'"$chain"$'\nclaudepid|-|40|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*delivering'; then ok "stdin wrapper: a shell below claude.exe makes the script deliver"
  else bad "stdin wrapper: a shell below claude.exe makes the script deliver" "$out"; fi
  if printf '%s\n' "$out" | grep -qE 'REMNANT|ORPHANED|SHELL without'; then bad "stdin wrapper: ... and nothing calls it a remnant" "$out"
  else ok "stdin wrapper: ... and nothing calls it a remnant"; fi
  assert_eq "stdin wrapper: ... in exactly one row" "1" "$(printf '%s\n' "$out" | grep -c '^shared ')"
  : > "$log"
  out="$(arm_as shared)"
  if printf '%s\n' "$out" | grep -q 'already delivering (PID 602)'; then ok "stdin wrapper arm: the next arm steps aside for it"
  else bad "stdin wrapper arm: the next arm steps aside for it" "$out"; fi
  assert_eq "stdin wrapper arm: ... and ends nothing" "" "$(cat "$log")"

  # An inventory that does not name the age of claude.exe (0) still counts the edge.
  mk_stub "$inv_std"$'\n'"$chain"$'\nclaudepid|-|40|0|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*delivering'; then ok "stdin wrapper: claude.exe without an age still counts"
  else bad "stdin wrapper: claude.exe without an age still counts" "$out"; fi

  # Controls, and the reason the cases above can go red: the same processes, and each time
  # the chain does NOT stand. Then nothing changes -- a remnant, reaped as before.
  mk_stub "$inv_std"$'\n'"$chain"$'\nclaudepid|-|41|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*REMNANT'; then ok "stdin wrapper control: a chain that does not end at claude.exe is a remnant"
  else bad "stdin wrapper control: a chain that does not end at claude.exe is a remnant" "$out"; fi
  : > "$log"
  arm_as shared >/dev/null
  assert_eq "stdin wrapper control: ... and the arm reaps it as before" "-Id 602" "$(cat "$log")"

  mk_stub "$inv_std"$'\n'"$chain"$'\nclaudepid|-|40|100|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*REMNANT'; then ok "stdin wrapper control: a claude.exe younger than the shell (reused pid) does not count"
  else bad "stdin wrapper control: a claude.exe younger than the shell (reused pid) does not count" "$out"; fi

  mk_stub "$inv_std"$'\nwinpar|-|601|401|600|\nwinpar|-|600|300|40|\nclaudepid|-|40|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*REMNANT'; then ok "stdin wrapper control: a starter younger than the shell does not count"
  else bad "stdin wrapper control: a starter younger than the shell does not count" "$out"; fi

  mk_stub "$inv_std"$'\nclaudepid|-|40|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*REMNANT'; then ok "stdin wrapper control: without parent edges it is a remnant as before"
  else bad "stdin wrapper control: without parent edges it is a remnant as before" "$out"; fi

  mk_stub "$inv_std"$'\n'"$chain"$'\nclaudepid|-|40|5000|0|'
  out="$(WATCH_BRIDGE_PROC=0 wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*REMNANT'; then ok "stdin wrapper control: without /proc it is a remnant as before"
  else bad "stdin wrapper control: without /proc it is a remnant as before" "$out"; fi

  # A shell that is an id-less arm stays with `resolve_unknown_arms`: two ids below it, so
  # nothing is resolved and nothing is invented.
  mkproc 9103 603 9101 bash /x/watch-bridge.sh other
  mk_stub "$inv_std"$'\n'"$chain"$'\nunknown|600|601|401|1|09-01 10:05\nclaudepid|-|40|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -q 'without a determinable session id' &&
     ! printf '%s\n' "$out" | grep -qE '^shared +602 .*delivering'; then
    ok "stdin wrapper: an id-less arm stays reported, nothing is invented for it"
  else bad "stdin wrapper: an id-less arm stays reported, nothing is invented for it" "$out"; fi
  rm -rf "$W/proc/9103"

  # A script without an msys parent is ORPHANED as before, whatever the Windows edges say.
  mkproc 9102 602 1 bash /x/watch-bridge.sh shared --once
  mk_stub "$inv_std"$'\n'"$chain"$'\nclaudepid|-|40|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*ORPHANED'; then ok "stdin wrapper: a script without an msys parent stays ORPHANED"
  else bad "stdin wrapper: a script without an msys parent stays ORPHANED" "$out"; fi

  # --- the watcher names its session: CLAUDE_PID ------------------------------------
  # Claude Code hands every command its own pid as CLAUDE_PID, and the watcher inherits it.
  # If the inventory knows that claude.exe alive and not younger than the script, and the
  # msys shell lives, the script delivers -- without the chain. Every case below has a chain
  # that does NOT stand (it ends at claude.exe 40, which is not alive; 41 is), so only the new
  # way can make them deliver. 9101/601 is the shell, 9102/602 the script.
  mkenv() { local d="$W/proc/$1"; shift; : > "$d/environ"; local a; for a in "$@"; do printf '%s\0' "$a" >> "$d/environ"; done; }
  rm -rf "$W/proc"; mkdir -p "$W/proc"
  mkproc 9101 601 1    bash -c '(( BASH_VERSINFO[0] * 100 )) && read -r -N 5 x'
  mkproc 9102 602 9101 bash /x/watch-bridge.sh shared --once
  mkenv 9102 PATH=/usr/bin CLAUDE_PID=41 HOME=/h
  mk_stub "$inv_std"$'\n'"$chain"$'\nclaudepid|-|41|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*delivering'; then ok "CLAUDE_PID: a live session named by the script makes it deliver, without the chain"
  else bad "CLAUDE_PID: a live session named by the script makes it deliver, without the chain" "$out"; fi
  assert_eq "CLAUDE_PID: ... in exactly one row" "1" "$(printf '%s\n' "$out" | grep -c '^shared ')"
  : > "$log"
  out="$(arm_as shared)"
  if printf '%s\n' "$out" | grep -q 'already delivering (PID 602)'; then ok "CLAUDE_PID arm: the next arm steps aside for it"
  else bad "CLAUDE_PID arm: the next arm steps aside for it" "$out"; fi
  assert_eq "CLAUDE_PID arm: ... and ends nothing" "" "$(cat "$log")"

  # A wrapper that HAS a row of its own, but whose chain the inventory saw broken (0): the
  # live session raises that row instead of adding a second one with the same pid.
  mk_stub "$inv_std"$'\nwrapper|shared|601|401|0|09-01 10:05\nclaudepid|-|41|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*delivering'; then ok "CLAUDE_PID: a wrapper row below no claude.exe is raised by the live session"
  else bad "CLAUDE_PID: a wrapper row below no claude.exe is raised by the live session" "$out"; fi
  if printf '%s\n' "$out" | grep -qE 'DOUBLE|REMNANT|ORPHANED'; then bad "CLAUDE_PID: ... and it is neither doubled nor a remnant" "$out"
  else ok "CLAUDE_PID: ... and it is neither doubled nor a remnant"; fi

  # Controls: each time one condition fails, the old rule decides -- here a remnant.
  mk_stub "$inv_std"$'\n'"$chain"$'\nclaudepid|-|41|100|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*REMNANT'; then ok "CLAUDE_PID control: a session younger than the script (reused pid) does not count"
  else bad "CLAUDE_PID control: a session younger than the script (reused pid) does not count" "$out"; fi
  mk_stub "$inv_std"$'\n'"$chain"$'\nclaudepid|-|43|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*REMNANT'; then ok "CLAUDE_PID control: a session that is not alive does not count"
  else bad "CLAUDE_PID control: a session that is not alive does not count" "$out"; fi
  mkenv 9102 PATH=/usr/bin CLAUDE_PID=4x1 HOME=/h
  mk_stub "$inv_std"$'\n'"$chain"$'\nclaudepid|-|41|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*REMNANT'; then ok "CLAUDE_PID control: a value that is not a number does not count"
  else bad "CLAUDE_PID control: a value that is not a number does not count" "$out"; fi
  mkenv 9102 PATH=/usr/bin NOT_CLAUDE_PID=41 HOME=/h
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*REMNANT'; then ok "CLAUDE_PID control: only the exact name counts"
  else bad "CLAUDE_PID control: only the exact name counts" "$out"; fi
  mkenv 9102 PATH=/usr/bin CLAUDE_PID=41 HOME=/h
  out="$(WATCH_BRIDGE_PROC=0 wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*REMNANT'; then ok "CLAUDE_PID control: without /proc it is a remnant as before"
  else bad "CLAUDE_PID control: without /proc it is a remnant as before" "$out"; fi
  # An id-less arm as the shell stays with `resolve_unknown_arms`, the variable or not.
  mkproc 9103 603 9101 bash /x/watch-bridge.sh other
  mk_stub "$inv_std"$'\n'"$chain"$'\nunknown|600|601|401|1|09-01 10:05\nclaudepid|-|41|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -q 'without a determinable session id' &&
     ! printf '%s\n' "$out" | grep -qE '^shared +602 .*delivering'; then
    ok "CLAUDE_PID: an id-less arm as the shell stays reported, nothing is invented"
  else bad "CLAUDE_PID: an id-less arm as the shell stays reported, nothing is invented" "$out"; fi
  rm -rf "$W/proc/9103"
  # The shell is gone: the harness has ended the task, even though the session lives.
  mkproc 9102 602 1 bash /x/watch-bridge.sh shared --once
  mkenv 9102 PATH=/usr/bin CLAUDE_PID=41 HOME=/h
  mk_stub "$inv_std"$'\n'"$chain"$'\nclaudepid|-|41|5000|0|'
  out="$(WATCH_BRIDGE_PROC="$W/proc" wb --status shared)"
  if printf '%s\n' "$out" | grep -qE '^shared +602 .*ORPHANED'; then ok "CLAUDE_PID: without an msys parent the script stays ORPHANED, the live session notwithstanding"
  else bad "CLAUDE_PID: without an msys parent the script stays ORPHANED" "$out"; fi

  # PowerShell half: the id classification itself, against a synthetic process table.
  if ! has_inventory; then
    printf '  skip no PowerShell -- the id classification cannot be exercised here\n'
    return 0
  fi
  local block
  block="$(awk '/^\$rx  = / {p=1} /^# --- Orphaned ConPTY hosts/ {p=0} p' "$WATCHER")"
  if [[ -z "$block" ]]; then bad "the id block is found in the script"; return 0; fi
  ok "the id block is found in the script"
  printf '%s\n' "$block" > "$W/ids.ps1"
  mkdir -p "$W/sid"; printf 'shared\n' > "$W/sid/.session-id"
  cat > "$W/idfix.ps1" <<'PS1'
$now = Get-Date
$all = @{}
function P($pid_, $parent, $name, $cl) {
  $all[[int]$pid_] = [pscustomobject]@{ Name=$name; ProcessId=$pid_; ParentProcessId=$parent;
    CreationDate=$now.AddSeconds(-300); CommandLine=$cl }
}
P 40  1  'claude.exe' 'claude'
P 111 1  'bash.exe'   'bash /x/watch-bridge.sh app'
P 112 40 'bash.exe'   'bash -c "bash /x/watch-bridge.sh app"'
P 222 40 'bash.exe'   'bash -c "bash /x/watch-bridge.sh $(head -1 .session-id)"'
P 223 40 'bash.exe'   ('bash -c "bash /x/watch-bridge.sh $(head -1 ' + $env:SIDDIR + '/.session-id)"')
P 224 40 'bash.exe'   'bash -c "bash /x/watch-bridge.sh --status"'
. $env:CLASSIFY
PS1
  out="$( SIDDIR="$(cygpath -w "$W/sid" 2>/dev/null || printf '%s' "$W/sid")" \
          CLASSIFY="$(cygpath -w "$W/ids.ps1" 2>/dev/null || printf '%s' "$W/ids.ps1")" \
          powershell.exe -NoProfile -NonInteractive -File "$(cygpath -w "$W/idfix.ps1" 2>/dev/null || printf '%s' "$W/idfix.ps1")" \
          2>&1 | tr -d '\r' | sed 's/|[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]$//' | LC_ALL=C sort )"
  # Every bash.exe also yields a `winpar` row (pid | age | parent pid) for `drop_own_tree`,
  # which consumes them before anyone else reads the inventory. Checked here once, then
  # left out of the classification below.
  if printf '%s\n' "$out" | grep -qx 'winpar|-|112|300|40|'; then
    ok "each bash.exe also yields its parent edge for the own-tree filter"
  else bad "each bash.exe also yields its parent edge for the own-tree filter" "$out"; fi
  out="$(printf '%s\n' "$out" | grep -v '^winpar|' | paste -sd' ' - )"
  # The literal id resolves twice (script and wrapper), the path-ful `.session-id` form
  # resolves by reading the file, the path-less one becomes `unknown`, and the one-shot
  # `--status` call is not an arm at all -- otherwise every diagnostic run would report itself.
  # The `unknown` row leaves PowerShell with its Windows PARENT pid in the id field (40, the
  # claude.exe) and its real `under-claude` value: `resolve_unknown_arms` needs both and
  # puts the `-` back before anyone else reads the row.
  assert_eq "classification: literal and path-ful resolve, path-less becomes 'unknown', one-shot is ignored" \
    "script|app|111|300|0 unknown|40|222|300|1 wrapper|app|112|300|1 wrapper|shared|223|300|1" "$out"

  # The `claudepid` row carries the age of the claude.exe in field 4. `mark_script_readers`
  # needs it to tell a real parent from a reused pid; the stubs above hand it in by hand, so
  # only this case sees whether the inventory really writes it (a mutation that put 0 there
  # stayed green until this one).
  block="$(awk '/^# --- Live claude.exe/ {p=1} /^PS_INV$/ {p=0} p' "$WATCHER")"
  printf '%s\n' "$block" > "$W/claudepid.ps1"
  out="$( CLASSIFY="$(cygpath -w "$W/claudepid.ps1" 2>/dev/null || printf '%s' "$W/claudepid.ps1")" \
          powershell.exe -NoProfile -NonInteractive -File "$(cygpath -w "$W/idfix.ps1" 2>/dev/null || printf '%s' "$W/idfix.ps1")" \
          2>&1 | tr -d '\r' | paste -sd' ' - )"
  assert_eq "inventory: the claudepid row names the age of the claude.exe" "claudepid|-|40|300|0|" "$out"
}

# --------------------------------------------------------------------------
# close-cc-sessions.ps1: the fifth line names what still runs
# --------------------------------------------------------------------------
#
# The script closes mintty windows. A background session has none, and one kept running for a
# day while the script said "Done". The fifth line reads the session registry and names every
# session that is still alive -- and terminates none of them.
# The watcher line of close-cc-sessions.ps1 spares the watcher of a live session. It used to
# recognise that session by `watch-bridge.sh` in the command line of the wrapper; since Claude
# Code may hand the command over on stdin, the watchers of live sessions were marked 'kill'.
# `Test-ShellUnderClaude` reads the shell from the watcher's sign of life and believes it only
# as far as the process table confirms it. Checked here against a synthetic table: 40 is a
# claude.exe, 600 the starter below it, 601 the msys shell, 602 the script.
closewatcher_cases() { # $1 = the script, $2 = a scratch directory
  local closeps="$1" W="$2" a b c out
  a="$(grep -n 'elseif (\$aktiv -contains \$id)' "$closeps" | head -1 | cut -d: -f1)"
  b="$(grep -n 'elseif (Test-ShellUnderClaude \$w \$id \$byId)' "$closeps" | head -1 | cut -d: -f1)"
  c="$(grep -n 'elseif (\$undetermined -gt 0)' "$closeps" | head -1 | cut -d: -f1)"
  if [[ -n "$a" && -n "$b" && -n "$c" && "$b" -gt "$a" && "$b" -lt "$c" ]]; then
    ok "watcher line: the sign of life is asked before a watcher is marked 'kill'"
  else bad "watcher line: the sign of life is asked before a watcher is marked 'kill'" "aktiv=$a shell=$b undetermined=$c"; fi
  if ! has_inventory; then
    printf '  skip no PowerShell -- the shell check cannot be exercised here\n'
    return 0
  fi
  cat > "$W/shellfix.ps1" <<'PS1'
$src = [System.IO.File]::ReadAllText($env:CLOSEPS)
$m = [regex]::Match($src, '(?ms)^function Test-ShellUnderClaude\(.*?^\}')
if (-not $m.Success) { 'BAD function not found'; exit 1 }
Invoke-Expression $m.Value
$tmp = $env:FIXTMP
$env:TMP = $tmp; $env:TEMP = $tmp
$t = Get-Date
function Tab([int]$shellAge = 100, [int]$starterAge = 100, [int]$starterParent = 40) {
    $b = @{}
    function P($id, $par, $name, $age) { $b[[int]$id] = [pscustomobject]@{ ProcessId = $id; ParentProcessId = $par; Name = $name; CreationDate = $t.AddSeconds(-$age) } }
    P 40 1 'claude.exe' 500; P 41 1 'explorer.exe' 500; P 45 40 'claude.exe' 400; P 46 40 'cmd.exe' 450
    P 47 1 'claude.exe' 50
    P 600 $starterParent 'bash.exe' $starterAge; P 601 600 'bash.exe' $shellAge; P 602 9999 'bash.exe' 99
    return $b
}
function Sign([string]$name, [string]$text) { Get-ChildItem $tmp | Remove-Item -Force; if ($name) { [System.IO.File]::WriteAllText((Join-Path $tmp $name), $text) } }
function Case([string]$name, [bool]$want, [hashtable]$tab) {
    $got = [bool](Test-ShellUnderClaude $tab[602] 'app' $tab)
    if ($got -eq $want) { "OK  $name" } else { "BAD $name (got $got)" }
}
$good = "2786823`nshell=601`nscript=602`n"
Sign 'watch-bridge-alive-app-123' $good;                          Case 'a shell below claude.exe: the session is alive' $true (Tab)
Sign '' '';                                                       Case 'no sign of life: no' $false (Tab)
Sign 'watch-bridge-alive-app-123' "2786823`n";                    Case 'line 1 only (older watcher): no' $false (Tab)
Sign 'watch-bridge-alive-app-123' "2786823`nshell=`nscript=`n";   Case 'empty values: no' $false (Tab)
Sign 'watch-bridge-alive-app-123' "2786823`nshell=601`nscript=600`n"; Case 'the file names another script: no' $false (Tab)
Sign 'watch-bridge-alive-app-x-123' $good;                        Case 'the sign of life of another id: no' $false (Tab)
Sign 'watch-bridge-alive-app-123' $good;                          Case 'a shell younger than the script: no' $false (Tab -shellAge 50)
Sign 'watch-bridge-alive-app-123' $good;                          Case 'a starter younger than the shell: no' $false (Tab -starterAge 60)
Sign 'watch-bridge-alive-app-123' $good;                          Case 'a chain that does not end at claude.exe: no' $false (Tab -starterParent 41)
Sign 'watch-bridge-alive-app-123' $good;                          Case 'a chain through a foreign process: no' $false (Tab -starterParent 46)
Sign 'watch-bridge-alive-app-123' "2786823`nshell=45`nscript=602`n"; Case 'the shell is no bash.exe: no' $false (Tab)
Sign 'watch-bridge-alive-app-123' "2786823`nshell=777`nscript=602`n"; Case 'the shell is not alive: no' $false (Tab)
# claude=<pid>: the session named by the watcher. Each case has a chain that does NOT stand
# (the starter hangs below explorer.exe 41), so only the fourth line can say yes. 47 is a
# claude.exe younger than the script (age 50 against 99: a reused pid).
$ses = "2786823`nshell=601`nscript=602`nclaude=40`n"
Sign 'watch-bridge-alive-app-123' $ses;                           Case 'claude=: a live session without the chain: the session is alive' $true (Tab -starterParent 41)
Sign 'watch-bridge-alive-app-123' "2786823`nshell=601`nscript=602`nclaude=777`n"; Case 'claude=: a session that is not alive: no' $false (Tab -starterParent 41)
Sign 'watch-bridge-alive-app-123' "2786823`nshell=601`nscript=602`nclaude=46`n";  Case 'claude=: a process that is no claude.exe: no' $false (Tab -starterParent 41)
Sign 'watch-bridge-alive-app-123' "2786823`nshell=601`nscript=602`nclaude=47`n";  Case 'claude=: a claude.exe younger than the script: no' $false (Tab -starterParent 41)
Sign 'watch-bridge-alive-app-123' $ses;                           Case 'claude=: a shell younger than the script: no' $false (Tab -starterParent 41 -shellAge 50)
Sign 'watch-bridge-alive-app-123' "2786823`nshell=777`nscript=602`nclaude=40`n";  Case 'claude=: a shell that is not alive: no' $false (Tab -starterParent 41)
PS1
  mkdir -p "$W/fixtmp"
  out="$( CLOSEPS="$(cygpath -w "$closeps" 2>/dev/null || printf '%s' "$closeps")" \
          FIXTMP="$(cygpath -w "$W/fixtmp" 2>/dev/null || printf '%s' "$W/fixtmp")" \
          powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass \
            -File "$(cygpath -w "$W/shellfix.ps1" 2>/dev/null || printf '%s' "$W/shellfix.ps1")" 2>&1 | tr -d '\r' )"
  assert_eq "watcher line: all eighteen cases of the shell check ran" "18" "$(printf '%s\n' "$out" | grep -cE '^(OK|BAD) ')"
  local line
  while IFS= read -r line; do
    case "$line" in
      "OK  "*)  ok  "watcher line: ${line#OK  }" ;;
      "BAD "*)  bad "watcher line: ${line#BAD }" "$out" ;;
    esac
  done <<< "$out"
}

test_closesessions() {
  head_ "close-cc-sessions: sessions that survive closing are named"
  local closeps="$ROOT/launcher/close-cc-sessions.ps1" W
  W="$(mktemp -d "$TMPROOT/closesess.XXXXXX")"
  closewatcher_cases "$closeps" "$W"

  # Structural half, everywhere: the line must not be able to kill, and both ways out of the
  # script must pass it -- the early "no window found" return is the very case it was built for.
  local body
  body="$(awk '/^function Get-RunningSessions/ {p=1} /^if \(\$RemnantsOnly\)/ {p=0} p' "$closeps")"
  if [[ -n "$body" ]] && ! printf '%s\n' "$body" | grep -qE 'Stop-Target|taskkill|Stop-Process'; then
    ok "the fifth line contains no kill"
  else bad "the fifth line contains no kill" "$(printf '%s\n' "$body" | grep -nE 'Stop-Target|taskkill|Stop-Process')"; fi
  local nowin early last done_
  nowin="$(grep -n 'No Claude remote-control windows found' "$closeps" | head -1 | cut -d: -f1)"
  early="$(grep -n '^    Show-RunningSessions ' "$closeps" | head -1 | cut -d: -f1)"
  last="$(grep -n '^Show-RunningSessions ' "$closeps" | tail -1 | cut -d: -f1)"
  done_="$(grep -n 'Done. You can shut the machine down now' "$closeps" | head -1 | cut -d: -f1)"
  if [[ -n "$nowin" && -n "$early" && "$early" -gt "$nowin" && "$early" -le $((nowin + 5)) ]]; then
    ok "... it also runs when there was no window to close"
  else bad "... it also runs when there was no window to close" "nowin=$nowin call=$early"; fi
  if [[ -n "$last" && -n "$done_" && "$last" -lt "$done_" ]]; then
    ok "... and before the script says 'Done'"
  else bad "... and before the script says 'Done'" "call=$last done=$done_"; fi

  # Executable half, Windows only: the registry is redirected through USERPROFILE, the
  # processes behind it are real. A copy of sleep.exe under the name claude.exe stands in for
  # a session -- the line asks the process table for that name, so nothing less would do.
  if ! has_inventory || [[ ! -r /proc/$$/winpid ]]; then
    printf '  skip no PowerShell or no winpid -- the registry reading cannot be exercised here\n'
    return 0
  fi
  # SAFETY RAIL: this half STARTS the script, and the script closes windows. It may only run
  # with a switch it binds; an unknown switch would be accepted silently and the script would
  # close every Claude window on the machine -- which happened once, when the suite was pointed
  # at a variant whose check switch had another name. So the script must declare -SessionCheck
  # and carry [CmdletBinding()] right above its param block (then any unknown switch fails
  # with exit 1 instead of running). Missing either: refuse, do not start it.
  local before_param
  before_param="$(grep -B1 '^param(' "$closeps" | head -1 | tr -d '\r')"
  if [[ "$before_param" != '[CmdletBinding()]' ]] ||
     ! awk '/^param\(/ {p=1} p {print} p && /^\)/ {exit}' "$closeps" | tr -d '\r' | grep -qE '^ *\[switch\]\$SessionCheck,? *$'; then
    bad "REFUSING to start close-cc-sessions.ps1: it needs [CmdletBinding()] above param() and a -SessionCheck switch" \
        "line above param: [$before_param]"
    return 0
  fi
  ok "safety rail: the script binds -SessionCheck and refuses unknown switches"
  local sleepexe; sleepexe="$(command -v sleep)"
  cp "$sleepexe" "$W/claude.exe" 2>/dev/null || cp "$sleepexe.exe" "$W/claude.exe"
  "$W/claude.exe" 120 & local fp=$!
  # Wait for the exec: right after the fork the winpid is still the forked bash's, and it
  # changes when sleep takes over (read too early, the pid named a process already gone).
  local wp="" exe="" i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    { read -r exe < "/proc/$fp/exename"; } 2>/dev/null
    # msys shows the name without its extension.
    [[ "$exe" == */claude || "$exe" == */claude.exe ]] && { read -r wp < "/proc/$fp/winpid"; } 2>/dev/null && break
    sleep 0.2
  done
  local start
  start="$(powershell.exe -NoProfile -NonInteractive -Command \
    "(Get-CimInstance Win32_Process -Filter 'ProcessId=$wp').CreationDate.ToFileTimeUtc()" 2>/dev/null | tr -d '\r')"
  if [[ -z "$wp" || ! "$start" =~ ^[0-9]+$ ]]; then
    bad "the stand-in claude.exe is in the process table" "winpid=$wp start=$start"
    kill "$fp" 2>/dev/null; return 0
  fi
  ok "the stand-in claude.exe is in the process table"
  local self; read -r self < "/proc/$$/winpid"

  local home reg; home="$W/home"; reg="$home/.claude/sessions"; mkdir -p "$reg"
  # No backslash and no quote in any value -- the entries are built with printf.
  entry() { # $1=file $2=pid $3=procStart|- $4=kind $5=entrypoint $6=name
    if [[ "$3" == - ]]; then
      printf '{"pid":%s,"cwd":"C:/probe/%s","kind":"%s","entrypoint":"%s","name":"%s"}' "$2" "$6" "$4" "$5" "$6" > "$reg/$1.json"
    else
      printf '{"pid":%s,"procStart":"%s","cwd":"C:/probe/%s","kind":"%s","entrypoint":"%s","name":"%s"}' "$2" "$3" "$6" "$4" "$5" "$6" > "$reg/$1.json"
    fi
  }
  check() {
    USERPROFILE="$(cygpath -w "$home")" powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass \
      -File "$(cygpath -w "$closeps")" -SessionCheck 2>&1 | tr -d '\r'
  }
  local out lines

  out="$(check)"
  if printf '%s\n' "$out" | grep -qx '  none' && ! printf '%s\n' "$out" | grep -q 'PID'; then
    ok "an empty registry: 'none'"
  else bad "an empty registry: 'none'" "$out"; fi

  entry 1 "$wp" "$start" bg cli zz-background
  entry 2 "$wp" "$((start + 100000000))" bg cli reused-pid
  entry 3 3999996 "$start" bg cli dead-pid
  entry 4 "$self" - bg cli other-program
  entry 5 "$wp" "$((start + 9000000))" interactive claude-desktop aa-desktop
  entry 6 "$wp" - interactive cli mm-window
  printf '{"pid": 12, "cwd": "C:/x"' > "$reg/broken.json"
  out="$(check)"
  lines="$(printf '%s\n' "$out" | sed -n 's/^  - \([^ ]*\)  (PID [0-9]*, \(.*\))  .*$/\1=\2/p' | paste -sd'|' -)"
  assert_eq "live entries are named with their kind, sorted; dead pid, reused pid, another program and a broken file are not" \
    "aa-desktop=desktop-app chat|mm-window=session in an open window|zz-background=background session, no window" "$lines"
  if printf '%s\n' "$out" | grep -q "(PID $wp, background session, no window)  C:/probe/zz-background"; then
    ok "... with pid and folder"
  else bad "... with pid and folder" "$out"; fi
  assert_eq "... and the command that ends background sessions, once" "1" \
    "$(printf '%s\n' "$out" | grep -c 'claude daemon stop --any')"
  if printf '%s\n' "$out" | grep -qiE 'ConvertFrom-Json|exception|CategoryInfo'; then
    bad "... and the broken file raises no error" "$out"
  else ok "... and the broken file raises no error"; fi

  rm -f "$reg"/*.json
  entry 5 "$wp" "$start" interactive claude-desktop aa-desktop
  out="$(check)"
  if printf '%s\n' "$out" | grep -q 'desktop-app chat' && ! printf '%s\n' "$out" | grep -q 'daemon'; then
    ok "without a background session the daemon command is not offered"
  else bad "without a background session the daemon command is not offered" "$out"; fi

  kill "$fp" 2>/dev/null; wait "$fp" 2>/dev/null
  unset -f entry check
}

# --------------------------------------------------------------------------
# link-memory: profile memory -> repo, linked
# --------------------------------------------------------------------------

test_linkmemory() {
  head_ "link-memory: profile memory moves into the repo, profile path becomes a link"
  local LM="$ROOT/launcher/link-memory.sh"
  local cfg="$TMPROOT/lmcfg.$RANDOM"; mkdir -p "$cfg"
  local repo="$TMPROOT/lmrepo.$RANDOM"; mkdir -p "$repo"
  # the slug the way Claude Code derives it (Windows form under msys, every non-alnum -> '-')
  local native slug mem out rc
  native="$(cygpath -w "$repo" 2>/dev/null || printf '%s' "$repo")"
  slug="$(slug_of "$repo")"
  mem="$cfg/projects/$slug/memory"
  mkdir -p "$mem"; echo idx > "$mem/MEMORY.md"; echo a > "$mem/a.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" -n "$repo" 2>&1)" || rc=$?
  assert_eq "-n: exit 0" "0" "$rc"
  assert_eq "-n changes nothing" "" "$(ls -A "$repo")"
  if printf '%s\n' "$out" | grep -qF '[move] 2 file(s) exist only in the profile'; then ok "-n announces the move"; else bad "-n announces the move" "$out"; fi
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" "$repo" 2>&1)" || rc=$?
  assert_eq "link: exit 0" "0" "$rc"
  assert_eq "the files moved into the repo" "MEMORY.md a.md" "$(ls -A "$repo/memory" | LC_ALL=C sort | paste -sd' ' -)"
  assert_eq "ls through the link shows the repo" "MEMORY.md a.md" "$(ls -A "$mem" | LC_ALL=C sort | paste -sd' ' -)"
  echo b > "$mem/b.md"
  assert_eq "a write through the link lands in the repo" "b" "$(cat "$repo/memory/b.md")"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" "$repo" 2>&1)" || rc=$?
  if [[ $rc -eq 0 ]] && printf '%s\n' "$out" | grep -q 'already linked'; then ok "second run: already linked, exit 0"; else bad "second run: already linked, exit 0" "$out"; fi
  # same file, different content on both sides -> abort, nothing touched
  local cfg2="$TMPROOT/lmcfg2.$RANDOM" mem2; mem2="$cfg2/projects/$slug/memory"; mkdir -p "$mem2"
  echo other > "$mem2/a.md"; echo idx > "$mem2/MEMORY.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg2" bash "$LM" "$repo" 2>&1)" || rc=$?
  assert_eq "conflict -> exit 1" "1" "$rc"
  assert_eq "conflict -> profile untouched" "other idx" "$(cat "$mem2/a.md" "$mem2/MEMORY.md" | paste -sd' ' -)"
  assert_eq "conflict -> repo untouched" "a" "$(cat "$repo/memory/a.md")"
  if printf '%s\n' "$out" | grep -q 'a.md'; then ok "conflict names the file"; else bad "conflict names the file" "$out"; fi
  # The session does the consolidating, so the abort has to hand it enough to start:
  # both full paths and how much differs. Bare filenames meant searching first.
  if printf '%s\n' "$out" | grep -q 'line(s) differ'; then
    ok "conflict states how much differs"
  else bad "conflict states how much differs" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'profile: .*a\.md' && printf '%s\n' "$out" | grep -q 'target:  .*a\.md'; then
    ok "conflict gives both full paths"
  else bad "conflict gives both full paths" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'consolidates them itself'; then
    ok "conflict says who merges"
  else bad "conflict says who merges" "$out"; fi
  # no profile memory at all -> created and linked
  local cfg3="$TMPROOT/lmcfg3.$RANDOM"; mkdir -p "$cfg3"
  CLAUDE_CONFIG_DIR="$cfg3" bash "$LM" "$repo" >/dev/null 2>&1
  assert_eq "missing profile memory -> link created" "MEMORY.md a.md b.md" "$(ls -A "$cfg3/projects/$slug/memory" | LC_ALL=C sort | paste -sd' ' -)"
  # the index differs on both sides (the normal case for a second machine): merged, not a conflict
  local cfg4="$TMPROOT/lmcfg4.$RANDOM" mem4; mem4="$cfg4/projects/$slug/memory"; mkdir -p "$mem4"
  printf 'idx\n- [nb](nb.md) only here\n' > "$mem4/MEMORY.md"; echo nb > "$mem4/nb.md"; echo a > "$mem4/a.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg4" bash "$LM" "$repo" 2>&1)" || rc=$?
  assert_eq "index merge: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -q '^\[index\] MEMORY.md differs on both sides -- 1 line(s)'; then ok "index merge is announced with the line count"; else bad "index merge is announced with the line count" "$out"; fi
  assert_eq "index merge: repo lines first, then the profile-only line" "idx - [nb](nb.md) only here" "$(paste -sd' ' "$repo/memory/MEMORY.md")"
  assert_eq "index merge: the profile-only file moved as well" "nb" "$(cat "$repo/memory/nb.md")"
  assert_eq "index merge: no backup left behind" "" "$(ls "$repo/memory" | grep pre-link)"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg4" bash "$LM" "$repo" 2>&1)" || rc=$?
  if [[ $rc -eq 0 ]] && printf '%s\n' "$out" | grep -q 'already linked'; then ok "index merge: second run already linked"; else bad "index merge: second run already linked" "$out"; fi

  # --cloud: the target is <SESSION_MEMORY_DIR>/<id>, the repo stays untouched
  local cloud="$TMPROOT/lmcloud.$RANDOM"; mkdir -p "$cloud"
  local cfg5="$TMPROOT/lmcfg5.$RANDOM" repo5 slug5 mem5
  repo5="$TMPROOT/lmrepo5.$RANDOM"; mkdir -p "$repo5"
  slug5="$(slug_of "$repo5")"
  mem5="$cfg5/projects/$slug5/memory"; mkdir -p "$mem5"; echo idx > "$mem5/MEMORY.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg5" bash "$LM" --cloud "$repo5" 2>&1)" || rc=$?
  assert_eq "--cloud without SESSION_MEMORY_DIR: refused, not guessed" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'no sync folder configured'; then ok "... and says how to configure it"; else bad "... and says how to configure it" "$out"; fi
  rc=0; out="$(SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfg5" bash "$LM" --cloud "$repo5" 2>&1)" || rc=$?
  assert_eq "--cloud: exit 0" "0" "$rc"
  assert_eq "--cloud: the id defaults to the directory name" "MEMORY.md" "$(ls -A "$cloud/${repo5##*/}" 2>/dev/null)"
  assert_eq "--cloud: nothing lands in the repo" "" "$(ls -A "$repo5")"
  assert_eq "--cloud: ls through the link shows the cloud folder" "MEMORY.md" "$(ls -A "$mem5")"
  if printf '%s\n' "$out" | grep -q 'no commit'; then ok "--cloud: the closing line says no commit is needed"; else bad "--cloud: the closing line says no commit is needed" "$out"; fi
  # .session-id (line 1) names the folder; --name overrides it
  local cfg6="$TMPROOT/lmcfg6.$RANDOM" repo6
  repo6="$TMPROOT/lmrepo6.$RANDOM"; mkdir -p "$repo6"; printf 'app-x\n/some/tree\n' > "$repo6/.session-id"
  SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfg6" bash "$LM" --cloud "$repo6" >/dev/null 2>&1
  if [[ -d "$cloud/app-x" ]]; then ok "--cloud: line 1 of .session-id names the folder"; else bad "--cloud: line 1 of .session-id names the folder" "$(ls "$cloud")"; fi
  local cfg7="$TMPROOT/lmcfg7.$RANDOM"
  SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfg7" bash "$LM" --cloud --name custom "$repo6" >/dev/null 2>&1
  if [[ -d "$cloud/custom" ]]; then ok "--cloud --name wins over .session-id"; else bad "--cloud --name wins over .session-id" "$(ls "$cloud")"; fi
  # the id is lower-cased whatever its source -- two machines must not create two folders
  local cfg8="$TMPROOT/lmcfg8.$RANDOM"
  SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfg8" bash "$LM" --cloud --name MiXeD "$repo6" >/dev/null 2>&1
  if [[ -d "$cloud/mixed" ]]; then ok "--name is lower-cased"; else bad "--name is lower-cased" "$(ls "$cloud")"; fi
  local cfg9="$TMPROOT/lmcfg9.$RANDOM" repo9
  repo9="$TMPROOT/Capitalised.$RANDOM"; mkdir -p "$repo9"
  SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfg9" bash "$LM" --cloud "$repo9" >/dev/null 2>&1
  if [[ -d "$cloud/$(printf '%s' "${repo9##*/}" | tr 'A-Z' 'a-z')" ]]; then
    ok "a capitalised directory name is lower-cased too"
  else bad "a capitalised directory name is lower-cased too" "$(ls "$cloud")"; fi
  local cfg10="$TMPROOT/lmcfg10.$RANDOM" repo10
  repo10="$TMPROOT/lmrepo10.$RANDOM"; mkdir -p "$repo10"; printf 'App-X\n' > "$repo10/.session-id"
  SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfg10" bash "$LM" --cloud "$repo10" >/dev/null 2>&1
  if [[ -d "$cloud/app-x" ]]; then ok "a capitalised .session-id is lower-cased too"; else bad "a capitalised .session-id is lower-cased too" "$(ls "$cloud")"; fi
  rc=0; SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfg7" bash "$LM" --name custom "$repo6" >/dev/null 2>&1 || rc=$?
  assert_eq "--name without --cloud is a usage error" "64" "$rc"
  # a link that points elsewhere (repo -> cloud switch) is refused, nothing touched
  rc=0; out="$(SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --cloud "$repo" 2>&1)" || rc=$?
  assert_eq "a link to another target is refused" "1" "$rc"
  if printf '%s\n' "$out" | grep -q '\-\-relink'; then ok "... and the message names --relink"; else bad "... and the message names --relink" "$out"; fi

  # --- --relink case 1: repo mode -> cloud mode, old target inside the repo ---
  local cfgR="$TMPROOT/rlcfg.$RANDOM" repoR slugR memR cloudR
  repoR="$TMPROOT/rlrepo.$RANDOM"; mkdir -p "$repoR/memory"; cloudR="$TMPROOT/rlcloud.$RANDOM"; mkdir -p "$cloudR"
  echo idx > "$repoR/memory/MEMORY.md"; echo a > "$repoR/memory/a.md"
  slugR="$(slug_of "$repoR")"
  memR="$cfgR/projects/$slugR/memory"; mkdir -p "$(dirname "$memR")"
  CLAUDE_CONFIG_DIR="$cfgR" bash "$LM" "$repoR" >/dev/null 2>&1     # repo mode first
  rc=0; out="$(SESSION_MEMORY_DIR="$cloudR" CLAUDE_CONFIG_DIR="$cfgR" bash "$LM" --relink --cloud --name proj "$repoR" 2>&1)" || rc=$?
  assert_eq "--relink repo->cloud: exit 0" "0" "$rc"
  assert_eq "--relink moved the files to the new target" "MEMORY.md a.md" "$(ls -A "$cloudR/proj" | LC_ALL=C sort | paste -sd' ' -)"
  assert_eq "--relink: ls through the link shows the new target" "MEMORY.md a.md" "$(ls -A "$memR" | LC_ALL=C sort | paste -sd' ' -)"
  assert_eq "--relink: the old folder inside the repo is moved aside" "memory.pre-link" "$(ls -A "$repoR" | LC_ALL=C sort | paste -sd' ' -)"
  if printf '%s\n' "$out" | grep -q 'check-ignore'; then ok "--relink names the ignore-rule cross-check"; else bad "--relink names the ignore-rule cross-check" "$out"; fi
  rc=0; out="$(SESSION_MEMORY_DIR="$cloudR" CLAUDE_CONFIG_DIR="$cfgR" bash "$LM" --relink --cloud --name proj "$repoR" 2>&1)" || rc=$?
  if [[ $rc -eq 0 ]] && printf '%s\n' "$out" | grep -q 'already linked'; then ok "--relink is idempotent"; else bad "--relink is idempotent" "$out"; fi

  # --- --relink case 2: shared memory -- the other session's folder is NOT touched ---
  local cfgT="$TMPROOT/rlcfg2.$RANDOM" repoT slugT memT other cloudT
  repoT="$TMPROOT/rlrepo2.$RANDOM"; mkdir -p "$repoT"; cloudT="$TMPROOT/rlcloud2.$RANDOM"; mkdir -p "$cloudT"
  other="$TMPROOT/rlother.$RANDOM"; mkdir -p "$other"; echo idx > "$other/MEMORY.md"; echo x > "$other/x.md"
  slugT="$(slug_of "$repoT")"
  memT="$cfgT/projects/$slugT/memory"; mkdir -p "$(dirname "$memT")"
  if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]]; then
    powershell.exe -NoProfile -NonInteractive -Command \
      "New-Item -ItemType Junction -Path '$(cygpath -w "$memT")' -Target '$(cygpath -w "$other")' | Out-Null" >/dev/null 2>&1
  else
    ln -s "$other" "$memT"
  fi
  rc=0; out="$(SESSION_MEMORY_DIR="$cloudT" CLAUDE_CONFIG_DIR="$cfgT" bash "$LM" --relink --cloud --name shared "$repoT" 2>&1)" || rc=$?
  assert_eq "--relink shared: exit 0" "0" "$rc"
  assert_eq "--relink shared: files copied to the common folder" "MEMORY.md x.md" "$(ls -A "$cloudT/shared" | LC_ALL=C sort | paste -sd' ' -)"
  assert_eq "--relink shared: the other session's memory is untouched" "MEMORY.md x.md" "$(ls -A "$other" | LC_ALL=C sort | paste -sd' ' -)"
  if [[ -e "$other.pre-link" ]]; then bad "--relink shared: nothing outside the repo is renamed" "$other.pre-link exists"
  else ok "--relink shared: nothing outside the repo is renamed"; fi
  if printf '%s\n' "$out" | grep -q 'left untouched'; then ok "... and it says so"; else bad "... and it says so" "$out"; fi
  # --- the id comes from the participant table when nothing better is at hand ---
  local bridge="$TMPROOT/lmbridge.$RANDOM"; mkdir -p "$bridge"
  local repoW="$TMPROOT/app-web.$RANDOM" repoP="$TMPROOT/app-product.$RANDOM"
  mkdir -p "$repoW" "$repoP"
  # the table lists the WEB directory under the id `app`; app-product is a different id
  {
    printf '| id | session | repo / working dir |\n|---|---|---|\n'
    printf '| `app` | web | `%s` (`main`) |\n' "$(winpath_of "$repoW")"
    printf '| `app-product` | product | `%s` (`main`) |\n' "$(winpath_of "$repoP")"
  } > "$bridge/README.md"
  local cfgV="$TMPROOT/lmcfg11.$RANDOM"
  SESSION_BRIDGE_DIR="$bridge" SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfgV" \
    bash "$LM" --cloud "$repoW" >/dev/null 2>&1
  if [[ -d "$cloud/app" ]]; then ok "the id comes from the participant table, not the directory name"
  else bad "the id comes from the participant table, not the directory name" "$(ls "$cloud")"; fi
  # ... and the neighbouring id must not be caught by a prefix match
  local cfgW="$TMPROOT/lmcfg12.$RANDOM"
  SESSION_BRIDGE_DIR="$bridge" SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfgW" \
    bash "$LM" --cloud "$repoP" >/dev/null 2>&1
  if [[ -d "$cloud/app-product" ]]; then ok "a neighbouring path is not caught by a prefix match"
  else bad "a neighbouring path is not caught by a prefix match" "$(ls "$cloud")"; fi
  # .session-id still wins over the table
  local cfgX="$TMPROOT/lmcfg13.$RANDOM"; printf 'explicit\n' > "$repoW/.session-id"
  SESSION_BRIDGE_DIR="$bridge" SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfgX" \
    bash "$LM" --cloud "$repoW" >/dev/null 2>&1
  if [[ -d "$cloud/explicit" ]]; then ok ".session-id wins over the table"; else bad ".session-id wins over the table" "$(ls "$cloud")"; fi
  rm "$repoW/.session-id"
  # no bridge at all -> silent fall back to the directory name
  local cfgY="$TMPROOT/lmcfg14.$RANDOM"
  SESSION_MEMORY_DIR="$cloud" CLAUDE_CONFIG_DIR="$cfgY" bash "$LM" --cloud "$repoW" >/dev/null 2>&1
  if [[ -d "$cloud/$(printf '%s' "${repoW##*/}" | tr 'A-Z' 'a-z')" ]]; then
    ok "without a bridge the directory name is used"
  else bad "without a bridge the directory name is used" "$(ls "$cloud")"; fi
  # --relink without an existing link is a harmless no-op
  local cfgU="$TMPROOT/rlcfg3.$RANDOM" repoU
  repoU="$TMPROOT/rlrepo3.$RANDOM"; mkdir -p "$repoU"
  rc=0; SESSION_MEMORY_DIR="$cloudT" CLAUDE_CONFIG_DIR="$cfgU" bash "$LM" --relink --cloud --name fresh "$repoU" >/dev/null 2>&1 || rc=$?
  assert_eq "--relink without an existing link: harmless" "0" "$rc"
}

# --relink from one memory CLONE to another (e.g. a session that got a new id). Every other
# --relink case starts from a folder without git, and that is how this one went unseen: the
# old clone's `.git` was swept into the file list, the dry run promised a move, the real run
# aborted on `.git` as a "conflict" and advised deleting it -- through the link.
test_relinkclone() {
  head_ "link-memory --git --relink: from one memory clone to another"
  local LM="$ROOT/launcher/link-memory.sh"
  local base="$TMPROOT/rc.$RANDOM"
  local cfg="$base/cfg" cloneroot="$base/clones" repo="$base/proj"
  mkdir -p "$cfg" "$cloneroot" "$repo" "$base/bare"
  local slug mem out rc n
  slug="$(slug_of "$repo")"; mem="$cfg/projects/$slug/memory"
  for n in old new; do
    git init --bare -q "$base/bare/memory-$n.git"
    git clone -q "$base/bare/memory-$n.git" "$cloneroot/$n" 2>/dev/null
  done
  # Both clones exist, so no step needs the network; the host is unresolvable on purpose.
  lm() { CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_REPO_DIR="$cloneroot" \
         SESSION_MEMORY_SSH_HOST="example.invalid" bash "$LM" "$@" "$repo" 2>&1; }
  files() { ls -A "$1" | grep -v '^\.git' | LC_ALL=C sort | paste -sd' ' -; }

  # fixture: the tool itself links the profile memory to clone "old"
  mkdir -p "$mem"; printf -- '- [A](a.md)\n' > "$mem/MEMORY.md"; echo old-a > "$mem/a.md"
  rc=0; out="$(lm --git --name old)" || rc=$?
  assert_eq "fixture: memory linked to clone 'old'" "0" "$rc"
  assert_eq "fixture: the files are in clone 'old'" "MEMORY.md a.md" "$(files "$cloneroot/old")"
  # clone "new" already holds a memory of its own
  printf -- '- [B](b.md)\n' > "$cloneroot/new/MEMORY.md"; echo new-b > "$cloneroot/new/b.md"
  git -C "$cloneroot/new" add -A
  git -C "$cloneroot/new" -c user.name=t -c user.email=t@t commit -qm init
  git -C "$cloneroot/new" push -q origin HEAD 2>/dev/null
  local old_head; old_head="$(git -C "$cloneroot/old" rev-parse HEAD)"

  # dry run, target clone not there yet: `.git` must not be announced as a move
  rc=0; out="$(lm -n --git --relink --name fresh)" || rc=$?
  assert_eq "dry run, target clone missing: exit 0" "0" "$rc"
  assert_eq "dry run, target clone missing: only memory files move" \
    "[move] 2 file(s) exist only in the profile and come into the target: MEMORY.md a.md" \
    "$(printf '%s\n' "$out" | grep -F '[move]')"
  assert_eq "dry run creates no clone" "new old" "$(ls -A "$cloneroot" | LC_ALL=C sort | paste -sd' ' -)"

  # dry run onto the existing clone: no `.git` conflict
  rc=0; out="$(lm -n --git --relink --name new)" || rc=$?
  assert_eq "dry run onto an existing clone: exit 0" "0" "$rc"
  assert_eq "dry run onto an existing clone: only the memory file moves" \
    "[move] 1 file(s) exist only in the profile and come into the target: a.md" \
    "$(printf '%s\n' "$out" | grep -F '[move]')"
  if printf '%s\n' "$out" | grep -qF '[abort]'; then
    bad "dry run onto an existing clone: no conflict" "$out"
  else ok "dry run onto an existing clone: no conflict"; fi

  # the real move
  rc=0; out="$(lm --git --relink --name new)" || rc=$?
  assert_eq "clone-to-clone move: exit 0" "0" "$rc"
  assert_eq "ls through the link shows the merged memory" "MEMORY.md a.md b.md" "$(files "$mem")"
  assert_eq "the index carries both entries" "- [A](a.md) - [B](b.md)" \
    "$(LC_ALL=C sort "$cloneroot/new/MEMORY.md" | paste -sd' ' -)"
  assert_eq "the move reached the new remote" "MEMORY.md a.md b.md" \
    "$(git --git-dir="$base/bare/memory-new.git" ls-tree --name-only HEAD | grep -v '^\.git' | LC_ALL=C sort | paste -sd' ' -)"
  assert_eq "the commit names where it came from" "memory: moved from old" \
    "$(git --git-dir="$base/bare/memory-new.git" log -1 --format=%s | sed 's/ (.*//')"
  # the old clone is another place's memory, and its repository stays whole
  assert_eq "the old clone keeps its files" "MEMORY.md a.md" "$(files "$cloneroot/old")"
  assert_eq "the old clone keeps its history" "$old_head" "$(git -C "$cloneroot/old" rev-parse HEAD 2>&1)"
  assert_eq "the old clone has nothing uncommitted" "" "$(git -C "$cloneroot/old" status --porcelain 2>&1)"
  assert_eq "the new clone still pushes to its own remote" "memory-new.git" \
    "$(git -C "$cloneroot/new" remote get-url origin | sed 's|.*/||')"
}

# --------------------------------------------------------------------------
# memory stamp + launcher display
# --------------------------------------------------------------------------

test_stamp() {
  head_ "memory: the wrap stamp and what the launcher makes of it"
  local LM="$ROOT/launcher/link-memory.sh"
  local cfg="$TMPROOT/stcfg.$RANDOM" repo slug mem out
  repo="$TMPROOT/strepo.$RANDOM"; mkdir -p "$repo"
  slug="$(slug_of "$repo")"
  mem="$cfg/projects/$slug/memory"; mkdir -p "$mem"
  echo idx > "$mem/MEMORY.md"; echo a > "$mem/a.md"; echo b > "$mem/b.md"
  state() { # -> the launcher's lines for this project
    ( export CLAUDE_CONFIG_DIR="$cfg"
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      cc_memory_state proj "$repo" 2>&1 )
  }
  assert_eq "no stamp -> the launcher says nothing" "" "$(state)"

  # --- the defect this branch carried: `$mem` is a directory whether or not it is linked, so
  # stamping an UNLINKED profile folder used to succeed silently. Reported from the field: the
  # stamp was green, the count was the profile folder's, and what warned was the *next* call,
  # `--push`. Whoever only stamps gets a wrap-up that looks clean over a memory that stays on
  # the machine. It warns now -- and still exits 0, because this sits in the saving path and an
  # abort could stop the ritual before it ever reaches the push that warns.
  local rc=0
  out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --stamp "$repo" 2>&1)" || rc=$?
  assert_eq "unlinked: exit stays 0 -- the saving path must not be blocked" "0" "$rc"
  if printf '%s\n' "$out" | grep -q 'profile folder with NO link'; then
    ok "unlinked: the stamp says the folder travels nowhere"
  else bad "unlinked: the stamp says the folder travels nowhere" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'UNLINKED, vouches for nothing'; then
    ok "... and on stdout too, which is where a green-looking wrap-up is read"
  else bad "... and on stdout too, which is where a green-looking wrap-up is read" "$out"; fi
  # The state is in the MESSAGE, never in the file. Writing it as a second line was built and
  # taken back out: `read` never sees a second line, but `cut -d' ' -f3 < file` and
  # `wc -w < file` read the whole file, and two cases in this suite went red within the minute
  # (`want [0] got [0\nfolder]`). A stamp whose line count varies breaks every reader that does
  # not take it line by line -- so the file stays one line with three fields, linked or not.
  assert_eq "unlinked: the file stays ONE line" "1" "$(wc -l < "$mem/.last-wrap" | tr -d ' ')"
  assert_eq "unlinked: and exactly three fields, like every other stamp" "3" \
    "$(wc -w < "$mem/.last-wrap" | tr -d ' ')"
  assert_eq "unlinked: the launcher parses it and stays quiet" "" "$(state)"

  # --- from here the normal case, which is what real use looks like: linked. The link is made
  # with the script itself, so this stays portable (junction on Windows, symlink elsewhere).
  CLAUDE_CONFIG_DIR="$cfg" bash "$LM" "$repo" >/dev/null 2>&1
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --stamp "$repo" 2>&1)" || rc=$?
  assert_eq "linked: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -q 'NO link'; then
    bad "linked: no false alarm (a false alarm here would block saving)" "$out"
  else ok "linked: no false alarm (a false alarm here would block saving)"; fi
  assert_eq "the stamp does not count itself" "3" "$(cut -d' ' -f3 < "$mem/.last-wrap")"
  assert_eq "one line, three fields" "3" "$(wc -w < "$mem/.last-wrap" | tr -d ' ')"
  assert_eq "the stamp is UTC in the protocol format" "0" \
    "$(cut -d' ' -f2 < "$mem/.last-wrap" | grep -cvE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$')"
  assert_eq "own host, complete -> still silent" "" "$(state)"
  # the case the count exists for: the stamp arrived, the files did not
  rm "$mem/a.md" "$mem/b.md"
  out="$(state)"
  if printf '%s\n' "$out" | grep -qF '[memory] proj: 3 file(s) expected, 1 present'; then
    ok "shortfall is reported with both numbers"
  else bad "shortfall is reported with both numbers" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'reads the memory ONCE at start'; then
    ok "... and names what to do about it"
  else bad "... and names what to do about it" "$out"; fi
  # more files than stamped is normal local work, not a finding
  echo a > "$mem/a.md"; echo b > "$mem/b.md"; echo c > "$mem/c.md"
  assert_eq "more files than stamped is not a finding" "" "$(state)"
  # a stamp from the other machine gets one informational line
  printf 'other-host 2026-08-30T07:11:51Z 4\n' > "$mem/.last-wrap"
  out="$(state)"
  if printf '%s\n' "$out" | grep -q '^\[memory\] proj: state from other-host'; then
    ok "a stamp from another host is shown"
  else bad "a stamp from another host is shown" "$out"; fi
  # ... and the line has to reach the LAUNCH, not only the function. Until 2026-10-08
  # cc_launch split its entry with `{ local IFS='|'; read ...; }` -- braces are not a scope,
  # so the '|' stayed in force for the rest of cc_launch and everything it calls, and
  # `read -r shost sts scount` put the whole stamp into the first field and returned
  # silently. Every check above calls cc_memory_state directly and stayed green for a month.
  local mbin="$TMPROOT/stbin.$RANDOM"; mkdir -p "$mbin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$mbin/mintty"; chmod +x "$mbin/mintty"
  out="$( ( export CLAUDE_CONFIG_DIR="$cfg" PATH="$mbin:$PATH" CC_LIVE_PIDS='' CC_NO_PULL=1 \
              CC_FRESH=0 CC_FORCE=0 CC_NO_CLONE=1
            # shellcheck source=/dev/null
            source "$ROOT/launcher/_lib.sh"
            cc_launch "proj|$repo" 2>&1 >/dev/null
            wait ) )"
  if printf '%s\n' "$out" | grep -q '^\[memory\] proj: state from other-host'; then
    ok "... and it reaches the launch, not only the function"
  else bad "... and it reaches the launch, not only the function" "$out"; fi
  # a garbled stamp must not produce noise or an error
  printf 'garbage\n' > "$mem/.last-wrap"
  assert_eq "a garbled stamp is ignored, not reported" "" "$(state)"
  printf 'host 2026-08-30T07:11:51Z notanumber\n' > "$mem/.last-wrap"
  assert_eq "a non-numeric count is ignored" "" "$(state)"
  # the stamp is per-machine and must not travel into the target on a move
  local cfgS="$TMPROOT/stcfg2.$RANDOM" repoS slugS memS cloudS
  repoS="$TMPROOT/strepo3.$RANDOM"; mkdir -p "$repoS"; cloudS="$TMPROOT/stcloud.$RANDOM"; mkdir -p "$cloudS"
  slugS="$(slug_of "$repoS")"
  memS="$cfgS/projects/$slugS/memory"; mkdir -p "$memS"
  echo idx > "$memS/MEMORY.md"; printf 'somehost 2026-08-30T07:11:51Z 1\n' > "$memS/.last-wrap"
  SESSION_MEMORY_DIR="$cloudS" CLAUDE_CONFIG_DIR="$cfgS" bash "$LM" --cloud --name m "$repoS" >/dev/null 2>&1
  assert_eq "the stamp does not travel into the target" "MEMORY.md" "$(ls -A "$cloudS/m" | LC_ALL=C sort | paste -sd' ' -)"
  # THE case the count exists for: nothing but the stamp is there yet. Both the stamp and
  # the launcher line used to count with `ls | grep -v`, which returns 1 when nothing is
  # left -- with `set -euo pipefail` in the callers that aborted the run instead of warning.
  local cfgE="$TMPROOT/stcfg3.$RANDOM" repoE slugE memE
  repoE="$TMPROOT/strepo4.$RANDOM"; mkdir -p "$repoE"
  slugE="$(slug_of "$repoE")"
  memE="$cfgE/projects/$slugE/memory"; mkdir -p "$memE"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfgE" bash "$LM" --stamp "$repoE" 2>&1)" || rc=$?
  assert_eq "--stamp on an empty memory: exit 0, not a silent abort" "0" "$rc"
  assert_eq "--stamp on an empty memory counts 0" "0" "$(cut -d' ' -f3 < "$memE/.last-wrap")"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfgE" bash "$LM" --stamp "$repoE" 2>&1)" || rc=$?
  assert_eq "--stamp with only the stamp present: still exit 0" "0" "$rc"
  printf 'other-host 2026-08-30T07:00:00Z 5\n' > "$memE/.last-wrap"
  out="$( CLAUDE_CONFIG_DIR="$cfgE" bash -c '
            set -euo pipefail
            # shellcheck source=/dev/null
            source "$1/launcher/_lib.sh"
            cc_memory_state proj "$2"
            echo REACHED' _ "$ROOT" "$repoE" 2>&1 )"
  if printf '%s\n' "$out" | grep -q '5 file(s) expected, 0 present'; then
    ok "the launcher reports a shortfall when only the stamp has arrived"
  else bad "the launcher reports a shortfall when only the stamp has arrived" "$out"; fi
  if printf '%s\n' "$out" | grep -q '^REACHED$'; then
    ok "... and the start run continues (no abort under set -euo pipefail)"
  else bad "... and the start run continues (no abort under set -euo pipefail)" "$out"; fi
  # THE case a real deployment always has: the memory is reached THROUGH A LINK. `ls`
  # follows it, `find` without -L does not -- an interim fix using plain `find` counted 0,
  # which makes `actual < scount` unsatisfiable and silences the shortfall warning for every
  # migrated project. A test against a plain directory cannot see that.
  local cfgL="$TMPROOT/stcfg4.$RANDOM" repoL slugL memL realL
  repoL="$TMPROOT/strepo5.$RANDOM"; realL="$TMPROOT/streal.$RANDOM"
  mkdir -p "$repoL" "$realL"; echo a > "$realL/a.md"; echo b > "$realL/b.md"; echo c > "$realL/c.md"
  slugL="$(slug_of "$repoL")"
  memL="$cfgL/projects/$slugL/memory"; mkdir -p "$(dirname "$memL")"
  if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]]; then
    powershell.exe -NoProfile -NonInteractive -Command \
      "New-Item -ItemType Junction -Path '$(cygpath -w "$memL")' -Target '$(cygpath -w "$realL")' | Out-Null" >/dev/null 2>&1
  else
    ln -s "$realL" "$memL"
  fi
  CLAUDE_CONFIG_DIR="$cfgL" bash "$LM" --stamp "$repoL" >/dev/null 2>&1
  assert_eq "--stamp counts THROUGH the link, not 0" "3" "$(cut -d' ' -f3 < "$realL/.last-wrap")"
  printf 'other-host 2026-08-30T07:00:00Z 5\n' > "$realL/.last-wrap"
  out="$( CLAUDE_CONFIG_DIR="$cfgL" bash -c '
            set -euo pipefail
            # shellcheck source=/dev/null
            source "$1/launcher/_lib.sh"
            cc_memory_state proj "$2"
            echo REACHED' _ "$ROOT" "$repoL" 2>&1 )"
  if printf '%s\n' "$out" | grep -q '5 file(s) expected, 3 present'; then
    ok "the shortfall warning fires through the link"
  else bad "the shortfall warning fires through the link" "$out"; fi
  if printf '%s\n' "$out" | grep -q '^REACHED$'; then ok "... and the run continues"; else bad "... and the run continues" "$out"; fi
  rm -f "$realL"/*.md
  out="$( CLAUDE_CONFIG_DIR="$cfgL" bash -c '
            set -euo pipefail
            source "$1/launcher/_lib.sh"
            cc_memory_state proj "$2"
            echo REACHED' _ "$ROOT" "$repoL" 2>&1 )"
  if printf '%s\n' "$out" | grep -q '5 file(s) expected, 0 present' && printf '%s\n' "$out" | grep -q REACHED; then
    ok "an empty linked memory reports 0 and does not abort"
  else bad "an empty linked memory reports 0 and does not abort" "$out"; fi
  # --stamp on a project without a linked memory: says so, exit 0
  local repo2; repo2="$TMPROOT/strepo2.$RANDOM"; mkdir -p "$repo2"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --stamp "$repo2" 2>&1)" || rc=$?
  assert_eq "--stamp without a linked memory: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -q 'nothing to stamp'; then ok "... and says so"; else bad "... and says so" "$out"; fi
}

# --------------------------------------------------------------------------
# autoMemoryDirectory: the setting that moves the memory out from under us
# --------------------------------------------------------------------------

# Claude Code can relocate the auto-memory folder by settings key. When that happens the
# profile path is a leftover, and every tool here that reasons from it reasons about the
# wrong folder. The case that made this a guard was measured, and it is the first assertion
# below: `--stamp` used to stamp the leftover with exit 0 and a success message, so the
# launcher would afterwards vouch for a folder nobody writes to.
#
# The negative half matters as much as the positive one: this guard sits in the wrap path,
# so a false positive blocks saving work. Hence the four no-trigger cases (null, a number,
# unrelated settings, and the key's name inside a hook command).
test_automemory() {
  head_ "autoMemoryDirectory: the guard, and what must NOT trigger it"
  local LM="$ROOT/launcher/link-memory.sh"
  local cfg="$TMPROOT/amcfg.$RANDOM" repo slug mem out rc keep
  repo="$TMPROOT/amrepo.$RANDOM"; mkdir -p "$cfg" "$repo"
  slug="$(slug_of "$repo")"
  mem="$cfg/projects/$slug/memory"; mkdir -p "$mem"
  echo idx > "$mem/MEMORY.md"; echo a > "$mem/a.md"; echo b > "$mem/b.md"
  set_key() { printf '%s\n' "$1" > "$cfg/settings.json"; }
  rc_of() { CLAUDE_CONFIG_DIR="$cfg" bash "$LM" "$@" >/dev/null 2>&1; echo $?; }

  # baseline: without the setting nothing changes at all
  assert_eq "no setting -> --stamp still works" "0" "$(rc_of --stamp "$repo")"
  assert_eq "no setting -> the stamp counts the files" "3" "$(cut -d' ' -f3 < "$mem/.last-wrap")"

  # THE measured case: the stamp must not vouch for the leftover
  keep="$(cat "$mem/.last-wrap")"
  set_key '{"autoMemoryDirectory": "C:\\elsewhere\\mem"}'
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --stamp "$repo" 2>&1)" || rc=$?
  assert_eq "--stamp refuses with exit 1" "1" "$rc"
  assert_eq "... and leaves the existing stamp untouched" "$keep" "$(cat "$mem/.last-wrap")"
  if printf '%s\n' "$out" | grep -qF "'autoMemoryDirectory' is set"; then
    ok "... and names the cause"
  else bad "... and names the cause" "$out"; fi
  if printf '%s\n' "$out" | grep -qF 'C:\elsewhere\mem'; then
    ok "... and shows the value with backslashes unescaped"
  else bad "... and shows the value with backslashes unescaped" "$out"; fi
  if printf '%s\n' "$out" | grep -qF "$cfg/settings.json"; then
    ok "... and names the file it is set in"
  else bad "... and names the file it is set in" "$out"; fi
  assert_eq "--push refuses too" "1" "$(rc_of --push "$repo")"
  # --retire aborts on a missing link anyway, so an exit code alone proves nothing here:
  # the message has to show it stopped for THIS reason.
  out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --retire --name x "$repo" 2>&1)" || true
  if printf '%s\n' "$out" | grep -qF "'autoMemoryDirectory' is set"; then
    ok "--retire refuses for this reason, not just for a missing link"
  else bad "--retire refuses for this reason, not just for a missing link" "$out"; fi
  assert_eq "linking refuses too, even as a dry run" "1" "$(rc_of -n "$repo")"
  # --mark-only never touches the profile path, so it stays usable
  out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --mark-only --name x 2>&1)" || true
  if printf '%s\n' "$out" | grep -qF "'autoMemoryDirectory' is set"; then
    bad "--mark-only is not blocked by the guard" "$out"
  else ok "--mark-only is not blocked by the guard"; fi

  # what must NOT trigger it -- a false positive here blocks saving work
  set_key '{"autoMemoryDirectory": null}'
  assert_eq "null does not trigger" "0" "$(rc_of --stamp "$repo")"
  set_key '{"autoMemoryDirectory": 7}'
  assert_eq "a non-string does not trigger" "0" "$(rc_of --stamp "$repo")"
  set_key '{"model": "opus", "env": {"X": "1"}}'
  assert_eq "unrelated settings do not trigger" "0" "$(rc_of --stamp "$repo")"
  set_key '{"hooks": {"Stop": [{"command": "grep autoMemoryDirectory x"}]}}'
  assert_eq "the key's name inside a hook command does not trigger" "0" "$(rc_of --stamp "$repo")"
  rm -f "$cfg/settings.json"

  # project-level files, and a value split across lines
  mkdir -p "$repo/.claude"
  printf '{\n  "autoMemoryDirectory":\n    "/tmp/elsewhere"\n}\n' > "$repo/.claude/settings.local.json"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --stamp "$repo" 2>&1)" || rc=$?
  assert_eq "settings.local.json triggers, value across lines" "1" "$rc"
  if printf '%s\n' "$out" | grep -qF '/tmp/elsewhere'; then
    ok "... and the value is read across the line break"
  else bad "... and the value is read across the line break" "$out"; fi
  mv "$repo/.claude/settings.local.json" "$repo/.claude/settings.json"
  assert_eq "a checked-in settings.json triggers as well" "1" "$(rc_of --stamp "$repo")"
  rm -rf "$repo/.claude"

  # the launcher half: one notice, and the shortfall warning must not fire instead
  state() {
    ( export CLAUDE_CONFIG_DIR="$cfg"
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"
      cc_memory_state proj "$repo" 2>&1
      echo REACHED )
  }
  printf 'other-host 2026-09-01T07:00:00Z 9\n' > "$mem/.last-wrap"
  out="$(state)"
  if printf '%s\n' "$out" | grep -q '9 file(s) expected'; then
    ok "without the setting the launcher still reports a shortfall"
  else bad "without the setting the launcher still reports a shortfall" "$out"; fi
  set_key '{"autoMemoryDirectory": "/tmp/elsewhere"}'
  out="$(state)"
  if printf '%s\n' "$out" | grep -qF "'autoMemoryDirectory' is set"; then
    ok "with the setting the launcher says where the memory really is"
  else bad "with the setting the launcher says where the memory really is" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'file(s) expected'; then
    bad "the stale stamp must not produce a shortfall warning" "$out"
  else ok "the stale stamp must not produce a shortfall warning"; fi
  if printf '%s\n' "$out" | grep -q '^REACHED$'; then
    ok "... and the start run continues"
  else bad "... and the start run continues" "$out"; fi
}

# --------------------------------------------------------------------------
# the participant-table rule exists in more than one file -- keep them equal
# --------------------------------------------------------------------------

# Suggested by the coordinating session after a backslash fix had to be applied by hand to
# every copy of this rule: instead of carrying the duplication as a documented debt, let a
# test carry it. It compares the rule's defining lines across the files that implement it,
# and runs one shared fixture through both, so divergence goes red on its own.
test_ruleparity() {
  head_ "participant-table rule: all copies stay identical"
  local a="$ROOT/bridge/watch-bridge.sh" b="$ROOT/launcher/link-memory.sh"
  rule() { # the defining lines of the parse rule, whitespace-normalised
    grep -hE 'gsub\(/\[ `\]/|split\(\$4, parts|p=parts\[i\]|print id "\\t" tolower\(p\)' "$1" \
      | sed 's/^[[:space:]]*//; s/[[:space:]]\{1,\}/ /g' | LC_ALL=C sort
  }
  assert_eq "watch-bridge.sh and link-memory.sh parse the table with the same rule" \
    "$(rule "$a")" "$(rule "$b")"
  if [[ -n "$(rule "$a")" ]]; then ok "the rule was actually found (the check can go red)"
  else bad "the rule was actually found (the check can go red)" "grep matched nothing"; fi
  # and one shared fixture through both implementations
  local bridge="$TMPROOT/parity.$RANDOM"; mkdir -p "$bridge/threads/001-x/msgs"
  local proj="$TMPROOT/parityproj.$RANDOM"; mkdir -p "$proj"
  local win; win="$(winpath_of "$proj")"
  {
    printf '| id | session | repo / working dir |\n|---|---|---|\n'
    printf '| `app` | x | `%s` (`main`) |\n' "$win"          # backslashes on Windows, slashes on Linux
  } > "$bridge/README.md"
  local cfgP="$TMPROOT/paritycfg.$RANDOM" cloudP="$TMPROOT/paritycloud.$RANDOM"
  mkdir -p "$cloudP"
  SESSION_BRIDGE_DIR="$bridge" SESSION_MEMORY_DIR="$cloudP" CLAUDE_CONFIG_DIR="$cfgP" \
    bash "$ROOT/launcher/link-memory.sh" --cloud "$proj" >/dev/null 2>&1
  if [[ -d "$cloudP/app" ]]; then ok "link-memory resolves the fixture table to 'app'"
  else bad "link-memory resolves the fixture table to 'app'" "$(ls "$cloudP")"; fi
  # the watcher reads the same table: from the matching directory its id check stays silent
  ( cd "$proj" && SESSION_BRIDGE_DIR="$bridge" bash "$a" --fold app 2>&1 ) > "$TMPROOT/parity.out" || true
  if grep -q 'SUSPICION' "$TMPROOT/parity.out"; then
    bad "watch-bridge reads the same table (no suspicion in the matching directory)" "$(cat "$TMPROOT/parity.out")"
  else ok "watch-bridge reads the same table (no suspicion in the matching directory)"; fi

  # Second duplicated rule, same treatment: which settings files can carry
  # `autoMemoryDirectory`, and how its value is read. link-memory.sh refuses on it,
  # _lib.sh reports it at start-up -- and a file added to one list but not the other
  # would leave exactly the silent half this guard exists to remove.
  # Compared as WHOLE FUNCTION BODIES, not as lines matching some content pattern. The
  # first version of this check grepped for lines containing `settings.json` -- and a
  # mutation that added a differently named file to one copy sailed straight through it,
  # green. A content filter can only see divergence it already anticipates; the body sees
  # all of it. (Comments are dropped: only one copy carries the display note.)
  local c="$ROOT/launcher/_lib.sh"
  amrule() { # $1 = file -> both function bodies, the `cc_` prefix normalised away
    sed -n '/^\(cc_\)\{0,1\}automemory_files() {/,/^}/p; /^\(cc_\)\{0,1\}automemory_value() {/,/^}/p' "$1" \
      | sed 's/^cc_//; s/^[[:space:]]*//; s/[[:space:]]\{1,\}/ /g' | grep -v '^#'
  }
  assert_eq "link-memory.sh and _lib.sh look in the same settings files, and read the value alike" \
    "$(amrule "$b")" "$(amrule "$c")"
  if [[ "$(amrule "$b" | grep -c 'managed-settings\.json')" == 3 ]]; then
    ok "the autoMemoryDirectory rule was actually found (the check can go red)"
  else bad "the autoMemoryDirectory rule was actually found (the check can go red)" "$(amrule "$b")"; fi
}

# --------------------------------------------------------------------------
# shipped scripts: LF only
# --------------------------------------------------------------------------

# A tooling trap, not a code bug: several editors and some scripting languages write CRLF by
# default on Windows, and a shell script with CR endings fails in ways that read like a syntax
# error somewhere else. `.gitattributes` keeps the COMMIT clean -- which is exactly why a
# working copy can be broken while everything looks fine in git. The warning against this
# lived in a notes file: read when looking something up, not when typing. So it lives here
# now, where it fires at the moment the change is made -- the test run before the push.
test_lineendings() {
  head_ "shipped scripts have LF line endings"
  local f broken=""
  for f in "$ROOT"/bridge/*.sh "$ROOT"/launcher/*.sh "$ROOT"/tests/*.sh; do
    [[ -f "$f" ]] || continue
    if LC_ALL=C grep -qU $'\r' "$f"; then broken+="${broken:+ }${f##*/}"; fi
  done
  assert_eq "no shell script carries CR (a CRLF script fails in confusing ways)" "" "$broken"
  # the check must be able to fail -- otherwise it guards nothing
  local probe="$TMPROOT/crlf.$RANDOM.sh"; printf '#!/bin/sh\r\necho hi\r\n' > "$probe"
  if LC_ALL=C grep -qU $'\r' "$probe"; then ok "the CR check detects a CRLF file (it can go red)"
  else bad "the CR check detects a CRLF file (it can go red)" "probe not detected"; fi
}

# --------------------------------------------------------------------------
# process inventory: both spellings of the id in a watcher command line
# --------------------------------------------------------------------------

# The arming paragraph exists in two forms: with a literal id, and -- for checkouts that
# share one CLAUDE.md -- as `$(head -1 <tree>/.session-id)`. The wrapper process carries the
# line UNEXPANDED, so an inventory that only knows literal ids attributes the wrapper to no
# id at all. In the field that made `--status` call a delivering session a silent remnant,
# and the next arm reaped the working wrapper. The processes cannot be reproduced here, but
# the RULE can: the same two regexes the script uses, against both spellings.
test_inventory_ids() {
  head_ "process inventory: literal id and the .session-id form both resolve"
  if ! has_inventory; then
    printf '  skip no PowerShell — the inventory regexes cannot be exercised here\n'
    return 0
  fi
  local W="$ROOT/bridge/watch-bridge.sh"
  local rx rxs sid="$TMPROOT/inv.$RANDOM"
  mkdir -p "$sid"; printf 'app\n' > "$sid/.session-id"
  # Fixed-string search on purpose: the lines start with a literal `$`, and escaping that
  # through bash into a regex is exactly the kind of quoting that fails silently and would
  # leave the check green over an empty pattern.
  rx="$(grep -m1 -F '$rx  = ' "$W" | sed 's/^[^"]*"//; s/"$//')"
  rxs="$(grep -m1 -F '$rxs = ' "$W" | sed "s/^[^']*'//; s/'\$//")"
  if [[ -z "$rx" || -z "$rxs" ]]; then
    bad "both id patterns are present in the inventory" "rx='$rx' rxs='$rxs'"; return 0
  fi
  ok "both id patterns are present in the inventory"
  local win; win="$(cygpath -m "$sid" 2>/dev/null || printf '%s' "$sid")"
  # The literal-id pattern contains single quotes itself; inside a PowerShell single-quoted
  # string each one has to be doubled, or the snippet dies with a parser error and the test
  # would report a mismatch that is the harness's fault, not the script's.
  local rxq="${rx//\'/\'\'}" rxsq="${rxs//\'/\'\'}"
  local out
  out="$(powershell.exe -NoProfile -NonInteractive -Command "
    \$rx = '$rxq'; \$rxs = '$rxsq'
    \$lines = @(
      'bash -c ''bash /x/watch-bridge.sh app''',
      'bash -c ''bash /x/watch-bridge.sh \$(head -1 $win/.session-id)'''
    )
    foreach (\$l in \$lines) {
      \$id = \$null
      if (\$l -match \$rx) { \$id = \$Matches[1] }
      if (-not \$id -and \$l -match \$rxs) {
        try { \$id = (Get-Content -LiteralPath \$Matches[1] -TotalCount 1 -ErrorAction Stop).Trim() } catch { \$id = \$null }
      }
      if (\$id) { \$id } else { 'NONE' }
    }" 2>/dev/null | tr -d '\r' | paste -sd' ' -)"
  assert_eq "both spellings resolve to the same id" "app app" "$out"
}

# --------------------------------------------------------------------------
# slash commands: global copy vs. repo copy
# --------------------------------------------------------------------------

# On a name collision the GLOBAL command file wins over the repo copy, so a file can have
# travelled with the repo and still do nothing -- and a file listing shows both, which is
# why this went unnoticed for six weeks in the field. The check runs once per start run.
# `cc_check_commands` resolves its repo as the parent of the directory holding _lib.sh,
# so the fixture has to be a real little repo with a real history: the whole point is that
# the blob hash, not the mtime, decides which case it is.
test_commands() {
  head_ "slash commands: outdated / not in repo / not shared"
  local G="git -c user.name=t -c user.email=t@t -c init.defaultBranch=main"
  local root="$TMPROOT/cmd.$RANDOM" out
  mkdir -p "$root/repo/launcher" "$root/repo/.claude/commands" "$root/profile/commands"
  cp "$ROOT/launcher/_lib.sh" "$root/repo/launcher/_lib.sh"
  $G init -q "$root/repo"
  run_check() {
    ( export CLAUDE_CONFIG_DIR="$root/profile"
      # shellcheck source=/dev/null
      source "$root/repo/launcher/_lib.sh"
      cc_check_commands 2>&1
      echo "findings=${CC_COMMANDS_FINDINGS:-unset}" )
  }
  # v1 committed, then v2 committed -> the repo file has a history
  printf 'version one\n' > "$root/repo/.claude/commands/wrap.md"
  ( cd "$root/repo" && $G add -A && $G commit -qm v1 )
  printf 'version two\n' > "$root/repo/.claude/commands/wrap.md"
  ( cd "$root/repo" && $G add -A && $G commit -qm v2 )

  # 1. identical -> silence
  cp "$root/repo/.claude/commands/wrap.md" "$root/profile/commands/wrap.md"
  assert_eq "identical copies produce no finding" "findings=0" "$(run_check)"

  # 2. the global copy is the OLD committed version -> OUTDATED (history decides, not mtime)
  printf 'version one\n' > "$root/profile/commands/wrap.md"
  out="$(run_check)"
  if printf '%s\n' "$out" | grep -q 'wrap.md: OUTDATED'; then
    ok "an older checked-in version is reported as outdated"
  else bad "an older checked-in version is reported as outdated" "$out"; fi
  # and the mtime points the other way -- the repo file is the newer one on disk
  touch "$root/repo/.claude/commands/wrap.md"
  if printf '%s\n' "$(run_check)" | grep -q 'OUTDATED'; then
    ok "... even when the repo file has the newer mtime (a pull stamps it)"
  else bad "... even when the repo file has the newer mtime" "$(run_check)"; fi

  # 3. the global copy is in no commit -> NOT IN REPO, and it must not be overwritten
  printf 'local edits nobody saved\n' > "$root/profile/commands/wrap.md"
  out="$(run_check)"
  if printf '%s\n' "$out" | grep -q 'wrap.md: NOT IN REPO'; then
    ok "an uncommitted global version is reported as not in the repo"
  else bad "an uncommitted global version is reported as not in the repo" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'do not overwrite'; then
    ok "... and the fix says not to overwrite it"
  else bad "... and the fix says not to overwrite it" "$out"; fi

  # 4. global only -> NOT SHARED (does not exist on the other machine)
  rm "$root/profile/commands/wrap.md"
  cp "$root/repo/.claude/commands/wrap.md" "$root/profile/commands/wrap.md"
  printf 'only here\n' > "$root/profile/commands/solo.md"
  out="$(run_check)"
  if printf '%s\n' "$out" | grep -q 'solo.md: NOT SHARED'; then
    ok "a global-only command is reported as not shared"
  else bad "a global-only command is reported as not shared" "$out"; fi
  assert_eq "... and it is the only finding" "findings=1" "$(printf '%s\n' "$out" | tail -1)"

  # 5. repo only is deliberately NOT a finding (those work through --add-dir)
  rm "$root/profile/commands/solo.md"
  printf 'repo side only\n' > "$root/repo/.claude/commands/repoonly.md"
  ( cd "$root/repo" && $G add -A && $G commit -qm repoonly )
  assert_eq "a repo-only command is not a finding" "findings=0" "$(run_check)"

  # 6. nothing to compare -> silent, and never fatal
  rm -rf "$root/repo/.claude"
  assert_eq "no repo copy -> silent" "findings=0" "$(run_check)"
  # the by-hand entry point says so instead of staying silent
  rc=0; out="$(CLAUDE_CONFIG_DIR="$root/profile" bash "$ROOT/launcher/check-commands.sh" 2>&1)" || rc=$?
  if [[ $rc -eq 1 ]] && printf '%s\n' "$out" | grep -q 'nothing to compare'; then
    ok "check-commands.sh says when there is nothing to compare"
  else bad "check-commands.sh says when there is nothing to compare" "rc=$rc $out"; fi
}

# --------------------------------------------------------------------------
# every path is canonicalised before it is compared or turned into a slug
# --------------------------------------------------------------------------

# The rule: `cd … && pwd -P` BEFORE `cygpath`, wherever a path becomes a profile slug or is
# compared against another path. Windows keeps an 8.3 short name for long directories, and a
# mount alias (`/tmp`) is a second spelling too -- compare two spellings of one directory and
# you silently find nothing. Three places had drifted apart for two days.
#
# Why structural and not behavioural: on a machine where both spellings coincide the
# behavioural tests pass no matter what -- which is exactly how it stayed unnoticed. This
# reads the rule instead of its effect.
#
# Deliberately NOT a blanket "every cygpath must canonicalise": the first draft of this check
# flagged install-watcher.sh, which converts a path in order to WRITE it into another
# session's arming paragraph. There the unresolved spelling is the better one -- it is what
# the reader typed. Emitting is not comparing. So the check has two precise halves instead of
# one broad heuristic:
#   A) any block that builds a slug (`[^A-Za-z0-9]/-/g`) -- a slug is always a lookup key;
#   B) a named list of the functions that compare paths.
# A new comparison site has to be added to (B) by hand; that is the price of not flagging
# code which merely renders a path.
canon_slug_offenders() { # $1 = file, $2 = label -> blocks that slug without canonicalising
  awk -v F="$2" '
    /^[ \t]*#/ { next }
    /^[a-z_]+\(\)[ \t]*\{/ { fn=$1; sub(/\(\).*/,"",fn); inb=1; has=0; can=0; next }
    inb && /^\}/ { if (has && !can) print F ": " fn; inb=0; next }
    {
      s = ($0 ~ /\[\^A-Za-z0-9\]\/-\/g/)
      p = ($0 ~ /pwd -P/)
      if (inb) { if (s) has=1; if (p) can=1 }
      else     { if (s) mhas=1; if (p) mcan=1 }
    }
    END { if (mhas && !mcan) print F ": (top level)" }
  ' "$1"
}

# --------------------------------------------------------------------------
# a missing INDEX slug: sync backlog, or an index older than a rename?
# --------------------------------------------------------------------------

# Reported by the coordinating session: renaming is the prescribed way to resolve a number
# collision, so EVERY correctly executed repair made the fold claim "the sync client is still
# fetching" and send the reader off to wait. The fix does not swap one asserted reason for
# another -- a thread with the same name part under a different number is evidence, not proof
# (two threads may legitimately share a name), so both explanations are printed and the
# candidate is shown as a candidate. Own fixture: adding a rename to a shared bridge would
# move which file decides the fold and silently invalidate the neighbouring assertions.
test_indexrename() {
  head_ "INDEX: a missing slug names both explanations, and the rename candidate"
  local b out
  b="$TMPROOT/idxren.$RANDOM"
  mkdir -p "$b/threads/221-release-notes/msgs" "$b/threads/003-unrelated/msgs" "$b/_archiv"
  {
    echo "# INDEX"
    echo ""
    echo "| Slug | Status |"
    echo "|---|---|"
    echo "| \`172-release-notes\` | OPEN |"
    echo "| \`221-release-notes\` | OPEN |"
    echo "| \`003-unrelated\` | OPEN |"
  } > "$b/INDEX.md"
  fold() { SESSION_BRIDGE_DIR="$b" WATCH_BRIDGE_SETTLE=0 bash "$ROOT/bridge/watch-bridge.sh" --fold someone 2>&1; }

  out="$(fold)"
  if printf '%s
' "$out" | grep -qF 'Two explanations, both possible'; then
    ok "a rename candidate makes the fold name both explanations"
  else bad "a rename candidate makes the fold name both explanations" "$out"; fi
  if printf '%s
' "$out" | grep -qF '172-release-notes -> 221-release-notes'; then
    ok "... and names the candidate, old slug to new"
  else bad "... and names the candidate, old slug to new" "$out"; fi
  if printf '%s
' "$out" | grep -qF 'Evidence, not proof'; then
    ok "... as a candidate, not as the reason (two threads may share a name)"
  else bad "... as a candidate, not as the reason" "$out"; fi
  if printf '%s
' "$out" | grep -qF 'The sync client is probably still fetching'; then
    bad "the asserted single reason is gone when a candidate exists" "$out"
  else ok "the asserted single reason is gone when a candidate exists"; fi

  # no candidate -> the old wording stays; the sync backlog really is the likely cause
  rm -rf "$b/threads/221-release-notes"
  out="$(fold)"
  if printf '%s
' "$out" | grep -qF 'The sync client is probably still fetching'; then
    ok "without a candidate the sync-backlog wording stays"
  else bad "without a candidate the sync-backlog wording stays" "$out"; fi
  if printf '%s
' "$out" | grep -qF 'Two explanations'; then
    bad "no candidate, no candidate line" "$out"
  else ok "no candidate, no candidate line"; fi

  # the archive is a location too: a renamed thread may already have moved there
  mkdir -p "$b/_archiv/221-release-notes/msgs"
  out="$(fold)"
  if printf '%s
' "$out" | grep -qF '172-release-notes -> 221-release-notes'; then
    ok "a candidate in _archiv/ counts as well"
  else bad "a candidate in _archiv/ counts as well" "$out"; fi

  # nothing missing -> no warning at all (the check must not invent work)
  mkdir -p "$b/threads/172-release-notes/msgs"
  out="$(fold)"
  if printf '%s
' "$out" | grep -qF 'listed in INDEX'; then
    bad "complete index, no warning" "$out"
  else ok "complete index, no warning"; fi

  # a slug without a leading number has no number to differ in -> no candidate, no crash
  rm -rf "$b/threads/172-release-notes"
  {
    echo "# INDEX"; echo ""; echo "| Slug | Status |"; echo "|---|---|"
    echo "| \`release-notes\` | OPEN |"
  } > "$b/INDEX.md"
  out="$(fold)"
  if printf '%s
' "$out" | grep -qF 'Two explanations'; then
    bad "a numberless slug yields no candidate" "$out"
  else ok "a numberless slug yields no candidate"; fi
  if printf '%s
' "$out" | grep -qF 'listed in INDEX, but in neither'; then
    ok "... but it is still reported as missing"
  else bad "... but it is still reported as missing" "$out"; fi
}

# --------------------------------------------------------------------------
# files that exist only in the profile: named BEFORE the conflict abort
# --------------------------------------------------------------------------

# Two sessions reported the same gap on the same day after consolidating their notebook
# memory: a per-file comparison only ever sees the intersection, and the files that exist
# on one side alone are copied in with no comparison at all -- which is where they found
# three genuine contradictions with the target, while the one reported conflict file
# carried five idle words. The tool did name those files, but only AFTER the abort had
# already exited, so a session planning its work never saw them. The notice now comes
# first. It stays silent about contradictions when the target is empty: there is nothing
# there to contradict, and a warning would be false.
test_movesnotice() {
  head_ "link-memory: profile-only files are named before the conflict stops the run"
  local LM="$ROOT/launcher/link-memory.sh"
  local cfg repo slug mem out rc
  cfg="$TMPROOT/mncfg.$RANDOM"; repo="$TMPROOT/mnrepo.$RANDOM"
  mkdir -p "$repo/memory"
  slug="$(slug_of "$repo")"; mem="$cfg/projects/$slug/memory"; mkdir -p "$mem"
  # target already holds a memory; profile has one conflict and two files of its own
  echo idx        > "$repo/memory/MEMORY.md"
  echo target     > "$repo/memory/shared.md"
  echo idx        > "$mem/MEMORY.md"
  echo profile    > "$mem/shared.md"
  echo own1       > "$mem/own1.md"
  echo own2       > "$mem/own2.md"

  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" -n "$repo" 2>&1)" || rc=$?
  assert_eq "a conflict still stops the run" "1" "$rc"
  if printf '%s\n' "$out" | grep -qF 'own1.md own2.md'; then
    ok "the profile-only files are named even though the run aborts"
  else bad "the profile-only files are named even though the run aborts" "$out"; fi
  if printf '%s\n' "$out" | grep -qF 'The script compares nothing for these'; then
    ok "... and it says why they are the unchecked half"
  else bad "... and it says why they are the unchecked half" "$out"; fi
  # order matters: after the abort text the reader has already stopped reading
  if [ "$(printf '%s\n' "$out" | grep -n 'only in the profile' | cut -d: -f1)" -lt \
       "$(printf '%s\n' "$out" | grep -n 'nothing touched' | cut -d: -f1)" ]; then
    ok "the notice comes before the abort, not after it"
  else bad "the notice comes before the abort, not after it" "$out"; fi
  if printf '%s\n' "$out" | grep -qF 'shared.md'; then
    ok "the conflict is still reported too"
  else bad "the conflict is still reported too" "$out"; fi

  # empty target -> the files come in, but there is nothing they could contradict
  local repo2 cfg2 mem2
  cfg2="$TMPROOT/mncfg2.$RANDOM"; repo2="$TMPROOT/mnrepo2.$RANDOM"; mkdir -p "$repo2"
  mem2="$cfg2/projects/$(slug_of "$repo2")/memory"; mkdir -p "$mem2"
  echo own1 > "$mem2/own1.md"; echo idx > "$mem2/MEMORY.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg2" bash "$LM" -n "$repo2" 2>&1)" || rc=$?
  assert_eq "empty target: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -qF 'exist only in the profile'; then
    ok "empty target: the files are still named"
  else bad "empty target: the files are still named" "$out"; fi
  if printf '%s\n' "$out" | grep -qF 'may contradict'; then
    bad "empty target: no contradiction warning (nothing to contradict)" "$out"
  else ok "empty target: no contradiction warning (nothing to contradict)"; fi

  # nothing profile-only at all -> no notice, no empty count line
  local cfg3 mem3
  cfg3="$TMPROOT/mncfg3.$RANDOM"; mem3="$cfg3/projects/$(slug_of "$repo")/memory"; mkdir -p "$mem3"
  echo idx > "$mem3/MEMORY.md"; echo target > "$mem3/shared.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg3" bash "$LM" -n "$repo" 2>&1)" || rc=$?
  if printf '%s\n' "$out" | grep -qF 'exist only in the profile'; then
    bad "nothing to move: no notice at all" "$out"
  else ok "nothing to move: no notice at all"; fi
}

# --------------------------------------------------------------------------
# "no profile memory": a fresh start, or the normal state on a second machine?
# --------------------------------------------------------------------------

# Two different situations shared one message. On a machine that has never held this
# project, the target is already full and nothing needs copying -- but the wording read
# like a deficiency, and the run was reported as suspect. The behaviour was always right
# (it goes through, exit 0, the count is correct); only the framing was missing, and the
# framing is what decides whether somebody stops and asks. Reported from the field after
# a stamp survey found this situation still ahead for almost every migrated project.
test_secondmachine() {
  head_ "link-memory: no profile memory is framed as normal when the target is populated"
  local LM="$ROOT/launcher/link-memory.sh"
  local cfg repo drive out rc
  drive="$TMPROOT/smdrive.$RANDOM"; mkdir -p "$drive/proj"
  printf 'a\n' > "$drive/proj/a.md"; printf 'b\n' > "$drive/proj/b.md"; printf 'i\n' > "$drive/proj/MEMORY.md"
  cfg="$TMPROOT/smcfg.$RANDOM"; repo="$TMPROOT/smrepo.$RANDOM"; mkdir -p "$repo" "$cfg"

  rc=0
  out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$drive" bash "$LM" -n --cloud --name proj "$repo" 2>&1)" || rc=$?
  assert_eq "populated target, no profile memory: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -qF 'normal on a second machine'; then
    ok "it is named as the normal case, not as a deficiency"
  else bad "it is named as the normal case, not as a deficiency" "$out"; fi
  if printf '%s\n' "$out" | grep -qF 'already there (3 file(s))'; then
    ok "... and says how much is already in the target"
  else bad "... and says how much is already in the target" "$out"; fi
  if printf '%s\n' "$out" | grep -qF 'the same number (3)'; then
    ok "... and states the expected outcome, so a session can tell right from wrong"
  else bad "... and states the expected outcome" "$out"; fi

  # and the expectation has to hold when the run goes through
  rc=0
  out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$drive" bash "$LM" --cloud --name proj "$repo" 2>&1)" || rc=$?
  assert_eq "link: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -qF '(3 file(s))'; then
    ok "the promised number is the one actually reported after linking"
  else bad "the promised number is the one actually reported after linking" "$out"; fi
  assert_eq "nothing was copied -- the target is unchanged" "MEMORY.md a.md b.md" \
    "$(ls -A "$drive/proj" | grep -v '^[.]last-wrap$' | LC_ALL=C sort | paste -sd' ' -)"

  # an EMPTY target is a genuinely fresh start -- there the old wording is the right one
  local cfg2 repo2 drive2
  drive2="$TMPROOT/smdrive2.$RANDOM"; mkdir -p "$drive2"
  cfg2="$TMPROOT/smcfg2.$RANDOM"; repo2="$TMPROOT/smrepo2.$RANDOM"; mkdir -p "$repo2" "$cfg2"
  rc=0
  out="$(CLAUDE_CONFIG_DIR="$cfg2" SESSION_MEMORY_DIR="$drive2" bash "$LM" -n --cloud --name fresh "$repo2" 2>&1)" || rc=$?
  assert_eq "empty target: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -qF 'will be created and linked'; then
    ok "empty target keeps the fresh-start wording"
  else bad "empty target keeps the fresh-start wording" "$out"; fi
  if printf '%s\n' "$out" | grep -qF 'normal on a second machine'; then
    bad "empty target does not claim a second machine" "$out"
  else ok "empty target does not claim a second machine"; fi
}

test_gitmemory() {
  head_ "link-memory --git: the memory moves into a repo of its own"
  local LM="$ROOT/launcher/link-memory.sh"
  local base="$TMPROOT/gm.$RANDOM"
  local cfg="$base/cfg" cloudroot="$base/cloud" cloneroot="$base/clones"
  local repo="$base/proj"
  mkdir -p "$cfg" "$cloudroot" "$cloneroot" "$repo"
  local slug mem out rc
  slug="$(slug_of "$repo")"; mem="$cfg/projects/$slug/memory"

  # --- argument handling, before anything can touch the network ---------------
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --git --cloud "$repo" 2>&1)" || rc=$?
  assert_eq "--git with --cloud: exit 64" "64" "$rc"
  if printf '%s\n' "$out" | grep -q 'which target is meant'; then
    ok "--git with --cloud says why instead of picking one"
  else bad "--git with --cloud says why instead of picking one" "$out"; fi

  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --mark-only "$repo" 2>&1)" || rc=$?
  assert_eq "--mark-only without --name: exit 64" "64" "$rc"

  # --- the memory currently lives in the cloud folder (the state before a move) -
  # The folder is deliberately called something OTHER than the id this project resolves to
  # (its directory name, "proj"). That is the real shape of the trap: a project whose memory
  # lives under another name because two checkouts share one memory on purpose.
  mkdir -p "$mem"; echo idx > "$mem/MEMORY.md"; echo one > "$mem/a.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" \
        bash "$LM" --cloud --name shared "$repo" 2>&1)" || rc=$?
  assert_eq "fixture: cloud link created" "0" "$rc"
  assert_eq "fixture: files are in the cloud folder" "MEMORY.md a.md" \
    "$(ls -A "$cloudroot/shared" | LC_ALL=C sort | paste -sd' ' -)"

  # --- no host configured -> abort, and nothing created ----------------------
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" \
        SESSION_MEMORY_REPO_DIR="$cloneroot" SESSION_MEMORY_SSH_HOST="" \
        bash "$LM" --git --relink --name shared "$repo" 2>&1)" || rc=$?
  assert_eq "--git without a host: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'SESSION_MEMORY_SSH_HOST'; then
    ok "--git without a host names the variable"
  else bad "--git without a host names the variable" "$out"; fi
  assert_eq "--git without a host creates no clone" "" "$(ls -A "$cloneroot")"

  # --- a move moves, it does not rename --------------------------------------
  # Target id differs from the folder the memory uses today -> abort, and crucially BEFORE
  # anything is created remotely: an abort must not leave an orphan repository behind.
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" \
        SESSION_MEMORY_REPO_DIR="$cloneroot" SESSION_MEMORY_SSH_HOST="example.invalid" \
        bash "$LM" --git --relink "$repo" 2>&1)" || rc=$?
  assert_eq "different name at the new place: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'should move, not rename'; then
    ok "the abort says a move must not rename"
  else bad "the abort says a move must not rename" "$out"; fi
  if printf '%s\n' "$out" | grep -q -- '--name shared'; then
    ok "the abort hands over the ready-made command with the old name"
  else bad "the abort hands over the ready-made command with the old name" "$out"; fi
  assert_eq "the rename abort creates no clone either" "" "$(ls -A "$cloneroot")"
  assert_eq "the rename abort leaves the link where it was" "MEMORY.md a.md" \
    "$(ls -A "$mem" | LC_ALL=C sort | paste -sd' ' -)"

  # --- the real move, with the clone already present (no network needed) ------
  # A clone that is already there proves the remote exists -- it was cloned from -- so this
  # path needs neither ssh nor a host. That is what makes it checkable here.
  local bare="$base/bare/memory-shared.git"
  mkdir -p "$(dirname "$bare")"; git init --bare -q "$bare"
  git clone -q "$bare" "$cloneroot/shared" 2>/dev/null
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" \
        SESSION_MEMORY_REPO_DIR="$cloneroot" \
        bash "$LM" --git --relink --name shared "$repo" 2>&1)" || rc=$?
  assert_eq "move with an existing clone: exit 0" "0" "$rc"
  assert_eq "the files are in the clone" "MEMORY.md a.md" \
    "$(ls -A "$cloneroot/shared" | grep -v '^\.git' | LC_ALL=C sort | paste -sd' ' -)"
  assert_eq "ls through the link shows the clone" "MEMORY.md a.md" \
    "$(ls -A "$mem" | grep -v '^\.git' | LC_ALL=C sort | paste -sd' ' -)"
  if printf '%s\n' "$out" | grep -q '\[push\] committed'; then
    ok "the move commits right away (the gap the sync client used to cover)"
  else bad "the move commits right away (the gap the sync client used to cover)" "$out"; fi
  assert_eq "the commit reached the remote" "a.md" \
    "$(git --git-dir="$bare" ls-tree -r --name-only HEAD | grep -F 'a.md')"
  # the per-machine stamp must not travel
  if git --git-dir="$bare" ls-tree -r --name-only HEAD | grep -q '^\.last-wrap$'; then
    bad "the per-machine stamp stays out of the history" "$(git --git-dir="$bare" ls-tree -r --name-only HEAD)"
  else ok "the per-machine stamp stays out of the history"; fi
  # and the marker is set in the old folder, for --retire
  if [[ -e "$cloudroot/shared/.migrated-$(hostname | tr 'A-Z' 'a-z')" ]]; then
    ok "the machine marker is written into the old folder"
  else bad "the machine marker is written into the old folder" "$(ls -A "$cloudroot/shared")"; fi

  # --- --push: three situations, told apart by property, not by name ---------
  echo two > "$mem/b.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --push "$repo" 2>&1)" || rc=$?
  assert_eq "--push on a memory clone: exit 0" "0" "$rc"
  assert_eq "--push carried the new file to the remote" "b.md" \
    "$(git --git-dir="$bare" ls-tree -r --name-only HEAD | grep -F 'b.md')"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --push "$repo" 2>&1)" || rc=$?
  if printf '%s\n' "$out" | grep -q 'nothing changed'; then
    ok "--push again: nothing changed"
  else bad "--push again: nothing changed" "$out"; fi

  # repo mode: the memory sits inside the project repo, whose own commit takes it along
  local rrepo="$base/infra"; mkdir -p "$rrepo"; git init -q "$rrepo"
  local rslug rmem; rslug="$(slug_of "$rrepo")"; rmem="$cfg/projects/$rslug/memory"
  mkdir -p "$rmem"; echo x > "$rmem/m.md"
  CLAUDE_CONFIG_DIR="$cfg" bash "$LM" "$rrepo" >/dev/null 2>&1
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --push "$rrepo" 2>&1)" || rc=$?
  assert_eq "--push in repo mode: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -q 'repo mode'; then
    ok "--push in repo mode names the reason (not 'still the cloud folder')"
  else bad "--push in repo mode names the reason (not 'still the cloud folder')" "$out"; fi

  # not migrated: still the cloud folder
  local crepo="$base/other"; mkdir -p "$crepo"
  local cslug cmem; cslug="$(slug_of "$crepo")"; cmem="$cfg/projects/$cslug/memory"
  mkdir -p "$cmem"; echo y > "$cmem/m.md"
  CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" bash "$LM" --cloud --name other "$crepo" >/dev/null 2>&1
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --push "$crepo" 2>&1)" || rc=$?
  assert_eq "--push on a non-migrated memory: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -q 'still the cloud folder'; then
    ok "--push on a non-migrated memory says so"
  else bad "--push on a non-migrated memory says so" "$out"; fi

  # --- a migration marker must never travel into the clone --------------------
  # It belongs to the OLD folder and is per-machine. With a SHARED memory (two projects on one
  # folder) the second migration runs over a folder in which the first already left its
  # marker -- without the filter it travels along as a "memory file" and gets committed. That
  # happened for real on the first rollout; this is the guard.
  local repo2="$base/proj2"; mkdir -p "$repo2"
  local slug2 mem2; slug2="$(slug_of "$repo2")"; mem2="$cfg/projects/$slug2/memory"
  mkdir -p "$mem2"; echo idx > "$mem2/MEMORY.md"
  CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot"     bash "$LM" --cloud --name shared "$repo2" >/dev/null 2>&1
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot"         SESSION_MEMORY_REPO_DIR="$cloneroot"         bash "$LM" --git --relink --name shared "$repo2" 2>&1)" || rc=$?
  assert_eq "second project onto the same memory: exit 0" "0" "$rc"
  if git -C "$cloneroot/shared" ls-files | grep -q '^\.migrated-'; then
    bad "a migration marker never enters the repository" "$(git -C "$cloneroot/shared" ls-files)"
  else ok "a migration marker never enters the repository"; fi
  if [[ -e "$cloneroot/shared/.migrated-$(hostname | tr 'A-Z' 'a-z')" ]]; then
    bad "a migration marker is not even copied into the clone" "$(ls -A "$cloneroot/shared")"
  else ok "a migration marker is not even copied into the clone"; fi
  if grep -qxF '.migrated-*' "$cloneroot/shared/.gitignore"; then
    ok "the clone ignores markers by rule, not by accident"
  else bad "the clone ignores markers by rule, not by accident" "$(cat "$cloneroot/shared/.gitignore")"; fi

  # --- an UNLINKED profile folder is not the cloud folder ---------------------
  # The dangerous half: saying "the sync client carries it" about a memory that travels
  # nowhere is falsely reassuring at exactly the project whose state is saved nowhere.
  local lrepo="$base/lonely"; mkdir -p "$lrepo"
  local lslug lmem; lslug="$(slug_of "$lrepo")"; lmem="$cfg/projects/$lslug/memory"
  mkdir -p "$lmem"; echo z > "$lmem/m.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --push "$lrepo" 2>&1)" || rc=$?
  assert_eq "--push on an unlinked profile memory: exit 0" "0" "$rc"
  if printf '%s
' "$out" | grep -q 'travels nowhere'; then
    ok "--push says an unlinked memory travels nowhere"
  else bad "--push says an unlinked memory travels nowhere" "$out"; fi
  if printf '%s
' "$out" | grep -q 'cloud folder'; then
    bad "--push does not claim the sync client carries an unlinked memory" "$out"
  else ok "--push does not claim the sync client carries an unlinked memory"; fi

  # --- --retire: verify, demand a marker per machine, then move aside --------
  local confdir="$base/conf"; mkdir -p "$confdir"
  : > "$confdir/projects.$(hostname | tr 'A-Z' 'a-z').conf"
  : > "$confdir/projects.othermachine.conf"

  # a file that exists only in the old folder must abort, by name
  echo orphan > "$cloudroot/shared/only-here.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" \
        SESSION_DEVICE_CONF_DIR="$confdir" bash "$LM" --retire --name shared "$repo" 2>&1)" || rc=$?
  assert_eq "--retire with an unmatched file: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'only-here.md'; then
    ok "--retire names the file that exists only in the old folder"
  else bad "--retire names the file that exists only in the old folder" "$out"; fi
  assert_eq "--retire did not move anything" "1" "$([[ -d "$cloudroot/shared" ]] && echo 1 || echo 0)"
  rm -f "$cloudroot/shared/only-here.md"

  # a file whose content differs must abort too
  echo changed > "$cloudroot/shared/a.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" \
        SESSION_DEVICE_CONF_DIR="$confdir" bash "$LM" --retire --name shared "$repo" 2>&1)" || rc=$?
  assert_eq "--retire with differing content: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'different content'; then
    ok "--retire separates 'missing' from 'differs'"
  else bad "--retire separates 'missing' from 'differs'" "$out"; fi
  echo one > "$cloudroot/shared/a.md"

  # --retire removes the last independent copy -- so the new place must be saved first.
  # Both gaps separately, because they are separate: uncommitted, and committed-but-unpushed.
  echo scratch > "$cloneroot/shared/uncommitted.md"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot"         SESSION_DEVICE_CONF_DIR="$confdir" bash "$LM" --retire --name shared "$repo" 2>&1)" || rc=$?
  assert_eq "--retire with an uncommitted clone: exit 1" "1" "$rc"
  if printf '%s
' "$out" | grep -q 'uncommitted changes'; then
    ok "--retire refuses while the clone has uncommitted changes"
  else bad "--retire refuses while the clone has uncommitted changes" "$out"; fi
  rm -f "$cloneroot/shared/uncommitted.md"

  git -C "$cloneroot/shared" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "local only"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot"         SESSION_DEVICE_CONF_DIR="$confdir" bash "$LM" --retire --name shared "$repo" 2>&1)" || rc=$?
  assert_eq "--retire with an unpushed clone: exit 1" "1" "$rc"
  if printf '%s
' "$out" | grep -q 'not pushed'; then
    ok "--retire refuses while the clone is not pushed"
  else bad "--retire refuses while the clone is not pushed" "$out"; fi
  git -C "$cloneroot/shared" push -q origin HEAD

  # everything matches, but the second machine has no marker yet
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" \
        SESSION_DEVICE_CONF_DIR="$confdir" bash "$LM" --retire --name shared "$repo" 2>&1)" || rc=$?
  assert_eq "--retire without the other machine's marker: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'othermachine'; then
    ok "--retire names the machine that has not migrated"
  else bad "--retire names the machine that has not migrated" "$out"; fi
  if printf '%s\n' "$out" | grep -q -- '--mark-only'; then
    ok "--retire offers the way out for a machine that does not carry the project"
  else bad "--retire offers the way out for a machine that does not carry the project" "$out"; fi

  # --mark-only closes exactly that gap
  rc=0; out="$(SESSION_MEMORY_DIR="$cloudroot" bash "$LM" --mark-only --name shared 2>&1)" || rc=$?
  assert_eq "--mark-only: exit 0" "0" "$rc"
  # (it marks THIS machine; simulate the other one by hand -- there is no second machine here)
  printf 'othermachine 2026-01-01T00:00:00Z not-carried\n' > "$cloudroot/shared/.migrated-othermachine"

  # An unrelated project's folder must never be retired on the strength of THIS project's
  # memory. `--name` and the link can name two different projects -- most easily when
  # <repo-dir> is left off and the script falls back to the current directory -- and the
  # content check then passes whenever the foreign folder happens to hold a subset.
  # Everything else is satisfied here on purpose (subset content, clean pushed clone, both
  # markers), so the name check is the only thing that can stop it.
  local hk; hk="$(hostname | tr 'A-Z' 'a-z')"
  mkdir -p "$cloudroot/foreign"
  cp "$cloudroot/shared/a.md" "$cloudroot/foreign/a.md"
  printf '%s 2026-01-01T00:00:00Z not-carried\n' "$hk" > "$cloudroot/foreign/.migrated-$hk"
  printf 'othermachine 2026-01-01T00:00:00Z not-carried\n' > "$cloudroot/foreign/.migrated-othermachine"
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" \
        SESSION_DEVICE_CONF_DIR="$confdir" bash "$LM" --retire --name foreign "$repo" 2>&1)" || rc=$?
  assert_eq "--retire against a folder the link does not name: exit 1" "1" "$rc"
  assert_eq "--retire leaves the foreign folder where it was" "1" \
    "$([[ -d "$cloudroot/foreign" ]] && echo 1 || echo 0)"
  assert_eq "--retire moved nothing aside" "0" \
    "$([[ -d "$cloudroot/_retired/foreign" ]] && echo 1 || echo 0)"
  if printf '%s\n' "$out" | grep -q -- '--name foreign'; then
    ok "--retire says which name the link fails to match"
  else bad "--retire says which name the link fails to match" "$out"; fi
  if printf '%s\n' "$out" | grep -q -- '<repo-dir>'; then
    ok "--retire points at the missing <repo-dir>"
  else bad "--retire points at the missing <repo-dir>" "$out"; fi
  rm -rf "$cloudroot/foreign"

  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" \
        SESSION_DEVICE_CONF_DIR="$confdir" bash "$LM" --retire -n --name shared "$repo" 2>&1)" || rc=$?
  assert_eq "--retire -n with every marker present: exit 0" "0" "$rc"
  assert_eq "--retire -n moves nothing" "1" "$([[ -d "$cloudroot/shared" ]] && echo 1 || echo 0)"

  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" \
        SESSION_DEVICE_CONF_DIR="$confdir" bash "$LM" --retire --name shared "$repo" 2>&1)" || rc=$?
  assert_eq "--retire: exit 0" "0" "$rc"
  assert_eq "the old folder is gone from its place" "0" "$([[ -d "$cloudroot/shared" ]] && echo 1 || echo 0)"
  assert_eq "it was moved aside, not deleted" "1" "$([[ -d "$cloudroot/_retired/shared" ]] && echo 1 || echo 0)"
  assert_eq "the content is untouched" "one" "$(cat "$cloudroot/_retired/shared/a.md")"
  assert_eq "the session keeps its memory through the link" "MEMORY.md a.md b.md" \
    "$(ls -A "$mem" | grep -v '^\.git' | LC_ALL=C sort | paste -sd' ' -)"

  # --retire while the link still points at the old folder must refuse
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" SESSION_MEMORY_DIR="$cloudroot" \
        SESSION_DEVICE_CONF_DIR="$confdir" bash "$LM" --retire --name other "$crepo" 2>&1)" || rc=$?
  assert_eq "--retire on a memory that has not moved: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'still points at the OLD folder'; then
    ok "--retire refuses while the link still points at the old folder"
  else bad "--retire refuses while the link still points at the old folder" "$out"; fi
  # --- a failed push has to say WHY ------------------------------------------
  # Two failures that call for opposite actions used to print one identical line: an
  # unreachable server (wait and repeat) and a rejection (fetch first, or you overwrite
  # someone else's work). The occasion was an announced maintenance window, inside which
  # every wrap-up hits the first case -- and the danger is not the failure, it is somebody
  # taking it for a broken clone and repairing the clone.
  local clone; clone="$(cd "$cfg/projects/$slug/memory" 2>/dev/null && pwd -P)"
  if [[ -z "$clone" ]]; then
    printf '  skip the memory clone cannot be located here\n'
  else
    local saved; saved="$(git -C "$clone" remote get-url origin)"

    echo three > "$mem/c.md"
    git -C "$clone" remote set-url origin ssh://nowhere.invalid/x.git
    rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --push "$repo" 2>&1)" || rc=$?
    assert_eq "--push with an unreachable remote: exit 1" "1" "$rc"
    if printf '%s\n' "$out" | grep -q 'git: '; then
      ok "... and git's own message is carried along"
    else bad "... and git's own message is carried along" "$out"; fi
    if printf '%s\n' "$out" | grep -qiE 'resolve|could not read|connect'; then
      ok "... naming the unreachable host, not just 'push failed'"
    else bad "... naming the unreachable host, not just 'push failed'" "$out"; fi
    if printf '%s\n' "$out" | grep -q 'nothing is lost'; then
      ok "... and it says the state is safe, so nobody repairs the clone"
    else bad "... and it says the state is safe, so nobody repairs the clone" "$out"; fi

    # The other failure, which needs the opposite action. The point of this case is that the
    # two must be TOLD APART -- before, both printed the same single line.
    git -C "$clone" remote set-url origin "$saved"
    local other="$base/other"; git clone -q "$bare" "$other" >/dev/null 2>&1
    git -C "$other" -c user.email=t@t -c user.name=t commit -q --allow-empty -m foreign
    git -C "$other" push -q origin HEAD >/dev/null 2>&1
    echo four > "$mem/d.md"
    rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --push "$repo" 2>&1)" || rc=$?
    assert_eq "--push against a remote that moved on: exit 1" "1" "$rc"
    if printf '%s\n' "$out" | grep -qiE 'reject|fetch first|non-fast-forward'; then
      ok "... and the rejection is distinguishable from an unreachable server"
    else bad "... and the rejection is distinguishable from an unreachable server" "$out"; fi

    # No false alarm on the way that works: a successful push must stay quiet.
    git -C "$clone" -c user.email=t@t -c user.name=t       pull -q --no-rebase --no-edit origin master >/dev/null 2>&1
    rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LM" --push "$repo" 2>&1)" || rc=$?
    assert_eq "--push after catching up: exit 0" "0" "$rc"
    if ! printf '%s\n' "$out" | grep -q 'git: '; then
      ok "... and a successful push says nothing about git"
    else bad "... and a successful push says nothing about git" "$out"; fi
  fi

}

test_canonicalise() {
  head_ "paths are canonicalised before becoming a slug or being compared"
  local f offenders=""
  # (A) the shipped scripts -- every slug there is a lookup key
  for f in "$ROOT"/launcher/*.sh "$ROOT"/bridge/*.sh; do
    [[ -f "$f" ]] || continue
    offenders+="$(canon_slug_offenders "$f" "$(basename "$f")")"
  done
  assert_eq "no shipped script builds a slug without canonicalising first" "" "$offenders"

  # (B) the functions that COMPARE paths, by name -- each must canonicalise
  # Each entry says what the function must CONTAIN, because canonicalising may be DELEGATED:
  # one that hands the path to a function which canonicalises is covered -- but only if the
  # delegation itself is named here. Otherwise the check decays into "somebody, somewhere
  # does it" the moment a caller is extracted. That is not hypothetical: this case went red
  # for exactly the right reason when cc_memory_path was split out of cc_memory_state.
  # Separator is '|', not ':' -- a Windows-style path in $ROOT would split on a colon.
  #
  # The match ignores comment lines. A function that only MENTIONS the vocabulary in its
  # prose passes otherwise, and the check then guards nothing: cc_check_commands explains
  # `-ef` twice above the line that uses it, so deleting that line left the group green.
  # Measured over all eight entries when this was added -- only that one had comment hits,
  # the other seven matched code, so the group had been intact by luck rather than design.
  canon_body_has_() { # <function> <file> <wanted text>
    awk -v n="$1" 'index($0, n "() {")==1 {i=1} i {print} i && /^}/ {exit}' "$2" \
      | grep -v '^[[:space:]]*#' | grep -qF -- "$3"
  }
  canon_body_found_() { # <function> <file> -- does the function exist at all
    [[ -n "$(awk -v n="$1" 'index($0, n "() {")==1 {i=1} i {print} i && /^}/ {exit}' "$2")" ]]
  }

  local spec fn file want missing=""
  for spec in "cc_session_running|$ROOT/launcher/_lib.sh|pwd -P" \
              "cc_has_transcript|$ROOT/launcher/_lib.sh|pwd -P" \
              "cc_memory_path|$ROOT/launcher/_lib.sh|pwd -P" \
              "cc_memory_state|$ROOT/launcher/_lib.sh|cc_memory_path" \
              "cc_memory_pull|$ROOT/launcher/_lib.sh|cc_memory_path" \
              "cc_check_commands|$ROOT/launcher/_lib.sh|-ef" \
              "norm|$ROOT/launcher/link-memory.sh|pwd -P" \
              "id_from_table|$ROOT/launcher/link-memory.sh|norm "; do
    fn="${spec%%|*}"; file="${spec#*|}"; want="${file#*|}"; file="${file%%|*}"
    # index() instead of a dynamic regex: escaping ( ) { inside an awk string is a trap of
    # its own (it cost two attempts here), and a plain-text match is what is meant anyway.
    canon_body_found_ "$fn" "$file" || { missing+="$fn (not found) "; continue; }
    canon_body_has_ "$fn" "$file" "$want" || missing+="$fn "
  done
  assert_eq "every path-comparing function canonicalises (or delegates to one that does)" "" "$missing"

  # (B) must be able to fail the same way (A) can -- and the probe runs through the SAME
  # function, not a copy of its logic. A copy is what made an earlier rule-parity check
  # worthless here: it stayed green against the mutation it was written for.
  local probe2="$TMPROOT/canon-comment.$RANDOM.sh"
  { printf 'f() {\n'; printf '  # this one talks about pwd -P but never runs it\n';
    printf '  echo "$1"\n'; printf '}\n'; } > "$probe2"
  if canon_body_has_ f "$probe2" 'pwd -P'; then
    bad "vocabulary in a comment does not count as canonicalising" "comment counted as code"
  else ok "vocabulary in a comment does not count as canonicalising"; fi

  # the check must be able to fail, or it guards nothing
  local probe="$TMPROOT/canon.$RANDOM.sh"
  { printf 'f() {\n'; printf '  echo "$1" | sed s/[^A-Za-z0-9]/-/g\n'; printf '}\n'; } > "$probe"
  if [[ -n "$(canon_slug_offenders "$probe" probe)" ]]; then
    ok "the check detects a slug built without canonicalising (it can go red)"
  else bad "the check detects a slug built without canonicalising (it can go red)" "probe not flagged"; fi
}

# link-commands.sh links the profile's command folder to the repo copy instead of comparing
# the two. The interesting cases are the refusals: everything that is in the profile and NOT
# in the repo without loss would become invisible behind the link, so the tool has to stop
# before touching anything. The fixture is a real little repo with a real history, because
# the blob hash -- not the mtime -- decides whether a differing file is a harmless older
# version or unsaved work.
test_linkskills() {
  head_ "link-skills: the profile skill folder becomes a link to the repo copy"
  local G="git -c user.name=t -c user.email=t@t -c init.defaultBranch=main"
  local LS="$ROOT/launcher/link-skills.sh"
  local root repo cfg out rc

  # Same split as the tool: a junction on Windows, a symlink elsewhere -- without it the
  # "points elsewhere" case would be Windows-only. Deliberately a copy of the helper in
  # test_linkcommands: the two groups must be able to fail independently.
  mklink2_() { # $1 = link, $2 = target
    case "$(uname -s 2>/dev/null || echo)" in
      MINGW*|MSYS*|CYGWIN*)
        powershell.exe -NoProfile -NonInteractive -Command \
          "New-Item -ItemType Junction -Path '$(cygpath -w "$1")' -Target '$(cygpath -w "$2")' | Out-Null" >/dev/null 2>&1 ;;
      *) ln -s "$2" "$1" ;;
    esac
  }
  # Canonicalise BOTH sides: on Windows the parent may carry an 8.3 short name, and then every
  # plain folder looks like a link. Only the CI sees that.
  is_link2_() {
    local p par
    [[ -L "$1" ]] && return 0
    par="$(cd "$(dirname "$1")" 2>/dev/null && pwd -P)" || return 1
    p="$(cd "$1" 2>/dev/null && pwd -P)" || return 1
    [[ "$p" != "$par/$(basename "$1")" ]]
  }

  # A repo with two skills and two commits of alpha/SKILL.md; the profile does NOT exist yet,
  # which is the state a freshly set up machine is in.
  setup2_() {
    root="$TMPROOT/ls.$RANDOM.$RANDOM"; repo="$root/repo"; cfg="$root/profile"
    mkdir -p "$repo/.claude/skills/alpha" "$repo/.claude/skills/beta" "$cfg"
    $G init -q "$repo"
    printf -- '---\nname: alpha\ndescription: a\n---\nv1\n' > "$repo/.claude/skills/alpha/SKILL.md"
    printf -- '---\nname: beta\ndescription: b\n---\nb1\n' > "$repo/.claude/skills/beta/SKILL.md"
    printf 'reference v1\n' > "$repo/.claude/skills/beta/reference.md"
    ( cd "$repo" && $G add -A && $G commit -qm v1 )
    printf -- '---\nname: alpha\ndescription: a\n---\nv2\n' > "$repo/.claude/skills/alpha/SKILL.md"
    ( cd "$repo" && $G add -A && $G commit -qm v2 )
  }
  run2_() { CLAUDE_CONFIG_DIR="$cfg" bash "$LS" "$@" 2>&1; }

  # --- no profile folder at all: the state that makes the skill invisible to every session
  setup2_
  rc=0; out="$(run2_ --status "$repo")" || rc=$?
  assert_eq "no profile folder: --status exits 10" "10" "$rc"
  if printf '%s\n' "$out" | grep -q 'does not exist on this machine'; then ok "... and says the folder is missing"; else bad "... and says the folder is missing" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'NO session'; then ok "... and what that costs: no session has the skills"; else bad "... and what that costs" "$out"; fi

  out="$(run2_ -n "$repo")"
  if printf '%s\n' "$out" | grep -q 'would create'; then ok "dry run on a missing folder: would create the link"; else bad "dry run on a missing folder" "$out"; fi
  if [[ -e "$cfg/skills" ]]; then bad "dry run creates nothing"; else ok "dry run creates nothing"; fi

  out="$(run2_ "$repo")"; rc=$?
  assert_eq "link: exit 0" "0" "$rc"
  if is_link2_ "$cfg/skills"; then ok "... the profile folder is a link now"; else bad "... the profile folder is a link now" "$out"; fi
  assert_eq "... and reading through it gives the repo file" "v2" "$(tail -1 "$cfg/skills/alpha/SKILL.md")"
  rc=0; run2_ --status "$repo" >/dev/null || rc=$?
  assert_eq "--status after linking: exit 0" "0" "$rc"
  out="$(run2_ "$repo")"
  if printf '%s\n' "$out" | grep -q 'already linked'; then ok "linking twice is idempotent"; else bad "linking twice is idempotent" "$out"; fi

  out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LS" --unlink 2>&1)"; rc=$?
  assert_eq "--unlink: exit 0" "0" "$rc"
  if is_link2_ "$cfg/skills"; then bad "... and the folder is a real folder again"; else ok "... and the folder is a real folder again"; fi
  assert_eq "... with both skills in it" "2" "$(ls -1 "$cfg/skills" | wc -l | tr -d ' ')"
  # --unlink must not need the repo: that is the moment you want to undo most.
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" bash "$LS" --unlink 2>&1)" || rc=$?
  assert_eq "--unlink without a link: exit 0" "0" "$rc"

  # --- a skill that exists only in the profile: linking would hide it
  setup2_; mkdir -p "$cfg/skills/own"; printf -- '---\nname: own\n---\nmine\n' > "$cfg/skills/own/SKILL.md"
  rc=0; out="$(run2_ "$repo")" || rc=$?
  assert_eq "a skill only in the profile: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q "exists only in the profile"; then ok "... named"; else bad "... named" "$out"; fi
  if is_link2_ "$cfg/skills"; then bad "... and nothing was touched"; else ok "... and nothing was touched"; fi

  # --- changed in the profile and in no commit: that is unsaved work
  setup2_; mkdir -p "$cfg/skills/alpha"; printf 'my own version\n' > "$cfg/skills/alpha/SKILL.md"
  rc=0; out="$(run2_ "$repo")" || rc=$?
  assert_eq "a profile version that is in no commit: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'in NO commit'; then ok "... named"; else bad "... named" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'diff '; then ok "... with the diff command to look at it"; else bad "... with the diff command" "$out"; fi

  # --- the OLDER committed version may pass: its content is in the history, nothing is lost
  setup2_; mkdir -p "$cfg/skills/alpha"
  printf -- '---\nname: alpha\ndescription: a\n---\nv1\n' > "$cfg/skills/alpha/SKILL.md"
  rc=0; out="$(run2_ "$repo")" || rc=$?
  assert_eq "an older committed version: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -q 'an older committed version'; then ok "... and is named as such"; else bad "... and is named as such" "$out"; fi
  assert_eq "... the link brings the newer one up" "v2" "$(tail -1 "$cfg/skills/alpha/SKILL.md")"

  # --- a file only in the profile INSIDE a shared skill. This is what separates a skill from
  # a command: comparing only SKILL.md would let a reference file disappear.
  setup2_; mkdir -p "$cfg/skills/beta"
  cp "$repo/.claude/skills/beta/SKILL.md" "$cfg/skills/beta/"
  printf 'notes of my own\n' > "$cfg/skills/beta/extra.md"
  rc=0; out="$(run2_ "$repo")" || rc=$?
  assert_eq "an extra file inside a shared skill: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'beta/extra.md exists only in the profile'; then ok "... named with its path"; else bad "... named with its path" "$out"; fi

  # --- a folder without SKILL.md is not a skill -- and would be hidden just the same. Writing
  # these tests is what found it: the first version of the tool only looped over real skills.
  setup2_; mkdir -p "$cfg/skills/notaskill"; printf 'just a readme\n' > "$cfg/skills/notaskill/readme.md"
  rc=0; out="$(run2_ "$repo")" || rc=$?
  assert_eq "a folder that is not a skill still blocks: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q "notaskill"; then ok "... named"; else bad "... named" "$out"; fi

  # --- a loose file at the top level blocks too
  setup2_; mkdir -p "$cfg/skills"; printf 'loose\n' > "$cfg/skills/loose.md"
  rc=0; out="$(run2_ "$repo")" || rc=$?
  assert_eq "a loose file in the profile blocks: exit 1" "1" "$rc"

  # --- the harness's own skill cache (synced/ with a .bucket* marker) is not work and must
  # not block. Found at the first rollout on a machine where the sync had run (18.09.2026):
  # the guard demanded that 4 MB of self-renewing cache be committed first.
  setup2_; mkdir -p "$cfg/skills/synced/uuid_bucket/docs"
  : > "$cfg/skills/synced/.bucket-uuid_bucket"
  printf '{}\n' > "$cfg/skills/synced/uuid_bucket/manifest.json"
  printf 'cached\n' > "$cfg/skills/synced/uuid_bucket/docs/SKILL.md"
  rc=0; out="$(run2_ "$repo")" || rc=$?
  assert_eq "the harness cache alone does not block: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -q "harness's skill cache"; then ok "... and is named as skipped"; else bad "... and is named as skipped" "$out"; fi
  if is_link2_ "$cfg/skills"; then ok "... and the link was made"; else bad "... and the link was made" "$out"; fi

  # ... but it must not hide another blocker next to it
  setup2_; mkdir -p "$cfg/skills/synced/uuid_bucket" "$cfg/skills/own"
  : > "$cfg/skills/synced/.bucket-uuid_bucket"
  printf -- '---\nname: own\n---\nmine\n' > "$cfg/skills/own/SKILL.md"
  rc=0; out="$(run2_ "$repo")" || rc=$?
  assert_eq "cache plus a real skill of your own: still exit 1" "1" "$rc"

  # ... and it is the marker that decides, not the name: a plain folder called synced blocks
  setup2_; mkdir -p "$cfg/skills/synced/notes"; printf 'mine\n' > "$cfg/skills/synced/notes/x.md"
  rc=0; out="$(run2_ "$repo")" || rc=$?
  assert_eq "a folder named synced WITHOUT the marker blocks: exit 1" "1" "$rc"

  # --- --status on a plain folder says what IS visible from the repository (per-skill link or
  # copy) -- the purpose can be served without the junction, and the exit code still measures
  # the junction. A copy stands in for the per-skill link here: the tool cannot tell them apart.
  setup2_; mkdir -p "$cfg/skills"; cp -R "$repo/.claude/skills/alpha" "$cfg/skills/alpha"
  rc=0; out="$(run2_ --status "$repo")" || rc=$?
  assert_eq "--status with one skill visible by copy: still exit 10" "10" "$rc"
  if printf '%s\n' "$out" | grep -q 'Visible from the repository: alpha (1 of 2)'; then ok "... and names what is visible, with the count"; else bad "... and names what is visible, with the count" "$out"; fi
  if printf '%s\n' "$out" | grep -q 'does NOT arrive this way'; then ok "... and what the per-skill way does not do"; else bad "... and what the per-skill way does not do" "$out"; fi

  # --- a link that points somewhere else is not ours to move
  setup2_; mkdir -p "$root/elsewhere"; mklink2_ "$cfg/skills" "$root/elsewhere"
  if is_link2_ "$cfg/skills"; then
    rc=0; out="$(run2_ "$repo")" || rc=$?
    assert_eq "a foreign link: exit 1" "1" "$rc"
    if printf '%s\n' "$out" | grep -q 'already points elsewhere'; then ok "... named, and not touched"; else bad "... named, and not touched" "$out"; fi
  else
    ok "a foreign link: skipped (this platform made no link)"
    ok "... named, and not touched (skipped)"
  fi

  # --- the cross-check through the link has to be able to FAIL, or it guards nothing. The
  # mutation run found this one: turning the check into `true` left the group green, because
  # in every other case the link works. Provoked by making the repo file unreadable, so the
  # link gets created and reading through it fails -- the tool must roll back and say so.
  # chmod has no effect as root or on Windows; probe it instead of assuming.
  setup2_
  chmod 000 "$repo/.claude/skills/alpha/SKILL.md" 2>/dev/null || true
  if cat "$repo/.claude/skills/alpha/SKILL.md" >/dev/null 2>&1; then
    ok "cross-check failure: skipped (this platform ignores chmod)"
    ok "... and rolls back (skipped)"
  else
    rc=0; out="$(run2_ "$repo")" || rc=$?
    assert_eq "a link that cannot be read through: exit 1" "1" "$rc"
    if printf '%s\n' "$out" | grep -q 'cross-check through the link failed'; then ok "... and says so, instead of reporting success"; else bad "... and says so" "$out"; fi
    if is_link2_ "$cfg/skills"; then bad "... and the link is gone again"; else ok "... and the link is gone again"; fi
  fi
  chmod 644 "$repo/.claude/skills/alpha/SKILL.md" 2>/dev/null || true

  # --- an empty repo folder would be an empty profile: refuse
  setup2_; rm -rf "$repo/.claude/skills/alpha" "$repo/.claude/skills/beta"
  rc=0; out="$(run2_ "$repo")" || rc=$?
  assert_eq "an empty repo skill folder: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'would be an empty profile'; then ok "... and says why"; else bad "... and says why" "$out"; fi

  unset -f mklink2_ is_link2_ setup2_ run2_
}

test_linkcommands() {
  head_ "link-commands: the profile folder becomes a link to the repo copy"
  local G="git -c user.name=t -c user.email=t@t -c init.defaultBranch=main"
  local LC="$ROOT/launcher/link-commands.sh"
  local root repo cfg out rc

  # A link the test makes itself (for the "points elsewhere" case). Same split as the tool:
  # a junction on Windows, a symlink everywhere else -- without it this case is Windows-only.
  mklink_() { # $1 = link, $2 = target
    case "$(uname -s 2>/dev/null || echo)" in
      MINGW*|MSYS*|CYGWIN*)
        powershell.exe -NoProfile -NonInteractive -Command \
          "New-Item -ItemType Junction -Path '$(cygpath -w "$1")' -Target '$(cygpath -w "$2")' | Out-Null" >/dev/null 2>&1 ;;
      *) ln -s "$2" "$1" ;;
    esac
  }
  # Is $1 a link (junction or symlink)? Canonicalise BOTH sides: comparing a resolved path
  # against the raw string is wrong on Windows, where the parent can carry an 8.3 short name
  # (RUNNER~1 next to runneradmin) -- then every plain folder looks like a link. That is the
  # same trap norm() documents in the tool itself, and it does not show on a dev machine
  # where both forms coincide; the CI is the only place that sees it.
  is_link_() {
    local p par
    [[ -L "$1" ]] && return 0
    par="$(cd "$(dirname "$1")" 2>/dev/null && pwd -P)" || return 1
    p="$(cd "$1" 2>/dev/null && pwd -P)" || return 1
    [[ "$p" != "$par/$(basename "$1")" ]]
  }

  setup_() { # a repo with two commits of wrap.md, plus an empty profile folder
    root="$TMPROOT/lc.$RANDOM.$RANDOM"; repo="$root/repo"; cfg="$root/profile"
    mkdir -p "$repo/.claude/commands" "$cfg/commands"
    $G init -q "$repo"
    printf 'wrap v1\n' > "$repo/.claude/commands/wrap.md"
    printf 'next v1\n' > "$repo/.claude/commands/next.md"
    ( cd "$repo" && $G add -A && $G commit -qm v1 )
    printf 'wrap v2\n' > "$repo/.claude/commands/wrap.md"
    ( cd "$repo" && $G add -A && $G commit -qm v2 )
  }
  run_() { CLAUDE_CONFIG_DIR="$cfg" bash "$LC" "$@" 2>&1; }

  # --- the clean case: profile identical to the repo -> link
  setup_
  cp "$repo/.claude/commands/wrap.md" "$repo/.claude/commands/next.md" "$cfg/commands/"
  rc=0; out="$(run_ "$repo")" || rc=$?
  assert_eq "linking an identical profile: exit 0" "0" "$rc"
  rc=0; CLAUDE_CONFIG_DIR="$cfg" bash "$LC" --status "$repo" >/dev/null 2>&1 || rc=$?
  assert_eq "--status then reports linked" "0" "$rc"
  # the point of the whole exercise: a new file in the repo is visible at once, no sync step
  printf 'third\n' > "$repo/.claude/commands/third.md"
  assert_eq "a new repo file appears in the profile immediately" "1" \
    "$([[ -f "$cfg/commands/third.md" ]] && echo 1 || echo 0)"
  out="$(run_ "$repo")"
  if printf '%s\n' "$out" | grep -q 'already linked'; then ok "a second run is idempotent"
  else bad "a second run is idempotent" "$out"; fi

  # --- undo, and it must work without a repo: that is when you need it most
  rc=0; out="$(CLAUDE_CONFIG_DIR="$cfg" CC_COMMANDS_REPO= bash "$LC" --unlink 2>&1)" || rc=$?
  assert_eq "--unlink without a repo argument: exit 0" "0" "$rc"
  assert_eq "--unlink leaves a real folder with the files" "1" \
    "$([[ -f "$cfg/commands/wrap.md" ]] && ! is_link_ "$cfg/commands" && echo 1 || echo 0)"

  # --- a file that exists only in the profile would vanish behind the link -> refuse
  setup_
  cp "$repo/.claude/commands/wrap.md" "$cfg/commands/"
  printf 'local only\n' > "$cfg/commands/local.md"
  rc=0; out="$(run_ "$repo")" || rc=$?
  assert_eq "a profile-only file: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'local.md exists only in the profile'; then
    ok "it names the file that would be lost"
  else bad "it names the file that would be lost" "$out"; fi
  assert_eq "and nothing was touched" "1" \
    "$([[ -f "$cfg/commands/local.md" ]] && ! is_link_ "$cfg/commands" && echo 1 || echo 0)"

  # --- a changed profile version that is in no commit carries unsaved work -> refuse
  setup_
  printf 'wrap CHANGED BY HAND\n' > "$cfg/commands/wrap.md"
  rc=0; out="$(run_ "$repo")" || rc=$?
  assert_eq "unsaved changes in the profile: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'in NO commit'; then ok "it says why it refuses"
  else bad "it says why it refuses" "$out"; fi
  assert_eq "and did not link" "0" "$(is_link_ "$cfg/commands" && echo 1 || echo 0)"

  # --- an OLDER COMMITTED version may pass: its content is in the history, nothing is lost
  setup_
  printf 'wrap v1\n' > "$cfg/commands/wrap.md"
  rc=0; out="$(run_ "$repo")" || rc=$?
  assert_eq "an older committed version: exit 0" "0" "$rc"
  if printf '%s\n' "$out" | grep -q 'older committed version'; then ok "it says it supersedes it"
  else bad "it says it supersedes it" "$out"; fi
  assert_eq "the profile now shows the repo version" "1" \
    "$(cmp -s "$cfg/commands/wrap.md" "$repo/.claude/commands/wrap.md" && echo 1 || echo 0)"

  # --- a link to somewhere else belongs to someone else -> do not touch it
  setup_
  mkdir -p "$root/other"; cp "$repo/.claude/commands/wrap.md" "$root/other/"
  rm -rf "$cfg/commands"; mklink_ "$cfg/commands" "$root/other"
  rc=0; out="$(run_ "$repo")" || rc=$?
  assert_eq "a link pointing elsewhere: exit 1" "1" "$rc"
  if printf '%s\n' "$out" | grep -q 'already points elsewhere'; then ok "it names the other target"
  else bad "it names the other target" "$out"; fi

  # --- an empty repo folder would produce an empty profile -> refuse
  setup_
  rm -f "$repo"/.claude/commands/*.md
  rc=0; out="$(run_ "$repo")" || rc=$?
  assert_eq "an empty target: exit 1" "1" "$rc"

  # --- and what the reporter makes of it: silent when linked, one line when not
  setup_
  mkdir -p "$repo/launcher"
  cp "$ROOT/launcher/_lib.sh" "$ROOT/launcher/link-commands.sh" "$repo/launcher/"
  cp "$repo/.claude/commands/wrap.md" "$repo/.claude/commands/next.md" "$cfg/commands/"
  check_() { ( export CLAUDE_CONFIG_DIR="$cfg"
               # shellcheck source=/dev/null
               source "$repo/launcher/_lib.sh"; cc_check_commands 2>&1 ) }
  out="$(check_)"
  if printf '%s\n' "$out" | grep -q 'not linked'; then ok "unlinked: the reporter says so even at parity"
  else bad "unlinked: the reporter says so even at parity" "$out"; fi
  run_ "$repo" >/dev/null 2>&1
  out="$(check_)"
  assert_eq "linked: the reporter stays silent" "" "$out"

  unset -f mklink_ is_link_ setup_ run_ check_
}

# --------------------------------------------------------------------------
# launcher: a missing clone is fetched instead of skipped
# --------------------------------------------------------------------------

test_clone() {
  head_ "launcher: fetch a missing clone, connect its memory, tell the session when that failed"
  local root="$TMPROOT/clone.$RANDOM"
  mkdir -p "$root/scripts" "$root/dst" "$root/bin"
  # A machine-wide ignore rule for `memory/` is a sensible guard -- session memory must never
  # land in a product repository by accident -- and it breaks this fixture, which NEEDS a repo
  # that tracks memory/: `git add -A` skips the directory, the launcher then correctly reads
  # "no tracked memory" and links in --git mode, and the case goes red against working code.
  # Red on such a machine, green in CI, is the worst of both. Measured 24.09.2026 on the PC:
  # `~/.config/git/ignore` holds `memory/` (Git reads that path with no core.excludesFile set,
  # which is why `git config --get core.excludesFile` answers nothing and proves nothing --
  # `git check-ignore -v` is the question that measures it).
  # An EMPTY FILE, not /dev/null: Git for Windows refuses that with
  # "fatal: cannot use nul as an exclude file".
  : > "$root/empty-excludes"
  local G="git -c user.name=t -c user.email=t@t -c init.defaultBranch=main -c core.excludesFile=$root/empty-excludes"
  # Two source repositories: one that tracks memory/ (repo mode), one that does not.
  local r
  for r in withmem nomem; do
    $G init -q "$root/src/$r"
    ( cd "$root/src/$r" && echo x > file.txt
      if [ "$r" = withmem ]; then mkdir memory && echo m > memory/a.md; fi
      $G add -A && $G commit -qm init ) >/dev/null
  done
  # link-memory.sh is replaced by a stub -- the real one creates a link in the user profile.
  # It records its arguments in a FILE: cc_link_memory_after_clone captures the stub's
  # output to build its note, so anything the stub prints never reaches the test. The
  # first version of these two checks asserted on the captured text and went red against
  # working code -- a fixture that cannot observe the thing under test proves nothing.
  cat > "$root/scripts/link-memory.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" > "${STUB_LOG:-/dev/null}"
[ "${STUB_FAIL:-0}" = "1" ] && { echo "refused: something is in the way"; exit 1; }
exit 0
STUB
  printf 'arm yourself\n' > "$root/scripts/session-startprompt.txt"
  {
    echo "# a comment must not be read as an entry"
    echo "withmem|$root/src/withmem"
    echo "  nomem  |  $root/src/nomem  "
    printf 'crlf|%s\r\n' "$root/src/nomem"
    echo "broken|$root/src/does-not-exist"
    echo "synced|-"
  } > "$root/scripts/projects.repos.conf"

  url() { ( # shellcheck source=/dev/null
            source "$ROOT/launcher/_lib.sh"; CC_SCRIPT_DIR="$root/scripts"
            cc_repo_url "$1"; echo "rc=$?" ) }
  assert_eq "a listed name yields its address"        "$root/src/withmem
rc=0" "$(url withmem)"
  assert_eq "surrounding spaces are trimmed"          "$root/src/nomem
rc=0" "$(url nomem)"
  assert_eq "a CRLF line is read as well"             "$root/src/nomem
rc=0" "$(url crlf)"
  # The prefix trap, third time in this toolkit: its price here is a silently cloned
  # wrong project, so the name is compared whole or not at all.
  assert_eq "a prefix of a listed name matches nothing" "rc=1" "$(url withme)"
  assert_eq "an unlisted name yields nothing"           "rc=1" "$(url nothing)"
  assert_eq "a comment line is not an entry"            "rc=1" "$(url '# a comment must not be read as an entry')"
  assert_eq "'-' means: not a git project"              "rc=2" "$(url synced)"

  local stublog="$root/stub.log"
  clone() { # $1=name $2=dir [$3=STUB_FAIL] -> output + rc
    : > "$stublog"
    ( export STUB_FAIL="${3:-0}" STUB_LOG="$stublog"
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"; CC_SCRIPT_DIR="$root/scripts"
      cc_clone_missing "$1" "$2" 2>&1; echo "rc=$?" )
  }
  local out
  out="$(clone nomem "$root/dst/nomem")"
  assert_eq "a missing clone is fetched"              "x" "$(cat "$root/dst/nomem/file.txt" 2>/dev/null)"
  assert_eq "... and its memory is connected as its own repository" "--git $root/dst/nomem" "$(cat "$stublog")"
  # Repo mode is decided by the FINDING (a tracked memory/), not by a list of names.
  out="$(clone withmem "$root/dst/withmem")"
  assert_eq "a repo that tracks memory/ is linked in repo mode" "$root/dst/withmem" "$(cat "$stublog")"
  assert_eq "an existing directory is left alone, silently" "rc=0" "$(clone nomem "$root/dst/nomem")"

  out="$(clone broken "$root/dst/broken")"
  if printf '%s\n' "$out" | grep -q 'rc=1'; then ok "a clone that fails does not start a session"; else bad "a clone that fails does not start a session" "$out"; fi
  # The half tree is the dangerous part: the next start would find a directory and open a
  # session inside it, so the failure would look like success.
  if [[ -e "$root/dst/broken" ]]; then bad "a failed clone leaves nothing behind" "$root/dst/broken exists"; else ok "a failed clone leaves nothing behind"; fi
  if compgen -G "$root/dst/*.clone-unfinished.*" >/dev/null; then bad "... not even the temporary tree" "leftover"; else ok "... not even the temporary tree"; fi

  # Leftovers of aborted attempts. The first real run produced one: the launcher died while
  # the login dialog was open, so the cleanup never ran. A dead pid means a dead tree.
  mkdir -p "$root/dst/leftover.clone-unfinished.999999"
  out="$(clone nomem "$root/dst/leftover")"
  if [[ -e "$root/dst/leftover.clone-unfinished.999999" ]]; then bad "a leftover with a dead pid is cleared" "still there"; else ok "a leftover with a dead pid is cleared"; fi
  assert_eq "... and the clone then proceeds"          "x" "$(cat "$root/dst/leftover/file.txt" 2>/dev/null)"
  if printf '%s\n' "$out" | grep -q 'cleared the leftover'; then ok "... and it says so"; else bad "... and it says so" "$out"; fi
  # A live pid means someone else is cloning: touch nothing, not even the target.
  mkdir -p "$root/dst/busy.clone-unfinished.$$"
  out="$(clone nomem "$root/dst/busy")"
  if printf '%s\n' "$out" | grep -q 'belongs to a running attempt'; then ok "a leftover with a live pid stops the fetch"; else bad "a leftover with a live pid stops the fetch" "$out"; fi
  if [[ -e "$root/dst/busy" ]]; then bad "... and nothing was created beside it" "target exists"; else ok "... and nothing was created beside it"; fi
  if [[ -d "$root/dst/busy.clone-unfinished.$$" ]]; then ok "... and the running attempt's tree is untouched"; else bad "... and the running attempt's tree is untouched" "removed"; fi
  rm -rf "$root/dst/busy.clone-unfinished.$$"
  # The leftover sweep runs BEFORE the "does the target exist" question, or a leftover next to
  # a successful clone would sit there forever -- which is what the first version did.
  mkdir -p "$root/dst/nomem.clone-unfinished.999998"
  assert_eq "a leftover beside an EXISTING clone is cleared too" "rc=0" "$(clone nomem "$root/dst/nomem" | tail -1)"
  if [[ -e "$root/dst/nomem.clone-unfinished.999998" ]]; then bad "... really gone" "still there"; else ok "... really gone"; fi
  # And a live attempt beside an existing target must not stop the start.
  mkdir -p "$root/dst/nomem.clone-unfinished.$$"
  assert_eq "a live attempt beside an existing clone does not stop the start" "rc=0" "$(clone nomem "$root/dst/nomem" | tail -1)"
  rm -rf "$root/dst/nomem.clone-unfinished.$$"

  out="$(clone unlisted "$root/dst/unlisted")"
  if printf '%s\n' "$out" | grep -q 'no clone address is known'; then ok "an unlisted project says so"; else bad "an unlisted project says so" "$out"; fi
  if printf '%s\n' "$out" | grep -q "unlisted|<address>"; then ok "... and names the exact fix"; else bad "... and names the exact fix" "$out"; fi
  out="$(clone synced "$root/dst/synced")"
  if printf '%s\n' "$out" | grep -q "not git"; then ok "a 'not git' entry is never cloned"; else bad "a 'not git' entry is never cloned" "$out"; fi
  assert_eq "CC_NO_CLONE=1 switches the fetching off" "rc=1" \
    "$( ( export CC_NO_CLONE=1
          # shellcheck source=/dev/null
          source "$ROOT/launcher/_lib.sh"; CC_SCRIPT_DIR="$root/scripts"
          cc_clone_missing nomem "$root/dst/off" >/dev/null 2>&1; echo "rc=$?" ) )"

  # What cc_launch really puts on the command line. A note that only reaches stderr is
  # read by nobody: the session has to learn that its memory is not connected.
  cat > "$root/bin/mintty" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$MINTTY_LOG"
STUB
  chmod +x "$root/bin/mintty"
  local cfg="$root/cfg"; mkdir -p "$cfg/sessions"
  launch() { # $1=name $2=dir [$3=STUB_FAIL] -> the command line mintty was called with
    local log="$root/log.$RANDOM"
    ( export PATH="$root/bin:$PATH" MINTTY_LOG="$log" CLAUDE_CONFIG_DIR="$cfg"
      export CC_LIVE_PIDS='' CC_NO_PULL=1 CC_FRESH=0 CC_FORCE=0 STUB_FAIL="${3:-0}"
      # shellcheck source=/dev/null
      source "$ROOT/launcher/_lib.sh"; CC_SCRIPT_DIR="$root/scripts"
      cc_launch "$1|$2" >/dev/null 2>&1
      wait )
    cat "$log" 2>/dev/null
  }
  assert_eq "a fresh clone whose memory connected carries no note" "0" \
    "$(launch nomem "$root/dst/a" | grep -c 'Note from the launcher')"
  assert_eq "a fresh clone whose memory failed tells the session"  "1" \
    "$(launch nomem "$root/dst/b" 1 | grep -c 'Note from the launcher')"
  # The note must not survive into the next entry of the same fleet start -- one process
  # launches many projects, and the next one's memory is fine.
  assert_eq "the note does not leak into the next launch"          "0" \
    "$(launch nomem "$root/dst/c" | grep -c 'Note from the launcher')"
  assert_eq "an unlisted project opens no window at all"           "0" \
    "$(launch unlisted "$root/dst/nope" | wc -l)"
  # The check has to be able to go red, or it guards nothing.
  assert_eq "an empty recording is not mistaken for a match"       "0" \
    "$(printf '' | grep -c 'Note from the launcher')"
  unset -f url clone launch
}

case "${1:-all}" in
  watcher) test_watcher ;;
  shared) test_shared ;;
  mark) test_mark; test_markrules ;;
  stophook) test_stophook ;;
  orphan) test_orphan ;;
  hook) test_hook ;;
  drop) test_drop ;;
  handover) test_handover ;;
  selftree) test_selftree ;;
  new_message) test_new_message ;;
  commands) test_commands ;;
  linkcommands) test_linkcommands ;;
  linkskills) test_linkskills ;;
  canonicalise) test_canonicalise ;;
  indexrename) test_indexrename ;;
  movesnotice) test_movesnotice ;;
  secondmachine) test_secondmachine ;;
  stamp) test_stamp ;;
  ruleparity) test_ruleparity ;;
  lineendings) test_lineendings ;;
  inventoryids) test_inventory_ids ;;
  install) test_install ;;
  numbers) test_numbers ;;
  newthread) test_new_thread ;;
  header) test_header ;;
  coverage) test_coverage ;;
  checkout) test_checkout ;;
  launcher) test_launcher ;;
  resume) test_resume ;;
  pull) test_pull ;;
  autostart) test_autostart ;;
  addedrepos) test_addedrepos ;;
  instructions) test_instructions ;;
  isync) test_isync ;;
  reap) test_reap ;;
  unknownarm) test_unknownarm ;;
  closesessions) test_closesessions ;;
  linkmemory) test_linkmemory ;;
  gitmemory) test_gitmemory ;;
  relinkclone) test_relinkclone ;;
  automemory) test_automemory ;;
  clone) test_clone ;;
  all)     test_watcher; test_shared; test_mark; test_markrules; test_stophook; test_orphan; test_hook; test_drop; test_handover; test_selftree; test_coverage; test_checkout; test_numbers; test_new_thread; test_new_message; test_header; test_install; test_launcher; test_resume; test_pull; test_clone; test_autostart; test_addedrepos; test_instructions; test_isync; test_reap; test_unknownarm; test_closesessions; test_linkmemory; test_gitmemory; test_relinkclone; test_stamp; test_automemory; test_ruleparity; test_lineendings; test_inventory_ids; test_commands; test_linkcommands; test_linkskills; test_canonicalise; test_indexrename; test_movesnotice; test_secondmachine ;;
  *) echo "usage: run.sh [watcher|shared|mark|coverage|checkout|numbers|newthread|new_message|header|install|launcher|resume|pull|clone|autostart|addedrepos|instructions|isync|reap|unknownarm|closesessions|linkmemory|gitmemory|relinkclone|automemory|stamp|ruleparity|lineendings|inventoryids|commands|linkcommands|linkskills|canonicalise|all]" >&2; exit 64 ;;
esac

printf '\n%s\n' "----------------------------------------"
printf 'passed: %d   failed: %d\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
