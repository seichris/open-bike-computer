# Firmware build caching

Keep using `python3 tools/build_firmware.py <environment>` from `esp32/`.
There is no cache setup command and no change to the upload workflow.

## What is reused

The pinned host runtime is shared at
`~/Library/Caches/OpenBikeComputer/firmware-runtime` on macOS. Verified compiled
core transport entries are shared at
`~/Library/Caches/OpenBikeComputer/firmware-builds`. Linux uses
`$XDG_CACHE_HOME/open-bike-computer/` or `~/.cache/open-bike-computer/`.
`OPEN_BIKE_FIRMWARE_BUILD_CACHE` selects an absolute isolated build-cache root,
primarily for CI and qualification; unsafe paths are rejected.

The same shared build-cache root keeps pinned download archives by SHA-256.
Each receiving worktree verifies the pinned size, digest, owner and permissions,
then copies the archive into its private download store without network access.
The shared payload is immutable and atomically published; APFS file clones
avoid duplicating unchanged archive bytes on this Mac.

Shared core lookup covers the exact environment, host runtime, PlatformIO
configuration, platform/package pins, declared component/partition inputs,
and the core-producing tools. Generated SDK sidecars and the complete original
archive are hashed and checked before restoration. Files, modes, owners, links,
archive inventory and manifest identities receive the same checks as private
core entries. Publication is atomic and serialized per environment. A dirty
build may consume an entry but cannot publish one. Corrupt shared entries stop
the build; they are never silently used or overwritten.

The custom SDK export retains ESP-IDF's complete generated `sections.ld` beside
its matching `sdkconfig.h` and archives. Recursive Arduino builds copy that
script unchanged into their linker search path; they must not reconstruct it
from the stock SDK's layout. External-BSS configurations reject scripts missing
either boundary. The transform and prebuild sources already participate in the
core key, and the exported script is covered by the package-tree attestation
and normal private/shared core transport.

The receiving worktree restores its own mutable tools and packages. Absolute
symlinks are rebased by the existing archive extractor; UTF-8 launchers and
configuration referring to the producer are rebased to the receiving project.
Compiled binaries remain byte-exact. The derived tree is independently
attested and published as an immutable private entry before PlatformIO runs.
The producer need not remain on disk. Shared cache entries are trusted local
build outputs, not remotely signed releases or substitutes for the pinned
runtime trust contract.
Shared core transport is gzip compressed to bound storage and CI transfer cost;
its compressed digest and original member inventory are both verified.
Local builds and relocated imports keep uncompressed private archives.
With `OPEN_BIKE_FIRMWARE_EPHEMERAL=1`, a same-path import instead copies the
verified compressed archive into a separate sealed private entry after
checking the hydrated outputs and input key. CI reads members in file order.
Within one build, identical archive bytes for the same project, environment
and key reuse the fully checked member inventory. Each validation still hashes
the archive and verifies the manifest, permissions and sidecars. No inventory
is trusted across processes or builds.
Publishing the transport copy is best-effort with respect to disk space. The
private entry is written only after its size was checked against the free
space below the cache root (`FIRMWARE_CORE_CACHE schema=1 status=publishing
… archiveBytes=… freeBytes=…`), but the gzip copy that follows is not
reserved: when its write fails with `ENOSPC` or `EDQUOT`, the build keeps its
attested private entry and firmware, prints `FIRMWARE_SHARED_CORE_CACHE
schema=1 status=skipped reason=enospc environment=… archiveBytes=…
freeBytes=…`, records `"sharedCoreTransport": "skipped"` in the build manifest
(`"published"` or `"present"` otherwise), and the next clean build of the same
core input key publishes the copy from the private entry. Until then other
worktrees and CI runners miss and build cold; `pack` on `main` still fails when
the transport is missing, so a skipped copy never looks published.

Compiler objects stay private to the worktree and profile. Their namespace
uses the exact core input key rather than the entire application Git identity.
SCons still fingerprints source files, included headers, and effective compiler
commands. Git SHA and commit timestamp are included only in
`firmware_metadata.cpp`, through a generated header with an explicit dependency.
Changing a commit therefore recompiles metadata and changed sources while
allowing unchanged libraries to be restored. Raw unverified builds retain
their previous global identity flags. Version, board/profile, and configuration
changes still affect normal compiler input identities.
LVGL's macro-expanded `LV_CONF_PATH` include is an explicit dependency of
application/library objects: relying on include scanning alone can restore an
allocator built with an older pool size. A real SCons host regression alternates
configuration sizes with the same object cache and checks the executable result.
Every existing file named by `-include`/`-imacros` in the compiler flags (such
as `include/nimble_connection_config.h`) is declared the same way, because the
scanner never reads compiler flags; a second SCons regression alternates one.
Verified compiles explicitly define `__DATE__`, `__TIME__`, and `__TIMESTAMP__`
as the Unix epoch through a generated header with a compiler dependency.
Arduino's chip report uses these macros; their fixed values prevent the source
clock from changing an object through an input absent from its compiler command.
ESP-IDF's optional application and bootloader compile-date descriptors are
disabled in the custom SDK configuration; the project's firmware metadata
continues to report the exact source commit and timestamp.

Final ELF linking is excluded from artifact caching, so each build produces
its own linker map. Firmware/build manifests and upload plans remain private
and bound to the exact clean source commit. No shared firmware image or upload
plan authorizes a device write.

## CI and qualification

The firmware-cache action reserves Actions cache space for the pinned
runtime (keyed by its lock) and compiler objects (keyed by core inputs plus
commit, with a matching-input restore prefix). Pinned downloads retain their
own job cache. CI, the warmer, diagnostics and speaker builds look up cores
only as trusted workflow artifacts. The SCons application cache may include
`.bin` outputs alongside objects and libraries. The verified ELF always
relinks. Cache qualification additionally regenerates the flashable images.
Mutable toolchain trees, current firmware manifests and upload plans are excluded.

The Actions cache is scoped to a branch and capped per repository, so cores
built on one pull request never warm another and the regular 1.75-inch cores
do not fit the cap together. **Firmware core warm** plans one build-only matrix
on relevant main pushes. It checks the five 1.75 profiles plus any affected
families against the same runner, environment and content key as the restore
action. Only a matching main artifact at most six days old can skip a build.
The weekly schedule builds both supported families after changes and renews
stale primary entries otherwise. An explicit family or `every` dispatch from
main forces a backfill. Weekly runs allow ten concurrent builds.
Push and manual runs allow five per matrix. No host tests, zone
contracts or merge gate run in the warmer. A successful build publishes its
verified entry with 14-day retention unless a hit consumed the same key from
an installed main artifact at most six days old with over seven days left.
A missing or stale entry, a cold build or `force_refresh` on a manual run
always requests publication. The decision happens after the build. The Linux runner
keeps installed SDKs when at least 32 GiB is free before cache restore.

Shared entries are named by the request key, which a new
worktree can compute before generated SDK sidecars exist, but the attested
build manifest records only the core input key. `pack` therefore archives the
single entry whose `transport.json` records that core input key, under its
request-key name. Pull requests restore the matching artifact before building.
The downloader uses four bounded byte ranges of the selected artifact ID.
It checks each response range, the total length and GitHub's SHA-256 for
the entire ZIP before unpacking its single tar. A digest mismatch fails the
job. Unsupported ranges, absent download metadata or a transport error use
the pinned download action. A failed lookup or unavailable download costs a
cold build. Only an artifact uploaded by a
run of this repository's own `main` branch is accepted (`select` checks the
uploading run's branch and repository id, so forks and other branches never
supply cores), the extracted entry is sealed read-only, and
`build_firmware.py` verifies it exactly like a locally shared entry. Partial
scopes called from `main` publish `Partial CI Gate (firmware)`, never the
protected **CI Gate**, and promotion dispatch ignores push runs.

The manual **Firmware cache qualification** workflow offers `compare-ci`
for both shipping families on Linux. The transfer jobs fetch the same main
artifact by both methods and compare every tar byte. These archives are never
used to build the candidate. A separate set of jobs builds each profile
cold, seeds its application cache, then compares the previous repeated checks
and optimized preparation in clean checkouts at the same path with identical
object inputs. CI reuses the full private entry and active tree verification
performed at the end of the locked restore. It checks generated SDK paths and
tracking again and retains independent post-build attestation. Local builds
keep the ordinary preparation path.

All restores must skip core bootstrap and match the cold build's four image
hashes, ELF and flash plan. The comparison rejects cached binary images.
An extra standard 1.75 run records one SCons stack per second until linking
for diagnosis. Its timings are separate from the comparison. The build times
exclude runner queueing, GitHub cache transfers and artifact publication.

The `macos` and `full` options offer one macOS
1.75-inch ordinary-profile job or the full eight-job Linux/macOS matrix for both
boards' ordinary/production profiles. Each selected job builds:

1. A cold source worktree with an empty isolated compiled-core cache.
2. A same-head warm rebuild, requiring matching image, ELF and flash-plan hashes.
3. A source-only commit, requiring the same core key and compiler cache hits.
4. A fresh worktree at a different path after the producer has been removed,
   requiring a core hit, no core bootstrap, and identical flashable image hashes.

Verified application compiles map project paths to `/open-bike-computer/esp32`
so debug/file paths do not change the ELF hash embedded in ESP32 images.
Private uploader/image paths in flash plans remain worktree-local; the actual
flashable image hashes must match. All phases require a fresh linker map. Timing JSON and full
logs are retained. Use this qualification to verify changes to cache keys or
relocation rules; passing host tests alone does not qualify relocation.
PR CI keeps ordinary firmware builds, verified cache restores and fast cache
integrity/compiler tests in the existing firmware host-test job. It does not
run dedicated cache qualification or runtime-performance benchmark jobs, and
**CI Gate** does not depend on manual benchmark results. Explicit `all` and
`firmware` CI scopes, including tagged release validation, likewise run the
normal builds and tests without dispatching cache benchmarks.

Run **Firmware cache qualification** manually when changing cache keys,
relocation rules or toolchains. It defaults to `full`; select `macos` for the
focused check. **Firmware runtime performance** is also manual-only and
retains its Linux/macOS five-sample warm-handoff measurements. These workflows
retain their checks and evidence artifacts. Fast tests do not establish real
cold/warm/relocated firmware-image equality; use the manual qualification when
that evidence is needed.

After identifying the connected board, the same build-only check is available
locally from the repository root:

```sh
python3 esp32/tools/benchmark_firmware_cache.py WAVESHARE_AMOLED_175 \
  --output /absolute/path/cache-evidence/results.json
```

The benchmark creates only its own detached worktrees and a temporary transport
cache. It retains logs/JSON outside those worktrees and removes its temporary
state, including on failure. It never flashes a device. Real timing records
include setup, core bootstrap, application compilation, final linking and
attestation; use these measurements rather than assuming a cache hit saves a
fixed number of seconds. CI artifacts report the exact tested source identities.
