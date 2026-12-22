##! Signal cancellation fixture with an owned child process.

use process_lib

let marker = Path(args[0])
defer process_lib.reraise(marker)

on SIGINT [fs, process, error] {
  process_lib.record_signal(marker, "INT")?
  exit 130
}

on SIGHUP [fs, process, error] {
  process_lib.record_signal(marker, "HUP")?
  exit 129
}

on SIGQUIT [fs, process, error] {
  process_lib.record_signal(marker, "QUIT")?
  exit 131
}

on SIGTERM [fs, process, error] {
  process_lib.record_signal(marker, "TERM")?
  exit 143
}

match process_lib.run_command(["/bin/sh", "-c", "printf '%s\n' $$; exec sleep 30"], quiet: true) {
  Ok(_) => { exit 0 }
  Err(failure) => {
    eprint f"ffmpeg-build: {failure.message}"
    exit 1
  }
}
