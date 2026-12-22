##! Pinned buildlib-tasks bootstrap acquisition and lock validation.

use common
use hashing
use process_lib
use support
use targets

type CommandResult = {code: Int, stdout: Str, stderr: Str}
type EnvItem = {name: Str, value: Str}
type FixtureSetup = {
  dir: Path,
  script: Path,
  catalog: Path,
  module: Path,
  library: Path,
  cache: Path,
}

proc bootstrap_run(
  ctx: TestContext,
  script: Path,
  catalog: Path,
  cache_root: Path,
  extra_env: List[EnvItem],
) -> Result[CommandResult, Error] {
  let root = support.repo_root()?
  let out = fs.tempfile()?
  let err = fs.tempfile()?
  let out_path = out.root.host_path()? / out.path
  let err_path = err.root.host_path()? / err.path
  var environment = process_lib.current_environment()?
  environment = process_lib.environment_set(environment, "HOME", cache_root.display())
  environment = process_lib.environment_set(environment, "RUNNER_TEMP", cache_root.display())
  environment = process_lib.environment_set(environment, "XDG_CACHE_HOME", (cache_root / "xdg").display())
  environment = process_lib.environment_set(environment, "PATH", env.get_or("PATH", "")?)
  for item in extra_env {
    environment = process_lib.environment_set(environment, item.name, item.value)
  }
  let plan = process.command_argv(
    "sh", ["sh", script.display(), catalog.display()],
    cwd: root, env: environment, stdout: out_path, stderr: err_path,
  )
  let status = process.run(plan)?
  let code = if status.exited() {
    status.exit_code()?
  } else {
    128 + status.signal_number()?
  }
  Ok(CommandResult(code:, stdout: out_path.read_text()?, stderr: err_path.read_text()?))
}

proc write_runtime_asset(path: Path) -> Result[Unit, Error] {
  path.parent().mkdir(parents: true)?
  let text = [
    r"""#!/bin/sh""",
    r"""if [ "$1" = --startup ]; then exit 0; fi""",
    r"""if [ -n "${XSH_MODULE_PATH-}" ] && [ -f "$XSH_MODULE_PATH/fixture.xsh" ]; then printf 'cached\n'; exit 0; fi""",
    "exit 1",
  ].join(separator: "\n") + "\n"
  path.write(text)?
  path.chmod(0o700)?
  Ok(())
}

proc write_fixture_lock(
  path: Path,
  target: Str,
  runtime_asset: Path,
  runtime_size: Int,
  runtime_sha: Str,
  archive_digest: Str,
  module_name: Str,
  module_sha: Str,
) -> Result[Unit, Error] {
  let runtime_size_text = if runtime_size < 0 { "0" } else { f"{runtime_size}" }
  let revision = support.repeated("a", 40)
  let text = f"{target} https://example.invalid/xsh {runtime_size_text} {runtime_sha} {revision}\n"
    + f"archive https://example.invalid/buildlib-xsh.zip 1 {archive_digest}\n"
    + f"module {module_name} {module_sha}\n"
  support.write_text(path, text)
}

proc fixture_setup(
  ctx: TestContext,
  label: Str,
) -> Result[FixtureSetup, Error] {
  let dir = support.scratch(ctx, label)?
  let script = dir / "bootstrap" / "buildlib-tasks"
  let source = support.repo_root()? / "bootstrap" / "buildlib-tasks"
  script.parent().mkdir(parents: true)?
  let _ = fs.copy_file(source, script, overwrite: true)?
  script.chmod(0o755)?
  let module_name = "fixture.xsh"
  let module = dir / "module" / module_name
  let module_text = "##! Fixture module.\n\n## Return a value.\nexport pure value() -> Str {\n  \"cached\"\n}\n"
  support.write_text(module, module_text)?
  let catalog = dir / "catalog.xsh"
  support.write_text(catalog, "use fixture\nprint fixture.value()\n")?
  let archive_digest = support.repeated("1", 64)
  let library = dir / "cache" / "buildlib-xsh" / f"buildlib-{archive_digest}"
  library.mkdir(parents: true)?
  let _ = fs.copy_file(module, library / module_name, overwrite: true)?
  Ok({
    dir: dir,
    script: script,
    catalog: catalog,
    module: module,
    library: library,
    cache: dir / "cache",
  })
}

test malformed_lock_records_are_rejected_before_acquisition { |ctx|
  let setup = fixture_setup(ctx, "bootstrap-lock")?
  let cases = [
    {text: "archive http://example.invalid/x.zip 1 " + support.repeated("a", 64) + "\n", message: "archive URL must use HTTPS"},
    {text: "archive https://example.invalid/x.zip 0 " + support.repeated("a", 64) + "\n", message: "invalid archive size"},
    {text: "archive https://example.invalid/x.zip 1 abc\n", message: "invalid archive SHA-256"},
    {text: "module bad-name.xsh " + support.repeated("a", 64) + "\n", message: "invalid module name"},
    {text: "module ok.xsh abc\n", message: "invalid SHA-256 for module"},
    {text: "module ok.xsh " + support.repeated("a", 64) + "\nmodule ok.xsh " + support.repeated("b", 64) + "\n", message: "duplicate module"},
    {text: "x86_64-unknown-linux-musl https://example.invalid/x 1 abc 1111111111111111111111111111111111111111\n", message: "invalid runtime SHA-256"},
    {text: "unknown-target https://example.invalid/x 1 " + support.repeated("a", 64) + " 1111111111111111111111111111111111111111\n", message: "unknown target in runtime lock"},
  ]
  var index = 0
  for item in cases {
    let directory = setup.dir / f"case-{index}"
    directory.mkdir(parents: true)?
    let lock_path = directory / "buildlib-tasks.lock"
    let _ = support.write_text(lock_path, item.text)?
    let script = directory / "buildlib-tasks"
    let _ = fs.copy_file(setup.script, script, overwrite: true)?
    script.chmod(0o755)?
    let result = bootstrap_run(ctx, script, setup.catalog, directory / "cache", [])?
    assert result.code != 0, f"{item.text}: accepted"
    assert item.message in result.stderr, result.stderr
    index += 1
  }
}

test cached_runtime_and_library_run_the_catalog { |ctx|
  let setup = fixture_setup(ctx, "bootstrap-cache")?
  let runtime = setup.dir / "runtime-asset"
  let _ = write_runtime_asset(runtime)?
  let runtime_sha = hashing.sha256_file(runtime)?
  let runtime_size = fs.stat(runtime)?.size
  let module_sha = hashing.sha256_file(setup.module)?
  let lock_path = setup.script.parent() / "buildlib-tasks.lock"
  let _ = write_fixture_lock(lock_path, targets.native_target()?.triple, runtime, runtime_size, runtime_sha, support.repeated("1", 64), "fixture.xsh", module_sha)?
  let curl_log = setup.dir / "curl.log"
  let bin = setup.dir / "bin"
  bin.mkdir(parents: true)?
  support.write_text(bin / "curl", f"#!/bin/sh\nprintf called >> \"{curl_log.display()}\"\nexit 1\n")?
  (bin / "curl").chmod(0o755)?
  let path_env = f"{bin.display()}:{env.get_or("PATH", "")?}"
  let result = bootstrap_run(
    ctx, setup.script, setup.catalog, setup.cache,
    [{name: "PATH", value: path_env}, {name: "BUILDLIB_XSH_RUNTIME_ASSET", value: runtime.display()}],
  )?
  assert result.code == 0, result.stderr
  assert result.stdout == "cached\n", result.stdout
  assert !(curl_log.exists() ?? false), "the warm cache invoked curl"
}

test wrong_runtime_digest_and_size_fail_before_running { |ctx|
  let setup = fixture_setup(ctx, "bootstrap-bad")?
  let runtime = setup.dir / "runtime-asset"
  let _ = write_runtime_asset(runtime)?
  let runtime_sha = hashing.sha256_file(runtime)?
  let runtime_size = fs.stat(runtime)?.size
  let module_sha = hashing.sha256_file(setup.module)?
  let lock_path = setup.script.parent() / "buildlib-tasks.lock"
  let cases = [
    {sha: support.repeated("0", 64), size: runtime_size, message: "runtime size or SHA-256 mismatch"},
    {sha: runtime_sha, size: runtime_size + 1, message: "runtime size or SHA-256 mismatch"},
  ]
  for item in cases {
    let _ = write_fixture_lock(lock_path, targets.native_target()?.triple, runtime, item.size, item.sha, support.repeated("1", 64), "fixture.xsh", module_sha)?
    let result = bootstrap_run(
      ctx, setup.script, setup.catalog, setup.cache,
      [{name: "BUILDLIB_XSH_RUNTIME_ASSET", value: runtime.display()}],
    )?
    assert result.code != 0, "wrong runtime pin was accepted"
    assert item.message in result.stderr, result.stderr
    assert result.stdout == "", result.stdout
  }
}

test truncated_download_fails_before_running { |ctx|
  let setup = fixture_setup(ctx, "bootstrap-truncated")?
  let runtime = setup.dir / "runtime-asset"
  let _ = write_runtime_asset(runtime)?
  let runtime_sha = hashing.sha256_file(runtime)?
  let runtime_size = fs.stat(runtime)?.size
  let module_sha = hashing.sha256_file(setup.module)?
  let lock_path = setup.script.parent() / "buildlib-tasks.lock"
  let _ = write_fixture_lock(lock_path, targets.native_target()?.triple, runtime, runtime_size, runtime_sha, support.repeated("1", 64), "fixture.xsh", module_sha)?
  let truncated = setup.dir / "truncated-runtime"
  let full = runtime.read_bytes()?
  truncated.write(full.slice(0, full.len() / 2))?
  truncated.chmod(0o700)?
  let bin = setup.dir / "bin"
  bin.mkdir(parents: true)?
  let destination_q = truncated.display()
  let wrapper = [
    r"""#!/bin/sh""",
    "out=",
    r"""while [ "$#" -gt 0 ]; do""",
    r"""case "$1" in --output) out=$2; shift 2;; --max-filesize|--max-time|--proto|--proto-redir) shift 2;; *) shift;; esac""",
    "done",
    f"cp \"{destination_q}\" \"$out\"",
  ].join(separator: "\n") + "\n"
  support.write_text(bin / "curl", wrapper)?
  (bin / "curl").chmod(0o755)?
  let path_env = f"{bin.display()}:{env.get_or("PATH", "")?}"
  let result = bootstrap_run(
    ctx, setup.script, setup.catalog, setup.cache,
    [{name: "PATH", value: path_env}],
  )?
  assert result.code != 0, "truncated runtime was accepted"
  assert "runtime size or SHA-256 mismatch" in result.stderr, result.stderr
  assert result.stdout == "", result.stdout
}

test wrong_library_archive_digest_fails_before_extracting { |ctx|
  let setup = fixture_setup(ctx, "bootstrap-library-bad")?
  let runtime = setup.dir / "runtime-asset"
  let _ = write_runtime_asset(runtime)?
  let runtime_sha = hashing.sha256_file(runtime)?
  let runtime_size = fs.stat(runtime)?.size
  let module_sha = hashing.sha256_file(setup.module)?
  let lock_path = setup.script.parent() / "buildlib-tasks.lock"
  let _ = write_fixture_lock(
    lock_path, targets.native_target()?.triple, runtime, runtime_size, runtime_sha,
    support.repeated("0", 64), "fixture.xsh", module_sha,
  )?
  let asset = setup.dir / "library-archive"
  asset.write("x")?
  let result = bootstrap_run(
    ctx, setup.script, setup.catalog, setup.cache,
    [
      {name: "BUILDLIB_XSH_RUNTIME_ASSET", value: runtime.display()},
      {name: "BUILDLIB_XSH_LIBRARY_ASSET", value: asset.display()},
    ],
  )?
  assert result.code != 0, "the mismatched library archive was accepted"
  assert "archive size or SHA-256 mismatch" in result.stderr, result.stderr
  assert result.stdout == "", result.stdout
}

test vendored_bootstrap_locks_agree_on_the_runtime_revision { |ctx|
  let root = support.repo_root()?
  let tasks_lock = (root / "bootstrap/buildlib-tasks.lock").read_text()?
  let xsht_lock = (root / "bootstrap/xsht-runtime.lock").read_text()?
  var revisions: Set[Str] = set.empty()
  var runtime_rows = 0
  for line in tasks_lock.lines() {
    let fields = line.fields()
    if fields.len() == 5 {
      revisions = revisions.add(fields[4])
      runtime_rows += 1
    } else if fields.len() == 4 {
      assert fields[0] == "archive", line
      assert fields[1].starts_with("https://"), line
    } else if fields.len() == 3 {
      assert fields[0] == "module", line
      assert hashing.is_sha256(fields[2]), line
    } else {
      test.fail(f"unexpected lock line: {line}")
    }
  }
  assert runtime_rows == 3, f"{runtime_rows}"
  var xsht_rows = 0
  for line in xsht_lock.lines() {
    let fields = line.fields()
    assert fields.len() == 5, line
    revisions = revisions.add(fields[4])
    xsht_rows += 1
  }
  assert xsht_rows == 3, f"{xsht_rows}"
  assert revisions.to_list().len() == 1, "bootstrap locks disagree on the XSH runtime revision"
  let _ = ctx
}
