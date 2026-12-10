#!/usr/bin/env bash
# Regression for the bar audio cache's concurrency contract. Six widget readers share one cold
# cache in production; the test makes them arrive together and proves that only one inspect call
# reaches the control plane, both while it is healthy and while its D-Bus name is unavailable.
# It also pins the event-driven watch: one inspect per published revision, never one per second.
set -euo pipefail

source_script=${1:?usage: nixaudio-bar.test.sh SOURCE_SCRIPT}
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT
runtime="$test_root/runtime"
mkdir -p "$runtime"

fake_ctl="$test_root/nixaudioctl"
rendered="$test_root/nixaudio-bar.sh"
cat > "$fake_ctl" <<'EOF'
#!/bin/sh
set -eu

case "${1:-}" in
    inspect)
        # Keep the counter correct even if the script under test regresses and calls us in
        # parallel. The count, not an overlapping-write accident, must expose the regression.
        exec 8>"$XDG_RUNTIME_DIR/fake-counter.lock"
        flock -x 8
        count=$(cat "$XDG_RUNTIME_DIR/fake-counter" 2>/dev/null || echo 0)
        printf '%s\n' "$((count + 1))" > "$XDG_RUNTIME_DIR/fake-counter"
        sleep 0.15
        [ ! -e "$XDG_RUNTIME_DIR/fail-inspect" ] || exit 1
        printf '%s\n' '{"default_output":"speaker","default_input":"mic","outputs":[{"id":"speaker","label":"Speakers","volume":0.5,"muted":false,"location":"local"}],"inputs":[{"id":"mic","label":"Microphone","volume":0.25,"muted":false,"location":"local"}],"health":{"status":"ok"}}'
        ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$fake_ctl"

# The watch contract is about what triggers an inspect, so the monitor is a script with a fixed
# schedule: two published revisions 200ms apart, then silence like the real bus.
fake_monitor="$test_root/dbus-monitor"
cat > "$fake_monitor" <<'EOF'
#!/bin/sh
set -eu
printf '%s\n' "signal time=0 sender=:1.2 -> destination=(null destination) serial=3 path=/ch/corbet/NixAudio2; interface=ch.corbet.NixAudio2; member=Changed"
sleep 0.2
printf '%s\n' "signal time=0 sender=:1.2 -> destination=(null destination) serial=4 path=/ch/corbet/NixAudio2; interface=ch.corbet.NixAudio2; member=Changed"
while :; do sleep 1; done
EOF
chmod +x "$fake_monitor"

sed \
    -e "s|@NIXAUDIOCTL@|$fake_ctl|g" \
    -e "s|@FLOCK@|$(command -v flock)|g" \
    -e "s|@DBUSMONITOR@|$fake_monitor|g" \
    "$source_script" > "$rendered"
chmod +x "$rendered"

run_six() {
    local action=$1 expected=$2
    local pids=() i
    for i in 1 2 3 4 5 6; do
        XDG_RUNTIME_DIR="$runtime" "$rendered" "$action" > "$test_root/out.$i" &
        pids+=("$!")
    done
    for i in "${pids[@]}"; do
        wait "$i"
    done
    if [[ -n "$expected" ]]; then
        for i in 1 2 3 4 5 6; do
            grep -Fx -- "$expected" "$test_root/out.$i" >/dev/null
        done
    fi
}

printf '0\n' > "$runtime/fake-counter"
run_six label 'VOL 50%'
[[ $(<"$runtime/fake-counter") == 1 ]]

# The first failed call writes an atomic five-second negative cache. Concurrent and immediately
# repeated readers must consume that state instead of turning daemon absence into a bus storm.
rm -f "$runtime/nixaudio-bar.cache" "$runtime/nixaudio-bar.cache.failed"
touch "$runtime/fail-inspect"
printf '0\n' > "$runtime/fake-counter"
run_six label 'VOL --'
[[ $(<"$runtime/fake-counter") == 1 ]]
run_six label 'VOL --'
[[ $(<"$runtime/fake-counter") == 1 ]]

# Once the backoff expires, exactly one caller is allowed to recover the positive cache.
touch -d '10 seconds ago' "$runtime/nixaudio-bar.cache.failed"
rm -f "$runtime/fail-inspect"
run_six label 'VOL 50%'
[[ $(<"$runtime/fake-counter") == 2 ]]

# Event-driven watch: one inspect for the initial state and one per published revision. The old
# loop ran the same count every second for as long as the bar was up.
rm -f "$runtime/nixaudio-bar.cache" "$runtime/nixaudio-bar.cache.failed"
printf '0\n' > "$runtime/fake-counter"
XDG_RUNTIME_DIR="$runtime" "$rendered" watch > "$test_root/watch.out" &
watcher=$!
for _ in $(seq 1 100); do
    [[ $(wc -l < "$runtime/fake-counter") -ge 3 ]] && break
    sleep 0.1
done
kill -TERM "$watcher"
wait "$watcher" || true
[[ $(<"$runtime/fake-counter") == 3 ]]
grep -Fx -- 'VOL 50%' "$test_root/watch.out" >/dev/null

