# bigfix_installers

Content for making installing the BigFix (BESAgent) client easier on all platforms.

The official BigFix client packages (`.deb` / `.rpm` / `.pkg`) have a number of
gaps that make automated, cross-distro installation harder than it should be:
they do not declare their shared-library dependencies (so an install can
"succeed" while leaving a client that cannot run), they provide no supported
way to seed client configuration at install time, and the `.rpm` has no start
path at all on hosts without systemd (containers, minimal images, CI).

This repo builds **companion packages** that fix those gaps **without modifying
the vendor packages** — their signatures and support status are untouched.
Install the companion alongside the vendor package and the package manager does
the rest.

Each gap is tracked upstream in
[bigfix_installers#1](https://github.com/jgstew/bigfix_installers/issues/1),
where the packages ideally get fixed at the source. Until then, this tooling is
the practical workaround, and complements
[`install_bigfix.sh`](https://github.com/jgstew/tools/blob/master/bash/install_bigfix.sh).

## Contents

| Path | What it does |
| --- | --- |
| [`deb/make_besagent_bootstrap.sh`](deb/make_besagent_bootstrap.sh) | Builds the full **deb** companion: computed library Depends + config drop-in + start shim. |
| [`rpm/make_besagent_bootstrap.sh`](rpm/make_besagent_bootstrap.sh) | Builds the full **rpm** companion: computed soname Requires + config drop-in + start shim. |
| [`deb/make_besagent_deps.sh`](deb/make_besagent_deps.sh) | Minimal variant: a deb metapackage declaring only the missing library dependencies. |
| [`shared/besclient-setup`](shared/besclient-setup) | Source of the `/usr/sbin/besclient-setup` payload both companions ship (single source of truth). |
| [`shared/lib.sh`](shared/lib.sh) | Helpers shared by the generators (ELF discovery, GUI detection, dep computation/verification). |
| [`tests/test_bootstrap_e2e.sh`](tests/test_bootstrap_e2e.sh) | End-to-end Docker tests: build each companion, install on a fresh minimal target, assert it works. |

> **Note:** the generators must be run from a checkout of this repo — they
> source `shared/` at build time.

## What the companion packages fix

### 1. Undeclared shared-library dependencies

The vendor `.deb` declares only `Depends: libc6`; the vendor `.rpm` declares no
library sonames at all (`rpm -qp --requires` lists only `/bin/sh`). On minimal
images the client then fails at runtime:

```
/opt/BESClient/bin/BESClient: error while loading shared libraries:
  libstdc++.so.6: cannot open shared object file: No such file or directory
```

The companions declare the real dependencies, **computed automatically from the
vendor binaries** — nothing is hardcoded, so this adapts across agent versions:

- **deb:** [`dpkg-shlibdeps`](https://manpages.debian.org/dpkg-shlibdeps) maps
  each binary's NEEDED sonames to `package (>= version)` entries — the same
  tool a correct package build would use.
- **rpm:** RPM has soname *virtual provides*, so no soname→package mapping is
  needed at all. `readelf` extracts the NEEDED entries and the companion emits
  them directly as `Requires: libstdc++.so.6()(64bit)` — dnf/yum/zypper resolve
  them to whatever package provides that soname on the distro.

Both exclude the X11 GUI binaries (`XBESClientUI`, `XOpenUI`, `xqna` — detected
structurally by their libX11 linkage) so headless servers don't pull in the X11
stack, and the rpm side also filters the vendor's private/dlopen'd libraries
(`libbfrpm*.so`) that no distro package provides.

Verified output (BESAgent 11.0.6.137):

```console
# deb companion
Depends: besagent (>= 11.0.6.137), libapt-pkg6.0 (>= 1.9~), libc6 (>= 2.14),
         libgcc-s1 (>= 3.0), libstdc++6 (>= 5.2)

# rpm companion
Requires: BESAgent >= 11.0.6.137, libacl.so.1()(64bit), libc.so.6()(64bit),
          libdbus-1.so.3()(64bit), libdl.so.2()(64bit), libgcc_s.so.1()(64bit),
          libm.so.6()(64bit), libpthread.so.0()(64bit), librt.so.1()(64bit),
          libstdc++.so.6()(64bit)
```

### 2. Configuration discovered nearby (like the macOS/Windows installers)

There is no supported way to seed client settings at install time on Linux.
The companions ship `/usr/sbin/besclient-setup` (run from postinst / `%post`,
safe to re-run) which discovers configuration **next to the installer**, the
same way the macOS and Windows BigFix installers look for a `clientsettings.cfg`
beside the installer file:

1. an existing **`besclient.config`** in the directory containing the companion
   package file, then in the invoking working directory → installed as-is
2. else a **`clientsettings.cfg`** (plain KEY=VALUE) in those same locations →
   `/var/opt/BESClient/besclient.config` is generated from it

Package managers run maintainer scripts from `/` and don't pass the package
path, so both locations are recovered from `/proc` process ancestry: the
apt/dpkg/dnf ancestor's command line names the package file, and its cwd is the
invoking working directory.

The masthead still goes to the vendor's expected location:
`/etc/opt/BESClient/actionsite.afxm`.

### 3. Startup without systemd (containers, minimal images)

The vendor `.rpm` ships only a systemd unit; in containers this yields
`System has not been booted with systemd as init system (PID 1). Can't operate.`
and the client never starts. `besclient-setup` starts the client via systemd
*when it is actually running as init*, else the SysV `init.d` script, else it
launches `/opt/BESClient/bin/BESClient` directly. If configuration was just
generated and the vendor scripts had already started an unconfigured client,
it is restarted so the settings apply. Set `StartBigFix=false` in the
environment to skip the start step.

## Usage

```bash
# --- build (on a container/host matching the target architecture, with the
# --- client's runtime libraries installed) ---

# deb (needs: dpkg-dev, file)
deb/make_besagent_bootstrap.sh downloads/BESAgent-11.0.6.137-ubuntu18.amd64.deb dist

# rpm (needs: rpm-build, binutils, file, cpio)
rpm/make_besagent_bootstrap.sh downloads/BESAgent-11.0.6.137-rhe7.x86_64.rpm dist

# --- install on the target ---

# put clientsettings.cfg (or a full besclient.config) NEXT TO the companion
# package; the masthead goes to the vendor's expected location
ls
#   BESAgent-11.0.6.137-ubuntu18.amd64.deb
#   besagent-bootstrap_11.0.6.137_amd64.deb
#   clientsettings.cfg
mkdir -p /etc/opt/BESClient
cp masthead.afxm /etc/opt/BESClient/actionsite.afxm

# deb target
apt-get install ./BESAgent-11.0.6.137-ubuntu18.amd64.deb \
                ./besagent-bootstrap_11.0.6.137_amd64.deb

# rpm target
dnf install ./BESAgent-11.0.6.137-rhe7.x86_64.rpm \
            ./besagent-bootstrap-11.0.6.137-1.x86_64.rpm
```

On install, the package manager pulls the declared libraries, then
`besclient-setup` reports:

```
besclient-setup: generated /var/opt/BESClient/besclient.config from /work/clientsettings.cfg
besclient-setup: starting /opt/BESClient/bin/BESClient directly (no working service manager)
```

## Tests

```bash
bash tests/test_bootstrap_e2e.sh
```

Runs six Docker checks (amd64; emulated on other hosts) as three parallel
chains: **deb** (build the companions + assert the computed Depends → install
vendor+companion on a fresh `debian:12` target), **rpm** (build from the `rhe7`
vendor rpm + assert the soname Requires → install on a fresh `almalinux:9.9`
target) and **sle** (the same from the `sle12` vendor rpm → install on a fresh
`opensuse/leap:15.0` target with zypper). The rpm builds also assert the
companion's payload is not zstd: rpm < 4.14.2, such as Leap 15.0's, can't unpack
zstd, so the generator forces gzip. Neither rpm target has systemd, so both
exercise the direct-launch shim. Each target install asserts:
`besclient.config` generated from the staged cfg, `ldd` reports no missing
libraries, and the client started and wrote its log. Output streams live to the
terminal (prefixed `[test-name]`) and to per-test files in `logs/`; containers
are named `e2e-<test>` for `docker ps` / `docker logs -f`. Vendor packages are
cached in `downloads/`, companion output goes to `dist/` (all gitignored).
`URLVERSION=<ver>` overrides the agent version under test.

Note: the tests use a dummy masthead, so the client starts, logs, then exits
with `NotASignedMessage` — with a real deployment masthead it keeps running.

## Notes and limitations

- **Architecture:** build on (or matching) the target architecture, with the
  client's runtime libraries installed on the build box.
- **Companion is version-locked:** the companion's version and `>=` dependency
  track the vendor package it was generated from; regenerate per agent release.
- **GUI:** X11-linked binaries are excluded, so headless installs never pull
  the X11 stack. GUI deployments would need those libraries separately.
- **Package name normalization:** dpkg registers the vendor package as
  lowercase `besagent`; the deb companion depends on that name.

## Roadmap

- `pkg/`: macOS/Solaris equivalents if gaps surface there (the macOS `.pkg`
  already handles config + startup itself — it is the model the companions
  replicate).
- Upstream: the real fix is for the vendor packages to do all of this
  themselves — tracked in
  [bigfix_installers#1](https://github.com/jgstew/bigfix_installers/issues/1).

## Related

- https://github.com/rustymyers/BigFix-Agent-Pkg-Customizer
- https://github.com/jgstew/bigfix_installers/issues/1
- https://github.com/jgstew/tools/issues/39 (predecessor issue, closed → migrated to #1)
- https://github.com/jgstew/tools/blob/master/bash/install_bigfix.sh
- https://github.com/bigfix/bfdocker
- https://github.com/jgstew/tools/blob/master/Python/bigfix_client_msi_clientsettings.py
