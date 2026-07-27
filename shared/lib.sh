# lib.sh - helpers shared by the deb/ and rpm/ package generators.
#  Source this file from bash, don't execute it:
#    SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
#    . "$SCRIPTDIR/../shared/lib.sh"

# print every ELF file under directory $1, one per line
collect_elf_files() {
  find "$1" -type f | while read -r f; do
    file -b "$f" | grep -q ELF && printf '%s\n' "$f"
  done
}

# return 0 if ELF $1 is an X11 GUI binary (links libX11). A headless client
#  does not need the X11 dependency chain, so generators skip these. Detected
#  structurally from the NEEDED entries (catches lowercase-named GUI binaries
#  like xqna as well as XBESClientUI/XOpenUI); falls back to BigFix's leading
#  capital-X naming convention when no binutils tool is available.
elf_is_gui() {
  if command -v objdump >/dev/null 2>&1; then
    objdump -p "$1" 2>/dev/null | grep -q 'NEEDED.*libX11\.so'
  elif command -v readelf >/dev/null 2>&1; then
    readelf -d "$1" 2>/dev/null | grep -q 'NEEDED.*libX11\.so'
  else
    case "$(basename "$1")" in X*) return 0 ;; *) return 1 ;; esac
  fi
}

# de-duplicate a comma-separated deb Depends fragment ($1) by package name,
#  keeping the first (version-constrained) entry of each
dedupe_deb_depends() {
  printf '%s' "$1" | tr ',' '\n' | sed 's/^ *//;s/ *$//' | awk '
    NF { name=$1; if (!seen[name]++) out = out (out ? ", " : "") $0 } END { print out }'
}

# compute a deb Depends fragment for the ELF files under extracted vendor
#  root $2, using scratch dir $1 for dpkg-shlibdeps (which wants a minimal
#  debian/ tree); $3 is the package architecture. Prints the de-duplicated
#  fragment on stdout, per-ELF skip notes on stderr.
#
#  dpkg-shlibdeps derives `package (>= version)` from each binary's NEEDED
#  entries - the same tool a correct package build would use, so nothing is
#  hardcoded. --ignore-missing-info downgrades a *found* library with no
#  shlibs/symbols info (e.g. the client's own private BESLib) to a warning;
#  a library missing from the build box entirely is still a hard error, so
#  binaries that don't fully resolve are skipped rather than aborting.
compute_deb_shlibdeps() {
  local work="$1" root="$2" arch="$3" raw="" out dep elf
  mkdir -p "$work/debian"
  printf 'Source: x\nPackage: x\nArchitecture: %s\n' "$arch" > "$work/debian/control"
  while read -r elf; do
    if elf_is_gui "$elf"; then
      echo "  note: skipped $(basename "$elf") (GUI binary, excluded from headless dep set)" >&2
      continue
    fi
    if out="$(cd "$work" && dpkg-shlibdeps -O --ignore-missing-info "$elf" 2>>"$work/shlibdeps.log")"; then
      dep="${out#shlibs:Depends=}"
      [ -n "$dep" ] && raw="$raw, $dep"
    else
      echo "  note: skipped $(basename "$elf") (unresolved libraries on this box)" >&2
    fi
  done < <(collect_elf_files "$root")
  dedupe_deb_depends "${raw#, }"
}

# return 0 if rpm capability $1 (e.g. "libstdc++.so.6()(64bit)") is provided
#  by some package. Checks the INSTALLED rpm database first (instant, offline;
#  the build box is required to have the runtime libraries installed anyway),
#  falling back to a repo query only for capabilities not installed locally.
#  When nothing can verify, keep the capability (return 0) rather than drop it.
verify_rpm_capability() {
  rpm -q --whatprovides "$1" >/dev/null 2>&1 && return 0
  if command -v dnf >/dev/null 2>&1; then
    [ -n "$(dnf -q repoquery --whatprovides "$1" 2>/dev/null | head -n1)" ] && return 0
    return 1
  fi
  return 0
}
