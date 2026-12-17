#!/usr/bin/env bash
# make_besagent_bootstrap.sh — build a `besagent-bootstrap` companion .rpm that
#  fixes the vendor BESAgent .rpm's packaging gaps without modifying it:
#
#   1. Declares the shared-library dependencies the vendor package omits.
#      RPM has soname virtual-provides, so no soname->package-name mapping is
#      needed at all: the companion just emits `Requires: libstdc++.so.6()(64bit)`
#      style entries, computed automatically from the vendor binaries with
#      readelf. dnf/yum/zypper resolve them to whatever package provides the
#      soname on that distro - nothing is hardcoded.
#   2. Ships /usr/sbin/besclient-setup (source: shared/besclient-setup) and
#      runs it from %post:
#      - generates /var/opt/BESClient/besclient.config from a staged
#        /etc/opt/BESClient/clientsettings.cfg (documented drop-in path),
#      - starts the client via systemd when it is actually running as init,
#        via init.d when present, else launches /opt/BESClient/bin/BESClient
#        directly. This matters for the rpm in particular: the vendor .rpm
#        ships ONLY a systemd unit, so containers/no-systemd hosts otherwise
#        have no start path at all.
#
#  See: https://github.com/jgstew/bigfix_installers/issues/1
#
# Usage: make_besagent_bootstrap.sh /path/to/BESAgent.rpm [outdir]
#  (run from a checkout of this repo - shared/ is required)
#
# Run on an rpm-based host/container of the SAME architecture as the target,
#  with the client's runtime libraries installed (needs: rpm, rpm2cpio, cpio,
#  rpmbuild, readelf, file). Install on targets alongside BESAgent:
#    dnf install ./BESAgent.rpm ./besagent-bootstrap-<ver>.<arch>.rpm
set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPTDIR/../shared/lib.sh"
SETUP_SRC="$SCRIPTDIR/../shared/besclient-setup"
[ -f "$SETUP_SRC" ] || { echo "missing $SETUP_SRC - run from a repo checkout" >&2; exit 1; }

BESRPM="${1:?usage: make_besagent_bootstrap.sh /path/to/BESAgent.rpm [outdir]}"
OUTDIR="${2:-.}"

for t in rpm rpm2cpio cpio rpmbuild readelf file find; do
  command -v "$t" >/dev/null || { echo "missing required tool: $t (install rpm-build binutils file cpio)" >&2; exit 1; }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# 1. read the vendor package identity and unpack its payload
read -r BESNAME BESVER BESARCH <<<"$(rpm -qp --qf '%{NAME} %{VERSION} %{ARCH}' "$BESRPM" 2>/dev/null)"
[ -n "$BESNAME" ] || { echo "could not read rpm metadata from $BESRPM" >&2; exit 1; }
if [ "$(uname -m)" != "$BESARCH" ]; then
  echo "WARNING: build host is $(uname -m) but package is $BESARCH - build on a matching host" >&2
fi
mkdir -p "$WORK/root"
( cd "$WORK/root" && rpm2cpio "$BESRPM" | cpio -idm --quiet )

# 2. collect the ELF files, and the sonames the vendor package provides ITSELF
#    (its private /opt/BESClient libraries) - those must not become Requires,
#    since no distro package provides them.
mapfile -t ELVES < <(collect_elf_files "$WORK/root")
[ "${#ELVES[@]}" -gt 0 ] || { echo "no ELF binaries found in $BESRPM" >&2; exit 1; }

SHIPPED_SONAMES="$WORK/shipped"
: > "$SHIPPED_SONAMES"
for elf in "${ELVES[@]}"; do
  # a shared library provides its SONAME if set, else its basename
  soname="$(readelf -d "$elf" 2>/dev/null | awk -F'[][]' '/SONAME/ {print $2; exit}')"
  [ -n "$soname" ] && echo "$soname" >> "$SHIPPED_SONAMES"
  case "$(basename "$elf")" in *.so*) basename "$elf" >> "$SHIPPED_SONAMES" ;; esac
done

# 3. compute soname Requires from each binary's NEEDED entries.
#    64-bit ELF sonames get the ()(64bit) marker rpm uses for its
#    virtual-provides namespace; 32-bit ones are bare.
REQFILE="$WORK/requires"
: > "$REQFILE"
for elf in "${ELVES[@]}"; do
  if elf_is_gui "$elf"; then
    echo "  note: skipped $(basename "$elf") (GUI binary, excluded from headless dep set)" >&2
    continue
  fi
  if readelf -h "$elf" 2>/dev/null | grep -q 'Class:.*ELF64'; then
    SUFFIX="()(64bit)"
  else
    SUFFIX=""
  fi
  readelf -d "$elf" 2>/dev/null | awk -F'[][]' '/NEEDED/ {print $2}' | while read -r lib; do
    # the dynamic loader is always provided by the installed glibc
    case "$lib" in ld-*|ld.so*|ld64*) continue ;; esac
    # an unversioned soname (bare *.so, e.g. the rpm4stub plugins' libbfrpm.so)
    #  is a private/dlopen-style library no distro package provides - skip it.
    #  Real public libraries always carry a version suffix (libfoo.so.N).
    case "$lib" in
      *.so) echo "  note: skipped soname $lib from $(basename "$elf") (unversioned - private library)" >&2; continue ;;
    esac
    # skip sonames the vendor package ships itself (private BESLib etc.)
    grep -qx "$lib" "$SHIPPED_SONAMES" && continue
    echo "$lib$SUFFIX" >> "$REQFILE"
  done
done
mapfile -t CANDIDATES < <(sort -u "$REQFILE")
[ "${#CANDIDATES[@]}" -gt 0 ] || { echo "no library requirements computed - unexpected" >&2; exit 1; }

# safety net: drop any capability nothing provides (checked against the
#  installed rpm database first - instant - with a repo query fallback), so
#  the companion can never be rendered uninstallable by a stray soname.
REQUIRES=()
for req in "${CANDIDATES[@]}"; do
  if verify_rpm_capability "$req"; then
    REQUIRES+=("$req")
  else
    echo "  note: dropped $req (nothing provides it on this box)" >&2
  fi
done
[ "${#REQUIRES[@]}" -gt 0 ] || { echo "all requirements were dropped by verification - unexpected" >&2; exit 1; }
echo "computed Requires:" >&2
printf '  %s\n' "${REQUIRES[@]}" >&2

# 4. the setup payload: config generation + portable start shim
mkdir -p "$WORK/SOURCES"
install -m 755 "$SETUP_SRC" "$WORK/SOURCES/besclient-setup"

# 5. generate the spec and build
SPEC="$WORK/besagent-bootstrap.spec"
{
  cat <<EOF
Name: besagent-bootstrap
Version: $BESVER
Release: 1
Summary: Dependency + configuration + startup companion for $BESNAME
License: MIT
AutoReqProv: no
Requires: $BESNAME >= $BESVER
EOF
  printf 'Requires: %s\n' "${REQUIRES[@]}"
  cat <<'EOF'

%description
Declares the shared-library dependencies the BESAgent package omits (computed
automatically from its binaries as soname requires), generates besclient.config
from a staged /etc/opt/BESClient/clientsettings.cfg, and starts the client even
where no init system is available (containers). Install alongside BESAgent.

%install
mkdir -p %{buildroot}/usr/sbin
install -m 755 %{_sourcedir}/besclient-setup %{buildroot}/usr/sbin/besclient-setup

%files
/usr/sbin/besclient-setup

%post
# never fail the package install over a start/config hiccup
/usr/sbin/besclient-setup || :
EOF
} > "$SPEC"

# Force a gzip payload: modern build hosts (EL9, Fedora) default to zstd, which
#  rpm < 4.14.2 cannot unpack (e.g. openSUSE Leap 15.0 has rpm 4.14.1 and fails
#  mid-transaction with "cpio: Bad magic", after the vendor rpm is already in).
#  gzip is readable by every rpm version the vendor packages target, and the
#  payload here is a few KB, so the compression ratio does not matter.
rpmbuild --define "_topdir $WORK/rpmbuild" --define "_sourcedir $WORK/SOURCES" \
  --define "_binary_payload w9.gzdio" \
  --quiet -bb "$SPEC"

mkdir -p "$OUTDIR"
BUILT="$(find "$WORK/rpmbuild/RPMS" -name 'besagent-bootstrap-*.rpm' | head -n1)"
[ -n "$BUILT" ] || { echo "rpmbuild produced no package" >&2; exit 1; }
cp "$BUILT" "$OUTDIR/"
echo "built: $OUTDIR/$(basename "$BUILT")"
