##! End-to-end build synthesis, stamp and partial build cleanup.

use build_lib
use common
use hashing
use package_lib
use process_lib
use source_lib
use support
use targets

proc write_script(path: Path, lines: List[Str]) -> Result[Unit, Error] {
  support.write_text(path, lines.join(separator: "\n") + "\n")?
  path.chmod(0o755)?
  Ok(())
}

test build_completes_stage_publishes_stamp_and_cleans_partial_outputs { |ctx|
  let repo = support.repo_root()?
  let root = support.scratch(ctx, "full-build")?
  let native = targets.native_target()?
  let triple = native.triple
  let platform_name = if triple.ends_with("darwin") { "macos" } else { "linux" }
  let arch = if triple.starts_with("aarch64") { "aarch64" } else { "x86_64" }
  let cpu_baseline = if platform_name == "macos" {
    "apple-m1"
  } else if arch == "x86_64" {
    "x86-64-v3 -madx -maes -mpclmul"
  } else {
    "armv8-a+crypto"
  }
  let scripts = root / "scripts"
  scripts.mkdir(parents: true)?
  let _ = fs.copy_tree(repo / "scripts", scripts, parents: true, overwrite: true)?
  let _ = fs.copy_file(repo / "build.xsh", root / "build.xsh", overwrite: true)?
  let patches = root / "patches"
  patches.mkdir(parents: true)?
  support.write_text(patches / "ffmpeg-owned-help.patch", "--- a/README\n+++ b/README\n@@ -1 +1 @@\n-old\n+new\n")?
  let profiles = root / "profiles"
  profiles.mkdir(parents: true)?
  var config: Map[Any] = {}
  config = config.set("platform", platform_name)
  config = config.set("arch", arch)
  config = config.set("cpu_baseline", cpu_baseline)
  if platform_name == "macos" {
    config = config.set("deployment_target", "27.0")
  }
  var targets_map: Map[Any] = {}
  targets_map = targets_map.set(triple, config)
  var profile: Map[Any] = {}
  profile = profile.set("profile", "fixturebuild")
  profile = profile.set("artifact", "tools")
  profile = profile.set("license", "gpl")
  profile = profile.set("sources", ["ffmpeg"])
  profile = profile.set("components", support.map_one("protocols", ["file"]))
  profile = profile.set("targets", targets_map)
  support.write_text(profiles / "fixturebuild.json", json.encode(profile)?)?
  let cache = root / ".work/cache/sources"
  cache.mkdir(parents: true)?
  let payload = root / "payload"
  let source = payload / "ffmpeg"
  source.mkdir(parents: true)?
  (source / "README").write("old\n")?
  for name in ["LICENSE.md", "CREDITS", "COPYING.GPLv2", "COPYING.LGPLv2.1"] {
    (source / name).write(f"notice {name}\n")?
  }
  let header = if arch == "aarch64" { "ARCH_AARCH64" } else { "ARCH_X86_64" }
  let configure = source / "configure"
  let config_lines = [
    r"""#!/bin/sh""",
    r"""mkdir -p ffbuild""",
    r"""printf '#define CONFIG_FILE_PROTOCOL 1\n' > config_components.h""",
    r"""printf 'FFMPEG_CONFIGURATION=--disable-network --enable-avdevice\nCONFIG_ZLIB=yes\nCONFIG_GPL=yes\nCFLAGS=-fPIC\n' > ffbuild/config.mak""",
    f"printf '#define {header} 1\\n' > config.h",
    r"""printf '#define FFMPEG_LICENSE "GPL version 2 or later"\n' >> config.h""",
    "exit 0",
  ]
  let _ = write_script(configure, config_lines)?
  let archive = cache / "ffmpeg-fixture.tar.gz"
  let tar_plan = process.command_argv("tar", ["tar", "-czf", archive.display(), "-C", payload.display(), "ffmpeg"])
  let tar_status = process.run(tar_plan)?
  assert tar_status.ok, "tar failed"
  let digest = hashing.sha256_file(archive)?
  let size = fs.stat(archive)?.size
  var lock_input: Map[Any] = {}
  lock_input = lock_input.set("name", "ffmpeg")
  lock_input = lock_input.set("version", "9.0.2")
  lock_input = lock_input.set("url", "https://127.0.0.1:1/fixture.tar.gz")
  lock_input = lock_input.set("sha256", digest)
  lock_input = lock_input.set("size", size)
  lock_input = lock_input.set("role", "source")
  lock_input = lock_input.set("filename", "ffmpeg-fixture.tar.gz")
  lock_input = lock_input.set("archive_root", "ffmpeg")
  var inputs: List[Any] = [lock_input]
  var lock: Map[Any] = {}
  lock = lock.set("schema_version", 1)
  lock = lock.set("inputs", inputs)
  support.write_text(root / "sources.lock.json", json.encode(lock)?)?
  (root / "bootstrap").mkdir(parents: true)?
  support.write_text(root / "bootstrap/buildlib-tasks.lock", "runtime")?
  let fakebin = root / "fakebin"
  fakebin.mkdir(parents: true)?
  let incomplete = root / "incomplete"
  let incomplete_path = incomplete.display()
  let make_lines = [
    r"""#!/bin/sh""",
    r"""if [ "$1" = "install" ]; then""",
    r"""  for arg in "$@"; do case "$arg" in DESTDIR=*) dest=${arg#DESTDIR=} ;; esac; done""",
    r"""  mkdir -p "$dest/opt/ffmpeg-build/bin" "$dest/opt/ffmpeg-build/include" "$dest/opt/ffmpeg-build/share/man" ;""",
    r"""  printf program > "$dest/opt/ffmpeg-build/bin/ffmpeg" ;""",
    f"  if [ ! -e \"{incomplete_path}\" ]; then printf program > \"$dest/opt/ffmpeg-build/bin/ffprobe\"; fi",
    r"""  printf header > "$dest/opt/ffmpeg-build/include/temporary.h" ;""",
    r"""  printf manual > "$dest/opt/ffmpeg-build/share/man/man1.1" ;""",
    "fi",
    "exit 0",
  ]
  let _ = write_script(fakebin / "make", make_lines)?
  let _ = write_script(fakebin / "strip", ["#!/bin/sh", "exit 0"])?
  let _ = write_script(fakebin / "codesign", ["#!/bin/sh", "exit 0"])?
  let _ = write_script(fakebin / "ldd", ["#!/bin/sh", r"""printf 'musl libc\nVersion 1.2.6\n'"""])?
  let git_plan = process.command_argv("git", ["git", "init", "-q"], cwd: root)
  let git_init = process.run(git_plan)?
  assert git_init.ok, "git init failed"
  let add_plan = process.command_argv("git", ["git", "-C", root.display(), "add", "."])
  let add_status = process.run(add_plan)?
  assert add_status.ok, "git add failed"
  let commit_plan = process.command_argv("git", [
    "git", "-C", root.display(), "-c", "user.email=test@example.invalid",
    "-c", "user.name=test", "commit", "-q", "-m", "init",
  ])
  let commit_status = process.run(commit_plan)?
  assert commit_status.ok, "git commit failed"
  let paths = common.paths(root)
  let old_stage = root / ".work/stage" / triple / "fixturebuild"
  old_stage.mkdir(parents: true)?
  (old_stage / "old").write("old")?
  let old_build = root / ".work/build" / triple / "fixturebuild"
  old_build.mkdir(parents: true)?
  (old_build / "old").write("old")?
  let path_env = support.path_with(fakebin)?
  env ({PATH: path_env}) {
    build_lib.build(paths, triple, "fixturebuild")?
  }?
  let stage = root / ".work/stage" / triple / "fixturebuild"
  let build_dir = root / ".work/build" / triple / "fixturebuild"
  assert !((stage / "old").exists() ?? false), "old stage file retained"
  assert !((build_dir / "old").exists() ?? false), "old build file retained"
  assert (stage / "bin/ffmpeg").is_file() ?? false, "ffmpeg missing"
  assert (stage / "bin/ffprobe").is_file() ?? false, "ffprobe missing"
  assert !((stage / "include").exists() ?? false), "tools stage kept include"
  let manifest_path = stage / "share/ffmpeg-build/manifest.json"
  let manifest = package_lib.parse_stage_manifest(manifest_path)?
  assert common.field_text(manifest, "profile") == "fixturebuild", "manifest profile"
  assert common.field_text(manifest, "target") == triple, "manifest target"
  let stamp_path = build_dir / "stamp.json"
  let stamp = common.read_json(stamp_path)?.require(Map[Any])?
  assert common.field_text(stamp, "target") == triple, "stamp target"
  assert common.field_text(stamp, "profile") == "fixturebuild", "stamp profile"
  assert common.field_text(stamp, "build_xsh_sha256") != "", "stamp lacks builder hash"
  assert common.field_text(stamp, "profile_sha256") == hashing.sha256_file(profiles / "fixturebuild.json")?, "stamp profile hash"
  let stamp_sources = common.field_map(stamp, "sources")
  let stamp_ffmpeg = common.field_map(stamp_sources, "ffmpeg")
  assert common.field_text(stamp_ffmpeg, "version") == "9.0.2", "stamp source version"
  assert common.field_text(stamp_ffmpeg, "sha256") == digest, "stamp source sha"
  assert "--disable-network" in common.field_strings(stamp, "flags"), "stamp flags"
  assert common.field_text(common.field_map(stamp, "toolchain"), "cc") != "", "stamp toolchain"
  let first_manifest = manifest_path.read_bytes()?
  let first_stamp = stamp_path.read_bytes()?
  env ({PATH: path_env}) {
    build_lib.build(paths, triple, "fixturebuild")?
  }?
  assert manifest_path.read_bytes()? == first_manifest, "up-to-date build rewrote manifest"
  assert stamp_path.read_bytes()? == first_stamp, "up-to-date build rewrote stamp"
  let cached_archive = cache / "ffmpeg-fixture.tar.gz"
  let saved_archive = cached_archive.read_bytes()?
  cached_archive.remove()?
  for corrupt in [bytes.from_text("[]"), bytes.from_text("{"), bytes.from_ints([255])?] {
    stamp_path.write(corrupt)?
    let rebuilt = env ({PATH: path_env}) {
      build_lib.build(paths, triple, "fixturebuild")
    }?
    match rebuilt {
      Ok(_) => test.fail("corrupt stamp rebuilt without sources")
      Err(_) => {}
    }
    assert manifest_path.read_bytes()? == first_manifest, "partial rebuild changed manifest"
    assert stamp_path.read_bytes()? == corrupt, "corrupt stamp changed"
  }
  cached_archive.write(saved_archive)?
  incomplete.write("stop")?
  stamp_path.remove(missing_ok: true)?
  let incomplete_build = env ({PATH: path_env}) {
    build_lib.build(paths, triple, "fixturebuild")
  }?
  match incomplete_build {
    Ok(_) => test.fail("incomplete stage build accepted")
    Err(failure) => assert "stage is incomplete after build" in failure.message, failure.message
  }
  assert !(stamp_path.exists() ?? false), "stamp published for incomplete stage"
}

test corrupt_build_stamp_defers_rebuild_until_sources_are_available { |ctx|
  let repo = support.repo_root()?
  let root = support.scratch(ctx, "corrupt-stamp")?
  let target = targets.native_target()?.triple
  let scripts = root / "scripts"
  scripts.mkdir(parents: true)?
  let _ = fs.copy_tree(repo / "scripts", scripts, parents: true, overwrite: true)?
  let _ = fs.copy_file(repo / "build.xsh", root / "build.xsh", overwrite: true)?
  let patches = root / "patches"
  patches.mkdir(parents: true)?
  support.write_text(patches / "ffmpeg-owned-help.patch", "--- a/README\n+++ b/README\n@@ -1 +1 @@\n-old\n+new\n")?
  let profiles = root / "profiles"
  profiles.mkdir(parents: true)?
  support.write_text(profiles / "tools.json", (repo / "profiles/tools.json").read_text()?)?
  let _ = fs.copy_file(repo / "sources.lock.json", root / "sources.lock.json", overwrite: true)?
  (root / "bootstrap").mkdir(parents: true)?
  support.write_text(root / "bootstrap/buildlib-tasks.lock", "runtime")?
  let fake_bin = root / "fakebin"
  fake_bin.mkdir(parents: true)?
  let _ = write_script(fake_bin / "cc", [
    "#!/bin/sh",
    r"""if [ "$1" = "--version" ]; then printf 'GCC fixture\n'; exit 0; fi""",
    r"""if [ "$1" = "-print-sysroot" ]; then printf '/'; exit 0; fi""",
    "exit 1",
  ])?
  let _ = write_script(fake_bin / "ldd", [
    "#!/bin/sh",
    r"""printf 'musl libc (x86_64)\nVersion 1.2.6\n'""",
  ])?
  let _ = write_script(fake_bin / "xcrun", [
    "#!/bin/sh",
    r"""if [ "$3" = "--show-sdk-path" ]; then printf '/fixture/sdk\n'; exit 0; fi""",
    r"""if [ "$3" = "--show-sdk-version" ]; then printf '27.1\n'; exit 0; fi""",
    "exit 1",
  ])?
  let path_env = support.path_with(fake_bin)?
  let paths = common.paths(root)
  let loaded = source_lib.load_profile(root, "tools")?
  let profile = loaded.profile
  let config = source_lib.target_config(profile, target)?
  let toolchain = env ({PATH: path_env}) {
    build_lib.platform_toolchain(config)?
  }?
  let build_dir = paths.build_root / target / "tools"
  let stage = paths.stage_root / target / "tools"
  build_dir.mkdir(parents: true)?
  stage.mkdir(parents: true)?
  let args = build_lib.configure_args_for(profile, target, build_dir, build_dir / "deps", toolchain)?
  let fingerprint = build_lib.build_fingerprint(paths, loaded.path, target, "tools", args, toolchain)?
  for relative in package_lib.notice_paths(profile) {
    support.write_text(stage / relative, "fixture notice")?
  }
  support.write_text(stage / "bin/ffmpeg", "fixture")?
  support.write_text(stage / "bin/ffprobe", "fixture")?
  let manifest_path = stage / "share/ffmpeg-build/manifest.json"
  support.write_text(manifest_path, "{\"fixture\": true}\n")?
  let lock_doc = common.read_json(root / "sources.lock.json")?.require(Map[Any])?
  let inputs = lock_doc.get("inputs")?.require(List[Any])?
  var ffmpeg_filename = ""
  for item in inputs {
    let entry = item.require(Map[Any])?
    if common.field_text(entry, "name") == "ffmpeg" {
      ffmpeg_filename = common.field_text(entry, "filename")
    }
  }
  let cache = paths.cache
  cache.mkdir(parents: true)?
  let destination = cache / ffmpeg_filename
  destination.symlink(to: Path("fixture"))?
  let stamp_path = build_dir / "stamp.json"
  support.write_text(stamp_path, json.encode(support.map_one("fingerprint", fingerprint))?)?
  let source = [
    "use build_lib",
    "use common",
    "let root = Path(args[0])",
    "let target = args[1]",
    r"""let paths = common.paths(root)""",
    r"""match build_lib.build(paths, target, "tools") {""",
    "  Ok(_) => { exit 0 }",
    "  Err(failure) => { eprint $failure.message; exit 1 }",
    "}",
  ].join(separator: "\n") + "\n"
  let manifest_before = manifest_path.read_bytes()?
  let stamp_before = stamp_path.read_bytes()?
  let up_to_date = env ({PATH: path_env}) {
    support.run_snippet(ctx, source, [root.display(), target])
  }?
  assert up_to_date.code == 0, up_to_date.stdout + up_to_date.stderr
  assert f"up to date: {stage}" in up_to_date.stdout, up_to_date.stdout
  assert manifest_path.read_bytes()? == manifest_before, "up-to-date build changed the manifest"
  assert stamp_path.read_bytes()? == stamp_before, "up-to-date build changed the stamp"
  for corrupt in [bytes.from_text("[]"), bytes.from_text("{"), bytes.from_ints([255])?] {
    stamp_path.write(corrupt)?
    let result = env ({PATH: path_env}) {
      support.run_snippet(ctx, source, [root.display(), target])
    }?
    assert result.code != 0, "corrupt stamp rebuilt without sources"
    assert "refusing to replace symlink" in result.stderr, result.stderr
    assert !(f"up to date: {stage}" in result.stdout), result.stdout
    assert manifest_path.read_bytes()? == manifest_before, "partial rebuild changed the manifest"
    assert stamp_path.read_bytes()? == corrupt, "corrupt stamp changed"
  }
}
