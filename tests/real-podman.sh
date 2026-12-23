#!/usr/bin/env bash
#
# inspect-container-users against a real Podman. The other tests use a fake podman,
# so they cannot notice that a new Podman release changed its output.
#
#   tests/real-podman.sh          (IMAGE=... to use another busybox image)
#
# Rootless without a systemd session, set CGROUP_PARENT to a cgroup path the
# user may create; `podman top` lists foreign processes otherwise.
#
# Creates its own containers (Quadlet is imitated through the label it sets), named systemd-rp<pid>-*, and removes them again.
# shellcheck disable=SC2046  # word splitting of container IDs is wanted

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${IMAGE:-quay.io/libpod/busybox:latest}"
PODMAN_MAJOR="$(podman version --format '{{.Client.Version}}' | cut -d. -f1)"
P="rp$$"        # prefix of everything created here
FAIL=0
UNITS="$(mktemp -d)"

cleanup() {
    podman rm -f -t 0 $(podman ps -aq --filter "name=^systemd-$P-") >/dev/null 2>&1
    rm -rf "$UNITS"
}
trap cleanup EXIT

# check DESCRIPTION COMMAND... - run COMMAND and report whether it succeeded.
check() {
    local desc="$1"; shift
    if "$@"; then echo "  ok   $desc"; else echo "  FAIL $desc"; FAIL=1; fi
}
has() { grep -qE -- "$1" <<< "$OUT"; }          # regex in the tool's output
setup() { "$@" >/dev/null || { echo "setup failed: $*"; exit 1; }; }

run() { OUT="$("$HERE/../inspect-container-users" "$@" "$UNITS" 2>&1)"; RC=$?; }
# unit NAME PODMAN-ARG... - write a unit and start the container Quadlet would.
# The Podman image used in CI turns cgroups off, but `podman top` needs them.
unit() {
    local name="$P-$1"; shift
    printf '[Container]\nImage=%s\n' "$IMAGE" > "$UNITS/$name.container"
    setup podman run -d --name "systemd-$name" --label "PODMAN_SYSTEMD_UNIT=$name.service" \
        --network none --cgroups enabled ${CGROUP_PARENT:+--cgroup-parent "$CGROUP_PARENT"} "$@" "$IMAGE" sleep 600
}
# bucket TITLE - the lines of the summary below TITLE.
bucket() { awk -v t="$1" 'index($0, t " (") == 1 { f = 1; next } /^$/ { f = 0 } f' <<< "$OUT"; }
in_bucket() { bucket "$1" | grep -qF -- "$2"; }

unit root
unit user --user 12345:12345
unit gone
setup podman rm -f -t 0 "systemd-$P-gone"
echo "Podman $PODMAN_MAJOR, uid $(id -u)"

run -q
check "exit 0" [ "$RC" -eq 0 ]
check "root container" in_bucket "Running ONLY as root" "systemd-$P-root (unit: $P-root.container"
check "root container: host user recognized" in_bucket "Running ONLY as root" "[root = host user]"
check "non-root container" in_bucket "Running as non-root" "systemd-$P-user (unit: $P-user.container, live: 12345->"
check "unit without a container" in_bucket "Not running / stopped" "systemd-$P-gone (unit: $P-gone.container) (image: $IMAGE, no container)"
run
check "detail: exit 0" [ "$RC" -eq 0 ]
check "detail: /etc/passwd read from the image" has "^root:x:0:0:"
check "no scratch container left" [ -z "$(podman ps -aq --filter label=io.github.upmcplanetracker.inspect-container-users.scratch=1)" ]

if [[ "$FAIL" -ne 0 ]]; then echo "--- last output"; echo "$OUT"; fi
exit "$FAIL"
