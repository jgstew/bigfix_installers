#!/usr/bin/env bash
# make_besagent_bootstrap.sh — build a `besagent-bootstrap` companion .deb that
#  fixes the vendor BESAgent .deb's packaging gaps without modifying it:
#
#   1. Declares the shared-library dependencies the vendor package omits,
#      computed automatically from its binaries with dpkg-shlibdeps
#      (same as make_besagent_deps.sh - nothing hardcoded).
#   2. Ships /usr/sbin/besclient-setup (source: shared/besclient-setup) and
#      runs it from postinst:
#      - generates /var/opt/BESClient/besclient.config from a staged
#        /etc/opt/BESClient/clientsettings.cfg (documented drop-in path),
#      - starts the client via systemd or init.d when available, else
#        launches /opt/BESClient/bin/BESClient directly (containers /
#        no-init environments), restarting it if config was just generated.
#
#  See: https://github.com/jgstew/bigfix_installers/issues/1
#
# Usage: make_besagent_bootstrap.sh /path/to/BESAgent.deb [outdir]
#  (run from a checkout of this repo - shared/ is required)
#
# Run on a host/container of the SAME architecture as the target, with the
#  runtime libraries installed (so dpkg-shlibdeps can map each soname to its
#  package + version). Install on targets alongside BESAgent:
#    apt-get install ./BESAgent.deb ./besagent-bootstrap_<ver>_<arch>.deb
set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPTDIR/../shared/lib.sh"
SETUP_SRC="$SCRIPTDIR/../shared/besclient-setup"
[ -f "$SETUP_SRC" ] || { echo "missing $SETUP_SRC - run from a repo checkout" >&2; exit 1; }

BESDEB="${1:?usage: make_besagent_bootstrap.sh /path/to/BESAgent.deb [outdir]}"
OUTDIR="${2:-.}"

for t in dpkg-shlibdeps dpkg-deb file find; do
  command -v "$t" >/dev/null || { echo "missing required tool: $t (install dpkg-dev / file)" >&2; exit 1; }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# 1. unpack the vendor package and read its identity
dpkg-deb -x "$BESDEB" "$WORK/root"
BESPKG="$(dpkg-deb -f "$BESDEB" Package)"
BESVER="$(dpkg-deb -f "$BESDEB" Version)"
BESARCH="$(dpkg-deb -f "$BESDEB" Architecture)"

# 2. compute the shared-library Depends from the vendor binaries (shared/lib.sh)
SHLIBDEPS="$(compute_deb_shlibdeps "$WORK" "$WORK/root" "$BESARCH")"

DEPENDS="$BESPKG (>= $BESVER)"
[ -n "$SHLIBDEPS" ] && DEPENDS="$DEPENDS, $SHLIBDEPS"
echo "computed Depends: $DEPENDS" >&2

# 3. assemble the companion package
PKGROOT="$WORK/pkg"
mkdir -p "$PKGROOT/DEBIAN" "$PKGROOT/usr/sbin"

# the setup payload: config generation + portable start shim
install -m 755 "$SETUP_SRC" "$PKGROOT/usr/sbin/besclient-setup"

cat > "$PKGROOT/DEBIAN/postinst" <<'POSTINST_EOF'
#!/bin/sh
set -e
case "$1" in
  configure)
    # never fail the package install over a start/config hiccup
    /usr/sbin/besclient-setup || true
    ;;
esac
exit 0
POSTINST_EOF
chmod 755 "$PKGROOT/DEBIAN/postinst"

cat > "$PKGROOT/DEBIAN/control" <<EOF
Package: besagent-bootstrap
Version: $BESVER
Architecture: $BESARCH
Maintainer: local build <root@localhost>
Depends: $DEPENDS
Section: net
Priority: optional
Description: Dependency + configuration + startup companion for BESAgent
 Declares the shared-library dependencies the BESAgent package omits (computed
 automatically with dpkg-shlibdeps), generates besclient.config from a staged
 /etc/opt/BESClient/clientsettings.cfg, and starts the client even where no
 init system is available (containers). Install alongside BESAgent.
EOF

mkdir -p "$OUTDIR"
OUT="$OUTDIR/besagent-bootstrap_${BESVER}_${BESARCH}.deb"
dpkg-deb --build --root-owner-group "$PKGROOT" "$OUT" >/dev/null
echo "built: $OUT"
