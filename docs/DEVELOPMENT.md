# Development environment

ffmpeg-build runs its controller and tests on the pinned XSH runtime with the
pinned `laputa-buildlib` XSH modules, provisioned by the buildlib bootstrap
copy in `bootstrap/`.

```sh
sh bootstrap/buildlib-tasks build.xsh version
sh bootstrap/xsht test
```

`bootstrap/buildlib-tasks` and its `bootstrap/buildlib-tasks.lock` pin the
per-target XSH runtime URL, size, SHA-256 and revision, the Buildlib
`buildlib-xsh.zip` URL, size and digest, and every module digest. `bootstrap/xsht`
reuses that acquisition and `bootstrap/xsht-runtime.lock` pins the matching
`xsht` binary used by `make lint` and `make test`. Both verify the cached
runtime and extracted modules before use and are warm-cache offline after the
first run.

Verified hosts are Apple Silicon macOS 27+ and Linux x86-64/arm64 with a musl
1.2.5 or newer loader (Alpine, Debian 13, Ubuntu 26.04 with the `musl` package).
The bootstrap needs `curl`, `ca-certificates`, `tar`, `xz` and `sha256sum`, which
those hosts provide. The Linux release jobs also need `shellcheck` for
`make lint` and `xz` for the single-threaded archive compressor.

## Gates

```sh
make lint
make test
```

`make lint` runs `xsht check` over `build.xsh`, `scripts/`, `tests/` and
`.github/scripts/`, and ShellCheck over `scripts/*.sh` and `tests/*.sh`.
`make test` runs the native `xsht` suite under `tests/*.xsh`. Neither needs
Python or `uv`.

The former Python coverage and mutation gates (`make coverage`,
`make mutants-diff`, the mutation scripts and selector/verifier helpers, the
mutation workflow and the Python mutation tests) were removed with the Python
controller; no replacement gate was built.

## Optional tools

- Docker with a working daemon runs the native Linux builds in the digest-pinned
  Alpine image used by CI (`scripts/linux-build.sh`, `scripts/linux-qualify.sh`);
  it is not needed for `make lint test`.
- `scripts/linux-fixtures.sh` generates the workflow fixtures
  (`tests/fixtures/gen.sh .work/fixtures`) with this repository's own `fixtures`
  profile build inside the pinned Linux container; a full host FFmpeg 9.0.2 also
  works.
- A native toolchain is required for `make build` on macOS and inside the Linux
  container; it is not needed for `make lint test`.

See [buildlib-adoption.md](buildlib-adoption.md) for the bootstrap layout and
[baseline.md](baseline.md) for recorded build evidence.
