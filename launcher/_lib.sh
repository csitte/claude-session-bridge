#!/usr/bin/env bash
#
# _lib.sh — shared mechanics of the Claude session launchers.
#
# Sourced by start-cc-sessions.sh and start-one.sh; holds the ONLY copy of the launch
# mechanics (mintty flags, exports). That way the details cannot drift apart between
# machines. The machine-specific DATA (project list, paths) lives next to it in
# projects.<host>.conf (example: projects.example.conf).
#

# --- Mechanics exports ---
# When started standalone from mintty (without the git-bash.exe wrapper) MSYSTEM is
# missing, and the child windows would not find 'claude' in PATH.
export MSYSTEM="${MSYSTEM:-MINGW64}"
# Suppresses the "summary vs. full session" dialog for large/old sessions
# -> '--continue' always loads the FULL session.
export CLAUDE_CODE_RESUME_TOKEN_THRESHOLD="${CLAUDE_CODE_RESUME_TOKEN_THRESHOLD:-999999999}"

# Directory of this file (all scripts and configs live together).
CC_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# cc_resolve_config — finds projects.<host>.conf for the current machine.
# Host from $HOSTNAME (fallback: the hostname command), lower-cased.
# Prints the path on stdout; returns 1 if no config exists.
cc_resolve_config() {
  local host cfg
  host="$(echo "${HOSTNAME:-$(hostname)}" | tr '[:upper:]' '[:lower:]')"
  cfg="$CC_SCRIPT_DIR/projects.$host.conf"
  if [[ ! -f "$cfg" ]]; then
    echo "[error] No config for host '$host': $cfg" >&2
    echo "        Available configs:" >&2
    ls "$CC_SCRIPT_DIR"/projects.*.conf 2>/dev/null | sed 's/^/          /' >&2
    return 1
  fi
  printf '%s\n' "$cfg"
}

# --- Autostart selection: local, not in the repo ---
#
# The autostart checkboxes are toggled all the time -- they are a convenience for the
# fleet start, and which sessions are active depends on what is being worked on. That
# state is NOT a signal; kept in the shared config it produced a commit on every toggle,
# which arrived on the other machine as a change and was read there as intent.
#
# What is volatile is exactly ONE thing: the `#off ` prefix per line. The list itself
# stays in the repo: name, path, third field (passed to claude as-is) and the fourth
# (`instructions=`). That is lasting knowledge and has to travel.
#
# STEP 1 (behaviour-preserving): the selection moved to `autostart.<host>.local` (ignored
# by git); if the file was missing it was seeded ONCE from the `#off` state of the config,
# so on every machine exactly the previous selection came out and nobody clicked anew.
#
# STEP 2 (once every machine had been seeded): `#off` is GONE from the config -- every line
# is an entry, the config is only the list. So there is nothing left to derive a selection
# from, and a missing local file is a state of its own (fresh clone, new machine): the
# fleet start starts NOTHING, says why, and OPENS THE SESSION MANAGER -- tick once, save,
# start. Not "all on" (a window storm on the first run), not "all off" without a way out,
# no default in the repo (that would be a shared opinion about checkboxes again). A `#off`
# prefix that still stands in a stale config is a comment to bash and would hide the entry
# SILENTLY -- which is why cc_stale_off_lines reports such lines out loud instead of
# reading or swallowing them.
#
# TRADE-OFF, known: local means unsaved. If the machine is lost, the selection is gone.
# Acceptable for a convenience.

# cc_resolve_autostart — path of the local selection, derived from the config path.
#
# The config path is PASSED IN, not resolved again. Two reasons: there is then only one
# host-detection path (no second one that can drift), and it saves a process start per
# run -- `cc_resolve_config` falls back to the `hostname` command when $HOSTNAME is unset.
cc_resolve_autostart() { # $1 = config path (from cc_resolve_config)
  local cfg="${1:-}" base
  [[ -n "$cfg" ]] || { echo "[autostart] cc_resolve_autostart called without a config path." >&2; return 1; }
  base="${cfg##*/}"; base="${base#projects.}"; base="${base%.conf}"
  printf '%s\n' "$CC_SCRIPT_DIR/autostart.$base.local"
}

# cc_stale_off_lines — names from stale `#off "…"` lines of the config, one per line.
#
# Since step 2 the prefix no longer exists. If it is still there (config not pulled,
# written back by hand, an old instruction followed), the line is a comment to bash: the
# entry silently drops out of the fleet start, the manager and the single start. The
# silence is the defect -- so the line is neither read nor swallowed but REPORTED
# (cc_all_entries and start-one.sh do that). Empty output = all is well.
cc_stale_off_lines() { # $1 = config path
  local cfg="$1" line quoted entry
  [[ -r "$cfg" ]] || return 1
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    [[ "$line" == '#off '* ]] || continue
    quoted="${line#\#off }"
    eval "entry=$quoted" 2>/dev/null || continue
    [[ -n "$entry" ]] && printf '%s\n' "${entry%%|*}"
  done < "$cfg"
  return 0
}

# cc_warn_stale_off — the message for it on stderr; 0 = nothing to report.
cc_warn_stale_off() { # $1 = config path
  local names
  names="$(cc_stale_off_lines "$1" | paste -sd', ' -)"
  [[ -n "$names" ]] || return 0
  echo "[conf] WARNING: stale '#off' line(s) in $(basename "$1"): $names" >&2
  echo "       The prefix no longer exists -- to bash the line is a comment and the entry is" >&2
  echo "       INVISIBLE. Remove the prefix (the line stays); the selection lives in the" >&2
  echo "       session manager (autostart.<host>.local)." >&2
  return 1
}

# cc_all_entries — every entry of the config, in FILE ORDER.
#
# Needed since the selection is not array membership but the local file: the fleet start
# walks ALL entries and takes the selected ones, in file order, so that a newly selected
# entry starts in its place. Same grammar as `Read-Conf` in session-manager.ps1 (RxOn) --
# two readers, one form; the test holds the output against the sourced `projects` array
# so this parser cannot drift away unnoticed. Stale `#off` lines are not read but
# reported (cc_warn_stale_off).
cc_all_entries() { # $1 = config path
  local cfg="$1" line entry
  [[ -r "$cfg" ]] || return 1
  cc_warn_stale_off "$cfg" || true
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"      # trim left
    [[ "$line" == '"'* ]] || continue
    eval "entry=$line" 2>/dev/null || continue
    [[ -n "$entry" ]] && printf '%s\n' "$entry"
  done < "$cfg"
  return 0
}

# cc_open_manager — open the session manager (the fallback without a local selection).
#
# Through cmd `start` and the .cmd wrapper, not through a powershell.exe started straight
# from bash: the fleet start exits right afterwards, and a PowerShell child whose bash side
# dies mid-call leaves behind exactly the ConPTY spinners that watch-bridge.sh --reap
# cleans up. `start` detaches; cmd is back within milliseconds.
# Test hook: CC_TEST_MANAGER (a script) is called instead.
cc_open_manager() {
  if [[ -n "${CC_TEST_MANAGER:-}" ]]; then "$CC_TEST_MANAGER"; return $?; fi
  local wrapper="$CC_SCRIPT_DIR/session-manager.cmd" win
  [[ -f "$wrapper" ]] || { echo "[autostart] $wrapper is missing -- open the manager by hand." >&2; return 1; }
  command -v cmd.exe >/dev/null 2>&1 || { echo "[autostart] no cmd.exe -- open the manager by hand: $wrapper" >&2; return 1; }
  win="$(cygpath -w "$wrapper" 2>/dev/null || printf '%s' "$wrapper")"
  cmd.exe //c start "" "$win" >/dev/null 2>&1
}

# cc_autostart_names — the selected project names, one per line.
#
# If the local file is missing there is NO seeding any more since step 2 (there is no seed
# left): return 3 and a message. The fleet start checks this itself beforehand (mapfile
# swallows the return value) and opens the manager; the case stands here only so that no
# other caller mistakes a missing file for an empty selection.
cc_autostart_names() { # $1 = config path -> 3 = no local selection on this machine
  local cfg="$1" sel name
  sel="$(cc_resolve_autostart "$cfg")" || return 1

  if [[ ! -f "$sel" ]]; then
    echo "[autostart] No local selection on this machine: $sel is missing." >&2
    echo "            Open the session manager, tick, save." >&2
    return 3
  fi

  # Trimming uses the character class [:space:], and that is deliberate: it also
  # swallows a carriage return. The session manager writes this file on Windows, and a
  # single Add-Content is enough for CRLF; such a character in a name would make every
  # comparison in the fleet start miss silently. Cross-checked: a selection written by
  # PowerShell with CRLF is read correctly here.
  while IFS= read -r name; do
    name="${name%%#*}"
    name="${name#"${name%%[![:space:]]*}"}"; name="${name%"${name##*[![:space:]]}"}"
    [[ -n "$name" ]] && printf '%s\n' "$name"
  done < "$sel"
  return 0
}

# cc_session_running — is a Claude session already running for this entry?
#
# Neither the launcher nor the session manager ever checked this; cc_launch knew
# exactly one reason to skip, the missing directory. A second start puts a second
# window on the same project; both sessions then work in the same tree, and at the
# bridge watcher the second arm steps aside (see docs/watcher.md), so the new
# session is SILENT — the same picture as two checkouts sharing one id, from a
# different cause.
#
# Source is ~/.claude/sessions/*.json — one file per RUNNING session, with `pid`,
# `cwd` and `name` (a by-product of Claude Code's native cross-session messaging).
#
# Why not the mintty window title: the title belongs to the WINDOW, not to the
# session. `exec bash` keeps the window open after claude exits — the title outlives
# the session it names. Measured once: 16 mintty windows, 15 running sessions.
#
# `cwd` is compared as a WHOLE path and `name` as a whole token, never as a
# substring: `D:/work/app` is contained in `D:/work/app-product`.
#
# No registry (older Claude version, another CLAUDE_CONFIG_DIR) means NO, and the
# start proceeds as before: better a duplicate window than a session that can no
# longer be started.
#
# An entry counts only if its `pid` is ALIVE: the registry file disappears only on
# a clean exit. After an unattended reboot the entries of every killed session were
# still there, the launcher took each one for running and started nothing — a
# second attempt worked only because Claude Code prunes dead entries when it
# starts. The process must be named `claude`, or a pid reused after the reboot
# would count as a hit. An EMPTY list means "nothing is alive", not "check broken":
# after a reboot it is rightly empty, and exactly then the start must go through.
#
# Test hook: CC_LIVE_PIDS (set, even if empty) replaces the process list.

# cc_has_transcript — is there anything to resume for this directory?
#
# `claude --continue` aborts interactively when the current directory holds no transcript
# yet ("No conversation found"): the window then sits there empty and the session never
# starts at all. In print mode (`-p`) this does NOT happen — there claude silently falls
# back to a new conversation, so anyone reproducing the behaviour with `-p` never sees it.
#
# Transcripts live under ~/.claude/projects/<encoded>/*.jsonl. Encoded = the WINDOWS path
# with every non-alphanumeric character replaced by '-' (colon, backslash, dot and space
# alike). Verified against a plain path and one containing spaces. Case does not matter:
# both spellings occur in the wild, and NTFS does not distinguish them.
#
# If the detection fails we deliberately start WITHOUT --continue and SAY so. A silently
# lost --continue would be the worse failure: the session would then run without its
# history and nobody would notice.
cc_has_transcript() { # $1 = directory (msys path) -> 0 = resumable
  local win enc d
  # Canonicalise as in cc_session_running and cc_memory_state: two spellings of one
  # directory (8.3 short name against the long one) give two different slugs, and this
  # function would then not find the existing transcript — the session would start without
  # `--continue` and lose its history. No test case covers that; it is carried here because
  # it is the same class as the cases next to it.
  d="$(cd "$1" 2>/dev/null && pwd -P)" || d="$1"
  # Without cygpath (not msys) keep the path as it is. No drive-letter rewrite is needed
  # here, unlike in cc_session_running: that one compares against the registry, which
  # carries real Windows paths, while this slug is built and looked up by us alone — and
  # every non-alphanumeric character collapses to '-' anyway, so '\' and '/' encode
  # identically. Returning 1 here instead would make the function answer "not resumable"
  # on every non-Windows host, which is a silent wrong answer rather than a missing one.
  win="$(cygpath -w "$d" 2>/dev/null || printf '%s' "$d")"
  [[ -n "$win" ]] || return 1
  enc="$(printf '%s' "$win" | sed 's/[^A-Za-z0-9]/-/g')"
  compgen -G "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/$enc/*.jsonl" >/dev/null 2>&1
}

# cc_live_claude_pids — Windows pids of all running claude processes, one per line.
# `ps -W` (msys) shows the Windows pid in column 4 and the command path last; the
# registry carries the same Windows pid. Without `ps -W` (not msys) the list is empty.
cc_live_claude_pids() {
  ps -W 2>/dev/null | awk 'NR > 1 && $NF ~ /[\/\\]claude(\.exe)?$/ { print $4 }'
}

# cc_session_describe — one line about the registry entry that blocks the start.
# The guard can be right and still look wrong: a Claude desktop-app chat opened in the
# project folder holds the lock, and "already running" then reads as a false alarm to
# anyone who sees no terminal window for it. So name WHO blocks: name, origin, pid, start
# time. The comparison itself is unchanged.
cc_session_describe() { # $1 = registry file, $2 = pid, $3 = name -> one line on stdout
  local ep st wo="" when=""
  ep="$(grep -oE '"entrypoint":"[^"]*"' "$1" | head -1 | cut -d'"' -f4)"
  st="$(grep -oE '"startedAt":[0-9]+' "$1" | head -1 | cut -d: -f2)"
  case "$ep" in
    claude-desktop) wo="desktop app" ;;
    cli)            wo="terminal" ;;
    *)              wo="$ep" ;;
  esac
  [[ -n "$st" ]] && when="$(date -d "@$(( st / 1000 ))" '+%Y-%m-%d %H:%M' 2>/dev/null)"
  printf 'session "%s" (%spid %s%s)' "${3:-unnamed}" "${wo:+$wo, }" "$2" "${when:+, since $when}"
}

# On a match sets CC_RUNNING_WHO (cc_session_describe plus the reason), otherwise empty.
cc_session_running() { # $1 = name, $2 = directory (msys path) -> 0 = already running
  local want_name="$1" want_dir="$2" f n c win pid pids label why
  local dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions"
  CC_RUNNING_WHO=""
  [[ -d "$dir" ]] || return 1

  # Canonicalise first, then convert -- the same rule as in cc_memory_state and
  # link-memory.sh: two spellings of one directory (an 8.3 short name against the long one,
  # or a mount alias like /tmp) give two different strings, and the cwd branch would then
  # not find the running session -- the launcher would start a second one in the same tree,
  # which is exactly what this function exists to prevent. If the directory does not exist
  # the value is kept as passed: the name comparison below must still work.
  want_dir="$(cd "$want_dir" 2>/dev/null && pwd -P)" || want_dir="$2"
  # msys path -> the Windows form the registry uses; without cygpath (not msys)
  # rewrite /d/x by hand, or the cwd branch is dead and only the name ever matches.
  win="$(cygpath -m "$want_dir" 2>/dev/null || printf '%s' "$want_dir" | sed -E 's|^/([a-zA-Z])/|\1:/|')"
  win="$(printf '%s' "$win" | tr 'A-Z' 'a-z' | tr -s '/' | sed 's|/$||')"
  pids="${CC_LIVE_PIDS-$(cc_live_claude_pids)}"

  for f in "$dir"/*.json; do
    [[ -f "$f" ]] || continue
    # A dead pid is a leftover entry and does not count. No pid field: same.
    pid="$(grep -oE '"pid":[0-9]+' "$f" | head -1 | cut -d: -f2)"
    [[ -n "$pid" ]] && grep -qx "$pid" <<<"$pids" || continue
    label="$(grep -oE '"name":"[^"]*"' "$f" | head -1 | cut -d'"' -f4)"
    n="$(printf '%s' "$label" | tr 'A-Z' 'a-z')"
    c="$(grep -oE '"cwd":"[^"]*"' "$f" | head -1 | cut -d'"' -f4 \
         | awk '{ gsub(/\\\\/,"/"); print tolower($0) }' | tr -s '/' | sed 's|/$||')"
    why=""
    if [[ -n "$c" && "$c" == "$win" ]]; then
      why="same folder"
    elif [[ -n "$n" && "$n" == "$(printf '%s' "$want_name" | tr 'A-Z' 'a-z')" ]]; then
      why="same name"
    fi
    if [[ -n "$why" ]]; then
      CC_RUNNING_WHO="$(cc_session_describe "$f" "$pid" "$label"), $why"
      return 0
    fi
  done
  return 1
}

# cc_check_commands — compares the global slash commands under ~/.claude/commands with a
# copy kept in this repo under .claude/commands. ONCE per start run, not per project: this
# is a state of the MACHINE, and showing the same message fifteen times would be noise.
#
# Why it exists: on a name collision the **global** file wins over the project copy. A
# command file can therefore have travelled correctly with the repo and still do nothing —
# and the file listing shows both, so it looks right. In the field one wrap-up command ran
# for six weeks in a version from six weeks earlier while the current one sat next to it,
# unused. The profile under ~/.claude/ does not travel between machines, and nobody
# compares it by hand.
#
# Three findings, silence otherwise:
#   OUTDATED     Both exist, contents differ, and the global version appears in the repo
#                file's history -> it is an older checked-in copy. Fix: copy from the repo.
#   NOT IN REPO  Both exist, differ, and the global version is in no commit -> it carries
#                changes that are saved nowhere. Fix: adopt it into the repo, do not
#                overwrite it.
#   NOT SHARED   Global only -> it does not exist on the other machine. Fix: put it in the
#                repo.
# "Repo only" is deliberately not a finding: such commands work through --add-dir.
#
# Why history and not mtime decides: a `git pull` stamps the repo file with the checkout
# time, so it always looks newer, even when its content is older. That is exactly the case
# that hid the incident above. The blob hash does not lie.
#
# Always returns 0 -- the display never decides about the start. The number of findings is
# left in CC_COMMANDS_FINDINGS for check-commands.sh, which also reports the all-clear.
cc_check_commands() {
  local repo glob rel f name h rev b found n=0
  repo="$(cd "$CC_SCRIPT_DIR/.." && pwd)"
  glob="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/commands"
  CC_COMMANDS_FINDINGS=0
  [[ -d "$repo/.claude/commands" && -d "$glob" ]] || return 0
  git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0

  # If the profile is LINKED to the repo copy (link-commands.sh), there is only one version
  # and comparing is moot -- stay quiet. Everything below describes the state before linking.
  #
  # Why linking exists although this reporter does: because it works and was not enough. In
  # the field it reported `wrap.md: OUTDATED` with a ready-made `cp`, and the profile on the
  # second machine was still eight days old. Reporting does not replace pulling across. And
  # the fleet start, where this runs, is exactly the moment when nobody is editing a ritual
  # file -- you do that in a single session you started by hand.
  #
  # Compare the two PLACES, not their spellings: `-ef` asks for device and inode, is true
  # through a junction or symlink, and stays false for a link that points somewhere else
  # (five cases measured, negative controls included).
  #
  # Why not the string comparison alone: Git Bash mounts
  # C:/Users/<user>/AppData/Local/Temp as /tmp (type usertemp). One place then has two
  # spellings, and `pwd -P` returns a different one depending on the way in -- through the
  # junction /tmp/x/target, directly the long path. The reporter said "not linked" right
  # after linking. Harmless in the field (neither ~/.claude nor the repositories live
  # there), but it turned one test red whenever TMPDIR pointed at that mount.
  #
  # The string comparison stays below as a fallback: `-ef` needs both sides to exist, and
  # if either test comes out wrong, only the old path runs on -- that costs a line of
  # output, never correctness.
  if [[ -e "$glob" && "$glob" -ef "$repo/.claude/commands" ]]; then
    return 0
  fi
  local gp rp
  gp="$(cd "$glob" 2>/dev/null && pwd -P)" || gp=""
  rp="$(cd "$repo/.claude/commands" 2>/dev/null && pwd -P)" || rp=""
  if [[ -n "$gp" && "$gp" == "$rp" ]]; then
    return 0
  fi

  for f in "$glob"/*.md; do
    [[ -f "$f" ]] || continue
    name="$(basename "$f")"
    rel=".claude/commands/$name"
    if [[ ! -f "$repo/$rel" ]]; then
      echo "[commands] $name: NOT SHARED -- only in this profile, missing from the repo." >&2
      echo "           Fix: put it in $repo/$rel and commit." >&2
      n=$((n + 1)); continue
    fi
    cmp -s "$f" "$repo/$rel" && continue
    # Does the global file's content appear in the history of the repo file?
    h="$(git -C "$repo" hash-object -- "$f" 2>/dev/null || true)"
    found=0
    if [[ -n "$h" ]]; then
      for rev in $(git -C "$repo" rev-list --max-count=50 HEAD -- "$rel" 2>/dev/null || true); do
        b="$(git -C "$repo" rev-parse "$rev:$rel" 2>/dev/null || true)"
        [[ "$b" == "$h" ]] && { found=1; break; }
      done
    fi
    if [[ "$found" == "1" ]]; then
      echo "[commands] $name: OUTDATED -- the global copy is an older checked-in version." >&2
      echo "           Fix: cp \"$repo/$rel\" \"$f\"" >&2
    else
      echo "[commands] $name: NOT IN REPO -- the global version is in no commit." >&2
      echo "           Fix: review it, then adopt it into $repo/$rel (do not overwrite)." >&2
    fi
    n=$((n + 1))
  done

  # While the profile is not linked, add a line about it -- even when everything matches,
  # because that is exactly when the gap is invisible: matching only means the divergence
  # has not happened yet. The line goes away for good once someone links; that is what
  # separates it from a warning you dismiss every time.
  local lc="$CC_SCRIPT_DIR/link-commands.sh"
  if [[ -f "$lc" ]]; then
    echo "[commands] profile not linked to the repo copy -- what you change here applies on" >&2
    echo "           this machine only. Fix for good: bash $lc" >&2
  fi

  CC_COMMANDS_FINDINGS="$n"
  return 0
}

# cc_pull_before_start — pulls the project repo BEFORE the session starts. Motivation:
# sessions alternate between two machines, and the launcher used to start whatever state
# happened to be on disk — CLAUDE.md, scripts and (with link-memory.sh) the memory only
# travel by push/pull.
# Which remote: CC_PULL_REMOTE if set and present in this repo, else the branch's
# upstream, else nothing (said, not pulled). Set CC_PULL_REMOTE in your starter if your
# machines share a remote under a fixed name.
# Fast-forward only. A local lead, a dirty tree, a sleeping remote are REPORTED and the
# session starts anyway: a silently skipped pull would be the worse failure (same rule
# as a lost --continue). Not a repo: silent. CC_NO_PULL=1 (--no-pull) skips the step,
# e.g. offline. ssh with ConnectTimeout and BatchMode so that neither a sleeping remote
# nor a passphrase prompt holds up the start. Always returns 0 — the pull never decides
# about the start.
cc_pull_before_start() { # $1 = name, $2 = directory (msys path)
  local name="$1" dir="$2" remote branch before after out
  [[ "${CC_NO_PULL:-0}" == "1" ]] && return 0
  git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  if [[ -n "${CC_PULL_REMOTE:-}" ]] && git -C "$dir" remote get-url "$CC_PULL_REMOTE" >/dev/null 2>&1; then
    remote="$CC_PULL_REMOTE"; branch="$(git -C "$dir" symbolic-ref --short HEAD 2>/dev/null || true)"
  elif branch="$(git -C "$dir" rev-parse --abbrev-ref '@{u}' 2>/dev/null)"; then
    remote="${branch%%/*}"; branch="${branch#*/}"
  else
    echo "[pull] $name: no upstream and no CC_PULL_REMOTE -- not pulled." >&2; return 0
  fi
  [[ -n "$branch" ]] || { echo "[pull] $name: no branch (detached HEAD) -- not pulled." >&2; return 0; }
  before="$(git -C "$dir" rev-parse --short HEAD 2>/dev/null || true)"
  if out="$(GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh} -o ConnectTimeout=5 -o BatchMode=yes" \
            git -C "$dir" pull --ff-only "$remote" "$branch" 2>&1)"; then
    after="$(git -C "$dir" rev-parse --short HEAD 2>/dev/null || true)"
    [[ "$before" == "$after" ]] || echo "[pull] $name: $remote/$branch caught up ($before -> $after)." >&2
  else
    echo "[pull] $name: $remote/$branch NOT pulled -- the session starts with the state on disk:" >&2
    printf '       %s\n' "$(printf '%s\n' "$out" | grep -v '^$' | tail -3)" >&2
  fi
  return 0
}

# cc_pull_added_repos — also pulls the directories passed with `--add-dir`, as far as
# they are git working trees themselves.
#
# MOTIVATION, measured rather than assumed: `cc_pull_before_start` pulls the project repo
# -- a repo reached through `--add-dir` never. In our fleet the shared tooling repo sat 53
# commits behind on one machine while a session was changing launcher scripts in exactly
# that directory; what caught it was the rejected push, i.e. AFTER the work. The failure
# is silent: an old working tree looks like a current one.
#
# WHY IT CARRIES DESPITE A SINGLE INCIDENT -- and why it stays small: of all `--add-dir`
# targets in both of our configs exactly ONE is a repo itself; the rest are parent
# folders and sync folders. The step therefore costs one extra pull in the whole config
# and covers the only case that can occur at all.
#
# HONEST LIMIT: the pull happens at START. Whoever touches a foreign repo inside a
# RUNNING session has that repo's state from the start of the session. The window gets
# shorter, it does not close.
#
# No repo test of its own: `cc_pull_before_start` is silent for anything that is not a
# git working tree (and for paths that do not exist) -- a second test would be duplicate
# maintenance, and that drifts. The `-d` below is therefore explicitly NOT a repo test,
# only a fast path that starts no git process for the sync folders; removing it leaves
# the behaviour unchanged (mutation-tested: the probe stayed green, and that IS the
# statement).
cc_pull_added_repos() { # $1 = name, $2 = extra arguments of the config entry
  local name="$1" extra="${2:-}" args=() i p
  [[ -n "$extra" ]] || return 0
  [[ "${CC_NO_PULL:-0}" == "1" ]] && return 0

  # The extra arguments come from our own config and are put into the launch line
  # anyway -- `eval` here is no new trust assumption, it is the same one.
  #
  # Split in a subshell of ITS OWN, not via `eval "args=( … )" || return 0`: a syntax
  # error (unbalanced quotes in the config) tears down the enclosing shell BEFORE the
  # `||` takes effect -- the function then returned 1 although it promises 0. Called
  # directly that went unnoticed, only in a command substitution; the test found it.
  # Here the error is contained and `|| true` makes the promise true again.
  local parsed
  parsed="$(eval "printf '%s
' $extra" 2>/dev/null || true)"
  [[ -n "$parsed" ]] || return 0
  mapfile -t args <<< "$parsed"

  for ((i = 0; i < ${#args[@]}; i++)); do
    case "${args[i]}" in
      --add-dir)    p="${args[i+1]:-}" ;;
      --add-dir=*)  p="${args[i]#--add-dir=}" ;;
      *)            continue ;;
    esac
    [[ -n "$p" && -d "$p" ]] || continue
    cc_pull_before_start "$name:${p##*/}" "$p"
  done
  return 0
}

# cc_instructions_root — root of the instructions source: a clone of your instructions
# repository.
#
# CC_INSTRUCTIONS_DIR wins (set it in your starter). Without it the clone is expected as a
# sibling of this repository, named `_instructions` -- a derivation instead of a second
# list of machine paths that can go stale. Whatever remote you keep it on is your choice;
# the launcher only needs a clone with a history.
cc_instructions_root() {
  if [[ -n "${CC_INSTRUCTIONS_DIR:-}" ]]; then printf '%s\n' "${CC_INSTRUCTIONS_DIR%/}"; return 0; fi
  local base
  base="$(cd "$CC_SCRIPT_DIR/.." && pwd)"   # …/<this repository>
  base="${base%/*}"                          # …/<its parent>
  printf '%s\n' "$base/_instructions"
}

# cc_instructions_before_start — puts a project's CLAUDE.md that is kept OUTSIDE its own
# git repository into the working tree before the session starts.
#
# Why a project would do that: its repository is public or shared, and the instructions
# for the session that works on it are not part of the product -- they are Claude's
# working notes about the product. So the file is untracked in the project and kept in a
# separate, private instructions repository, one folder per project key.
#
# THE SOURCE IS A GIT CLONE, not a sync folder. The reason is not the storage location but
# the BASELINE: a first version compared source against working tree only, and thereby
# conflated two situations -- "merely outdated" (nothing touched here, changed over there;
# taking it over is lossless) and "changed on both sides" (touch nothing). When sessions
# alternate between two machines the first is the normal case, but it was reported as a
# conflict: the step helped exactly once, at the first start on a machine, and after that
# it never spoke again when it mattered.
#
# A clone KNOWS what it last delivered. If the file in the working tree matches any
# version in the clone's history, it was not touched locally -> catch up safely. If it
# matches none, it is a real conflict -> touch nothing, say so loudly. No new state that
# anybody has to maintain, and explicitly NOT via the mtime: a `cp` or a pull stamps the
# file anew (own lesson from cc_check_commands).
#
# An UNRESOLVED CLONE does not abort the start. The reason is one line further down: on a
# conflict nothing is copied, so the working tree keeps its old, INTACT version. A file
# with conflict markers cannot reach the session from here -- an abort would protect
# nothing, it would only force the repair. Better: start on the local state and let the
# session resolve the conflict; it can read and judge both versions, a start script can
# only apply one rule. The task reaches the session through the START PROMPT
# (CC_INSTRUCTIONS_NOTE, picked up in cc_launch): messages on stderr are read by nobody
# inside the session -- it reads CLAUDE.md and the prompt.
#
# Only the session whose OWN key is in conflict gets the task. Otherwise, on a fleet
# start, every session would see the same conflict and work on it at once: a race,
# duplicate commits, in the worst case three different resolutions. And it is the only
# one that can judge the content.
#
# Returns 0 always (a missing source is reported, the start proceeds without
# instructions). CC_NO_INSTRUCTIONS=1 skips everything.

# cc_instructions_note — puts the REASON into the start prompt why this session runs without
# its project instructions, or with an outdated copy.
#
# Why it exists: the branches below all report loudly -- on stderr, into a console that
# nobody inside the session reads. The case was real: on a newly set up machine the
# instructions clone was simply missing, the project started without its CLAUDE.md, and it
# only noticed because it went looking for the file itself. For the merge conflict the path
# into the start prompt already existed; for the silent cases it did not. A session reads
# CLAUDE.md and the start prompt, nothing else.
#
# It reports the STATE, not the intent: whether a (possibly outdated) file is lying in the
# working tree or none at all decides what the session has to do.
#
# NO backtick, NO dollar sign in the text -- it travels through a double-quoted bash -lc
# line, where both would be expanded.
cc_instructions_note() { # $1 = reason (one sentence), $2 = the fix, $3 = file in the working tree
  local reason="$1" fix="$2" dst="$3" state
  if [[ -e "$dst" ]]; then
    state="A CLAUDE.md is lying in the working tree, but nothing was copied in - it may be outdated."
  else
    state="There is NO CLAUDE.md in the working tree - you are running without your project instructions."
  fi
  # The fix comes LAST because it is usually a command: a sentence behind it sticks to the
  # path, and whoever copies the line copies the sentence with it.
  CC_INSTRUCTIONS_NOTE="Note from the launcher: $reason $state A file copied in now takes effect as an instruction at the NEXT session start - if you need it now, read it yourself in this session. And report the situation instead of quietly working around it. The fix: $fix"
}

cc_instructions_before_start() { # $1 = name, $2 = directory, $3 = key
  local name="$1" dir="$2" key="$3" root src dst tmp h

  [[ -n "$key" ]] || return 0
  [[ "${CC_NO_INSTRUCTIONS:-0}" == "1" ]] && return 0
  root="$(cc_instructions_root)"

  if [[ ! -d "$root/.git" ]]; then
    echo "[instructions] $name: no clone under $root" >&2
    echo "               The session starts WITHOUT project instructions. Clone your" >&2
    echo "               instructions repository there, or set CC_INSTRUCTIONS_DIR." >&2
    cc_instructions_note \
      "This project keeps its CLAUDE.md outside its own repository, in the instructions clone $root - and that clone does not exist on this machine." \
      "clone the instructions repository to $root, or point CC_INSTRUCTIONS_DIR at it." \
      "$dir/CLAUDE.md"
    return 0
  fi

  # Pull once per process, not once per project: on a fleet start that would otherwise
  # be a network call per entry. cc_pull_before_start reports a failure itself, loudly.
  if [[ "${CC_INSTRUCTIONS_PULLED:-0}" != "1" ]]; then
    CC_INSTRUCTIONS_PULLED=1
    cc_pull_before_start "instructions" "$root"
  fi

  # A STATE check, not a failure check: `cc_pull_before_start` runs `--ff-only` and can
  # never leave markers behind (it fails cleanly and leaves an old, intact state);
  # markers only appear when somebody merged by hand. That is what is measured.
  if [[ -n "$(git -C "$root" ls-files -u 2>/dev/null)" ]]; then
    if [[ -n "$(git -C "$root" ls-files -u -- "$key/CLAUDE.md" 2>/dev/null)" ]]; then
      echo "[instructions] $name: '$key/CLAUDE.md' is in a MERGE CONFLICT in the clone." >&2
      echo "               NOTHING is copied -- the session starts on the intact state in the" >&2
      echo "               working tree and is given the task of resolving it." >&2
      # No backtick, no dollar sign: the text travels into a double-quoted `bash -lc`
      # line, and both would be expanded there (the heredoc trap, at another place).
      CC_INSTRUCTIONS_NOTE="Note from the launcher: in the instructions clone $root the file $key/CLAUDE.md is in a merge conflict. Your CLAUDE.md in the working tree is intact but possibly outdated - nothing was copied in. Please look at the conflict there and resolve it (read both sides, do not guess), then commit and push. Important for your report: the resolved version takes effect at the NEXT session start; this session keeps running on the old state."
    else
      echo "[instructions] $name: the clone has a merge conflict in ANOTHER project's file --" >&2
      echo "               nothing copied, the start proceeds. The session owning that file" >&2
      echo "               is responsible; see: git -C '$root' status" >&2
    fi
    return 0
  fi

  src="$root/$key/CLAUDE.md"
  dst="$dir/CLAUDE.md"

  if [[ ! -r "$src" ]]; then
    echo "[instructions] $name: '$key/CLAUDE.md' is not in the clone ($root)" >&2
    echo "               The session starts WITHOUT project instructions -- wrong key, or" >&2
    echo "               the file has not been committed yet." >&2
    cc_instructions_note \
      "The file $key/CLAUDE.md is missing from the instructions clone $root." \
      "either the key in the config is wrong, or the file was never committed - look in the clone." \
      "$dst"
    return 0
  fi

  if [[ -e "$dst" ]]; then
    cmp -s "$src" "$dst" && return 0                     # normal case: there and equal.

    # Baseline: has the clone's history seen this content before?
    if cc_instructions_known "$root" "$key/CLAUDE.md" "$dst"; then
      tmp="$dir/.CLAUDE.md.$$.tmp"
      if cp -- "$src" "$tmp" 2>/dev/null && mv -- "$tmp" "$dst" 2>/dev/null; then
        echo "[instructions] $name: CLAUDE.md caught up (the working tree held an older version from the history)." >&2
      else
        rm -f -- "$tmp"
        echo "[instructions] $name: catching up failed ($src -> $dst) -- old state stays." >&2
        cc_instructions_note \
          "The newer version from the instructions clone could not be pulled in ($src)." \
          "copy it by hand and look at the reason (permissions, a lock, no space)." \
          "$dst"
      fi
      return 0
    fi

    echo "[instructions] $name: working tree and repo differ, and the working-tree version" >&2
    echo "               is in NO version of the history -- it was changed locally." >&2
    echo "               NOTHING touched; the session starts with the state on disk." >&2
    echo "               repo:         $src" >&2
    echo "               working tree: $dst" >&2
    # Into the start prompt as well. Until then this case went to stderr ONLY, into a starter
    # console nobody reads -- the one path of this function that neither copies nor reaches
    # the session. A session ran seven weeks on a stale CLAUDE.md this way, with a freshly
    # pulled clone, and was only noticed through a failing mirror test.
    cc_instructions_note \
      "Your CLAUDE.md in the working tree differs from the instructions clone and matches no version in its history - either it was changed here locally, or the clone is newer and a foreign state lies here. The launcher therefore touched nothing." \
      "compare both files, decide which one holds (ask the user if the content does not say), then bring the valid one to both places. Clone: $src - working tree: $dst" \
      "$dst"
    return 0
  fi

  tmp="$dir/.CLAUDE.md.$$.tmp"
  if cp -- "$src" "$tmp" 2>/dev/null && mv -- "$tmp" "$dst" 2>/dev/null; then
    echo "[instructions] $name: CLAUDE.md copied in from the repo ($src)." >&2
  else
    rm -f -- "$tmp"
    echo "[instructions] $name: could not be copied in ($src -> $dst)" >&2
    echo "               The session starts WITHOUT project instructions." >&2
    cc_instructions_note \
      "The file $src could not be copied into the working tree." \
      "copy it by hand and look at the reason (permissions, a lock, no space)." \
      "$dst"
  fi
  return 0
}

# cc_instructions_known — has the content of this file ever occurred as <path> in the clone?
# That is the baseline: it answers "was the file in the working tree touched locally?"
# without a stamp being maintained anywhere. Checked across ALL refs, so a clone on a
# different branch does not wrongly report "unknown".
#
# LINE ENDINGS DO NOT COUNT. A history can carry both forms (one machine commits CRLF, the
# other LF), and a file that differs from a known version only in its line endings was not
# "changed locally" -- an editor or a copy path converted it. Reproduced: an old version with
# LF instead of CRLF fell into the "changed locally" branch and stayed. First the byte hash
# (cheap, the normal case), then the same without CR. Nothing else is normalised on purpose:
# whitespace or a BOM can be content, a line ending cannot.
cc_instructions_known() { # $1 = clone, $2 = path in the repo, $3 = file in the working tree
  local root="$1" path="$2" file="$3" c have want want_n have_n commits
  want="$(git -C "$root" hash-object -- "$file" 2>/dev/null || true)"
  [[ -n "$want" ]] || return 1
  commits="$(git -C "$root" log --all --format=%H -- "$path" 2>/dev/null)"
  while IFS= read -r c; do
    [[ -n "$c" ]] || continue
    have="$(git -C "$root" rev-parse --quiet --verify "$c:$path" 2>/dev/null || true)"
    [[ "$have" == "$want" ]] && return 0
  done <<< "$commits"
  want_n="$(tr -d '\r' < "$file" | git -C "$root" hash-object --stdin 2>/dev/null || true)"
  [[ -n "$want_n" ]] || return 1
  while IFS= read -r c; do
    [[ -n "$c" ]] || continue
    have_n="$(git -C "$root" show "$c:$path" 2>/dev/null | tr -d '\r' | git -C "$root" hash-object --stdin 2>/dev/null || true)"
    [[ "$have_n" == "$want_n" ]] && return 0
  done <<< "$commits"
  return 1
}

# cc_memory_state — reports the state of the project memory BEFORE the start. Source is
# `<memory>/.last-wrap`, written by the wrap-up ritual via `link-memory.sh --stamp`:
# `<host> <UTC> <file count>`.
#
# What is read is always the PROFILE path `~/.claude/projects/<slug>/memory` — that is the
# link, no matter whether the repo or a sync folder sits behind it. The launcher therefore
# does not need to know the mode.
#
# Two cases, silence otherwise (a message carries only if it names an action or says
# something you do not already know):
#   SHORTFALL    fewer files present than stamped -> the sync client is still loading.
#                Loud, because this is exactly where a session used to start with half a
#                memory.
#   OTHER HOST   stamp from the other machine -> one line, so it is visible how old the
#                state is. Own host = nothing travelled = nothing to say.
# MORE files than stamped is normal (written locally since the wrap), not a case. No stamp
# (not migrated, never wrapped) or unreadable: silent. Always returns 0 — the display never
# decides about the start.
# cc_memory_path — the profile path of a project's memory (the link).
#
# Canonicalise first, then build the slug -- exactly as link-memory.sh does when it creates
# the folder. Without it the two tools compute different slugs as soon as Windows keeps an
# 8.3 short name for a long directory (`C--Users-RUNNER-1-…` against
# `C--Users-runneradmin-…`): the launcher would never see a stamp and would stay silent --
# precisely the shortfall warning cc_memory_state exists for. Measured on CI (5 cases).
# ONE place for the rule, because two functions need it now (report the state AND fetch the
# memory clone) -- a second copy is the duplication that made this rule drift once already.
cc_memory_path() { # $1 = directory (msys path) -> profile memory path
  local dir="$1" native slug
  dir="$(cd "$dir" 2>/dev/null && pwd -P)" || return 1
  native="$(cygpath -w "$dir" 2>/dev/null || printf '%s' "$dir")"
  slug="$(printf '%s' "$native" | sed 's/[^A-Za-z0-9]/-/g')"
  printf '%s\n' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/$slug/memory"
}

# cc_memory_pull — fetch the memory clone BEFORE the session starts (git mode).
#
# A sync client carried the memory in BOTH directions for free; git does not. Without this
# fetch the second machine starts on the state it last wrote itself -- and notices nothing.
# That would make the move a step backwards from what it replaces.
#
# Fetched with cc_pull_before_start rather than fresh git code: implementing the same thing
# twice means fixing it once. That function is already generic -- silent for anything that is
# not a worktree, reports every failure, never blocks the start.
#
# Repo mode is skipped: there the memory sits INSIDE the project repo, which was fetched a
# line earlier. Recognised by the property (same worktree), not by the folder name -- the
# cloud folder and the clone root are both called `_session-memory`.
cc_memory_pull() { # $1 = name, $2 = directory (msys path)
  local name="$1" dir="$2" mem top proj
  # If the memory lives elsewhere via `autoMemoryDirectory`, the profile path is a leftover
  # and a pull on it would fetch the wrong clone. Skipped silently: the situation is
  # reported one line later in cc_memory_state, and saying it twice does not make it truer.
  [[ -z "$(cc_automemory_override "$dir")" ]] || return 0
  mem="$(cc_memory_path "$dir")" || return 0
  [[ -d "$mem" ]] || return 0
  top="$(git -C "$mem" rev-parse --show-toplevel 2>/dev/null)" || return 0
  proj="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true)"
  [[ -n "$top" && "$top" != "$proj" ]] || return 0
  cc_pull_before_start "$name:memory" "$top"
  return 0
}

# cc_automemory_override -- does the memory live elsewhere by setting?
#
# Claude Code has a setting of its own for the memory folder, `autoMemoryDirectory`. When
# it is set, the profile path that `cc_memory_path` builds is NOT the memory any more -- and
# everything this file concludes from it applies to a folder nobody writes to: the stamp
# vouches for a leftover, the pull fetches the wrong clone. Both would be silent.
#
# Only WHETHER it is set is checked, never what follows from it -- resolution has five
# settings layers plus two environment variables, and reimplementing that here would mean
# keeping it in sync with someone else's precedence order. Only a string value triggers it
# (`null` explicitly means "not set"; a number Claude Code rejects itself).
#
# TWO COPIES OF THIS RULE: candidate list and value read are the same in
# `launcher/link-memory.sh` (`automemory_files` / `automemory_value`), which carries the
# guard. Add a file here and you add it there -- `test_ruleparity` compares both versions
# line by line and goes red on its own.
cc_automemory_files() { # $1 = project directory -> candidates, in Claude Code's order
  local d="$1" pd="${PROGRAMDATA:-}"
  [[ -n "$pd" ]] && pd="$(cygpath -u "$pd" 2>/dev/null || printf '%s' "$pd")"
  printf '%s\n' "${pd:-/c/ProgramData}/ClaudeCode/managed-settings.json" \
    "/Library/Application Support/ClaudeCode/managed-settings.json" \
    "/etc/claude-code/managed-settings.json" \
    "$d/.claude/settings.local.json" \
    "$d/.claude/settings.json" \
    "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"
}
cc_automemory_value() { # $1 = settings file -> string value, else empty
  [[ -r "$1" ]] || return 0
  tr -d '\n' < "$1" | sed -n 's/.*"autoMemoryDirectory"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1 | sed 's/\\\\/\\/g'
}
cc_automemory_override() { # $1 = project directory -> "<file>|<value>" or empty
  local f v
  while IFS= read -r f; do
    v="$(cc_automemory_value "$f")"
    [[ -n "$v" ]] || continue
    printf '%s|%s\n' "$f" "$v"; return 0
  done < <(cc_automemory_files "$1")
  return 0
}

cc_memory_state() { # $1 = name, $2 = directory (msys path)
  local name="$1" dir="$2" mem shost sts scount actual ts_s now_s age="" over
  # The override first, the stamp second: if the memory lives elsewhere by setting, a stamp
  # under the profile path is a statement about a leftover. A shortfall warning drawn from
  # it would be worse than none -- it would read as "sync still running" and reassure
  # afterwards. Reported exactly ONCE per start (here, not also in cc_memory_pull) and
  # without a return value: the notice never decides whether a session starts.
  over="$(cc_automemory_override "$dir")"
  if [[ -n "$over" ]]; then
    echo "[memory] $name: 'autoMemoryDirectory' is set (${over%%|*})." >&2
    echo "         The memory lives at ${over#*|} -- not under the profile path." >&2
    echo "         Stamp, save and retire do not apply there; link-memory.sh refuses." >&2
    return 0
  fi
  mem="$(cc_memory_path "$dir")" || return 0
  [[ -d "$mem" && -r "$mem/.last-wrap" ]] || return 0
  read -r shost sts scount < "$mem/.last-wrap" 2>/dev/null || return 0
  [[ -n "$scount" && "$scount" != *[!0-9]* ]] || return 0
  # `ls -A` follows the link, `find` without `-L` does not -- and `$mem` IS a link for every
  # migrated project. An interim version using `find` counted 0, which made the condition
  # `actual < scount` unsatisfiable: the warning could never fire again. `{ grep … || true; }`
  # only neutralises the exit code, because if nothing remains after filtering `grep` returns
  # 1 -- and the starters run with `set -euo pipefail`, which would have aborted the whole
  # start run instead of warning. Two bugs on one line, both measured: the empty folder AND
  # access through the link. Whoever touches it checks both.
  actual="$(ls -A "$mem" 2>/dev/null | { grep -vxF '.last-wrap' || true; } | wc -l | tr -d ' ')"
  # Age only if `date -d` understands the stamp -- otherwise show the raw time.
  if ts_s="$(date -u -d "$sts" +%s 2>/dev/null)" && now_s="$(date -u +%s)"; then
    age=" ($(( (now_s - ts_s) / 60 )) min ago)"
  fi
  if (( actual < scount )); then
    echo "[memory] $name: $scount file(s) expected, $actual present -- sync still running (state $shost $sts$age)." >&2
    echo "         Wait a moment before working on; the session reads the memory ONCE at start." >&2
  elif [[ "$shost" != "$(hostname)" ]]; then
    echo "[memory] $name: state from $shost, $sts$age, $actual file(s)." >&2
  fi
  return 0
}

# --------------------------------------------------------------------------
# When the clone is missing, fetch it instead of skipping (2026-09-17)
#
# Until now a missing directory was the only reason to skip an entry. On a freshly set up
# machine that hit 13 of 22 entries — the session manager listed projects that could not be
# started, and the reason sat in a stderr line nobody reads there. The list is meant to stay
# complete; what is not on the machine yet gets fetched at start.
#
# THE ADDRESS DOES NOT BELONG IN THE PROJECT CONFIG, for two reasons. The config is the
# **list** (name, path, options), and adding or dropping a project is a decision, not
# mechanics. And the config is **per machine** — the paths diverge (`/d/gitwork/x` against
# `/c/gitrep/x`) while the clone address is the same everywhere. Two copies of one address
# are two places where it can go stale. Hence a separate, machine-independent file next to
# the configs: `projects.repos.conf`, one `name|address` line each.
#
# NOTHING IS GUESSED. Without a line the entry is skipped as before — but with the reason
# and the exact fix. An address assembled from the project name would sooner or later hit a
# same-named foreign repository, and that does not announce itself: the clone succeeds, the
# session starts, and only the content gives it away.
cc_repos_file() { printf '%s\n' "${CC_REPOS_FILE:-$CC_SCRIPT_DIR/projects.repos.conf}"; }

cc_repo_url() { # $1 = project name -> address on stdout
                # 0 = address, 1 = no line, 2 = explicitly "not a git project"
  local name="$1" file url
  file="$(cc_repos_file)"
  [[ -r "$file" ]] || return 1
  # Exact comparison over the WHOLE first field, never as a prefix. That trap has struck
  # repeatedly in this toolkit (`app` against `app-product`, `app` against `app-b`); here
  # its price would be a silently cloned wrong project.
  url="$(awk -F'|' -v n="$name" '
           { sub(/\r$/, "") }                  # CRLF: this file travels between machines
           /^[[:space:]]*#/ { next }
           NF < 2 { next }
           { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $1)
             gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2) }
           $1 == n { print $2; exit }' "$file")"
  [[ -n "$url" ]] || return 1
  [[ "$url" == "-" ]] && return 2
  printf '%s\n' "$url"
}

# cc_link_memory_after_clone — connect the memory of the fresh clone.
#
# Without this step the session would write into a profile directory that nobody backs up
# and no second machine sees — the very gap the memory setup exists to close. If it fails
# the session is started ANYWAY, but it learns about it: the note travels through the start
# prompt into the session. A stderr line is read by no session, and "does not save, but
# only tells the console" is exactly the silent shape this whole path is built against.
cc_link_memory_after_clone() { # $1 = name, $2 = directory
  local name="$1" dir="$2" lm out mode=()
  CC_CLONE_NOTE=""
  lm="$CC_SCRIPT_DIR/link-memory.sh"
  if [[ ! -r "$lm" ]]; then
    CC_CLONE_NOTE="Note from the launcher: your project was just freshly cloned. The memory is NOT connected — link-memory.sh could not be found ($lm). Please sort that out before writing anything to memory: a wrap-up would otherwise save into a directory no second machine sees."
    echo "[memory] $name: link-memory.sh not found ($lm) — memory NOT connected." >&2
    return 1
  fi
  # Repo mode or a memory repository of its own? Decided by the FINDING, not by a list of
  # names: if the fresh clone itself tracks a `memory/` directory, the memory lives inside
  # the repo. A list of names would be a second registry that goes stale the moment a
  # project changes mode.
  if [[ -z "$(git -C "$dir" ls-files memory 2>/dev/null | head -1)" ]]; then
    mode=(--git)
  fi
  if out="$(bash "$lm" "${mode[@]}" "$dir" 2>&1)"; then
    echo "[memory] $name: connected (${mode[*]:-repo mode})." >&2
    return 0
  fi
  # Strip backticks, `$` and `"` from the foreign output before it goes into the note: the
  # start prompt ends up as a double-quoted string on a command line, and there the shell
  # would execute them rather than show them.
  CC_CLONE_NOTE="Note from the launcher: your project was just freshly cloned, but the memory could NOT be connected. Last lines from link-memory.sh: $(printf '%s' "$out" | grep -v '^$' | tail -2 | tr '\n' ' ' | tr -d '`$"'). Please sort that out before working — a wrap-up would otherwise save into a directory no second machine sees."
  echo "[memory] $name: NOT connected — the session starts without a saved memory:" >&2
  printf '         %s\n' "$(printf '%s\n' "$out" | grep -v '^$' | tail -3)" >&2
  return 1
}

# cc_clone_leftovers — leftovers of aborted attempts. 0 = go on, 1 = one is still running.
#
# If the launcher dies IN THE MIDDLE of the clone -- window closed, login dialog cancelled --
# the `rm -rf` in the failure branch never runs: the first real run of this code left a 53 KB
# tree behind, found only because the successful second attempt sat next to it. An `rm` on our
# own `$$` does not catch that, the pid is a different one.
#
# Checked BEFORE asking whether the target exists. Otherwise the leftover of the first attempt
# stays forever once the second one succeeded -- that was the first version. The pid is in the
# name: if it is gone the tree is dead; if it is alive someone else is cloning and we touch
# **nothing**.
cc_clone_leftovers() { # $1 = name, $2 = directory
  local name="$1" dir="$2" leftover pid rc=0
  for leftover in "$dir".clone-unfinished.*; do
    [[ -d "$leftover" ]] || continue
    pid="${leftover##*.}"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      echo "[clone] $name: '$leftover' belongs to a running attempt (pid $pid) — nothing touched." >&2
      rc=1; continue
    fi
    echo "[clone] $name: cleared the leftover of an aborted attempt ($leftover)." >&2
    rm -rf "$leftover" 2>/dev/null || true
  done
  return $rc
}

# cc_clone_missing — fetches the missing clone. 0 = it is there now, 1 = it is not.
cc_clone_missing() { # $1 = name, $2 = directory
  local name="$1" dir="$2" url rc parent tmp out busy=0
  cc_clone_leftovers "$name" "$dir" || busy=1
  # With the target already in place a foreign attempt decides nothing -- the session starts.
  [[ -d "$dir" ]] && return 0
  (( busy == 0 )) || return 1
  if [[ "${CC_NO_CLONE:-0}" == "1" ]]; then
    echo "[clone] $name: directory missing; CC_NO_CLONE=1 — not fetched." >&2
    return 1
  fi
  url="$(cc_repo_url "$name")"; rc=$?
  if (( rc == 2 )); then
    echo "[clone] $name: listed as 'not git' in $(cc_repos_file) — '$dir' has to be there by itself." >&2
    echo "        For a synced folder that means: the sync is still loading, or the folder is not marked offline." >&2
    return 1
  fi
  if (( rc == 1 )); then
    echo "[clone] $name: directory '$dir' is missing and no clone address is known." >&2
    echo "        Fix: add a line '$name|<address>' to $(cc_repos_file)" >&2
    echo "        (or '$name|-' if it is not a git project). Nothing is guessed here." >&2
    return 1
  fi
  parent="$(dirname "$dir")"
  mkdir -p "$parent" 2>/dev/null || { echo "[clone] $name: cannot create '$parent'." >&2; return 1; }
  echo "[clone] $name: '$dir' is missing — fetching $url" >&2
  echo "        This can take a while. A hosted remote may pop up a login window once." >&2
  # Clone into a sibling directory and rename only then. An aborted clone would otherwise
  # leave half a tree behind, and the next start would find an existing directory and open
  # a session inside it — the failure would look like success.
  tmp="$dir.clone-unfinished.$$"
  rm -rf "$tmp" 2>/dev/null || true
  # BatchMode for ssh and no terminal prompt: a clone waiting for input inside the launcher
  # blocks the starter console for no visible reason — and in a fleet start everything
  # behind it. A GUI credential helper is NOT affected, that is a window of its own; only
  # git's own terminal question falls away, and then it fails loudly instead of waiting.
  if out="$(GIT_TERMINAL_PROMPT=0 \
            GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh} -o BatchMode=yes" \
            git clone "$url" "$tmp" 2>&1)"; then
    if mv "$tmp" "$dir" 2>/dev/null; then
      echo "[clone] $name: fetched into '$dir'." >&2
    else
      echo "[clone] $name: cloned, but '$tmp' could not be renamed to '$dir'." >&2
      return 1
    fi
  else
    echo "[clone] $name: NOT fetched — the session will not be started:" >&2
    printf '        %s\n' "$(printf '%s\n' "$out" | grep -v '^$' | tail -3)" >&2
    rm -rf "$tmp" 2>/dev/null || true
    return 1
  fi
  cc_link_memory_after_clone "$name" "$dir" || true
  return 0
}

# cc_launch — starts ONE entry in its own mintty window.
# Format:  "name|path"  or  "name|path|extra-args"  (3rd field passed to claude as-is)
#          or "name|path|extra-args|instructions=<key>" (4th field, see
#          cc_instructions_before_start).
# Returns: 0 = started, 1 = skipped (directory missing),
#          2 = already running (not an error, see cc_session_running).
cc_launch() {
  local entry="$1" name dir extra="" instr="" _f=()
  # Split by field instead of cutting off a prefix: there is a FOURTH field now
  # (`instructions=<key>`), and `extra="${rest#*|}"` would have taken it along and passed
  # it to `claude` as-is. For three-field entries the result is unchanged.
  # The separator is set FOR THIS ONE `read` only. Until 2026-10-08 this read
  # `{ local IFS='|'; read ...; }` -- braces are not a scope, so '|' stayed in force for the
  # rest of cc_launch and everything it calls, and the memory stamp
  # (`read -r shost sts scount`) landed whole in its first field: the "state from another
  # machine" and "sync still running" lines never appeared at a launch.
  IFS='|' read -r -a _f <<< "$entry"
  name="${_f[0]}"; dir="${_f[1]:-}"; extra="${_f[2]:-}"
  case "${_f[3]:-}" in
    "")               instr="" ;;
    instructions=*)   instr="${_f[3]#instructions=}" ;;
    *) echo "[config] $name: fourth field not understood ('${_f[3]}') — ignored." >&2 ;;
  esac

  # A leftover from an earlier entry of the same run would be fatal here: a fleet start
  # calls cc_launch repeatedly in ONE process, and the note would otherwise reach the next
  # session, whose memory is fine.
  CC_CLONE_NOTE=""
  if [[ ! -d "$dir" ]]; then
    # Since 2026-09-17 the clone is fetched instead of skipped (see cc_clone_missing). The
    # skip branch stays for everything that cannot be fetched: no address known, explicitly
    # not a git project, or the clone failed. cc_clone_missing has named the reason by then.
    if ! cc_clone_missing "$name" "$dir"; then
      echo "[skipped] $name: directory '$dir' does not exist." >&2
      return 1
    fi
  fi

  # Its own return value, not 1: "already running" is the normal case on a second
  # run and must not keep the starter console open as an error.
  # CC_FORCE=1 (--force) starts anyway — there are legitimate cases, e.g. a second
  # window on the same project for a quick job on the side.
  if [[ "${CC_FORCE:-0}" != "1" ]] && cc_session_running "$name" "$dir"; then
    echo "[running] $name: a session is already running in '$dir' — not started again." >&2
    [[ -n "${CC_RUNNING_WHO:-}" ]] && echo "          Blocked by $CC_RUNNING_WHO. End it, or use --force." >&2
    return 2
  fi

  # Pull first, then start — otherwise the session runs on the other machine's state
  # from yesterday (see cc_pull_before_start).
  cc_pull_before_start "$name" "$dir"
  # And the repos passed with --add-dir along with it: those NEVER got a pull before,
  # although work happens in them (see cc_pull_added_repos).
  cc_pull_added_repos "$name" "$extra"
  # AFTER the pull: if the project tracks its own CLAUDE.md, the pull's result is what the
  # instructions source is compared against. Before `claude`, because the file is read at
  # start. Sets CC_INSTRUCTIONS_NOTE when the project's own instructions file is in
  # conflict in the clone -- the text goes into the start prompt below, so that the task
  # actually REACHES the session. Messages on stderr are read by nobody inside it.
  CC_INSTRUCTIONS_NOTE=""
  cc_instructions_before_start "$name" "$dir" "$instr"
  # Fetch the memory clone -- BEFORE the state report, or that reports the state from before.
  cc_memory_pull "$name" "$dir"
  # And say how old the memory is, or that it has not fully arrived yet.
  cc_memory_state "$name" "$dir"

  # Start prompt: '--continue' alone runs NO turn — the session is there, but never
  # executes the arming ritual from its CLAUDE.md. After one machine restart we
  # therefore had 12 sessions running and 1 watcher armed: no push at all, until every
  # window had been touched by hand. The prompt forces exactly one turn and fences it
  # in ("do not begin a task" is load-bearing — without it, some CLAUDE.md files send
  # the session off into a full review unsupervised). Arming stays the session's own
  # job: Monitor is a tool call, and a watcher started by the launcher would have no
  # channel into the session (see docs/watcher.md).
  #
  # Passed as a file + $(cat) rather than inline, because the backticks in the wording
  # would otherwise become command substitutions inside this doubly nested quoting. If
  # the file is missing, the session starts as it did before — unarmed, but it starts.
  #
  # The start prompt carries two things: the arming ritual (from the file) and -- if set
  # -- the task from cc_instructions_before_start. The two are independent: if the file is
  # missing, the task is passed on ANYWAY. A test found exactly that -- before, a missing
  # start prompt would have swallowed the task silently, and "swallowed silently" is the
  # failure mode this whole step is built against.
  local promptarg="" prompt_have=0
  if [[ -r "$CC_SCRIPT_DIR/session-startprompt.txt" ]]; then
    prompt_have=1
  else
    echo "[note] $name: session-startprompt.txt missing — the session will not arm itself." >&2
  fi
  # Two sources for the addition, one delivery: the task from cc_instructions_before_start
  # and -- since 2026-09-17 -- the note from a fresh clone whose memory could not be
  # connected. Both have to REACH the session; it does not read stderr.
  local note="${CC_INSTRUCTIONS_NOTE:-}"
  if [[ -n "${CC_CLONE_NOTE:-}" ]]; then
    note="${note:+$note

}$CC_CLONE_NOTE"
  fi
  if (( prompt_have )) && [[ -n "$note" ]]; then
    promptarg="\"\$(cat '$CC_SCRIPT_DIR/session-startprompt.txt')

$note\""
  elif (( prompt_have )); then
    promptarg="\"\$(cat '$CC_SCRIPT_DIR/session-startprompt.txt')\""
  elif [[ -n "$note" ]]; then
    promptarg="\"$note\""
  fi

  # --continue only when there is something to resume (see cc_has_transcript).
  #
  # CC_FRESH=1 suppresses --continue for this run (the --fresh switch of the calling
  # scripts). It is needed to have the REMOTE session created anew: --continue attaches to
  # the existing one ("Reattaching to session cse_...", instead of "Created session"), and
  # that one keeps its name — including an old, hostname-generated one. The price is the
  # same as for /clear: an empty context. See the naming block below.
  local contarg="--continue"
  if [[ "${CC_FRESH:-0}" == "1" ]]; then
    contarg=""
    echo "[fresh] $name: --fresh set — starting without --continue (empty context, new remote session)." >&2
  elif ! cc_has_transcript "$dir"; then
    contarg=""
    echo "[new] $name: nothing to resume in '$dir' — starting fresh." >&2
  fi

  echo "[start] $name  ->  $dir"
  # --Title (capital T): pins the window title — Claude Code cannot overwrite it at
  #   runtime (lower-case -t/--title can be overwritten).
  # -o ConfirmExit=no: no "processes are running" dialog when closing.
  # 'exec bash': keeps the window open after claude exits (so errors stay readable).
  #
  # TWO NAMES IN TWO PLACES — they have nothing to do with each other:
  #
  # (1) LOCAL (prompt box, /resume picker, ~/.claude/sessions/<pid>.json): --name.
  #   Without it Claude DERIVES the name from the folder ("nameSource":"derived":
  #   app-af instead of Notes, acme-39 instead of mail) — and it does so afresh on every
  #   start, which is why it only became obvious after a reboot. --name also takes effect
  #   when resuming (measured: every session started with --continue carried its config
  #   name). This matters beyond cosmetics: cc_session_running above compares the registry
  #   `name` field, and without --name that comparison can never match — only the cwd
  #   branch would carry the guard.
  #
  # (2) REMOTE (claude.ai, phone): the name of the remote-control session. It is assigned
  #   when the session is CREATED — with --continue Claude attaches to the existing one
  #   ("Reattaching to session cse_...", visible with --debug-file) and inherits its old
  #   name. That is why sessions can keep showing a hostname-style name on the phone even
  #   though both flags below are on the command line: their remote sessions predate them,
  #   and a reboot changes nothing (the launcher passes --continue again afterwards). The
  #   only cure is a start without --continue -> CC_FRESH=1 / --fresh, see above.
  #   On creation, --name also names the remote session (measured: --name PROBE-A next to
  #   prefix PROBEA showed up as "PROBE-A", without the random suffix the prefix adds).
  #   --remote-control-session-name-prefix only steers AUTO-generated names (default: the
  #   hostname) and is therefore the fallback if no --name takes hold; --remote-control
  #   switches RC on even without the `remoteControlAtStartup` settings line. Both stay.
  mintty -o ConfirmExit=no --Title "$name" -e bash -lc \
    "cd '$dir' && claude $contarg $promptarg --name \"$name\" --remote-control \"$name\" --remote-control-session-name-prefix \"$name\" $extra; exec bash" &
  return 0
}
