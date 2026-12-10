#!/bin/sh
# nixaudio-bar.sh — everything the bar knows about nixaudio, in one file.
#
# ── WHY A SCRIPT AND NOT ELEVEN INLINE ONE-LINERS ────────────────────────────────────────────
#
# Two reasons, and the second is not obvious. The first is cost: a bar readout, two sliders and
# two mute buttons is five widgets, and giving each its own `nixaudioctl inspect` would spawn five
# processes and five D-Bus round trips per poll interval, for one answer that is the same for all
# five. They read a cache this file maintains instead.
#
# The second is that ironbar's own dynamic-string parser ENDS A SCRIPT SEGMENT AT THE FIRST `}}`
# (dynamic_string.rs). A jq program is mostly braces, so a jq one-liner embedded in desktop.nix
# would be truncated mid-program by the config parser, with no error that names the cause. Keeping
# the jq in a file the config merely NAMES sidesteps that entirely.
#
# @NIXAUDIOCTL@ is substituted at build time rather than resolved from PATH: ironbar is started by
# the session, whose PATH is not guaranteed to carry a home-manager profile, and a control binary
# that silently is not there renders as a permanently empty label.
#
# `watch` does not poll. nixaudiod already publishes a NEW SNAPSHOT on the session bus
# (`Changed(revision)` on ch.corbet.NixAudio2, emitted after its own 120ms debounce), so the bar
# subscribes once and takes exactly one inspect per revision. The old loop took one every second
# for as long as the bar was up -- 86,400 inspects a day to learn that nothing had changed -- and
# each inspect was a nixaudioctl process plus a jq process. An idle bar now spawns nothing.
set -eu

CTL=@NIXAUDIOCTL@
FLOCK=@FLOCK@
MONITOR=@DBUSMONITOR@
CACHE="${XDG_RUNTIME_DIR:-/tmp}/nixaudio-bar.cache"
LOCK="$CACHE.lock"
FAILED="$CACHE.failed"

# This script runs CONCURRENTLY with itself: the bar label, two sliders and three show_if tests are
# six independent invocations. A PID-specific temp file prevents truncated writes; the lock below
# also prevents all six readers from observing one cold cache and issuing six identical D-Bus
# calls. That second half is essential when nixaudiod has lost its bus name: without a single
# writer and a negative cache, the readers can create hundreds of failed connections per minute
# and eventually exhaust the session broker.
#
# The bound is a fallback, not the refresh clock. While the bar is up, `watch` owns the cache and
# rewrites it on nixaudiod's `Changed` events, so a quiet cache can legitimately be minutes old.
# A getter must fetch for itself only when no watcher has run recently (first login, watcher dead),
# which is what this age admits.
cache_is_fresh() {
    [ -f "$CACHE" ] && [ -n "$(find "$CACHE" -newermt '-60 seconds' 2>/dev/null)" ]
}

failure_is_fresh() {
    [ -f "$FAILED" ] && [ -n "$(find "$FAILED" -newermt '-5 seconds' 2>/dev/null)" ]
}

mark_failure() {
    : > "$FAILED.tmp.$$"
    mv "$FAILED.tmp.$$" "$FAILED"
}

# A level the daemon does not publish is carried as EMPTY, never as 0. nixaudio reports null for a
# remote endpoint because the fabric wire has no level on it, and writing 0 here would turn "we do
# not know" into "it is silent" -- the same invented number, one layer down. `number` below maps
# empty to 0 for the slider alone, which needs a position and has no way to show absence.
#
# Levels are carried as 0..150 whole percent, where 100 is unity. That is the slider's domain and
# the readout's, so nothing but `set_level` ever divides, and the "which scale is this" mistake
# that made the daemon report 100% for a sink at 40% cannot be made twice.
refresh() (
    # `refresh force` is the watcher's path: the caller knows a revision was just published, so
    # neither cache state may suppress the read. Without it, a cache written by another reader a
    # moment ago (possibly from a snapshot taken before the event) would satisfy the freshness
    # test and the event would be lost.
    force=${1:-}
    if [ "$force" != force ]; then
        cache_is_fresh && return 0
        failure_is_fresh && return 1
    fi
    exec 9>"$LOCK"
    "$FLOCK" -w 1 9 || return 1
    if [ "$force" != force ]; then
        # Repeat both freshness checks after taking the lock: another reader may have populated the
        # positive or negative cache while this one waited. The bounded wait lets first-login readers
        # consume the first good snapshot without queueing indefinitely behind a wedged D-Bus call.
        cache_is_fresh && return 0
        failure_is_fresh && return 1
    fi

    snapshot=$("$CTL" inspect 2>/dev/null) || {
        mark_failure
        return 1
    }
    if printf '%s' "$snapshot" | jq -r '
        . as $s
        | ($s.default_output // "") as $oid
        | ($s.default_input  // "") as $iid
        | ((first($s.outputs[] | select(.id == $oid))) // null) as $o
        | ((first($s.inputs[]  | select(.id == $iid))) // null) as $i
        | "OUT_ID=\($oid)",
          "OUT_LABEL=\($o.label // "")",
          "OUT_VOL=\(if ($o.volume == null) then "" else (($o.volume * 100) | round) end)",
          "OUT_MUTE=\(if ($o.muted == null) then "" else (if $o.muted then "on" else "off" end) end)",
          "OUT_LOCAL=\(if (($o.location // "") == "local") then "yes" else "no" end)",
          "IN_ID=\($iid)",
          "IN_LABEL=\($i.label // "")",
          "IN_VOL=\(if ($i.volume == null) then "" else (($i.volume * 100) | round) end)",
          "IN_MUTE=\(if ($i.muted == null) then "" else (if $i.muted then "on" else "off" end) end)",
          "IN_LOCAL=\(if (($i.location // "") == "local") then "yes" else "no" end)",
          "HEALTH=\($s.health.status // "")"
    ' > "$CACHE.tmp.$$" 2>/dev/null; then
        mv "$CACHE.tmp.$$" "$CACHE"
        rm -f "$FAILED"
        return 0
    fi

    rm -f "$CACHE.tmp.$$"
    mark_failure
    return 1
)

# A getter refreshes only when the cache has gone cold. `watch` below keeps it warm from
# nixaudiod's events while the bar is up; this bound is what makes a getter correct on the first
# poll after login, before the watcher has run even once, and correct again if the watcher ever
# dies.
ensure() {
    if ! cache_is_fresh; then
        refresh || true
    fi
    [ -f "$CACHE" ] || return 1
}

# Every mutation ends here. The settle is not a guess dressed up as a constant: a level or mute
# write reaches PipeWire, PipeWire reports a Node change, and nixaudiod publishes a new snapshot
# only on the far side of its own 120ms debounce. Refreshing sooner reads the value we just
# replaced -- which is how a mute TOGGLE became a mute SET, reading "off" from a cache written
# before the daemon had noticed, and muting an already-muted sink twice in a row.
settle() {
    # A successful mutation proves the control plane is reachable again. Clear both cache states
    # so the post-debounce read is not suppressed by an earlier transient failure.
    rm -f "$CACHE" "$FAILED"
    sleep 0.25
    refresh || true
}

# A slider's value script must ALWAYS produce a number. ironbar parses the output as a float and
# logs a hard error on anything else, so "no answer" has to be spelled 0 rather than left blank --
# there is no representation for "unknown" in a GTK slider position.
number() {
    v=$(field "$1")
    case "$v" in
        "" | *[!0-9]*) echo 0 ;;
        *)             echo "$v" ;;
    esac
}

field() {
    ensure || { echo ""; return 0; }
    # `cut` rather than sourcing the file: a device label is arbitrary text off the hardware, and
    # sourcing it would execute whatever a USB descriptor happened to contain.
    grep "^$1=" "$CACHE" 2>/dev/null | head -1 | cut -d= -f2- || echo ""
}

# A REMOTE endpoint has no level to report and none to set. nixaudio carries no level on the
# fabric wire, so every peer output arrives hardcoded at 1.0 and unmuted, and `wpctl` on this host
# has nothing to write to -- `set_volume` refuses it outright. Printing "VOL 100%" there would be
# inventing a number, so it prints where the sound is going instead, which is the true answer to
# the question the reader is actually asking.
label() {
    ensure || { echo "VOL --"; return 0; }
    [ -n "$(field OUT_ID)" ] || { echo "VOL --"; return 0; }
    [ "$(field OUT_LOCAL)" = "yes" ] || { echo "VOL remote"; return 0; }
    v=$(field OUT_VOL)
    [ -n "$v" ] || { echo "VOL --"; return 0; }
    if [ "$(field OUT_MUTE)" = "on" ]; then echo "VOL MUTE"; else echo "VOL $v%"; fi
}

# ironbar hands a slider's value through as a trailing argument, as a float.
set_level() {
    kind=$1; value=$2
    kindu=$(echo "$kind" | tr 'a-z' 'A-Z')
    id=$(field "${kindu}_ID")
    [ -n "$id" ] || exit 0
    # Refused rather than attempted: the daemon answers "remote endpoint level control is not
    # available" and the slider would spring back, which reads as a broken widget.
    [ "$(field "${kindu}_LOCAL")" = "yes" ] || exit 0
    "$CTL" volume "$id" "$(awk -v v="$value" 'BEGIN { printf "%.3f", v / 100 }')"
    settle
}

toggle_mute() {
    kind=$(echo "$1" | tr 'a-z' 'A-Z')
    # Forced fresh, not read from the cache. A toggle is the one operation whose correctness
    # depends on the value it read being current: acting on a stale "off" does not toggle, it
    # re-asserts, and the button then appears dead.
    rm -f "$CACHE" "$FAILED"
    id=$(field "${kind}_ID"); [ -n "$id" ] || exit 0
    [ "$(field "${kind}_LOCAL")" = "yes" ] || exit 0
    if [ "$(field "${kind}_MUTE")" = "on" ]; then "$CTL" mute "$id" off; else "$CTL" mute "$id" on; fi
    settle
}

# The one thing ironbar's config language genuinely cannot express is a list whose length is only
# known at runtime, and the fabric's device list is exactly that -- a peer appearing adds outputs.
# Stepping through the available ones covers the actual need without pretending otherwise.
cycle_output() {
    # The list and the current position come from ONE snapshot on purpose. Taking the position
    # from the cache and the list from a fresh read lets them disagree -- after a peer appears the
    # cached id may no longer be at the index the fresh list puts it -- and the step then lands
    # somewhere nobody asked for.
    next=$("$CTL" inspect 2>/dev/null | jq -r '
        [.outputs[] | select(.available) | .id] as $ids
        | (.default_output // "") as $cur
        | if ($ids | length) == 0 then empty
          else ($ids | index($cur)) as $at
             | $ids[ ((if $at == null then -1 else $at end) + 1) % ($ids | length) ]
          end') || exit 0
    [ -n "$next" ] || exit 0
    "$CTL" default-output "$next"
    settle
}

# ── watch: subscribe to the published revision ───────────────────────────────────────────────
#
# nixaudiod rebuilds its snapshot only when the relevant PipeWire graph actually changed and then
# emits `Changed(revision)`. `dbus-monitor` is one long-lived process for the whole watch (not one
# per poll), and `NameOwnerChanged` for the daemon's own bus name covers a daemon restart, after
# which there is no event to wait for until someone emits one.

# The watcher file holds two pids: this script and its monitor. A pid alone is not proof of
# identity -- runtime state outlives a crash and pids are reused -- so a caller matches the recorded
# process's command line before ending it.
watcher_field() {
    [ -f "$CACHE.watcher" ] || return 0
    w_shell=
    w_monitor=
    read -r w_shell w_monitor _ < "$CACHE.watcher" 2>/dev/null || true
    case "$1" in
        shell) printf '%s' "$w_shell" ;;
        monitor) printf '%s' "$w_monitor" ;;
    esac
}

stop_pid() {
    pid=${1:-}
    case "$pid" in
        '' | *[!0-9]*) return 0 ;;
    esac
    [ "$pid" = "$$" ] && return 0
    grep -qa -- "$2" "/proc/$pid/cmdline" 2>/dev/null || return 0
    kill "$pid" 2>/dev/null || true
}

watch_cleanup() {
    trap - EXIT HUP INT TERM
    [ -n "${monitor:-}" ] && kill "$monitor" 2>/dev/null || true
    [ -n "${fifo:-}" ] && rm -f "$fifo" || true
}

# One forced snapshot and one label line. A failed read is retried on a clock, because while the
# daemon is gone there is no `Changed` to wait for; five seconds, not one, because an absent daemon
# is a state to report, not a gap to sample.
update() {
    while :; do
        if refresh force; then
            label
            return 0
        fi
        # Success cleared the negative cache; a failure just wrote it. label therefore prints
        # "VOL --" from the negative cache instead of inspecting a second time.
        label
        sleep 5
    done
}

watch_loop() {
    # `cbar reload` (like ironbar before it) builds a new module tree WITHOUT stopping the old
    # module's watch script, and cbar kills that script with SIGKILL, so it cannot clean up after
    # itself. The newcomer therefore ends the recorded pair itself, before it starts its own.
    old_shell=$(watcher_field shell)
    old_monitor=$(watcher_field monitor)
    stop_pid "$old_shell" "nixaudio-bar.sh"
    stop_pid "$old_monitor" "ch.corbet.NixAudio2"
    rm -f "$CACHE.events.$old_shell"

    # A per-pid fifo: a superseded watcher's cleanup must never remove the pipe the new one is
    # blocked on. The name is harmless state under the runtime dir and dies with the login.
    fifo="$CACHE.events.$$"
    trap watch_cleanup EXIT
    trap 'watch_cleanup; exit 0' HUP INT TERM

    while :; do
        rm -f "$fifo"
        if ! mkfifo "$fifo" 2>/dev/null; then
            sleep 5
            continue
        fi

        "$MONITOR" --session \
            "type='signal',interface='ch.corbet.NixAudio2',member='Changed'" \
            "type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged',arg0='ch.corbet.NixAudio2'" \
            > "$fifo" 2>/dev/null &
        monitor=$!
        printf '%s %s\n' "$$" "$monitor" > "$CACHE.watcher"

        # Opening the read end unblocks the monitor's own open, after which it connects and
        # installs its match rules. The short arming pause is what makes the first snapshot
        # race-free without a noisy readiness rule: a change before AddMatch is inside this
        # snapshot, and one after it is queued on the fifo.
        exec 8< "$fifo"
        sleep 0.2
        update
        while IFS= read -r line <&8; do
            case "$line" in
                *member=Changed* | *member=NameOwnerChanged*) update ;;
            esac
        done
        exec 8<&-

        # The monitor exited (bus restart, killed). Bring it back, but never spin.
        kill "$monitor" 2>/dev/null || true
        sleep 5
    done
}

case "${1:-}" in
    watch)        watch_loop ;;
    label)        label ;;
    get)          field "$2" ;;
    num)          number "$2" ;;
    set-out)      set_level out "$2" ;;
    set-in)       set_level in  "$2" ;;
    mute-out)     toggle_mute out ;;
    mute-in)      toggle_mute in ;;
    cycle-output) cycle_output ;;
    *)            echo "usage: nixaudio-bar.sh watch|label|get FIELD|num FIELD|set-out V|set-in V|mute-out|mute-in|cycle-output" >&2; exit 2 ;;
esac
