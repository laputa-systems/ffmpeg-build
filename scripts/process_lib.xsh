##! Owned child processes, command assertions and interrupts.

## A command or host operation failed with a message.
export error ProcessFailure = Failed

## The command an entry script prints when it is interrupted.
export const INTERRUPTED = "ffmpeg-build: interrupted. Retry to start a fresh run with the pinned inputs."

## The status of one captured command.
export type RunStatus = {code: Int, stdout: Str, stderr: Str}

## The exit status, or the negated signal number when a signal ended the process.
export proc status_code(status: Status) -> Result[Int, Error] {
  return Ok(0 - status.signal_number()?) when status.signaled()
  Ok(status.exit_code()?)
}

proc command_strings(command: List[Any]) -> List[Str] {
  [match item {
    path is Path => path.display()
    text is Str => text
    else => json.encode(item) ?? "?"
  } for item in command]
}

proc command_display(command: List[Any]) -> Str {
  command_strings(command).join(separator: " ")
}

proc quoted_command(command: List[Any]) -> Str {
  [shlex.quote(word) for word in command_strings(command)].join(separator: " ")
}

proc command_failure(command: List[Any], code: Int, detail: Str = "") -> Error {
  let shown = command_display(command)
  ProcessFailure.Failed(f"command failed ({code}): {shown}{detail}")
}

## Read every environment variable into a raw-byte map.
export proc current_environment() [env, error] -> Result[Map[Bytes], Error] {
  var kept: Map[Bytes] = {}
  for entry in env.entries()? {
    kept = kept.set(entry.name.utf8()?, entry.value)
  }
  Ok(kept)
}

## Add or replace a UTF-8 variable in a raw-byte environment map.
export pure environment_set(environment: Map[Bytes], name: Str, value: Str) -> Map[Bytes] {
  environment.set(name, bytes.from_text(value))
}

proc wait_completion(child: ProcessHandle) -> Result[Status, Error] {
  loop {
    let done = process.wait_timeout([child], 200ms)?
    if let completed = done {
      return Ok(completed.status)
    }
  }
  Err(ProcessFailure.Failed("process wait ended unexpectedly"))
}

proc plan_for(command: List[Any], cwd: Path, environment: Map[Bytes], stdout: Path?, stderr: Path?) -> Command {
  let words = command_strings(command)
  let target = words[0]
  if let out = stdout {
    if let err = stderr {
      return process.command_argv(
        target, words, cwd:, env: environment, env_clear: true,
        stdout: out, stderr: err, new_session: true,
      )
    }
    return process.command_argv(
      target, words, cwd:, env: environment, env_clear: true,
      stdout: out, new_session: true,
    )
  }
  if let err = stderr {
    return process.command_argv(
      target, words, cwd:, env: environment, env_clear: true,
      stderr: err, new_session: true,
    )
  }
  process.command_argv(target, words, cwd:, env: environment, env_clear: true, new_session: true)
}

## Run one owned command with inherited output, printing it unless quiet.
export proc run_command(
  command: List[Any],
  cwd: Path? = null,
  env: Map[Bytes]? = null,
  quiet: Bool = false,
) -> Result[Unit, Error] {
  if !quiet {
    print f"+ {quoted_command(command)}"
  }
  let working = cwd ?? Path(".")
  let environment = env ?? current_environment()?
  let plan = plan_for(command, working, environment, null, null)
  let child = spawn plan ?
  let status = wait_completion(child)?
  let code = status_code(status)?
  if code != 0 {
    return Err(command_failure(command, code))
  }
  Ok(())
}

## Run one command and capture stdout and stderr without failing on its status.
export proc capture_status(
  command: List[Any],
  cwd: Path? = null,
  env: Map[Bytes]? = null,
) -> Result[RunStatus, Error] {
  let working = cwd ?? Path(".")
  let environment = env ?? current_environment()?
  let stdout_file = fs.tempfile()?
  let stderr_file = fs.tempfile()?
  let stdout_path = stdout_file.root.host_path()? / stdout_file.path
  let stderr_path = stderr_file.root.host_path()? / stderr_file.path
  let plan = plan_for(command, working, environment, stdout_path, stderr_path)
  let child = spawn plan ?
  let status = wait_completion(child)?
  let code = status_code(status)?
  Ok(RunStatus(
    code: code,
    stdout: stdout_path.read_text()?,
    stderr: stderr_path.read_text()?,
  ))
}

## Run one command, capture stdout and stderr, and fail when it exits nonzero.
export proc run_capture(
  command: List[Any],
  cwd: Path? = null,
  env: Map[Bytes]? = null,
  quiet: Bool = false,
) -> Result[Str, Error] {
  if !quiet {
    print f"+ {quoted_command(command)}"
  }
  let result = capture_status(command, cwd:, env:)?
  if result.code != 0 {
    let trimmed = result.stderr.trim()
    let detail = if trimmed == "" { "" } else { f"\n{trimmed}" }
    return Err(command_failure(command, result.code, detail))
  }
  Ok(result.stdout)
}

## Run one command quietly and return its trimmed stdout.
export proc output(command: List[Any], cwd: Path? = null, env: Map[Bytes]? = null) -> Result[Str, Error] {
  Ok(run_capture(command, cwd:, env:, quiet: true)?.trim())
}

## Run one command with stdout written to a file and stderr inherited.
export proc run_to_file(
  command: List[Any],
  destination: Path,
  cwd: Path? = null,
  env: Map[Bytes]? = null,
) -> Result[Unit, Error] {
  let working = cwd ?? Path(".")
  let environment = env ?? current_environment()?
  let plan = plan_for(command, working, environment, destination, null)
  let child = spawn plan ?
  let status = wait_completion(child)?
  let code = status_code(status)?
  if code != 0 {
    return Err(command_failure(command, code))
  }
  Ok(())
}

## Run one command with inherited output and return its status code.
export proc status_inherited(
  command: List[Any],
  cwd: Path? = null,
  env: Map[Bytes]? = null,
) -> Result[Int, Error] {
  let working = cwd ?? Path(".")
  let environment = env ?? current_environment()?
  let plan = plan_for(command, working, environment, null, null)
  let child = spawn plan ?
  let status = wait_completion(child)?
  status_code(status)
}

## Record a handled signal for the deferred re-raise; a repeat kills this process at once.
export proc record_signal(marker: Path, signal: Str) [fs, process, error] -> Result[Unit, Error] {
  if marker.exists()? {
    process.set_signal_action(signal, "default")?
    unix.exec(process.command_argv("kill", ["kill", "-s", signal, f"{process.current_pid()?}"]))
  }
  marker.write(signal)?
  Ok(())
}

## Print the interruption note and end this process by the recorded signal.
export proc reraise(marker: Path) [fs, process, error] -> Result[Unit, Error] {
  if !(marker.exists() ?? false) {
    return Ok()
  }
  let signal = marker.read_text()?
  marker.remove()?
  eprint $INTERRUPTED
  process.set_signal_action(signal, "default")?
  unix.exec(process.command_argv("kill", ["kill", "-s", signal, f"{process.current_pid()?}"]))
}
