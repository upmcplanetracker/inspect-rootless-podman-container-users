#!/usr/bin/env bash
#
# Test suite for inspect-container-users. Uses tests/stub/podman instead of
# a real Podman, so it runs anywhere (including CI) without containers.
#
# Usage: tests/run-tests.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../inspect-container-users"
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
    mkdir -p "$STUB_DIR/images" "$STUB_DIR/containers" "$T/units" "$T/home"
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

# ---------------------------------------------------------------------------
for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
    "$t"
done

echo
echo "passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]
