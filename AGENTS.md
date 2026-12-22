# ffmpeg-build

`make clean` removes the local release, build, and stage outputs.
It preserves installed dependencies and unrelated scratch files.

Producer repository for the pinned FFmpeg sources, profiles, builds, audits, and releases consumed by `play` and `usr`.

The roadmap, [docs/roadmap.md](docs/roadmap.md), holds all current and future work; its Status is the resume point.

Topic docs: [development environment](docs/DEVELOPMENT.md), [artifacts](docs/artifacts.md), [release](docs/release.md), [tools](docs/tools-profile.md), [runtime](docs/runtime.md), [play-sdk](docs/play-sdk.md), [fixtures](docs/fixtures.md), [baseline](docs/baseline.md) and [buildlib adoption](docs/buildlib-adoption.md).

## Commands

```sh
make build verify TARGET=aarch64-apple-darwin
make lint
make test
sh bootstrap/buildlib-tasks build.xsh fetch --target aarch64-apple-darwin --profile runtime
sh bootstrap/buildlib-tasks build.xsh build --target aarch64-apple-darwin --profile runtime
sh bootstrap/buildlib-tasks build.xsh audit --target aarch64-apple-darwin --profile runtime
scripts/linux-build.sh x86_64-unknown-linux-musl runtime
scripts/linux-build.sh x86_64-unknown-linux-musl fixtures
```

## Invariants

- `build.xsh` and `.github/scripts/assemble_release.xsh` run on the pinned XSH runtime and import `laputa-buildlib`'s XSH modules through `bootstrap/buildlib-tasks`, which verifies the runtime, `buildlib-xsh.zip` archive and every extracted module against `bootstrap/buildlib-tasks.lock`; never vendor or edit those modules. `bootstrap/xsht` runs the matching pinned `xsht` runtime from `bootstrap/xsht-runtime.lock` for `make lint` and `make test`.
- Build only from `sources.lock.json` (`schema_version` 1, an `inputs` list); every input has a name, version, URL, and SHA-256.
- The profile is the authoritative component list. Do not add a component without a named workflow that fails without it.
- `runtime` is exactly the union of `tools` and `play-sdk` per target, built shared: no network protocols or `ffplay`, and the virtual `lavfi` input is the only device.
- `play-sdk` has no programs, encoders, muxers, devices, or network protocols.
- `tools` has no network protocols or `ffplay`, and the virtual `lavfi` input is the only device.
- `fixtures` is test-only and GPL: static `ffmpeg`/`ffprobe` with the external encoders listed in [fixtures](docs/fixtures.md), built for the Linux musl targets and released only as the `ffmpeg-fixtures-<version>-x86_64-unknown-linux-musl.tar.xz` archive for generating Play's test data. It is not a runtime.
- Each profile declares `license`: `tools` and `runtime` are `gpl` (GPL version 2 or later, needed for `cropdetect`), `fixtures` is `gpl` (its x264 and x265 encoders are GPLv2), `play-sdk` is `lgpl`. Nonfree and version-3 code are never enabled.
- Artifacts are relocatable and contain no absolute build prefix. `play-sdk` and `tools` are static. `runtime` ships shared libav* and, on Linux, bundled `libva.so.2` and `libva-drm.so.2`; dav1d, zlib, libwebp, and Linux libdrm are linked in. Programs and libraries find each other only through `$ORIGIN` or `@loader_path` (macOS install names are `@rpath`), and Linux `NEEDED` is limited to these bundled libraries and musl libc.
- Archive symlinks exist only in `runtime`, directly in `lib/`, as sibling names that resolve to a regular file.
- Keep scratch under `.work/`, never `/tmp` or `$TMPDIR`. Set `TMPDIR=.work/tmp` for commands that spill files.
- Releases are cut only by `.github/workflows/release.yml`, tagged `release-<commit>`; archives are `ffmpeg-<profile>-<version>-<target>.tar.xz` with a `.manifest.json`. See `docs/release.md`.
- Do not run formatters.

## Verification

- `make lint` runs `xsht check` over `build.xsh`, `scripts/`, `tests/` and `.github/scripts/` and runs ShellCheck on the shell scripts. `make test` runs the native `xsht` suite under `tests/*.xsh`; neither needs Python or `uv`.
- The native `make verify` suite separately checks actual artifacts after a build.
- The former Python coverage and mutation gates (`make coverage`, `make mutants-diff`, the mutation scripts, selector and verification helpers, mutation workflow data and the Python mutation tests) were removed with the Python controller; no XSH replacement was added.
- `tests/source_fetch_test.xsh`, `tests/package_qualify_test.xsh` and `tests/release_test.xsh` cover source acquisition, packaging, qualification and release assembly; `tests/cli_test.xsh` exercises the `build.xsh` version command, target rejection, and required package arguments through the process boundary. The Makefile and native Linux wrapper have separate usage paths.
- `sources.lock.json` and profile configuration consumed by the builder: `tests/profile_test.xsh`, `tests/configure_test.xsh`; stage synthesis, archives, manifests, symlinks, layouts and audits: `tests/stage_test.xsh` and `tests/audit_test.xsh`; a full synthetic build, stamp and partial-build cleanup: `tests/build_test.xsh`; pinned bootstrap acquisition: `tests/bootstrap_test.xsh`; signal cancellation: `tests/process_test.xsh`. Upstream downloads and full builds run separately.
- Archive names, members, symlinks and release manifests consumed by `play` and `usr` are covered by `tests/stage_test.xsh`, `tests/package_qualify_test.xsh` and `tests/release_test.xsh`; full artifact qualification is `make verify` after a build.
- `play` consumes the static SDK and fixture tools: `tests/qualify-sdk.sh`, `tests/sdk-consumer.c`, and `tests/qualify-fixtures.sh` exercise built artifacts, outside `make test`.
- `usr` consumes tools; runtime is intended for `play`, `usr`, and Laputa packages: `tests/qualify-tools.sh`, `tests/qualify-runtime.sh`, and `tests/tools-workflows.sh` exercise built artifacts, outside `make test`.
- No public API or server endpoint is declared. FFmpeg's shipped CLI and library behavior is covered only for the workflows above, not exhaustively.
- Performance workload: none established. Playback decoding and tool transcoding are user-visible hot paths; later runtime-affecting work needs representative target-specific workloads and a baseline before a performance gate.
