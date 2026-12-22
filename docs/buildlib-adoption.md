# Buildlib adoption

The controller (`build.xsh`) and the release assembler
(`.github/scripts/assemble_release.xsh`) run on the pinned XSH runtime and import
Buildlib's XSH modules.

## Bootstrap

`bootstrap/buildlib-tasks` is Buildlib's consumer entry copied verbatim, and
`bootstrap/buildlib-tasks.lock` pins:

- the per-target XSH runtime URL, byte count, SHA-256 and source revision;
- the Buildlib `buildlib-xsh.zip` URL, byte count and SHA-256;
- every extracted module's name and SHA-256.

`bootstrap/xsht` reuses that entry's acquisition and `bootstrap/xsht-runtime.lock`
pins the matching `xsht` binary used by `make lint` and `make test`. Both verify
the cached runtime and extracted modules before use, cache under
`${XDG_CACHE_HOME:-$HOME/.cache}/buildlib-xsh` (or `$RUNNER_TEMP/buildlib-xsh`),
and need no network on a warm cache. Never vendor or edit the module files.

To update the bootstrap, copy Buildlib's `bootstrap/buildlib-tasks` verbatim,
replace the runtime, archive and module rows in `bootstrap/buildlib-tasks.lock`
with the released lock rows, and replace `bootstrap/xsht-runtime.lock` with the
matching `xsht` rows. Change the runtime revision on every row together, and
verify the digests against the release's `SHA256SUMS` before committing.

## Controller layout

| Module | Responsibility |
| --- | --- |
| `scripts/common.xsh` | paths, constants, JSON and audit helpers, ELF and Mach-O parsers |
| `scripts/process_lib.xsh` | child commands, captured output, interrupts |
| `scripts/source_lib.xsh` | `sources.lock.json`, source fetch and extraction, profile admission, component policy |
| `scripts/build_lib.xsh` | configure arguments, toolchain and environment, dependency builders, build orchestration, stamp |
| `scripts/audit_lib.xsh` | build-tree, stage and binary audit cases |
| `scripts/package_lib.xsh` | stage synthesis, notices, pkg-config normalisation, manifest and archive |
| `scripts/qualify_lib.xsh` | archive naming and members, extraction validation, qualification |

Buildlib owns lock parsing and verified fetch, SHA-256 helpers, release names,
manifest rendering, the deterministic `.tar.xz` writer, safe extraction and
`SHA256SUMS`. This repository owns the source-lock extension fields (`filename`,
`archive_root`, `role`, `tag`, `commit`), profile component, licence and device
policy, configure and environment construction, manifest fields, the foreign
library and framework policy, archive member checks, release layout, and every
audit case.
