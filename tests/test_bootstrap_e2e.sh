#!/usr/bin/env bash
# End-to-end tests for the companion package generators, run in Docker.
#
# For each package type:
#   1. BUILD:  run the generator on a matching build container (the whole repo
#              is mounted so generators can use shared/).
#   2. TARGET: on a FRESH minimal container, stage a clientsettings.cfg and a
#              dummy masthead, install vendor package + companion, and assert:
#                - the package manager resolved the companion's dependencies
#                  (ldd on BESClient reports nothing missing),
#                - besclient.config was generated from the staged cfg,
#                - the client started and wrote its log.
#
# NOTE: the test masthead is a dummy, so the client starts, logs, then exits
#  with "NotASignedMessage" - "started and wrote its log" is the strongest
#  honest assertion possible without a real deployment masthead.
#
# Tests (three chains, run IN PARALLEL; each chain is internally ordered because
#  the bootstrap target install consumes the build phase's dist/ output):
#   deb chain:  deb-build -> deb-bootstrap    (debian:12)
#   rpm chain:  rpm-build -> rpm-bootstrap    (almalinux:9.9, vendor rhe7 rpm)
#   sle chain:  sle-build -> sle-bootstrap    (opensuse/leap:15.0, vendor sle12
#               rpm; its rpm 4.14.1 cannot read zstd payloads, so this guards
#               the generator's gzip payload)
#  Neither rpm target has systemd, so both exercise the direct-launch shim the
#  vendor rpm lacks entirely.
#
# Output is streamed live to the terminal (prefixed [test-name]) AND tee'd to
#  per-test log files in logs/ (override with E2E_LOGDIR). Containers are named
#  e2e-<test>, so while a phase runs you can watch it with `docker ps` /
#  `docker logs -f e2e-<test>`.
#
# The BUILD phases run in docker-layer-cached toolchain images
#  (bigfix-e2e-deb-build / bigfix-e2e-rpm-build) so the ~2min toolchain install
#  is paid once, not per run; `docker rmi` the tags to force a rebuild. The
#  TARGET phases stay pristine base images on purpose.
#
# Prerequisites: docker (with amd64 emulation on non-x86 hosts), network access
#  to software.bigfix.com and docker hub.
# Usage:
#   bash tests/test_bootstrap_e2e.sh
#   URLVERSION=11.0.7.74 overrides the vendor agent version under test.
# Exits 0 if all tests pass, 1 otherwise.
set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
URLVERSION="${URLVERSION:-11.0.7.74}"
URLMAJORMINOR="$(echo "$URLVERSION" | awk -F. '{print $1 $2}')"
PLATFORM=linux/amd64
VENDOR_DEB="BESAgent-$URLVERSION-ubuntu18.amd64.deb"
VENDOR_RPM="BESAgent-$URLVERSION-rhe7.x86_64.rpm"
VENDOR_SLE="BESAgent-$URLVERSION-sle12.x86_64.rpm"

# vendor downloads are cached in downloads/, companion output goes to dist/,
#  per-test logs to logs/ (all gitignored)
LOGDIR="${E2E_LOGDIR:-$REPO/logs}"
# the rhe7 and sle12 companions share a file name, so the sle one is built into
#  its own dist subdirectory
mkdir -p "$REPO/downloads" "$REPO/dist/sle" "$LOGDIR"

# run one test phase: stream its output to the terminal (prefixed with the
#  test name, so the parallel chains stay readable) AND to $LOGDIR/<name>.log,
#  and record the real command exit code in $LOGDIR/<name>.exit (tee would
#  mask it; the parent shell reads these files for the summary).
run_logged() { # <name> <command...>
  local name="$1" rc; shift
  docker rm -f "e2e-$name" >/dev/null 2>&1 || true
  "$@" 2>&1 | tee "$LOGDIR/$name.log" | awk -v p="[$name] " '{print p $0; fflush()}'
  rc="${PIPESTATUS[0]}"
  echo "$rc" > "$LOGDIR/$name.exit"
  return "$rc"
}

# target staging: dummy masthead in the vendor location, and clientsettings.cfg
#  in /work NEXT TO the companion package (each chain copies its companion into
#  /work and installs it from there) - this exercises the nearby-config lookup
#  that matches the macOS/Windows installer behavior
STAGE_TARGET='
mkdir -p /etc/opt/BESClient /work
printf "_BESClient_Custom_BootstrapMarker=bootmark77\n_BESClient_Log_Days=7\n" > /work/clientsettings.cfg
echo "dummy-masthead-for-e2e" > /etc/opt/BESClient/actionsite.afxm
'

# assertions shared by every target container
ASSERT_TARGET='
sleep 5
grep -q bootmark77 /var/opt/BESClient/besclient.config \
  || { echo "FAIL: besclient.config not generated from staged cfg"; exit 1; }
echo "PASS: besclient.config generated from staged clientsettings.cfg"
MISSING=$(ldd /opt/BESClient/bin/BESClient | grep "not found" || true)
[ -z "$MISSING" ] || { echo "FAIL: missing libraries: $MISSING"; exit 1; }
echo "PASS: ldd clean (all dependencies resolved by the package manager)"
grep -q "Starting client version" /var/opt/BESClient/__BESData/__Global/Logs/*.log \
  || { echo "FAIL: client never started (no log)"; exit 1; }
echo "PASS: client started and wrote its log"
'

# --- cached build images ------------------------------------------------
# Installing the build toolchain took ~2min per run under amd64 emulation
#  (dpkg-dev alone pulls the container to 225 packages), while the actual
#  generator work is ~15s. Bake the toolchain into docker-layer-cached images
#  instead: reruns cost ~0s, and a rebuild only happens when the Dockerfile
#  lines below change (docker rmi the tags to force one). The TARGET containers
#  deliberately stay pristine base images - installing onto a fresh minimal
#  system is exactly what the tests verify.
# Both images also preinstall the client's RUNTIME libraries: that is the
#  documented build-box requirement (dpkg-shlibdeps can only map libraries
#  that are present; rpm capability verification is instant against the
#  installed rpm database).
DEB_BUILD_IMG=bigfix-e2e-deb-build
RPM_BUILD_IMG=bigfix-e2e-rpm-build

build_image() { # <tag> (dockerfile on stdin)
  docker build --platform "$PLATFORM" -t "$1" - 2>&1 \
    | tee "$LOGDIR/image-$1.log" | awk -v p="[image-$1] " '{print p $0; fflush()}'
  return "${PIPESTATUS[0]}"
}

build_image "$DEB_BUILD_IMG" <<'EOF' &
FROM debian:12
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      dpkg-dev file curl ca-certificates libstdc++6 libdbus-1-3 && \
    rm -rf /var/lib/apt/lists/*
EOF
DEB_IMG_PID=$!
build_image "$RPM_BUILD_IMG" <<'EOF' &
FROM almalinux:9
RUN dnf install -y rpm-build binutils file cpio libstdc++ dbus-libs libacl && \
    dnf clean all
EOF
RPM_IMG_PID=$!
wait "$DEB_IMG_PID" || { echo "FATAL: failed to build $DEB_BUILD_IMG (log: $LOGDIR/image-$DEB_BUILD_IMG.log)"; exit 1; }
wait "$RPM_IMG_PID" || { echo "FATAL: failed to build $RPM_BUILD_IMG (log: $LOGDIR/image-$RPM_BUILD_IMG.log)"; exit 1; }

deb_chain() {
  run_logged deb-build \
    docker run --rm --name e2e-deb-build --platform "$PLATFORM" -v "$REPO:/repo" "$DEB_BUILD_IMG" bash -c "
set -e
cd /repo/downloads
[ -f $VENDOR_DEB ] || curl -fSO https://software.bigfix.com/download/bes/$URLMAJORMINOR/$VENDOR_DEB
bash /repo/deb/make_besagent_deps.sh      /repo/downloads/$VENDOR_DEB /repo/dist
bash /repo/deb/make_besagent_bootstrap.sh /repo/downloads/$VENDOR_DEB /repo/dist
# deb-deps assertion: the metapackage declares the key omitted library
dpkg-deb -f /repo/dist/besagent-deps_${URLVERSION}_amd64.deb Depends | grep -q libstdc++6 \
  || { echo 'FAIL: besagent-deps does not declare libstdc++6'; exit 1; }
echo 'PASS: besagent-deps Depends includes libstdc++6'
" || return  # bootstrap phase consumes the build output; skip it on failure

  run_logged deb-bootstrap \
    docker run --rm --name e2e-deb-bootstrap --platform "$PLATFORM" -v "$REPO:/repo:ro" debian:12 bash -c "
set -e
export DEBIAN_FRONTEND=noninteractive
$STAGE_TARGET
cp /repo/dist/besagent-bootstrap_${URLVERSION}_amd64.deb /work/
cd /work
apt-get update -qq >/dev/null 2>&1
apt-get install -y /repo/downloads/$VENDOR_DEB ./besagent-bootstrap_${URLVERSION}_amd64.deb
$ASSERT_TARGET
"
}

# rpm-family chain: <build-test> <bootstrap-test> <vendor rpm> <dist dir>
#  <target image> <install command (vendor + companion paths appended)>
rpm_family_chain() {
  local build="$1" boot="$2" vendor="$3" dist="$4" image="$5" install="$6"
  local companion="besagent-bootstrap-$URLVERSION-1.x86_64.rpm"
  run_logged "$build" \
    docker run --rm --name "e2e-$build" --platform "$PLATFORM" -v "$REPO:/repo" "$RPM_BUILD_IMG" bash -c "
set -e
cd /repo/downloads
[ -f $vendor ] || curl -fSO https://software.bigfix.com/download/bes/$URLMAJORMINOR/$vendor
bash /repo/rpm/make_besagent_bootstrap.sh /repo/downloads/$vendor /repo/$dist
# the companion must declare the key omitted soname
rpm -qp --requires /repo/$dist/$companion | grep -q 'libstdc++.so.6' \
  || { echo 'FAIL: companion rpm does not require libstdc++.so.6'; exit 1; }
echo 'PASS: companion rpm requires libstdc++.so.6()(64bit)'
# a zstd payload is unreadable by rpm < 4.14.2 (e.g. openSUSE Leap 15.0)
if rpm -qp --requires /repo/$dist/$companion | grep -q PayloadIsZstd; then
  echo 'FAIL: companion rpm has a zstd payload (unreadable by older rpm)'; exit 1
fi
echo 'PASS: companion rpm payload is not zstd'
" || return  # bootstrap phase consumes the build output; skip it on failure

  run_logged "$boot" \
    docker run --rm --name "e2e-$boot" --platform "$PLATFORM" -v "$REPO:/repo:ro" "$image" bash -c "
set -e
$STAGE_TARGET
cp /repo/$dist/$companion /work/
cd /work
$install /repo/downloads/$vendor ./$companion
$ASSERT_TARGET
"
}

rpm_chain() {
  rpm_family_chain rpm-build rpm-bootstrap "$VENDOR_RPM" dist \
    almalinux:9.9 "dnf install -y"
}

# Leap 15.0 is EOL (its repo signing key expired in 2024) and the vendor rpm is
#  unsigned, hence --no-gpg-checks / --allow-unsigned-rpm
sle_chain() {
  rpm_family_chain sle-build sle-bootstrap "$VENDOR_SLE" dist/sle \
    opensuse/leap:15.0 "zypper --non-interactive --no-gpg-checks install --allow-unsigned-rpm"
}

# clear stale exit markers, then run the two chains in parallel
rm -f "$LOGDIR"/*.exit
deb_chain &
DEB_PID=$!
rpm_chain &
RPM_PID=$!
sle_chain &
SLE_PID=$!
wait "$DEB_PID" "$RPM_PID" "$SLE_PID"

echo
echo "==== RESULTS ===="
FAILURES=0
for t in deb-build deb-bootstrap rpm-build rpm-bootstrap sle-build sle-bootstrap; do
  if [ ! -f "$LOGDIR/$t.exit" ]; then
    echo "$t: SKIP (earlier phase in its chain failed)"
    FAILURES=$((FAILURES + 1))
  elif [ "$(cat "$LOGDIR/$t.exit")" = "0" ]; then
    echo "$t: PASS"
  else
    echo "$t: FAIL (exit=$(cat "$LOGDIR/$t.exit"))  (log: $LOGDIR/$t.log)"
    FAILURES=$((FAILURES + 1))
  fi
done

if [ "$FAILURES" -eq 0 ]; then
  echo "ALL TESTS PASSED"
  exit 0
else
  echo "$FAILURES TEST(S) FAILED/SKIPPED (logs in $LOGDIR)"
  exit 1
fi
