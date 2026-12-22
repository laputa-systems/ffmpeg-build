##! Shared native-test helpers for the ffmpeg-build suite.

use common

## One command's captured result.
export type RunResult = {code: Int, stdout: Str, stderr: Str}

## The repository root of the test run.
export proc repo_root() -> Result[Path, Error] {
  fs.cwd()?.resolve()
}

## The repository paths record.
export proc repo_paths() -> Result[common.Paths, Error] {
  let root = repo_root()?
  Ok(common.paths(root))
}

## A fresh scratch directory owned by a test.
export proc scratch(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  let nonce = hash.sha256(random.bytes(16)?).hex()[0..8]
  let path = directory / nonce
  path.mkdir(parents: true)?
  Ok(path)
}

## Write a text file, creating parent directories.
export proc write_text(path: Path, text: Str) -> Result[Unit, Error] {
  path.parent().mkdir(parents: true)?
  path.write(text)?
  Ok(())
}

## Repeat text a fixed number of times.
export pure repeated(text: Str, count: Int) -> Str {
  var output = ""
  for _ in range(count) {
    output += text
  }
  output
}

## Build a one-entry JSON object map.
export pure map_one(key: Str, value: Any) -> Map[Any] {
  var result: Map[Any] = {}
  result = result.set(key, value)
  result
}

## Build a two-entry JSON object map.
export pure map_two(first_key: Str, first_value: Any, second_key: Str, second_value: Any) -> Map[Any] {
  var result: Map[Any] = {}
  result = result.set(first_key, first_value)
  result = result.set(second_key, second_value)
  result
}

## Build a three-entry JSON object map.
export pure map_three(first_key: Str, first_value: Any, second_key: Str, second_value: Any, third_key: Str, third_value: Any) -> Map[Any] {
  var result: Map[Any] = {}
  result = result.set(first_key, first_value)
  result = result.set(second_key, second_value)
  result = result.set(third_key, third_value)
  result
}

## Decode a JSON object into a map.
export proc map_json(text: Str) -> Result[Map[Any], Error] {
  Ok(json.decode(text)?.require(Map[Any])?)
}

## One string-map entry.
export type StrPair = {key: Str, value: Str}

## Build a string map from key/value records.
export pure str_map(pairs: List[StrPair]) -> Map[Str] {
  var result: Map[Str] = {}
  for pair in pairs {
    result = result.set(pair.key, pair.value)
  }
  result
}

## Find a string's index in a list, or -1.
export pure index_of(values: List[Str], needle: Str) -> Int {
  var index = 0
  for value in values {
    if value == needle {
      return index
    }
    index += 1
  }
  -1
}

## Prefix the current PATH with `bin`.
export proc path_with(bin: Path) -> Result[Str, Error] {
  let current = env.get_or("PATH", "")?
  Ok(f"{bin.display()}:{current}")
}

## Run `sh bootstrap/buildlib-tasks CATALOG ...` and capture its result.
export proc run_cli(
  ctx: TestContext,
  catalog: Str,
  command_args: List[Str],
  cwd: Path,
) -> Result[RunResult, Error] {
  let root = repo_root()?
  let script = root / "bootstrap" / "buildlib-tasks"
  let out = fs.tempfile()?
  let err = fs.tempfile()?
  let out_path = out.root.host_path()? / out.path
  let err_path = err.root.host_path()? / err.path
  var argv = ["sh", script.display(), catalog]
  for arg in command_args {
    argv += [arg]
  }
  let plan = process.command_argv(
    "sh", argv, cwd:, stdout: out_path, stderr: err_path,
  )
  let status = process.run(plan)?
  let code = if status.exited() {
    status.exit_code()?
  } else {
    128 + status.signal_number()?
  }
  Ok(RunResult(code:, stdout: out_path.read_text()?, stderr: err_path.read_text()?))
}

## Run an XSH catalog script through the pinned bootstrap and capture its result.
export proc run_catalog(
  ctx: TestContext,
  script: Path,
  script_args: List[Str],
  cwd: Path,
) -> Result[RunResult, Error] {
  let _ = ctx
  let root = repo_root()?
  let bootstrap = root / "bootstrap" / "buildlib-tasks"
  let out = fs.tempfile()?
  let err = fs.tempfile()?
  let out_path = out.root.host_path()? / out.path
  let err_path = err.root.host_path()? / err.path
  var argv = ["sh", bootstrap.display(), script.display()]
  for arg in script_args {
    argv += [arg]
  }
  let plan = process.command_argv("sh", argv, cwd:, stdout: out_path, stderr: err_path)
  let status = process.run(plan)?
  let code = if status.exited() {
    status.exit_code()?
  } else {
    128 + status.signal_number()?
  }
  Ok(RunResult(code:, stdout: out_path.read_text()?, stderr: err_path.read_text()?))
}

## Run an inline XSH snippet with this repository's modules available and capture its output.
export proc run_snippet(
  ctx: TestContext,
  source: Str,
  script_args: List[Str],
) -> Result[RunResult, Error] {
  let repo = repo_root()?
  let dir = scratch(ctx, "snippet")?
  for module in (repo / "scripts").glob("*.xsh")? {
    let link = dir / module.name()
    link.symlink(to: module)?
  }
  let script = dir / "snippet.xsh"
  script.write(source)?
  run_catalog(ctx, script, script_args, repo)
}

## Run the build controller with its arguments.
export proc run_build(
  ctx: TestContext,
  command_args: List[Str],
  cwd: Path,
) -> Result[RunResult, Error] {
  run_cli(ctx, "build.xsh", command_args, cwd)
}
