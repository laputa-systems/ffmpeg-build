# Buildlib adoption

The controller and release assembler now run as XSH scripts on the pinned XSH
runtime and the pinned `laputa-buildlib` XSH module archive. Python is no
longer part of the repository or its build path.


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

To update the bootstrap, copy Buildlib's `bootstrap/buildlib-tasks` verbatim and
replace the runtime, archive and module rows in `bootstrap/buildlib-tasks.lock`
with the released lock rows and `bootstrap/xsht-runtime.lock` with the matching
`xsht` rows, changing the runtime revision on every row together. Test each
supported target and verify the digests against the release's `SHA256SUMS`
before committing.

The former `bootstrap.py`, `bootstrap/buildlib-run`, `bootstrap/python.lock`,
`pyproject.toml` and `uv.lock` were removed with the Python controller.

## Controller layout

The 2,405-line `build.py` is now `build.xsh` plus focused modules under
`scripts/`:

| Module | Responsibility |
| --- | --- |
| `scripts/common.xsh` | paths, constants, JSON and audit helpers, ELF/Mach-O parsers |
| `scripts/process_lib.xsh` | owned child commands, captured output, interrupts |
| `scripts/source_lib.xsh` | `sources.lock.json`, source fetch/extract, profile admission, component policy |
| `scripts/build_lib.xsh` | configure arguments, toolchain/environment, dependency builders, build orchestration, stamp |
| `scripts/audit_lib.xsh` | build-tree, stage and binary audit cases |
| `scripts/package_lib.xsh` | stage synthesis, notices, pkg-config normalisation, manifest and archive packaging |
| `scripts/qualify_lib.xsh` | archive naming/members, extraction validation, qualification |

`.github/scripts/assemble_release.xsh` and its
`.github/scripts/assemble_release_lib.xsh` replace the Python assembler.
Buildlib modules (`locks`, `hashing`, `release_assets`, `targets`,
`safe_extract`, `lock_text`, `python_json`) are imported from the verified
extracted archive; no module source is copied into this repository.

The buildlib functions already used by the controller keep their contract:
`sources.lock.json` parsing and verified fetch, SHA-256 helpers, release names,
manifest rendering, deterministic `.tar.xz` layout and `SHA256SUMS`. The Python
wheel's single-threaded `lzma` output is preserved by writing Buildlib's
deterministic tar and compressing it with `xz -T1 -6 --check=crc64`, so

`package` archives and checksums remain byte-identical to the Python build.

Consumer policy that stays local: source-lock extension fields (`filename`,
`archive_root`, `role`, `tag`, `commit`), profile component/licence/device
policy, configure and environment construction, manifest fields, foreign
NEEDED/framework policy, archive member/mode/symlink checks, release layout, and
every audit case.

## Verification

```sh
make lint
make test
```

`make lint` runs `xsht check` over `build.xsh`, `scripts/`, `tests/` and
`.github/scripts/`, and ShellCheck over the shell scripts. `make test` runs the
native `xsht` suite, which ports the removed Python tests as native XSH tests.

The Python coverage and mutation lane (`make coverage`, `make mutants-diff`,
`scripts/mutants-diff.sh`, `scripts/run-mutation-scope.sh`, the selector and
verifier under `.github/scripts/`, `.github/mutation-*`,
`whole-change-mutation-trial.yml` and the Python mutation tests) was removed
with the Python controller; no replacement gate was built.

The release workflow and native Linux wrappers run the same XSH entrypoints as
local development.
