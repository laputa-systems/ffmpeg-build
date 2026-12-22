##! Build, audit, package and qualify the pinned FFmpeg profiles.

use scripts.audit_lib
use scripts.build_lib
use scripts.common
use scripts.package_lib
use scripts.process_lib
use scripts.qualify_lib
use scripts.source_lib

let root = common.root()?
let layout = common.paths(root)
let interrupted = fs.temp_sibling(layout.tmp_root / "build-interrupted")?
defer process_lib.reraise(interrupted)

on SIGINT [fs, process, error] {
  layout.tmp_root.mkdir(parents: true)?
  process_lib.record_signal(interrupted, "INT")?
  exit 130
}

on SIGHUP [fs, process, error] {
  layout.tmp_root.mkdir(parents: true)?
  process_lib.record_signal(interrupted, "HUP")?
  exit 129
}

on SIGQUIT [fs, process, error] {
  layout.tmp_root.mkdir(parents: true)?
  process_lib.record_signal(interrupted, "QUIT")?
  exit 131
}

on SIGTERM [fs, process, error] {
  layout.tmp_root.mkdir(parents: true)?
  process_lib.record_signal(interrupted, "TERM")?
  exit 143
}

proc print_usage() {
  print "usage: build.xsh [-h] {fetch,build,audit,package,version,qualify} ..."
  print "Build, audit, and inspect the pinned FFmpeg profiles."
  print ""
  print "commands:"
  print "  fetch    acquire the pinned sources into .work/cache/sources"
  print "  build    build one target and profile into its stage"
  print "  audit    audit a built stage"
  print "  package  package a completed stage into dist/"
  print "  qualify  qualify a packaged archive"
  print "  version  print the pinned FFmpeg version"
}

proc usage_text(command: Str) -> Str {
  if command == "qualify" {
    "usage: build.xsh qualify [-h] --archive ARCHIVE"
  } else if command == "version" {
    "usage: build.xsh version [-h]"
  } else if command == "" {
    "usage: build.xsh [-h] {fetch,build,audit,package,version,qualify} ..."
  } else {
    f"usage: build.xsh {command} [-h] --target TARGET --profile PROFILE"
  }
}

proc print_command_usage(command: Str) {
  print (usage_text(command))
}

proc parser_error(command: Str, message: Str) {
  eprint (usage_text(command))
  if command == "" {
    eprint f"build.xsh: error: {message}"
  } else {
    eprint f"build.xsh {command}: error: {message}"
  }
  exit 2
}

proc option_value(argv: List[Str], index: Int, name: Str, command: Str) -> Str {
  if index + 1 >= argv.len() {
    parser_error(command, f"argument {name}: expected one argument")
  }
  argv[index + 1]
}

proc build_main(argv: List[Str]) -> Result[Int, Error] {
  if argv.len() == 0 {
    parser_error("", "the following arguments are required: command")
  }
  let command = argv[0]
  if command == "-h" or command == "--help" {
    print_usage()
    exit 0
  }
  if command == "version" {
    if argv.len() > 1 {
      if argv[1] == "-h" or argv[1] == "--help" {
        print_command_usage("version")
        exit 0
      }
      let rest = argv[1..argv.len()].join(separator: " ")
      parser_error("version", f"unrecognized arguments: {rest}")
    }
    let sources = source_lib.load_sources(layout.root)?
    let ffmpeg = source_lib.find_source(sources, "ffmpeg")?
    print $ffmpeg.version
    return Ok(0)
  }
  if command not in ["fetch", "build", "audit", "package", "qualify"] {
    parser_error("", f"invalid choice: {command}")
  }
  var target: Str? = null
  var profile: Str? = null
  var archive: Str? = null
  var unknown: List[Str] = []
  var index = 1
  while index < argv.len() {
    let arg = argv[index]
    if arg == "-h" or arg == "--help" {
      print_command_usage(command)
      exit 0
    }
    if command == "qualify" {
      if arg == "--archive" {
        archive = option_value(argv, index, "--archive", command)
        index += 2
      } else if arg.starts_with("--archive=") {
        archive = arg.byte_slice(10)
        index += 1
      } else {
        unknown += [arg]
        index += 1
      }
    } else {
      if arg == "--target" {
        target = option_value(argv, index, "--target", command)
        index += 2
      } else if arg.starts_with("--target=") {
        target = arg.byte_slice(9)
        index += 1
      } else if arg == "--profile" {
        profile = option_value(argv, index, "--profile", command)
        index += 2
      } else if arg.starts_with("--profile=") {
        profile = arg.byte_slice(10)
        index += 1
      } else {
        unknown += [arg]
        index += 1
      }
    }
  }
  if command == "qualify" {
    if unknown.len() > 0 {
      let rest = unknown.join(separator: " ")
      parser_error(command, f"unrecognized arguments: {rest}")
    }
    if archive == null {
      parser_error(command, "the following arguments are required: --archive")
    }
    return qualify_lib.qualify(Path(archive ?? ""), layout)
  }
  if unknown.len() > 0 {
    let rest = unknown.join(separator: " ")
    parser_error(command, f"unrecognized arguments: {rest}")
  }
  var missing: List[Str] = []
  if target == null {
    missing += ["--target"]
  }
  if profile == null {
    missing += ["--profile"]
  }
  if missing.len() > 0 {
    let names = missing.join(separator: ", ")
    parser_error(command, f"the following arguments are required: {names}")
  }
  let chosen_target = target ?? ""
  let chosen_profile = profile ?? ""
  if command == "fetch" {
    let loaded = source_lib.load_profile(layout.root, chosen_profile)?
    let _ = source_lib.target_config(loaded.profile, chosen_target)?
    let sources = source_lib.load_sources(layout.root)?
    source_lib.fetch_profile_sources(loaded.profile, sources, layout.cache)?
    return Ok(0)
  }
  if command == "build" {
    build_lib.build(layout, chosen_target, chosen_profile)?
    return Ok(0)
  }
  if command == "audit" {
    return audit_lib.audit(layout, chosen_target, chosen_profile)
  }
  let _ = package_lib.package(layout, chosen_target, chosen_profile)?
  Ok(0)
}

match build_main(args) {
  Ok(code) => { exit code }
  Err(failure) => {
    eprint f"error: {failure.message}"
    exit 1
  }
}
