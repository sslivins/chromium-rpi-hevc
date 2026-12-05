# Upstream source pinning

This repo's build is **fully pinned** to a single Chromium upstream
version: `1:156.0.8078.129-1~deb13u1+rpt1`. This is a point-release rebase
from `156.0.8078.79-1~deb13u1+rpt1` (CVE fixes), skipping RPi's `.108`
and `.114`. RPi-Distro added `disable/ntp-dummy-module.patch`, an
`override_dh_install: dh_install -X.so.TOC` target and an
`enable_mojom_message_id_scrambling` define that only applies to
component builds (armhf), so `build/cli.sh` needed no change. All local
HEVC patches re-applied with zero fuzz and zero offset.

156.0.8078.79 replaced Debian's GN-level `pre-gen.patch` with a
`deb_pre_gen.py add-ninja-hooks` step that runs after `gn gen` in
`override_dh_auto_build-arch` and rewrites `toolchain.ninja` to use the
pre-generated outputs (devtools Node scripts, bindgen). `build/cli.sh`
configure now copies every recipe line before the first `ninja` from that
target (marker v3), not only the `gn gen` line, so the fast build gets the
hooks too. The 154 rebase introduced copying upstream's `gn` bootstrap
prerequisites (154 builds `./out/Release/gn` instead of using a system
`gn`), and the 156.73 rebase added `_reset_configure_state` because
upstream's system-TypeScript setup in `override_dh_auto_configure` is not
idempotent; both still hold.

The five 1080p HEVC fixture checks on Pi 5 (8-bit, 10-bit, HDR-coded, and
weighted-prediction 8-bit/10-bit) all passed on this build, both as a raw
`out/Release/chrome` binary and via the installed Debian packages on
Pi100, with hardware V4L2 decode confirmed (`/dev/video19` and its media
node held open, no software-fallback log hits). This does **not** establish
interactive GeForce NOW gameplay, 4K decoding, or HDR display output. See
the binary release notes for packaged-artifact verification and release
status.

The keyboard fix is deliberately narrower than "no keyboard attached":
`wl_keyboard.enter` followed by `modifiers` can arrive without an initial
keymap when joining an existing Sway session. Patch `0023` returns
`EF_NONE` instead of dereferencing a null `xkb_state`; a later valid keymap
restores normal modifier processing. Its existing-fixture regression tests
cover missing and invalid keymaps, a late keymap, depressed/latched/locked
modifiers, and preservation of valid state after an invalid replacement.

This document explains how the pin works, why it exists, and how to
move it forward when the time comes.

## What is pinned

Four independently-drifting inputs feed our build. All four are
locked.

| Input | What it is | Where the pin lives |
|---|---|---|
| Chromium source (`*.orig.tar.xz`, ~920 MiB) | Google's chromium tarball as repackaged by RPi-Distro | This repo's GitHub Release `upstream-source-156.0.8078.129-1-deb13u1-rpt1`, with SHA256 in `build/cli.sh` |
| Chromium pre-gen source (`*.orig-pre-gen.tar.xz`, ~15 MB) | Second orig component introduced by the 151.x `.dsc` and still present in 152.x (multi-tarball Debian format 3.0 quilt); holds pre-generated files not in the main orig tarball | Same release, same SHA256 enforcement |
| RPi debian/ overlay (`*.debian.tar.xz`, ~560 KB) | RPi-Distro's `debian/` packaging directory: `debian/rules`, ~100 packaging patches, etc. | Same release, same SHA256 enforcement |
| Base Docker image | `debian:trixie` userland | Multi-arch manifest digest in `build/Dockerfile`'s `FROM` line |

Note: the 147.x pin only had three components (orig + debian + dsc).
The `orig-pre-gen` tarball is new to the 151.x `.dsc` — discovered the
hard way when `dpkg-source -x` failed with `cannot fstat file
./chromium_151.0.7922.173.orig-pre-gen.tar.xz: No such file or
directory` because it wasn't in our first cut of the vendored release.

The build dependency packages (`apt-get build-dep chromium`) are
**not** pinned individually — they're whatever's current in the RPi
archive when the Docker image is built. In practice these drift slowly
and are backwards-compatible. If we ever need to pin them too, the
right move is to snapshot the resolved package list at image-build
time and check it in.

## Why pin

Without a pin, `apt-get source chromium` returns whatever version
the RPi archive currently advertises. That version moves whenever
RPi-Distro releases a security update, which has happened multiple
times in the lifetime of these patches. When upstream moves, our
patches no longer apply cleanly — silent build break.

Pinning means:

1. Anyone who clones this repo at a given tag and runs the build
   gets the exact same bytes we got, regardless of how much time has
   passed since the tag was cut.
2. SHA256 verification means a corrupted download or a compromised
   mirror is detected and aborts the build, rather than producing a
   silently-wrong binary.
3. We can reason about "the patches apply" independent of "the
   archive still has this version".

## How the pin works

`build/cli.sh` `_cmd_fetch` STAGE 1:

1. Constructs the four filenames from `CHROMIUM_VERSION_FULL` and
   `CHROMIUM_VERSION_UPSTREAM`.
2. Downloads each from `${UPSTREAM_RELEASE_URL}/<filename>` (defaults
   to this repo's release; can be overridden by setting
   `UPSTREAM_RELEASE_URL` in the environment, useful for forks or
   air-gapped mirrors).
3. SHA256-verifies each against constants compiled into `cli.sh`.
4. Aborts if any checksum mismatches.
5. Runs `dpkg-source -x <dsc>` to extract.

`build/Dockerfile` `FROM` line uses
`debian:trixie@sha256:<digest>`, which freezes the base image
contents.

## Bumping to a new chromium version

When a new RPi `+rptN` chromium release is published and we want to
re-base our patches onto it:

0. **Triage the packaging delta** before anything else, and paste the
   result into the `upstream-update` issue:

   ```bash
   scripts/upstream-delta.sh --markdown 156.0.8078.79-1~deb13u1+rpt1 156.0.8078.129-1~deb13u1+rpt1
   ```

   The last line, `touches cli.sh dependencies: yes|no|manual`, tells
   you whether the `debian/rules` recipes `cli.sh` copies (configure,
   the pre-`ninja` part of `override_dh_auto_build-arch`) changed. `yes`
   or `manual` means read the highlighted diff and port it into
   `cli.sh` (bump the marker version). The tool does not yet see
   `ifeq` guards around a watched target or exec-bit-only changes, so
   read the diff when in doubt.
1. **Rebase the patches.** On a build VM, fetch the new source via
   `apt-get source chromium=<new-version>`, copy the new `debian/`
   tree into our quilt environment, and try to apply each of our
   patches in order with quilt's zero-fuzz checks, not only
   `git apply --check`. Fix conflicts manually (patch hunk offsets
   shift; sometimes upstream changes break a patch entirely).

   **Cut the port branch from `main`, and verify it.** The 152 port
   branch was cut from a stale base and silently lost two patches
   (`0020-rpi-advertise-stateless-hevc`,
   `0021-hevc-10bit-external-sampler-sand-rec601`), which cost a full
   rebuild to rediscover. The build succeeds and HEVC simply is not
   advertised. Before building, confirm the only patch differences are
   ones you intended:

   ```bash
   git diff --stat origin/main..HEAD -- patches
   ```

   Also check for number collisions — a new patch reusing an existing
   number silently displaces the original in the quilt series.
2. **Iterate locally** until a full build produces a .deb and the
   binary plays HEVC correctly on a Pi. `cli.sh debs` STAGE 7 fails the
   build if the .deb does not contain the binary just compiled; do not
   bypass it, since that check exists because a stale binary shipped
   once.
3. **Vendor and publish the new source files, and write the pins.** The
   helper reads the `.dsc` instead of assuming a fixed component list,
   downloads every declared source artifact, verifies RPi-Distro's
   SHA256s, publishes the pinned-source release, and (with
   `--write-pins`) rewrites the `build/cli.sh` version/URL/SHA256
   constants and `CHROMIUM_BUILD_DEPS_VERSION` in `build/Dockerfile`.
   `--publish` checks `gh` auth *before* the ~1 GB download:

   ```bash
   gh auth token | ssh <vm> 'read -r GH_TOKEN; export GH_TOKEN; cd ~/chromium-rpi-hevc &&
     scripts/vendor-upstream-source.sh --publish --write-pins 156.0.8078.79-1~deb13u1+rpt1'
   ```

   If the `.dsc`'s component list changes, `_cmd_fetch` and the pin
   constants need a manual edit (the helper refuses unknown shapes).
4. **Update the `debian:trixie` manifest digest** in `build/Dockerfile`
   if the base image has rolled.
5. **Build, validate and publish, in this order.** One fresh build
   root per version (e.g. `~/chromium154-57`). `vm.sh` runs on the
   laptop, `vm-run.sh` on the VM, and `pi-validate.sh` on the laptop:

   ```bash
   # laptop: bring the VM up (adds this IP to the NSG only if missing)
   scripts/vm.sh up                 # on the MS VPN: scripts/vm.sh up --cidr P/N (never /0 or *)
   # VM:
   scripts/vm-run.sh ~/chromium154-57 fetch
   scripts/vm-run.sh ~/chromium154-57 patch             # strict zero-fuzz
   scripts/vm-run.sh --detach ~/chromium154-57 fast     # prints `run: RUN`; ~90 min cold
   # laptop: wait for it, using the id --detach printed
   scripts/vm.sh wait --run RUN '~/chromium154-57'
   # VM: raw-binary tarball; note the `build id:` it logs (smoke id)
   scripts/vm-run.sh ~/chromium154-57 smoke-tarball
   # laptop: copy the tarball over, then the first five-clip run
   scripts/pi-validate.sh --smoke chromium-<ver>-smoketest.tar.gz --build-id <smoke id>
   # VM: package (relinks, so the STAGE 7 Build ID differs from the smoke id)
   CHROMIUM_DEBS_CONFIRM=1 scripts/vm-run.sh --detach ~/chromium154-57 debs
   # laptop:
   scripts/vm.sh wait --run RUN2 '~/chromium154-57'   # STAGE 6/7 must say ok
   # laptop: copy the 4 debs over, then the second five-clip run
   scripts/pi-validate.sh --debs <dir with exactly the 4 debs> --build-id <STAGE 7 id>
   # VM: publish (try --dry-run first)
   scripts/publish-release.sh --notes-file notes.md ~/chromium154-57
   # laptop: the published release itself, sha256-verified
   scripts/pi-validate.sh --tag chromium-<ver>-rptN-hevcM --build-id <STAGE 7 id>
   # clean up: delete the smoke tarball from the VM out/ and the laptop, then
   scripts/vm.sh down
   ```

   **`vm.sh wait`** exits with the build's own rc (3 lost, 4 unknown
   run, 5 gave up). The run record is in `ROOT/.vm-run/RUN/` (log, rc).
   The run id is fixed at launch, so a later launch never rebinds a
   waiter.

   **`vm.sh down`** refuses while a build runs on the VM (`--force`
   skips only that check), puts the NSG back to what `up` saved (drift
   is reported, never overwritten) and deallocates. Confirm
   `VM deallocated` and that `AllowSSHFromMe` is
   `67.182.129.53/32, 131.107.0.0/16`.

   **`vm-run.sh`** builds/tags the image by build-deps version,
   bind-mounts this checkout's `build/cli.sh` (no image rebuild for
   script changes), and refuses a second container on the same root.
   `cli.sh` also holds a `flock` on the source tree: two concurrent
   `debs` runs on one tree (2026-09-21) raced on ninja's `.rsp` files
   and failed with `FileNotFoundError: ...lib.rsp` in
   `rustc_wrapper.py`.

   **`pi-validate.sh`** takes the password from `PI_PASSWORD` in the
   environment, never argv (see the script header for the PowerShell
   wrapper). The smoke and debs runs are separate five-clip acceptance
   runs, each checked against its own Build ID. Each run gets a run id
   `YYYYMMDDTHHMMSSZ-xxxx`, and its files land in
   `$CRH_STATE_DIR/pi-validate/RUN/` (`pi-validate.log`, `report.json`,
   `evidence.json`, `codecs.txt`, `holder.log`). A reused, non-empty
   `--out` is refused. `RESULT: GOOD` (exit 0) is printed last, only
   after the Pi confirms teardown. It requires 5/5 PASS,
   `software_fallback_hits` 0 and `/dev/video19` on every clip, and a
   Build ID match for both the deb and the installed binary. Exit 1
   means broken or refused (wrong Build ID, bad metadata). Exit 2 means
   it couldn't test (busy, no space, unreachable, or teardown failed).
   A smoke run that doesn't fit next to the installed package is
   reported as PENDING (not a pass). Free space on the Pi and rerun it.

   **Pi cleanup** is automatic. On exit, including Ctrl-C or a killed
   laptop, the Pi holder stops the validator, restarts
   agora-player/agora-watchdog, deletes the apt caches the install
   regenerated, removes `/var/tmp/crh-validate/RUN` and releases the
   lock. If the units don't come back, the run exits nonzero with
   `TEARDOWN FAILED`. If a holder died hard, the next run takes over its
   stale lock. A live lock is never broken except with `--break-lock`.
   To inspect: `ssh agora@192.168.1.100 bash /var/tmp/crh-validate/<RUN>/harness/pi-validate-remote.sh status`.

   **`publish-release.sh`** derives the tag, requires a pushed HEAD and
   appends the sha256 block `fetch_release.py` verifies against.
6. **Update this document** with the new pinned version.

## Release versioning

Build release tags identify both the exact RPi-Distro base and our local
patchset revision:

```text
chromium-<chromium-version>-<debian-revision>-rpt<revision>-hevc<revision>
```

For example, the first local build based on
`153.0.8010.47-2~deb13u1+rpt1` is:

```text
chromium-153.0.8010.47-2-rpt1-hevc1
```

Increment `hevcN` for a local-only patch or packaging rebuild. Reset it to
`hevc1` whenever the RPi-Distro base changes, including an `rpt` revision.
Pinned-source releases use the exact Debian base too, for example
`upstream-source-153.0.8010.47-2-deb13u1-rpt1`; this prevents a later
`rpt2` source release from overwriting the `rpt1` artifacts.

## Verifying the pin manually

### Reusing a previous build safely

Keep the old source/output tree intact. Extract the new pin into a separate
build root, apply the complete patch series there, then copy the old
`out/Release` and reuse the existing compiler cache and toolchain image.
Do not run `fetch` against the old build root: source discovery accepts an
already-extracted tree and is not a version check.

For source timestamp reuse, compare contents rather than dates: restore the
old mtime only for byte-identical files, and mark changed/new files newer than
the retained outputs. Upstream archive mtimes can predate the previous build.
For example, the `.82` network-isolation Mojom input was dated September 2
while the retained `.75` generated header was dated September 5. Keeping that
mtime incorrectly reused a header missing `kSharedWorkerSameSiteCookiesNone`.
Do not fix this by editing generated headers or dropping the compiler cache.

GN can still schedule tens of thousands of actions across a version change;
report the actual action count and ccache hit rate, not an assumed tiny
incremental rebuild. Validate the raw binary before running `debs`, and build
all packaging targets before shipping their outputs.

### Checksums

```bash
# Inside the build container after STAGE 1, you should see:
#   ok: chromium_153.0.8010.47.orig.tar.xz (d7b52d13...)
#   ok: chromium_153.0.8010.47.orig-pre-gen.tar.xz (bdfb320a...)
#   ok: chromium_153.0.8010.47-2~deb13u1+rpt1.debian.tar.xz (16bca097...)
#   ok: chromium_153.0.8010.47-2~deb13u1+rpt1.dsc (889f8b8c...)
sha256sum /build/src/chromium_*.{orig.tar.xz,orig-pre-gen.tar.xz,debian.tar.xz,dsc}
```

The three archive SHA256s also appear in the `Checksums-Sha256:` block
of the `.dsc` file — they are RPi-Distro's own checksums, which we
recorded but did not generate. The `.dsc` itself is hashed separately.

## Independent provenance check

The RPi-Distro `debian/` overlay (`*.debian.tar.xz`) is
content-equivalent to the matching tag in the
[RPi-Distro/chromium](https://github.com/RPi-Distro/chromium) repo,
named `pios/1%<upstream-version>-1_deb13u1+rptN`. If our release is
ever lost, that tag is an independent record of what we
patched against. Compare the extracted `debian/` content; recreating a
tarball need not reproduce its original byte-level SHA256. This was verified for the
147 pin (tag `pios/1%147.0.7727.116-1_deb13u1+rpt1`, commit
`c5a65d9`); the equivalent 152 tag has not been byte-verified.

The upstream chromium tarball (`*.orig.tar.xz`) is a repackage of
Google's upstream chromium release. Google's own snapshots are at
`https://commondatastorage.googleapis.com/chromium-browser-official/chromium-<version>.tar.xz`
or similar paths, but RPi sometimes runs `xz -e` re-compression which
changes the SHA256. Treat our release as the authoritative copy.
