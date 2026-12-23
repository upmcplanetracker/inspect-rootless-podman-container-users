#!/usr/bin/env bash
#
# Test suite for inspect-container-users. Uses tests/stub/podman instead of
# a real Podman, so it runs anywhere (including CI) without containers.
#
# Usage: tests/run-tests.sh [SCRIPT]

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${1:-$HERE/../inspect-container-users}"
STUB_BIN="$HERE/stub"
ME="$(id -un)"

PASS=0
FAIL=0
T=""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Fresh sandbox per test: units dir, stub state, fake HOME.
setup() {
    T="$(mktemp -d)"
    export STUB_DIR="$T/stub"
    mkdir -p "$STUB_DIR/images" "$STUB_DIR/containers" "$STUB_DIR/scratch" "$T/units" "$T/home"
    : > "$STUB_DIR/ps.txt"
}

teardown() {
    [[ -n "$T" ]] && rm -rf "$T"
}

key() { printf '%s' "$1" | tr '/:@' '___'; }

# mk_image ref id user passwd-marker
# Creates an image reachable by both ref and id.
mk_image() {
    local ref="$1" id="$2" user="$3" marker="$4" d
    d="$STUB_DIR/images/$(key "$id")"
    mkdir -p "$d/rootfs/etc"
    printf 'root:x:0:0:root:/root:/bin/sh\n%s:x:1000:1000::/:/sbin/nologin\n' "$marker" \
        > "$d/rootfs/etc/passwd"
    printf '%s' "$id" > "$d/id"
    printf '%s' "$user" > "$d/user"
    : > "$d/env"
    : > "$d/entrypoint"
    [[ -n "$ref" ]] && ln -sfn "$d" "$STUB_DIR/images/$(key "$ref")"
}

img_root() { printf '%s/images/%s/rootfs' "$STUB_DIR" "$(key "$1")"; }
img_meta() { printf '%s/images/%s' "$STUB_DIR" "$(key "$1")"; }

# mk_container name unit state image-id "user huser" ...
mk_container() {
    local name="$1" unit="$2" state="$3" id="$4"
    shift 4
    printf '%s|%s|%s|%s\n' "$name" "$unit" "$state" "$id" >> "$STUB_DIR/ps.txt"
    mkdir -p "$STUB_DIR/containers/$name"
    : > "$STUB_DIR/containers/$name/env"
    {
        echo "USER   HUSER"
        local p
        for p in "$@"; do echo "$p"; done
    } > "$STUB_DIR/containers/$name/top"
}

unit() { # unit file-name content
    mkdir -p "$(dirname "$T/units/$1")"
    printf '%s\n' "$2" > "$T/units/$1"
}

run_script() {
    OUT="$(PATH="$STUB_BIN:$PATH" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" \
        XDG_CONFIG_HOME="$T/home/.config" "$SCRIPT" "$@" 2>"$T/stderr")"
    RC=$?
    ERR="$(cat "$T/stderr")"
}

# Like run_script, with extra environment: run_env VAR=x ... -- args...
run_env() {
    local -a envs=()
    while [[ $# -gt 0 && "$1" != -- ]]; do envs+=("$1"); shift; done
    shift
    OUT="$(env PATH="$STUB_BIN:$PATH" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" \
        XDG_CONFIG_HOME="$T/home/.config" "${envs[@]}" "$SCRIPT" "$@" 2>"$T/stderr")"
    RC=$?
    ERR="$(cat "$T/stderr")"
}

# Same "<pid>:<starttime>" identity the script uses for scratch owners.
proc_identity() {
    local stat rest
    local -a f
    stat="$(<"/proc/$1/stat")" || return 1
    rest="${stat##*) }"
    read -r -a f <<<"$rest"
    printf '%s:%s' "$1" "${f[19]}"
}

scratch_count() {
    find "$STUB_DIR/scratch" -type f ! -name '*.owner' | wc -l | tr -d ' '
}

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; [[ -n "${2:-}" ]] && printf '%s\n' "$2" | sed 's/^/       /'; }

assert_contains() { # haystack needle msg
    if grep -qF -- "$2" <<<"$1"; then ok "$3"; else bad "$3" "missing: $2"$'\n'"--- output ---"$'\n'"$1"; fi
}
assert_not_contains() {
    if grep -qF -- "$2" <<<"$1"; then bad "$3" "unexpected: $2"; else ok "$3"; fi
}
assert_eq() {
    if [[ "$1" == "$2" ]]; then ok "$3"; else bad "$3" "expected '$2', got '$1'"; fi
}

# Extract one summary bucket's lines from OUT.
bucket() {
    awk -v t="$1" 'index($0, t) == 1 { on = 1; next } on && /^$/ { exit } on' <<<"$OUT"
}

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

test_default_quadlet_name() {
    echo "Quadlet default name systemd-<unit> (no label, no ContainerName=)"
    setup
    mk_image docker.io/acme/web:1 sha256aaa nginx webuser
    mk_container systemd-web "" running sha256aaa "nginx  100999"
    unit web.container $'[Container]\nImage=docker.io/acme/web:1'
    run_script "$T/units"
    assert_contains "$(bucket 'Running as non-root')" "systemd-web" "found via systemd-<unit> default"
    assert_not_contains "$(bucket 'Not running')" "web" "not misreported as stopped"
    teardown
}

test_label_lookup_with_specifier() {
    echo "PODMAN_SYSTEMD_UNIT label lookup handles ContainerName=%N"
    setup
    mk_image docker.io/acme/app:1 sha256bbb "" appuser
    mk_container app-ctr app.service running sha256bbb "1000  101000"
    unit app.container $'[Container]\nImage=docker.io/acme/app:1\nContainerName=%N-ctr'
    run_script "$T/units"
    assert_contains "$(bucket 'Running as non-root')" "app-ctr (unit: app.container" "matched by label"
    teardown
}

test_template_units() {
    echo "Template unit reports every instance"
    setup
    mk_image docker.io/acme/w:1 sha256ccc "" w
    mk_container w-a "worker@a.service" running sha256ccc "1000  101000"
    mk_container w-b "worker@b.service" running sha256ccc "1000  101000"
    unit worker@.container $'[Container]\nImage=docker.io/acme/w:1'
    run_script "$T/units"
    local b; b="$(bucket 'Running as non-root')"
    assert_contains "$b" "w-a" "instance a"
    assert_contains "$b" "w-b" "instance b"
    teardown
}

test_running_image_not_tag() {
    echo "Inspects the image the container runs, flags stale tag"
    setup
    mk_image "" sha256old "" OLDMARKER
    mk_image docker.io/acme/db:16 sha256new "" NEWMARKER
    mk_container db db.service running sha256old "postgres  100998"
    unit db.container $'[Container]\nImage=docker.io/acme/db:16'
    run_script "$T/units"
    assert_contains "$OUT" "OLDMARKER" "passwd read from running image"
    assert_not_contains "$OUT" "NEWMARKER" "current tag's image not used"
    assert_contains "$(bucket 'Running as non-root')" "image updated since start" "stale flagged in summary"
    teardown
}

test_running_with_tag_gone() {
    echo "Running container whose tag was removed is still inspected"
    setup
    mk_image "" sha256gone "" GONEMARKER
    mk_container gone gone.service running sha256gone "app  100999"
    unit gone.container $'[Container]\nImage=docker.io/acme/gone:1'
    run_script "$T/units"
    assert_contains "$(bucket 'Running as non-root')" "gone" "classified from live data"
    assert_not_contains "$(bucket 'Not running')" "gone" "not filed as stopped"
    teardown
}

test_image_and_build_units() {
    echo "Image=foo.image / Image=foo.build resolve through the referenced unit"
    setup
    mk_image docker.io/acme/base:2 sha256ddd "" BASEMARKER
    mk_image localhost/mybuild:latest sha256eee "" BUILDMARKER
    unit base.image $'[Image]\nImage=docker.io/acme/base:2'
    unit sub/mybuild.build $'[Build]\nImageTag=localhost/mybuild:latest\nFile=Containerfile'
    unit a.container $'[Container]\nImage=base.image'
    unit b.container $'[Container]\nImage=mybuild.build'
    run_script "$T/units"
    local b; b="$(bucket 'Not running')"
    assert_contains "$b" "image: docker.io/acme/base:2, no container)" ".image resolved"
    assert_contains "$b" "image: localhost/mybuild:latest, no container)" ".build resolved (subdir)"
    assert_not_contains "$b" "not pulled" "not reported as missing image"
    assert_contains "$OUT" "BASEMARKER" "passwd of resolved image shown"
    teardown
}

test_exited_container() {
    echo "Exited container is 'stopped', not 'podman top failed'"
    setup
    mk_image docker.io/acme/x:1 sha256fff "" x
    mk_container x x.service exited sha256fff
    unit x.container $'[Container]\nImage=docker.io/acme/x:1\nContainerName=x'
    run_script "$T/units"
    assert_contains "$(bucket 'Not running')" "x (unit: x.container) (image: docker.io/acme/x:1, state: exited)" "stopped bucket"
    assert_eq "$(bucket 'Unknown' | grep -c 'top failed')" "0" "no top failure"
    teardown
}

test_unit_parsing() {
    echo "Unit parsing: sections, last-wins, drop-ins, continuations, quotes, comments"
    setup
    mk_image docker.io/acme/final:1 sha256ggg "" FINALMARKER
    mk_container p p.service running sha256ggg "app  100999"
    unit p.container '[Unit]
Description=Image=docker.io/wrong:unit-section
[Service]
User=svcuser
[Container]
# Image=docker.io/wrong:commented
; Image=docker.io/wrong:semicolon
Image=docker.io/wrong:first
User=\
  "app#1"
Environment=FOO=bar'
    unit p.container.d/10-image.conf $'[Container]\nImage=docker.io/acme/final:1'
    run_script "$T/units"
    assert_contains "$OUT" "Image=:        docker.io/acme/final:1" "drop-in overrides Image= (last wins)"
    assert_contains "$OUT" "Quadlet User=: app#1" "continuation + quotes, '#' kept inside value"
    assert_not_contains "$OUT" "svcuser" "[Service] User= ignored"
    assert_contains "$OUT" "Drop-in:       $T/units/p.container.d/10-image.conf" "drop-in listed"
    teardown
}

test_no_code_execution() {
    echo "Image contents are read without running the image"
    setup
    mk_image docker.io/acme/r:1 sha256hhh "" r
    mk_container r r.service running sha256hhh "root  $ME"
    unit r.container $'[Container]\nImage=docker.io/acme/r:1'
    run_script "$T/units"
    local calls; calls="$(cat "$STUB_DIR/calls.log")"
    assert_not_contains "$calls" "run " "podman run never called"
    assert_contains "$(grep '^create' <<<"$calls")" "--network=none" "scratch has no network"
    assert_contains "$(grep '^create' <<<"$calls")" "--pull=never" "scratch never pulls"
    assert_contains "$(grep '^create' <<<"$calls")" "--image-volume=ignore" "image volumes ignored"
    assert_eq "$(find "$STUB_DIR/scratch" -type f | wc -l | tr -d ' ')" "0" "all scratch containers removed"
    teardown
}

test_probe_only_when_root() {
    echo "Privilege-drop probe runs only when root is seen"
    setup
    mk_image docker.io/acme/n:1 sha256iii "" n
    mk_container n n.service running sha256iii "nobody  100999"
    unit n.container $'[Container]\nImage=docker.io/acme/n:1'
    run_script "$T/units"
    assert_not_contains "$(cat "$STUB_DIR/calls.log")" "/entrypoint.sh" "no probe for non-root"
    teardown
}

test_mechanisms() {
    echo "Mechanism detection: PUID via live env, gosu via Config.Entrypoint, binaries skipped"
    setup
    # lsio-style: PUID only in the container's runtime env
    mk_image docker.io/lsio/a:1 sha256jjj "" a
    mk_container lsio lsio.service running sha256jjj "root  $ME" "abc  100910"
    echo "PUID=1000" > "$STUB_DIR/containers/lsio/env"
    unit lsio.container $'[Container]\nImage=docker.io/lsio/a:1\nContainerName=lsio'

    # gosu in a custom entrypoint path named by Config.Entrypoint
    mk_image docker.io/acme/g:1 sha256kkk "" g
    mkdir -p "$(img_root sha256kkk)/opt/app"
    printf '#!/bin/sh\n# setpriv in a comment must not count\nexec gosu app "$@"\n' \
        > "$(img_root sha256kkk)/opt/app/start"
    printf '/opt/app/start\n' > "$(img_meta sha256kkk)/entrypoint"
    mk_container g g.service running sha256kkk "root  $ME"
    unit g.container $'[Container]\nImage=docker.io/acme/g:1\nContainerName=g'

    # binary entrypoint containing a matching string must be ignored
    mk_image docker.io/acme/b:1 sha256lll "" b
    mkdir -p "$(img_root sha256lll)/usr/bin"
    printf 'ELF\x00\x01gosu setpriv\x00' > "$(img_root sha256lll)/usr/bin/tini"
    printf '/usr/bin/tini\n' > "$(img_meta sha256lll)/entrypoint"
    mk_container b b.service running sha256lll "root  $ME"
    unit b.container $'[Container]\nImage=docker.io/acme/b:1\nContainerName=b'

    run_script "$T/units"
    assert_contains "$(bucket 'Running as root + other users')" "lsio (unit: lsio.container" "lsio mixed root"
    assert_contains "$(bucket 'Running as root + other users')" "mechanism: PUID/PGID" "PUID from live env"
    local ro; ro="$(bucket 'Running ONLY as root')"
    assert_contains "$(grep '^  - g ' <<<"$ro")" "mechanism: setpriv/gosu" "gosu from entrypoint"
    assert_not_contains "$(grep '^  - b ' <<<"$ro")" "mechanism: setpriv/gosu" "binary ignored"
    assert_contains "$ro" "[root = host user]" "container root == host account flagged"
    teardown
}

test_cli() {
    echo "CLI: exit codes, bundled flags, --, no stray escape codes"
    setup
    mk_image docker.io/acme/c:1 sha256mmm "" c
    mk_container c c.service running sha256mmm "c  100999"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'

    run_script --bogus
    assert_eq "$RC" "2" "unknown option exits 2"
    run_script -qz "$T/units"
    assert_eq "$RC" "2" "unknown bundled option exits 2"
    run_script -h
    assert_eq "$RC" "0" "--help exits 0"
    assert_contains "$OUT" "--pull" "help documents --pull"

    run_script -ql -- "$T/units"
    assert_eq "$RC" "0" "bundled -ql and -- accepted"
    assert_not_contains "$OUT" "Verdict:" "quiet suppresses detail"
    if grep -q $'\e' "$T/stderr"; then bad "no escape codes when stderr is not a tty"; else ok "no escape codes when stderr is not a tty"; fi

    local log; log="$(find "$T/home/.local/share/inspect-container-users" -name 'inspect-*.log' | head -n1)"
    assert_contains "$(cat "$log")" "Verdict: running as non-root" "detail written to log"
    assert_eq "$(stat -c %a "$log")" "600" "log file is 0600"

    run_script "$T/does-not-exist"
    assert_eq "$RC" "1" "missing directory exits 1"
    teardown
}

test_log_dir_options() {
    echo "Log dir: --log-dir, ICU_LOG_DIR, deprecated LOG_DIR"
    setup
    mk_image docker.io/acme/c:1 sha256nnn "" c
    mk_container c c.service running sha256nnn "c  100999"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'

    run_script -q --log-dir "$T/logs1" "$T/units"
    assert_eq "$(find "$T/logs1" -name '*.log' | wc -l | tr -d ' ')" "1" "--log-dir implies -l"

    OUT="$(PATH="$STUB_BIN:$PATH" HOME="$T/home" ICU_LOG_DIR="$T/logs2" "$SCRIPT" -q -l "$T/units" 2>/dev/null)"
    assert_eq "$(find "$T/logs2" -name '*.log' | wc -l | tr -d ' ')" "1" "ICU_LOG_DIR honored"

    ERR="$(PATH="$STUB_BIN:$PATH" HOME="$T/home" LOG_DIR="$T/logs3" "$SCRIPT" -q -l "$T/units" 2>&1 >/dev/null)"
    assert_contains "$ERR" "LOG_DIR is deprecated" "LOG_DIR warns"
    assert_eq "$(find "$T/logs3" -name '*.log' | wc -l | tr -d ' ')" "1" "LOG_DIR still honored"
    teardown
}

test_default_search_paths() {
    echo "Default search paths: XDG config dir, first-wins by name"
    if [[ "$(id -u)" -eq 0 ]]; then
        echo "  skip (running as root uses the rootful search paths)"
        return
    fi
    setup
    mk_image docker.io/acme/s:1 sha256ooo "" s
    mk_container s s.service running sha256ooo "s  100999"
    mkdir -p "$T/run/containers/systemd" "$T/home/.config/containers/systemd/nested"
    printf '[Container]\nImage=docker.io/acme/s:1\nContainerName=s\n' > "$T/run/containers/systemd/s.container"
    printf '[Container]\nImage=docker.io/acme/WRONG:1\n' > "$T/home/.config/containers/systemd/nested/s.container"
    run_script -q
    assert_eq "$RC" "0" "runs with no directory argument"
    assert_contains "$OUT" "Found 1 unit file(s)" "duplicate name counted once"
    assert_contains "$(bucket 'Running as non-root')" "s (unit: s.container" "higher-priority dir wins"
    teardown
}

test_labels_via_inspect() {
    echo "Unit labels come from 'container inspect' (ps {{.Labels}} is a string on Podman 6.x)"
    setup
    mk_image docker.io/acme/app:1 sha256p6 "" appuser
    mk_container app-ctr app.service running sha256p6 "1000  101000"
    unit app.container $'[Container]\nImage=docker.io/acme/app:1\nContainerName=%N-ctr'
    printf 'k' > "$STUB_DIR/scratch/orphan"; printf '999999999:1' > "$STUB_DIR/scratch/orphan.owner"
    run_script "$T/units"
    assert_eq "$RC" "0" "runs when ps cannot index .Labels"
    assert_contains "$(bucket 'Running as non-root')" "app-ctr (unit: app.container" "matched by label via inspect"
    assert_not_contains "$(cat "$STUB_DIR/calls.log")" "index .Labels" "ps never indexes .Labels"
    assert_contains "$ERR" "removed 1 scratch container(s)" "orphan sweep works too"
    teardown
}

test_podman_warnings_not_parsed() {
    echo "podman WARN lines on stderr are never parsed as data"
    setup
    mk_image docker.io/acme/r:1 sha256w1 "" r
    mk_container r r.service running sha256w1 "root  $ME"
    unit r.container $'[Container]\nImage=docker.io/acme/r:1\nContainerName=r'
    run_env STUB_WARN=1 -- "$T/units"
    assert_eq "$RC" "0" "run succeeds"
    assert_contains "$(bucket 'Running ONLY as root')" "r (unit: r.container" "root-only stays root-only"
    assert_not_contains "$(bucket 'Running as root + other users')" "r (unit:" "header not taken for a user"
    assert_not_contains "$OUT" "level=warning" "warning not shown as data (Config.User etc.)"
    teardown
}

test_log_naming_and_markers() {
    echo "Logs: UTC names, never overwritten, start/complete markers"
    setup
    mk_image docker.io/acme/c:1 sha256l1 "" c
    mk_container c c.service running sha256l1 "c  100999"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'
    run_script -q --log-dir "$T/logs" "$T/units"
    run_script -q --log-dir "$T/logs" "$T/units"
    assert_eq "$(find "$T/logs" -name '*.log' | wc -l | tr -d ' ')" "2" "back-to-back runs keep both logs"
    local names; names="$(find "$T/logs" -name '*.log' -printf '%f\n')"
    assert_eq "$(grep -cE '^inspect-[0-9]{8}T[0-9]{6}Z-[A-Za-z0-9]{6}\.log$' <<<"$names")" "2" "UTC timestamped, unique suffix"
    local log; log="$(find "$T/logs" -name '*.log' | head -n1)"
    assert_contains "$(cat "$log")" "# Started:" "start marker"
    assert_contains "$(cat "$log")" "# Run completed:" "completion marker"
    teardown
}

test_interrupted_run() {
    echo "SIGTERM mid-run: log marked incomplete, scratch containers removed"
    setup
    mk_image docker.io/acme/s:1 sha256i1 "" s
    mk_container slow slow.service running sha256i1 "root  $ME"
    echo 2 > "$STUB_DIR/containers/slow/top_sleep"
    unit slow.container $'[Container]\nImage=docker.io/acme/s:1\nContainerName=slow'
    PATH="$STUB_BIN:$PATH" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" \
        "$SCRIPT" -q --log-dir "$T/logs" "$T/units" >/dev/null 2>&1 &
    local pid=$! rc _
    for _ in $(seq 50); do
        grep -q '^top ' "$STUB_DIR/calls.log" 2>/dev/null && break
        sleep 0.1
    done
    kill -TERM "$pid"
    wait "$pid"; rc=$?
    assert_eq "$rc" "143" "exit status 143"
    assert_contains "$(cat "$T"/logs/*.log)" "RUN INCOMPLETE: interrupted by SIGTERM" "log marked incomplete"
    assert_not_contains "$(cat "$T"/logs/*.log)" "Run completed" "no completion marker"
    assert_eq "$(scratch_count)" "0" "scratch container removed"
    teardown
}

test_stale_scratch_sweep() {
    echo "Scratch containers of dead runs are removed; a live run's are kept"
    setup
    mk_image docker.io/acme/c:1 sha256s1 "" c
    mk_container c c.service running sha256s1 "c  100999"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'
    sleep 30 & local live=$!
    printf 'k' > "$STUB_DIR/scratch/deadrun";  printf '999999999:1' > "$STUB_DIR/scratch/deadrun.owner"
    printf 'k' > "$STUB_DIR/scratch/legacy";   : > "$STUB_DIR/scratch/legacy.owner"
    printf 'k' > "$STUB_DIR/scratch/liverun";  proc_identity "$live" > "$STUB_DIR/scratch/liverun.owner"
    printf 'k' > "$STUB_DIR/scratch/reused";   printf '%s:1' "$live" > "$STUB_DIR/scratch/reused.owner"
    run_script -q "$T/units"
    kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
    assert_contains "$ERR" "removed 3 scratch container(s)" "orphans reported"
    assert_eq "$(scratch_count)" "1" "only the live run's container left"
    if [[ -f "$STUB_DIR/scratch/liverun" ]]; then ok "live owner kept"; else bad "live owner kept"; fi
    teardown
}

test_second_listing_fails() {
    echo "A failed second container listing does not throw away what was already audited"
    setup
    mk_image docker.io/acme/a:1 sha256a1 "" a
    mk_container a a.service running sha256a1 "a  100999"
    unit a.container $'[Container]\nImage=docker.io/acme/a:1\nContainerName=a'
    unit b.container $'[Container]\nImage=docker.io/acme/b:1\nContainerName=b'
    : > "$STUB_DIR/ps2_error"
    run_script -q "$T/units"
    assert_eq "$RC" "4" "exit status 4"
    assert_contains "$(bucket 'Running as non-root')" "a (unit: a.container" "first pass still reported"
    assert_contains "$(bucket 'Unknown / check failed')" "b (not running at first" "deferred unit is Unknown"
    assert_contains "$ERR" "database is locked" "podman's error shown"
    teardown
}

test_unmatched_host_users() {
    echo "Processes that podman cannot match to the host are not taken for the container's"
    setup
    mk_image docker.io/acme/c:1 sha256h1 "" c
    mk_container c c.service running sha256h1 "nobody  ?" "root  ?" "12345  ?"
    mk_container d d.service running sha256h1 "root  $ME" "1000  ?"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'
    unit d.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=d'
    run_script -q "$T/units"
    assert_eq "$RC" "4" "exit status 4"
    assert_contains "$(bucket 'Unknown / check failed')" "c (unit: c.container, podman top matched no process" "no match at all: Unknown"
    assert_contains "$(bucket 'Running as root + other users')" "d (unit: d.container" "one unmatched process: still judged"
    teardown
}

test_stale_work_dir_sweep() {
    echo "Work directories of killed runs are removed; a live run's are kept"
    setup
    mk_image docker.io/acme/c:1 sha256w1 "" c
    mk_container c c.service running sha256w1 "c  100999"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'
    sleep 30 & local live=$! n
    for n in dead live none; do mkdir -p "$T/tmp/inspect-container-users.$n"; done
    echo 999999999:1 > "$T/tmp/inspect-container-users.dead/owner"
    echo SECRET=x > "$T/tmp/inspect-container-users.dead/probe.env"
    proc_identity "$live" > "$T/tmp/inspect-container-users.live/owner"
    run_env TMPDIR="$T/tmp" -- -q "$T/units"
    kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
    assert_eq "$RC" "0" "exit status 0"
    assert_eq "$(cd "$T/tmp" && echo *)" "inspect-container-users.live inspect-container-users.none" \
        "only the dead run's directory is gone"
    teardown
}

test_read_errors_not_missing() {
    echo "podman cp errors are reported, not treated as missing files"
    setup
    mk_image docker.io/acme/e:1 sha256e1 "" e
    mk_container e e.service running sha256e1 "root  $ME"
    unit e.container $'[Container]\nImage=docker.io/acme/e:1\nContainerName=e'
    : > "$STUB_DIR/cp_error"
    run_script "$T/units"
    assert_contains "$OUT" "(failed to read /etc/passwd from image: Error: copier" "passwd read error shown"
    assert_contains "$(bucket 'Running ONLY as root')" "mechanism: unknown (probe incomplete)" "probe marked incomplete"
    rm -f "$STUB_DIR/cp_error"
    run_script "$T/units"
    assert_not_contains "$(bucket 'Running ONLY as root')" "probe incomplete" "missing files alone are not a probe failure"
    teardown
}

test_symlinks_and_bare_entrypoint() {
    echo "Probe follows in-image symlinks and resolves bare Entrypoint via PATH"
    setup
    # /docker-entrypoint.sh -> opt/real/entry.sh (relative link)
    mk_image docker.io/acme/l:1 sha256y1 "" l
    mkdir -p "$(img_root sha256y1)/opt/real"
    printf '#!/bin/sh\nexec gosu app "$@"\n' > "$(img_root sha256y1)/opt/real/entry.sh"
    ln -s opt/real/entry.sh "$(img_root sha256y1)/docker-entrypoint.sh"
    mk_container l l.service running sha256y1 "root  $ME"
    unit l.container $'[Container]\nImage=docker.io/acme/l:1\nContainerName=l'
    # Entrypoint ["start-app"], found through the image's PATH
    mk_image docker.io/acme/p:1 sha256y2 "" p
    mkdir -p "$(img_root sha256y2)/opt/bin"
    printf '#!/bin/sh\nexec setpriv --reuid=1000 "$@"\n' > "$(img_root sha256y2)/opt/bin/start-app"
    printf 'start-app\n' > "$(img_meta sha256y2)/entrypoint"
    printf 'PATH=/opt/bin:/usr/bin\n' > "$(img_meta sha256y2)/env"
    mk_container p p.service running sha256y2 "root  $ME"
    unit p.container $'[Container]\nImage=docker.io/acme/p:1\nContainerName=p'
    # symlink loop must terminate
    mk_image docker.io/acme/o:1 sha256y3 "" o
    ln -s /start.sh "$(img_root sha256y3)/start.sh"
    mk_container o o.service running sha256y3 "root  $ME"
    unit o.container $'[Container]\nImage=docker.io/acme/o:1\nContainerName=o'
    run_script "$T/units"
    local ro; ro="$(bucket 'Running ONLY as root')"
    assert_contains "$(grep '^  - l ' <<<"$ro")" "mechanism: setpriv/gosu" "symlinked entrypoint followed"
    assert_contains "$(grep '^  - p ' <<<"$ro")" "mechanism: setpriv/gosu" "bare entrypoint resolved via PATH"
    assert_contains "$(grep '^  - o ' <<<"$ro")" "mechanism: unknown (probe incomplete)" "symlink loop bounded"
    assert_contains "$OUT" "too many levels of symbolic links" "loop reported"
    teardown
}

test_image_exists_error() {
    echo "'image exists' errors are not treated as a missing image (no pull)"
    setup
    unit q.container $'[Container]\nImage=docker.io/acme/q:1'
    : > "$STUB_DIR/exists_error"
    run_script -p "$T/units"
    assert_contains "$(bucket 'Not running')" "image check failed" "reported as check failure"
    assert_eq "$(grep -c '^pull' "$STUB_DIR/calls.log")" "0" "no pull attempted"
    teardown
}

test_restart_during_audit() {
    echo "Container changes between snapshot and check are detected; ID used"
    setup
    mk_image docker.io/acme/c:1 sha256r1 "" c
    mk_container a a.service running sha256r1 "c  100999"
    echo exited > "$STUB_DIR/containers/a/state"
    mk_container b b.service running sha256r1 "c  100999"
    : > "$STUB_DIR/containers/b/gone"
    mk_container d d.service running sha256r1 "c  100999"
    echo abc123 > "$STUB_DIR/containers/d/id"
    unit a.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=a'
    unit b.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=b'
    unit d.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=d'
    run_script "$T/units"
    assert_contains "$(bucket 'Not running')" "a (unit: a.container) (image: docker.io/acme/c:1, state: exited, changed during audit)" "stopped since snapshot"
    assert_contains "$(bucket 'Unknown')" "b (unit: b.container, container disappeared during audit -- re-run)" "gone since snapshot"
    assert_contains "$(cat "$STUB_DIR/calls.log")" "top abc123 user huser" "top addressed by container ID"
    teardown
}

test_recent_start_flagged() {
    echo "Root seen right after start is flagged (epoch StartedAt, no TZ parsing)"
    setup
    mk_image docker.io/acme/c:1 sha256t1 "" c
    mk_container fresh fresh.service running sha256t1 "root  $ME"
    echo $(( $(date +%s) - 5 )) > "$STUB_DIR/containers/fresh/started"
    mk_container old old.service running sha256t1 "root  $ME"
    echo $(( $(date +%s) - 86400 )) > "$STUB_DIR/containers/old/started"
    unit fresh.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=fresh'
    unit old.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=old'
    run_script "$T/units"
    local ro; ro="$(bucket 'Running ONLY as root')"
    assert_contains "$(grep '^  - fresh ' <<<"$ro")" ", started " "recent start in summary"
    assert_not_contains "$(grep '^  - old ' <<<"$ro")" ", started " "old container not flagged"
    assert_contains "$OUT" "Re-run later to confirm." "detail note"
    teardown
}

test_env_validation() {
    echo "Environment: bad timeouts fail fast; unset HOME does not crash"
    setup
    mk_image docker.io/acme/c:1 sha256v1 "" c
    mk_container c c.service running sha256v1 "c  100999"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'
    run_env ICU_PODMAN_TIMEOUT=abc -- "$T/units"
    assert_eq "$RC" "1" "non-numeric ICU_PODMAN_TIMEOUT exits 1"
    assert_contains "$ERR" "ICU_PODMAN_TIMEOUT must be a positive whole number" "clear message"
    run_env ICU_PULL_TIMEOUT=0 -- "$T/units"
    assert_eq "$RC" "1" "ICU_PULL_TIMEOUT=0 rejected"
    if [[ "$(id -u)" -ne 0 ]]; then
        # Default rootless search paths need ~/.config: HOME comes from getent.
        mkdir -p "$T/run/containers/systemd"
        cp "$T/units/c.container" "$T/run/containers/systemd/"
        OUT="$(env -u HOME -u XDG_CONFIG_HOME PATH="$STUB_BIN:$PATH" \
            XDG_RUNTIME_DIR="$T/run" "$SCRIPT" -q 2>"$T/stderr")"
        RC=$?; ERR="$(cat "$T/stderr")"
        assert_eq "$RC" "0" "runs with HOME unset"
        assert_not_contains "$ERR" "unbound variable" "no unbound-variable crash"
        assert_contains "$(bucket 'Running as non-root')" "c (unit: c.container" "audit still done"
    else
        echo "  skip HOME check (root uses rootful search paths)"
    fi
    teardown
}

test_dash_truncated_dropins() {
    echo "Drop-ins: foo-.container.d applies to foo-bar.container; specific wins"
    setup
    mk_image docker.io/acme/h:1 sha256d1 "" h
    mk_container specific "" running sha256d1 "c  100999"
    unit foo-bar.container $'[Container]\nImage=docker.io/wrong:1'
    unit foo-.container.d/10-image.conf $'[Container]\nImage=docker.io/acme/h:1'
    unit foo-.container.d/20-name.conf $'[Container]\nContainerName=general'
    unit foo-bar.container.d/20-name.conf $'[Container]\nContainerName=specific'
    unit foo-bar.container.d/nested/30.conf $'[Container]\nImage=docker.io/wrong:nested'
    run_script "$T/units"
    assert_contains "$OUT" "Image=:        docker.io/acme/h:1" "truncated-prefix drop-in applied"
    assert_contains "$(bucket 'Running as non-root')" "specific (unit: foo-bar.container" "more specific same-name drop-in wins"
    assert_not_contains "$OUT" "wrong:nested" "nested directory not treated as a drop-in"
    teardown
}

test_dropin_order_is_bytewise() {
    echo "Drop-in order is byte-wise (as Quadlet) regardless of locale"
    local loc
    loc="$(locale -a 2>/dev/null | grep -m1 -iE '^en_US\.utf-?8$')"
    if [[ -z "$loc" ]]; then
        echo "  skip (no en_US.UTF-8 locale installed)"
        return
    fi
    setup
    mk_image docker.io/acme/lower:1 sha256o1 "" lower
    mk_container c c.service running sha256o1 "c  100999"
    unit c.container $'[Container]\nImage=docker.io/wrong:1\nContainerName=c'
    # byte order: B.conf < a.conf, so a.conf is applied last and wins
    unit c.container.d/a.conf $'[Container]\nImage=docker.io/acme/lower:1'
    unit c.container.d/B.conf $'[Container]\nImage=docker.io/acme/upper:1'
    run_env LC_ALL="$loc" LANG="$loc" -- "$T/units"
    assert_contains "$OUT" "Image=:        docker.io/acme/lower:1" "a.conf applied after B.conf"
    teardown
}

test_unreadable_inputs() {
    echo "Unreadable unit files and directories are reported, not skipped silently"
    if [[ "$(id -u)" -eq 0 ]]; then
        echo "  skip (root can read everything)"
        return
    fi
    setup
    mk_image docker.io/acme/c:1 sha256u1 "" c
    mk_container c c.service running sha256u1 "c  100999"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'
    unit c.container.d/10-name.conf $'[Container]\nContainerName=other'
    chmod 000 "$T/units/c.container.d/10-name.conf"
    mkdir -p "$T/units/locked"
    chmod 000 "$T/units/locked"
    run_script "$T/units"
    assert_contains "$(bucket 'Unknown')" "c (unit file or drop-in unreadable:" "unit with unreadable drop-in is unknown"
    assert_not_contains "$(bucket 'Running as non-root')" "c (unit:" "not classified from partial config"
    assert_contains "$ERR" "while scanning $T/units" "unreadable directory warned"
    chmod 755 "$T/units/locked"
    chmod 644 "$T/units/c.container.d/10-name.conf"
    teardown
}

test_scratch_lifecycle() {
    echo "Scratch containers are removed one by one; a failed create never reuses an old one"
    setup
    mk_image docker.io/acme/a:1 sha256z1 "" a
    mkdir -p "$(img_root sha256z1)"
    printf '#!/bin/sh\nexec gosu app "$@"\n' > "$(img_root sha256z1)/entrypoint.sh"
    mk_container a a.service running sha256z1 "root  $ME"
    mk_image docker.io/acme/b:1 sha256z2 "" b
    mk_container b b.service running sha256z2 "root  $ME"
    unit a.container $'[Container]\nImage=docker.io/acme/a:1\nContainerName=a'
    unit b.container $'[Container]\nImage=docker.io/acme/b:1\nContainerName=b'
    printf sha256z2 > "$STUB_DIR/create_error"
    run_script "$T/units"
    assert_not_contains "$ERR" "command not found" "no undefined functions"
    assert_contains "$(grep '^  - b ' <<<"$OUT")" "mechanism: unknown (probe incomplete)" "b not judged by a's image"
    rm "$STUB_DIR/create_error"; : > "$STUB_DIR/calls.log"
    run_script "$T/units"
    # Removed before the next one is created, not all at the end.
    assert_eq "$(grep -oE '^(create|rm)' "$STUB_DIR/calls.log" | paste -sd' ' -)" "create rm create rm" "one scratch container at a time"
    teardown
}

test_transient_restart() {
    echo "A unit restarting during the first snapshot is checked again"
    setup
    mk_image docker.io/acme/c:1 sha256n1 "" c
    mk_container gap gap.service running sha256n1 "c  100999"
    mk_container ex ex.service running sha256n1 "c  100999"
    cp "$STUB_DIR/ps.txt" "$STUB_DIR/ps2.txt"
    printf 'ex|ex.service|exited|sha256n1\n' > "$STUB_DIR/ps.txt"
    unit gap.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=gap'
    unit ex.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=ex'
    run_script "$T/units"
    assert_contains "$(bucket 'Running as non-root')" "gap (unit:" "recreated container audited"
    assert_contains "$(bucket 'Running as non-root')" "ex (unit:" "restarted container audited"
    assert_contains "$(bucket 'Not running')" "(none)" "neither filed as stopped"
    assert_eq "$RC" "0" "exit 0"
    teardown
}

test_label_failure() {
    echo "Failed label lookup is 'unknown', not 'no container'"
    setup
    mk_image docker.io/acme/c:1 sha256f1 "" c
    mk_container custom app.service running sha256f1 "c  100999"
    unit app.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=%p-x'
    : > "$STUB_DIR/label_error"
    run_script "$T/units"
    assert_contains "$(bucket 'Unknown')" "labels could not be read" "reported as unknown"
    assert_contains "$(bucket 'Not running')" "(none)" "not claimed to be stopped"
    assert_eq "$RC" "4" "exit 4"
    teardown
}

test_service_name() {
    echo "ServiceName= is honored for labels and default names"
    setup
    mk_image docker.io/acme/c:1 sha256k1 "" c
    mk_container one web-svc.service running sha256k1 "c  100999"
    mk_container systemd-db-svc "" running sha256k1 "c  100999"
    unit web.container $'[Container]\nImage=docker.io/acme/c:1\nServiceName=web-svc\nContainerName=%i'
    unit db.container $'[Container]\nImage=docker.io/acme/c:1\nServiceName=db-svc'
    run_script "$T/units"
    assert_contains "$(bucket 'Running as non-root')" "one (unit: web.container" "matched by label"
    assert_contains "$(bucket 'Running as non-root')" "systemd-db-svc (unit: db.container" "matched by default name"
    teardown
}

test_dangling_and_unit_dirs() {
    echo "Dangling unit symlinks are reported; QUADLET_UNIT_DIRS is honored"
    setup
    mk_image docker.io/acme/c:1 sha256g1 "" c
    mk_container c c.service running sha256g1 "c  100999"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'
    ln -s /nonexistent/lost.container "$T/units/lost.container"
    ln -s /dev/null "$T/units/masked.container"
    run_env QUADLET_UNIT_DIRS="$T/units" --
    assert_contains "$(bucket 'Running as non-root')" "c (unit:" "QUADLET_UNIT_DIRS scanned"
    assert_contains "$(bucket 'Unknown')" "lost (unit file or drop-in unreadable" "dangling symlink reported"
    assert_not_contains "$OUT" "masked" "unit masked with /dev/null ignored"
    assert_eq "$RC" "4" "exit 4 when something is unknown"
    teardown
}

test_cut_archive() {
    echo "A cut-off podman cp archive is an error, not an empty file"
    setup
    mk_image docker.io/acme/c:1 sha256q1 "" c
    mk_container c c.service running sha256q1 "root  $ME"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'
    : > "$STUB_DIR/cp_cut"
    run_script "$T/units"
    assert_contains "$OUT" "incomplete or invalid archive" "reported"
    assert_not_contains "$OUT" "/etc/passwd is empty" "not claimed empty"
    teardown
}

test_truncated_script() {
    echo "An entrypoint script larger than the cap makes a negative probe inconclusive"
    setup
    mk_image docker.io/acme/c:1 sha256h1 "" c
    { yes 'echo filler' | head -c 1100000; echo 'exec gosu app'; } > "$(img_root sha256h1)/entrypoint.sh"
    mk_container c c.service running sha256h1 "root  $ME"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'
    run_script "$T/units"
    assert_contains "$(bucket 'Running ONLY as root')" "unknown (probe incomplete)" "marked incomplete"
    teardown
}

test_stdout_failure() {
    echo "Failed writes to stdout give exit 3"
    if [[ ! -w /dev/full ]]; then echo "  skip (no /dev/full)"; return; fi
    setup
    mk_image docker.io/acme/c:1 sha256j1 "" c
    mk_container c c.service running sha256j1 "c  100999"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'
    PATH="$STUB_BIN:$PATH" HOME="$T/home" "$SCRIPT" "$T/units" >/dev/full 2>"$T/stderr"; RC=$?
    assert_eq "$RC" "3" "exit 3"
    assert_eq "$(grep -c 'writing to standard output failed' "$T/stderr")" "1" "reported once"
    teardown
}

test_clock_step() {
    echo "A start time in the future counts as a recent start"
    setup
    mk_image docker.io/acme/c:1 sha256m1 "" c
    mk_container c c.service running sha256m1 "root  $ME"
    echo $(( $(date +%s) + 3600 )) > "$STUB_DIR/containers/c/started"
    unit c.container $'[Container]\nImage=docker.io/acme/c:1\nContainerName=c'
    run_script "$T/units"
    assert_contains "$(bucket 'Running ONLY as root')" "start time is in the future" "flagged"
    teardown
}

test_interrupted_pull() {
    echo "SIGTERM during a pull takes effect at once and stops the pull"
    setup
    unit q.container $'[Container]\nImage=docker.io/acme/q:1'
    echo 47 > "$STUB_DIR/pull_sleep"
    PATH="$STUB_BIN:$PATH" HOME="$T/home" "$SCRIPT" -q -p --log-dir "$T/logs" "$T/units" >/dev/null 2>&1 &
    local pid=$! rc _ start
    for _ in $(seq 50); do
        grep -q '^pull ' "$STUB_DIR/calls.log" 2>/dev/null && break
        sleep 0.1
    done
    sleep 0.3; start=$SECONDS
    kill -TERM "$pid"; wait "$pid"; rc=$?
    assert_eq "$rc" "143" "exit status 143"
    if (( SECONDS - start < 5 )); then ok "ended promptly"; else bad "ended promptly" "$((SECONDS - start))s"; fi
    if pgrep -f 'sleep 47' >/dev/null; then bad "pull stopped"; else ok "pull stopped"; fi
    assert_contains "$(cat "$T"/logs/*.log)" "RUN INCOMPLETE: interrupted by SIGTERM" "log marked incomplete"
    teardown
}

# ---------------------------------------------------------------------------
for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
    "$t"
done

echo
echo "passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]
