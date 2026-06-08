#!/bin/bash
#
# memory-guard.sh — proactive macOS memory pressure watchdog.
#
# Runs periodically (via launchd). When the system gets close to thrashing,
# it pops an interactive alert naming the biggest memory hogs and lets you
# quit them gracefully and/or free inactive memory. Stays silent otherwise.
#
# It triggers on *memory pressure* + *swap*, NOT on "free RAM" — macOS keeps
# free RAM near zero on purpose, so free-RAM-based "cleaners" are snake oil.
#
# Usage:
#   memory-guard.sh           # normal check (used by launchd)
#   memory-guard.sh --test    # force the alert now, ignoring thresholds
#   memory-guard.sh --status  # print current pressure/swap/top apps and exit

set -u

# ----------------------------- configuration --------------------------------
# The trigger is macOS's OWN memory-pressure level — the green/yellow/red signal
# behind Activity Monitor's "Memory Pressure" graph (kern.memorystatus_vm_pressure_level):
#   1 = normal (green)   2 = warning (yellow)   4 = critical (red)
# Fire at this level or above. 2 = warn early; 4 = only when truly critical.
# NOTE: free RAM % and absolute swap are NOT used as triggers — both look
# "scary" during totally healthy operation on Apple Silicon. They're shown for
# context only.
PRESSURE_LEVEL_WARN=2

# Safety backstop for old macOS where the sysctl is missing: fire if free memory
# drops at/below this %. Kept very low so it never fires during normal use.
FREE_PCT_FLOOR=8

TOP_N=4                 # how many hog apps to list
COOLDOWN_SECS=120       # minimum seconds between alerts (avoid nagging)
ENABLE_PURGE=1          # offer "free inactive memory" (needs sudoers, see README)

STATE_DIR="${TMPDIR:-/tmp}"
LAST_FILE="$STATE_DIR/memory-guard.last"
LOCK_DIR="$STATE_DIR/memory-guard.lock"
CAND_FILE="$STATE_DIR/memory-guard.candidates"
# ---------------------------------------------------------------------------

MODE="${1:-}"

# Single-instance lock (mkdir is atomic). A blocking dialog must not stack.
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  exit 0
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null; rm -f "$CAND_FILE" 2>/dev/null' EXIT

# --- read current pressure --------------------------------------------------
# Sets globals: pressure_level (1/2/4), pressure_state (word), free_pct,
# swap_used_mb. Re-callable so the dialog can show live numbers as you quit apps.
read_stats() {
  # THE trigger signal — macOS's own pressure level.
  pressure_level=$(/usr/sbin/sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null)
  case "$pressure_level" in
    4) pressure_state="Critical" ;;
    2) pressure_state="Warning" ;;
    1) pressure_state="Normal" ;;
    *) pressure_level=0; pressure_state="Unknown" ;;   # sysctl missing → use backstop
  esac

  # Context only (not triggers):
  free_pct=$(/usr/bin/memory_pressure 2>/dev/null \
    | awk -F': ' '/free percentage/ {gsub(/%/,"",$2); print $2+0}')
  [ -z "$free_pct" ] && free_pct=100

  swap_used_mb=$(/usr/sbin/sysctl -n vm.swapusage 2>/dev/null \
    | awk '{for(i=1;i<=NF;i++) if($i=="used"){v=$(i+2); u=v; sub(/[0-9.]+/,"",u); gsub(/[A-Za-z]/,"",v);
              if(u=="G")v=v*1024; else if(u=="K")v=v/1024; printf "%d", v; exit}}')
  [ -z "$swap_used_mb" ] && swap_used_mb=0
}
read_stats

# --- build the list of top memory-consuming user apps -----------------------
# Aggregate RSS by top-level .app bundle; keep only user-facing apps
# (under /Applications or /Users) — those are the ones you can meaningfully close.
build_candidates() {
  ps -axo rss=,pid=,comm= | awk '
    {
      rss=$1; pid=$2;
      comm=$0; sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+/,"",comm);
      # only user-facing apps
      if (comm !~ /^\/Applications\// && comm !~ /^\/Users\//) next;
      if (match(comm, /\/[^\/]+\.app\//)) {
        seg=substr(comm,RSTART,RLENGTH); gsub(/^\//,"",seg); sub(/\.app\/$/,"",seg);
        app=seg;
      } else { n=split(comm,a,"/"); app=a[n]; }
      total[app]+=rss; pids[app]=pids[app] " " pid;
    }
    END {
      for (k in total) printf "%d\t%s\t%s\n", total[k], k, pids[k];
    }' | sort -rn | head -n "$TOP_N" > "$CAND_FILE"
}

human_mb() { # KB -> human string
  awk -v kb="$1" 'BEGIN{
    mb=kb/1024;
    if (mb>=1024) printf "%.1f GB", mb/1024; else printf "%d MB", mb;
  }'
}

print_status() {
  echo "Pressure:     ${pressure_state} (level ${pressure_level})"
  echo "Free memory:  ${free_pct}%   (context only)"
  echo "Swap used:    ${swap_used_mb} MB   (context only)"
  echo "Would alert:  $([ "$pressure_level" -ge "$PRESSURE_LEVEL_WARN" ] && echo yes || echo no)"
  echo "Top apps:"
  build_candidates
  while IFS=$'\t' read -r kb app pids; do
    printf "  %-22s %s\n" "$app" "$(human_mb "$kb")"
  done < "$CAND_FILE"
}

if [ "$MODE" = "--status" ]; then
  print_status
  exit 0
fi

# --- decide whether to alert ------------------------------------------------
# Trigger on macOS's real pressure level; free-% backstop only if sysctl missing.
danger=0
if [ "$MODE" = "--test" ]; then
  danger=1
elif [ "$pressure_level" -ge "$PRESSURE_LEVEL_WARN" ]; then
  danger=1
elif [ "$pressure_level" -eq 0 ] && [ "$free_pct" -le "$FREE_PCT_FLOOR" ]; then
  danger=1   # sysctl unavailable → fall back to a very low free-memory floor
fi
[ "$danger" -eq 0 ] && exit 0

# log why we fired (launchd captures stdout to the log) for later diagnosis
echo "$(date '+%Y-%m-%d %H:%M:%S') alert: pressure=${pressure_state}(${pressure_level}) free=${free_pct}% swap=${swap_used_mb}MB"

# cooldown (skipped in --test)
if [ "$MODE" != "--test" ] && [ -f "$LAST_FILE" ]; then
  last=$(cat "$LAST_FILE" 2>/dev/null || echo 0)
  now=$(date +%s)
  if [ $(( now - last )) -lt "$COOLDOWN_SECS" ]; then
    exit 0
  fi
fi

build_candidates
[ -s "$CAND_FILE" ] || exit 0   # nothing to act on

# record that we alerted (start cooldown regardless of what you choose)
date +%s > "$LAST_FILE"

# --- quit a single app gracefully -------------------------------------------
quit_app() {
  local app="$1"
  # graceful first: ask the app to quit (lets it prompt to save)
  if /usr/bin/osascript -e "tell application \"$app\" to quit" 2>/dev/null; then
    return 0
  fi
  # fallback: TERM the specific pids we recorded for this app
  local pids
  pids=$(awk -F'\t' -v a="$app" '$2==a {print $3}' "$CAND_FILE")
  for p in $pids; do kill -TERM "$p" 2>/dev/null; done
}

PURGE_LABEL="🧹  Free inactive memory (purge caches)"
SCPT="$STATE_DIR/memory-guard.scpt"

# Apps already quit this session — filtered out of the refreshed list so a
# just-quit app (still winding down in `ps`) does not reappear. Form: |App1|App2|
QUIT_MARK="|"
is_quit() { case "$QUIT_MARK" in *"|$1|"*) return 0 ;; *) return 1 ;; esac; }

# --- one-at-a-time loop: pick ONE app, quit just it, then re-offer the rest --
while : ; do
  read_stats
  build_candidates

  # assemble the list, skipping apps already quit this session
  items=""
  [ "$ENABLE_PURGE" -eq 1 ] && items="\"$PURGE_LABEL\""
  app_count=0
  while IFS=$'\t' read -r kb app pids; do
    is_quit "$app" && continue
    label="$app  —  $(human_mb "$kb")"
    if [ -z "$items" ]; then items="\"$label\""; else items="$items, \"$label\""; fi
    app_count=$(( app_count + 1 ))
  done < "$CAND_FILE"
  [ "$app_count" -eq 0 ] && break   # nothing left to quit

  prompt="⚠️ Memory pressure: ${pressure_state}.

Free memory: ${free_pct}%    Swap: ${swap_used_mb} MB

Pick ONE app to quit (it'll be asked to save first). You can quit another after, or click Done."

  # Single-selection list — no multi-select, so it is unmistakably one app.
  cat > "$SCPT" <<EOF
set theList to {$items}
set theChoice to choose from list theList with title "Memory Guard" with prompt "$prompt" OK button name "Quit it" cancel button name "Done"
if theChoice is false then
  return "##DONE##"
else
  return item 1 of theChoice
end if
EOF
  chosen=$(/usr/bin/osascript "$SCPT" 2>/dev/null)

  [ "$chosen" = "##DONE##" ] && break
  [ -z "$chosen" ] && break

  if [ "$chosen" = "$PURGE_LABEL" ]; then
    if sudo -n /usr/sbin/purge 2>/dev/null; then
      /usr/bin/osascript -e 'display notification "Freed inactive memory." with title "Memory Guard"' 2>/dev/null
    else
      /usr/bin/osascript -e 'display notification "Purge needs a one-time sudoers setup — see README." with title "Memory Guard"' 2>/dev/null
    fi
    continue
  fi

  # recover the app name from the "App  —  size" label and quit just that one
  app="${chosen%%  —  *}"
  quit_app "$app"
  QUIT_MARK="$QUIT_MARK$app|"
  /usr/bin/osascript -e "display notification \"Quit $app\" with title \"Memory Guard\"" 2>/dev/null
done

rm -f "$SCPT" 2>/dev/null
exit 0
