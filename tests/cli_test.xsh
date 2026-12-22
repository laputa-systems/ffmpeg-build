##! Process-boundary CLI behavior.

use common
use source_lib
use support

proc locked_ffmpeg_version(root: Path) -> Result[Str, Error] {
  let sources = source_lib.load_sources(root)?
  let ffmpeg = source_lib.find_source(sources, "ffmpeg")?
  Ok(ffmpeg.version)
}

test version_prints_the_locked_release { |ctx|
  let root = support.repo_root()?
  let result = support.run_build(ctx, ["version"], root)?
  let expected = locked_ffmpeg_version(root)?
  assert result.code == 0, result.stderr
  assert result.stdout == f"{expected}\n", result.stdout
  assert result.stderr == "", result.stderr
}

test audit_rejects_a_target_outside_the_profile { |ctx|
  let root = support.repo_root()?
  let result = support.run_build(ctx, ["audit", "--target", "not-a-target", "--profile", "tools"], root)?
  assert result.code == 1, result.stderr
  assert result.stdout == "", result.stdout
  assert result.stderr == "error: target not-a-target is not in profile tools\n", result.stderr
}

test each_targeted_command_reaches_profile_validation { |ctx|
  let root = support.repo_root()?
  for command in ["fetch", "build", "audit", "package"] {
    let result = support.run_build(ctx, [command, "--target", "not-a-target", "--profile", "tools"], root)?
    assert result.code == 1, f"{command}: {result.stderr}"
    assert result.stdout == "", result.stdout
    assert result.stderr == "error: target not-a-target is not in profile tools\n", result.stderr
  }
}

test package_requires_a_profile { |ctx|
  let root = support.repo_root()?
  let result = support.run_build(ctx, ["package", "--target", "aarch64-apple-darwin"], root)?
  assert result.code == 2, result.stderr
  assert result.stdout == "", result.stdout
  let lines = result.stderr.lines()
  assert lines.len() > 0
  assert lines[lines.len() - 1] == "build.xsh package: error: the following arguments are required: --profile", result.stderr
}

test parser_rejects_missing_and_unknown_arguments { |ctx|
  let root = support.repo_root()?
  let cases: List[List[Str]] = [
    [],
    ["unknown"],
    ["fetch", "--profile", "tools"],
    ["qualify"],
    ["version", "extra"],
    ["audit", "--target", "t", "--profile", "p", "--unknown"],
  ]
  for arguments in cases {
    let listed_args = arguments.join(separator: " ")
    let result = support.run_build(ctx, arguments, root)?
    assert result.code == 2, f"{listed_args}: {result.stderr}"
    assert result.stdout == "", result.stdout
    assert "error:" in result.stderr, result.stderr
  }
}

test parser_errors_and_help_name_the_new_command { |ctx|
  let root = support.repo_root()?
  for arguments in [[], ["fetch", "--profile", "tools"], ["package", "--target", "t"], ["qualify"]] {
    let result = support.run_build(ctx, arguments, root)?
    assert result.code == 2, result.stderr
    assert "required" in result.stderr, result.stderr
  }
  let help = support.run_build(ctx, ["--help"], root)?
  assert help.code == 0, help.stderr
  assert "Build, audit, and inspect the pinned FFmpeg profiles." in help.stdout, help.stdout
  assert "build.xsh" in help.stdout, help.stdout
}
