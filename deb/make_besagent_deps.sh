#!/usr/bin/env bash
# make_besagent_deps.sh — build a `besagent-deps` companion .deb that declares
#  the shared-library dependencies the vendor BESAgent .deb omits. The deps are
#  computed automatically from the BESAgent binaries with dpkg-shlibdeps (the
#  same tool a correct package build would use) — nothing is hardcoded.
#
# Why: the official BESAgent .deb declares only `Depends: libc6` and omits its
#  other runtime libraries (notably libstdc++6). On minimal images the client
#  then fails at runtime with "cannot open shared object file". See:
#  https://github.com/jgstew/bigfix_installers/issues/1
#
# This is the dependencies-only metapackage; see make_besagent_bootstrap.sh for
#  the fuller companion that also handles configuration and startup.
#
# Usage: make_besagent_deps.sh /path/to/BESAgent.deb [outdir]
#  (run from a checkout of this repo - shared/lib.sh is required)
#
# Run on a host/container of the SAME architecture as the target, with the
#  runtime libraries installed (so dpkg-shlibdeps can map each soname to its
#  package + version). The resulting metapackage is then installed on thin
#  targets alongside BESAgent, and apt pulls the libraries in:
#    apt-get install ./BESAgent.deb ./besagent-deps_<ver>_<arch>.deb
set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPTDIR/../shared/lib.sh"

BESDEB="${1:?usage: make_besagent_deps.sh /path/to/BESAgent.deb [outdir]}"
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

# 3. assemble the metapackage: depend on BESAgent itself + the computed libs
PKGROOT="$WORK/pkg"
mkdir -p "$PKGROOT/DEBIAN"
cat > "$PKGROOT/DEBIAN/control" <<EOF
Package: besagent-deps
Version: $BESVER
Architecture: $BESARCH
Maintainer: local build <root@localhost>
Depends: $DEPENDS
Section: net
Priority: optional
Description: Dependency-completion metapackage for BESAgent
 Declares the shared-library dependencies the BESAgent package omits, computed
 automatically from its binaries with dpkg-shlibdeps. Install alongside BESAgent
 so apt pulls in the required runtime libraries on minimal systems.
EOF

mkdir -p "$OUTDIR"
OUT="$OUTDIR/besagent-deps_${BESVER}_${BESARCH}.deb"
dpkg-deb --build --root-owner-group "$PKGROOT" "$OUT" >/dev/null
echo "built: $OUT"
