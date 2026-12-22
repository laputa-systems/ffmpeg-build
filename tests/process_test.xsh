##! Process cancellation and exit-code behavior.

use process_lib
use support

proc run_cancellation_case(
  ctx: TestContext,
  label: Str,
  signal: Str,
  signal_number: Int,
  shell_code: Int,
) -> Result[Unit, Error] {
  let root = support.repo_root()?
  let dir = support.scratch(ctx, label)?
  let marker = dir / "interrupted"
  let out = dir / "controller.out"
  let err = dir / "controller.err"
  let plan = process.command_argv("/bin/sh", [
    "sh", "bootstrap/buildlib-tasks", "scripts/fixtures/cancel_controller.xsh", marker.display(),
  ], cwd: root, stdout: out, stderr: err)
  let controller = spawn plan ?
  defer { let _ = controller.cancel(signal: "KILL", kill_after: 0ms) }
  var tries = 0
  var started = false
  while tries < 500 and !started {
    if (out.exists() ?? false) and "\n" in (out.read_text() ?? "") {
      started = true
    } else {
      time.sleep(10ms)?
      tries += 1
    }
  }
  assert started, "the cancellation fixture did not start"
  let line = out.read_text()?.lines()[0]
  let child_pid = line.parse_int() ?? 0
  assert child_pid > 0, line
  process.kill(controller.pid, signal: signal)?
  let status = wait controller ?
  assert status.signaled(), f"the build did not terminate by signal: {status.shell_code()?}"
  assert status.signal_number()? == signal_number, f"{status.signal_number()?}"
  assert status.shell_code()? == shell_code, f"{status.shell_code()?}"
  let diagnostic = err.read_text()?
  assert "ffmpeg-build: interrupted." in diagnostic, diagnostic
  match process.stats(child_pid) {
    Ok(_) => test.fail("the cancelled build left an unreaped child process")
    Err(_) => {}
  }
  Ok(())
}

test cancellation_propagates_sigint { |ctx|
  run_cancellation_case(ctx, "sigint", "INT", 2, 130)?
}

test cancellation_propagates_sigterm { |ctx|
  run_cancellation_case(ctx, "sigterm", "TERM", 15, 143)?
}
