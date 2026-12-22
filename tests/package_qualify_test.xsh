##! Packaging and qualification tests.

use common
use hashing
use package_lib
use process_lib
use qualify_lib
use release_assets
use source_lib
use support
use targets

type StageFixture = {stage: Path, manifest_path: Path, manifest: Map[Any]}
type RepoFixture = {root: Path, paths: common.Paths}

proc create_stage(
  root: Path,
  target: Str,
  profile_name: Str,
  commit: Str,
  qualify_ready: Bool,
) -> Result[StageFixture, Error] {
  let repo = support.repo_root()?
  let profile = source_lib.load_profile(repo, profile_name)?.profile
  let sources = source_lib.load_sources(repo)?
  let lock_ffmpeg = source_lib.find_source(sources, "ffmpeg")?
  let version = lock_ffmpeg.version
  let stage = root / f".work/stage/{target}/{profile_name}"
  let artifact = common.field_text(profile, "artifact")
  for entry in package_lib.license_files(profile) {
    for filename in entry.files {
      let path = stage / f"share/licenses/{entry.name}/{filename}"
      path.parent().mkdir(parents: true)?
      path.write("fixture notice")?
    }
  }
  (stage / "README").write("fixture readme\n")?
  if artifact == "tools" {
    for name in common.TOOLS_PROGRAMS {
      let path = stage / f"bin/{name}"
      path.parent().mkdir(parents: true)?
      path.write("fixture")?
    }
  } else if artifact == "sdk" {
    (stage / "include/libavutil/ffversion.h").parent().mkdir(parents: true)?
    (stage / "include/libavutil/ffversion.h").write("fixture")?
    for name in ["libavcodec", "libavformat", "libavfilter", "libavutil", "libswresample", "libswscale", "dav1d", "zlib"] {
      let archive = stage / f"lib/{name}.a"
      archive.parent().mkdir(parents: true)?
      archive.write("fixture")?
      let pc = stage / f"lib/pkgconfig/{name}.pc"
      pc.parent().mkdir(parents: true)?
      pc.write(r"""prefix=${pcfiledir}/../..""" + "\n")?
    }
    (stage / "include/dav1d/dav1d.h").parent().mkdir(parents: true)?
    (stage / "include/dav1d/dav1d.h").write("fixture")?
    (stage / "include/zlib.h").write("fixture")?
  } else {
    for name in common.TOOLS_PROGRAMS {
      let path = stage / f"bin/{name}"
      path.parent().mkdir(parents: true)?
      path.write("fixture")?
    }
    (stage / "include/libavutil/ffversion.h").parent().mkdir(parents: true)?
    (stage / "include/libavutil/ffversion.h").write("fixture")?
    for library in common.RUNTIME_LIBRARIES {
      let link = stage / common.development_link(library, if target.ends_with("darwin") { "macos" } else { "linux" })
      link.parent().mkdir(parents: true)?
      link.write("fixture")?
      let pc = stage / f"lib/pkgconfig/{library}.pc"
      pc.parent().mkdir(parents: true)?
      pc.write(r"""prefix=${pcfiledir}/../..""" + "\n")?
    }
    if "linux" in target {
      for library in common.RUNTIME_VA_LIBRARIES {
        let path = stage / f"lib/{library}.so.2"
        path.parent().mkdir(parents: true)?
        path.write("fixture")?
      }
    }
  }
  var source_map: Map[Any] = {}
  for name in common.field_strings(profile, "sources") {
    let input = source_lib.find_source(sources, name)?
    var item: Map[Any] = {}
    item = item.set("version", input.version)
    item = item.set("url", input.urls[0])
    item = item.set("sha256", input.sha256)
    source_map = source_map.set(name, item)
  }
  var manifest: Map[Any] = {}
  manifest = manifest.set("profile", profile_name)
  manifest = manifest.set("target", target)
  manifest = manifest.set("sources", source_map)
  var producer: Map[Any] = {}
  producer = producer.set("commit", commit)
  manifest = manifest.set("producer", producer)
  if qualify_ready {
    manifest = manifest.set("contract", 1)
    manifest = manifest.set("configure_args", ["--disable-network"])
    manifest = manifest.set("configure", "--disable-network")
    manifest = manifest.set("components", support.map_one("protocols", ["file"]))
    manifest = manifest.set("requested_components", support.map_one("protocols", ["file"]))
    manifest = manifest.set("auto_selected", {})
    manifest = manifest.set("external_libraries", [])
    manifest = manifest.set("bundled_dependencies", [])
    manifest = manifest.set("frameworks", [])
    manifest = manifest.set("system_libraries", [])
    manifest = manifest.set("toolchain", support.map_three("cc", "fixture", "sysroot", "/", "cpu_baseline", "fixture"))
    manifest = manifest.set("license", "gpl")
    var release: Map[Any] = {}
    let name = f"ffmpeg-{profile_name}-{version}-{target}"
    release = release.set("archive", f"{name}.tar.xz")
    manifest = manifest.set("release", release)
  }
  let manifest_path = stage / "share/ffmpeg-build/manifest.json"
  manifest_path.parent().mkdir(parents: true)?
  manifest_path.write(json.encode(manifest)? + "\n")?
  Ok({stage: stage, manifest_path: manifest_path, manifest: manifest})
}

proc temp_paths(repo: Path, root: Path) -> common.Paths {
  common.Paths(
    root: repo,
    work: root / ".work",
    build_root: root / ".work/build",
    stage_root: root / ".work/stage",
    tmp_root: root / ".work/tmp",
    dist: root / "dist",
    cache: repo / ".work/cache/sources",
  )
}

proc repo_with_fake_tests(ctx: TestContext, label: Str, status: Str) -> Result[RepoFixture, Error] {
  let repo = support.repo_root()?
  let root = support.scratch(ctx, label)?
  root.mkdir(parents: true)?
  let profiles_link = root / "profiles"
  profiles_link.symlink(to: repo / "profiles")?
  let _ = fs.copy_file(repo / "sources.lock.json", root / "sources.lock.json", overwrite: true)?
  let tests = root / "tests"
  tests.mkdir(parents: true)?
  for name in ["qualify-sdk.sh", "qualify-tools.sh", "qualify-runtime.sh", "qualify-fixtures.sh"] {
    let script = tests / name
    let log_path = (tests / "called").display()
    support.write_text(script, [
      "#!/bin/sh",
      f"printf '%s\\n' \"$0\" >> \"{log_path}\"",
      "exit $(cat \"$(dirname \"$0\")/status\")",
    ].join(separator: "\n") + "\n")?
    script.chmod(0o755)?
  }
  support.write_text(tests / "status", status)?
  Ok({root: root, paths: temp_paths(root, root)})
}

test package_writes_archive_and_release_manifest { |ctx|
  let repo = support.repo_root()?
  let root = support.scratch(ctx, "package-ok")?
  let paths = temp_paths(repo, root)
  let target = "aarch64-apple-darwin"
  let commit = support.repeated("e", 40)
  let made = create_stage(root, target, "tools", commit, false)?
  let archive_file = package_lib.package(paths, target, "tools")?
  let version = source_lib.find_source(source_lib.load_sources(repo)?, "ffmpeg")?.version
  assert archive_file.name() == f"ffmpeg-tools-{version}-{target}.tar.xz", archive_file.name()
  let sidecar = common.read_json(paths.dist / f"ffmpeg-tools-{version}-{target}.manifest.json")?.require(Map[Any])?
  let lock_sha = hashing.sha256_file(repo / "sources.lock.json")?
  let template = r"""{"schema_version":1,"product":"ffmpeg-tools","version":"VERSION","target":"TARGET","source_revision":"COMMIT","sources_lock_sha256":"LOCK"}"""
  let expected_text = template
    .replace("VERSION", with: version)
    .replace("TARGET", with: target)
    .replace("COMMIT", with: commit)
    .replace("LOCK", with: lock_sha)
  let expected = json.decode(expected_text)?.require(Map[Any])?
  assert common.json_same(sidecar, expected), "sidecar manifest changed"
  let entries = archive.list(archive_file, .Tar, compression: .Xz)? |> collect()
  var names: List[Str] = []
  for entry in entries {
    names += [entry.path.display()]
    assert (entry.modified ?? 0) == 0, "archive member mtime"
  }
  let root_name = f"ffmpeg-tools-{version}-{target}"
  assert f"{root_name}/bin/ffmpeg" in names, "archive lacks ffmpeg"
  assert f"{root_name}/share/ffmpeg-build/manifest.json" in names, "archive lacks manifest"
  let packaged_manifest = package_lib.parse_stage_manifest(made.manifest_path)?
  let release_entry = common.field_map(packaged_manifest, "release")
  assert common.field_text(release_entry, "archive") == f"ffmpeg-tools-{version}-{target}.tar.xz", "release manifest"
  let _ = made
}

test missing_source_inventory_requires_all_profile_pins { |ctx|
  let root = support.scratch(ctx, "pins")?
  let profile = support.map_one("components", {})
  var profile_map: Map[Any] = profile
  profile_map = profile_map.set("profile", "tools")
  profile_map = profile_map.set("artifact", "tools")
  profile_map = profile_map.set("license", "gpl")
  profile_map = profile_map.set("sources", ["ffmpeg", "dav1d", "zlib", "x265", "webp"])
  let sources = source_lib.load_sources(support.repo_root()?)?
  let mismatched = package_lib.mismatched_source_pins({}, profile_map, sources)?
  assert mismatched == ["ffmpeg", "dav1d", "zlib", "x265", "webp"], f"{mismatched.len()}"
}

test package_reports_incomplete_stage_and_invalid_identity { |ctx|
  let repo = support.repo_root()?
  let root = support.scratch(ctx, "package-invalid")?
  let paths = temp_paths(repo, root)
  let target = "aarch64-apple-darwin"
  let stage = root / f".work/stage/{target}/tools"
  match package_lib.package(paths, target, "tools") {
    Ok(_) => test.fail("incomplete stage packaged")
    Err(failure) => assert failure.message == f"stage {stage} is incomplete; run build first", failure.message
  }
  let commit = support.repeated("e", 40)
  let made = create_stage(root, target, "tools", commit, false)?
  let valid = made.manifest
  var stale_sources = common.field_map(valid, "sources")
  var dav1d = common.field_map(stale_sources, "dav1d")
  dav1d = dav1d.set("sha256", support.repeated("0", 64))
  stale_sources = stale_sources.set("dav1d", dav1d)
  stale_sources = stale_sources.remove("zlib")
  var no_sources = valid
  no_sources = no_sources.remove("sources")
  var bad_profile = valid
  bad_profile = bad_profile.set("profile", "runtime")
  var bad_target = valid
  bad_target = bad_target.set("target", "x86_64-unknown-linux-musl")
  var no_producer = valid
  no_producer = no_producer.remove("producer")
  var empty_map: Map[Any] = {}
  var empty_producer = valid
  empty_producer = empty_producer.set("producer", empty_map)
  var stale = valid
  stale = stale.set("sources", stale_sources)
  var empty_sources = valid
  empty_sources = empty_sources.set("sources", empty_map)
  let cases = [
    {manifest: bad_profile, message: f"stage manifest is for runtime/{target}"},
    {manifest: bad_target, message: "stage manifest is for tools/x86_64-unknown-linux-musl"},
    {manifest: no_sources, message: "stage manifest FFmpeg version disagrees with sources.lock.json"},
    {manifest: empty_sources, message: "stage manifest FFmpeg version disagrees with sources.lock.json"},
    {manifest: no_producer, message: "stage manifest producer commit is not a commit hash"},
    {manifest: empty_producer, message: "stage manifest producer commit is not a commit hash"},
    {manifest: stale, message: "stage manifest sources disagree with sources.lock.json: dav1d, zlib"},
  ]
  for item in cases {
    let original = json.encode(item.manifest)? + "\n"
    made.manifest_path.write(original)?
    match package_lib.package(paths, target, "tools") {
      Ok(_) => test.fail(f"{item.message}: accepted")
      Err(failure) => assert failure.message == item.message, failure.message
    }
    assert made.manifest_path.read_text()? == original, "manifest changed"
    assert !(paths.dist.exists() ?? false), "dist created"
  }
}

test manifest_reader_and_malformed_manifest_records { |ctx|
  let repo = support.repo_root()?
  let root = support.scratch(ctx, "manifest-reader")?
  let paths = temp_paths(repo, root)
  let target = "aarch64-apple-darwin"
  let stage = root / f".work/stage/{target}/tools"
  let check = common.audit_new()
  let missing = package_lib.read_manifest(check, stage)?
  assert missing.check.results == [false] and missing.manifest.keys().len() == 0, "missing manifest read"
  let made = create_stage(root, target, "tools", support.repeated("e", 40), false)?
  let present = package_lib.read_manifest(common.audit_new(), stage)?
  assert present.check.results == [true] and common.json_same(present.manifest, made.manifest), "present manifest read"
  let cases = [
    {text: "{}", message: "manifest root must not be empty"},
    {text: "[]", message: "manifest root must be an object"},
    {text: "{\"sources\":[]}", message: "manifest sources must be an object"},
    {text: "{\"sources\":{\"ffmpeg\":null}}", message: "manifest source ffmpeg must be an object"},
    {text: "{\"producer\":[]}", message: "manifest producer must be an object"},
    {text: "{\"producer\":{\"commit\":12}}", message: "manifest producer.commit must be a string"},
    {text: "{\"toolchain\":[]}", message: "manifest toolchain must be an object"},
    {text: "{\"toolchain\":{\"libc\":null}}", message: "manifest toolchain.libc must be a string"},
    {text: "{\"toolchain\":{\"cc\":12}}", message: "manifest toolchain.cc must be a string"},
    {text: "{\"toolchain\":{\"sysroot\":[]}}", message: "manifest toolchain.sysroot must be a string"},
    {text: "{\"toolchain\":{\"cpu_baseline\":true}}", message: "manifest toolchain.cpu_baseline must be a string"},
    {text: "{\"libraries\":[]}", message: "manifest libraries must be an object"},
    {text: "{\"libraries\":{\"libavutil\":null}}", message: "manifest libraries.libavutil must be an object"},
    {text: "{\"libraries\":{\"libavutil\":{\"file\":[]}}}", message: "manifest libraries.libavutil.file must be a string"},
    {text: "{\"libraries\":{\"libavutil\":{\"links\":\"lib/alias\"}}}", message: "manifest libraries.libavutil.links must be a list of strings"},
    {text: "{\"libraries\":{\"libavutil\":{\"links\":[1]}}}", message: "manifest libraries.libavutil.links must be a list of strings"},
  ]
  for item in cases {
    made.manifest_path.write(item.text)?
    match package_lib.parse_stage_manifest(made.manifest_path) {
      Ok(_) => test.fail(f"{item.text}: accepted")
      Err(failure) => assert item.message in failure.message, failure.message
    }
    let read = package_lib.read_manifest(common.audit_new(), stage)?
    assert read.check.results == [false], f"{item.text}: readable"
  }
  made.manifest_path.write("{")?
  let invalid_json = package_lib.read_manifest(common.audit_new(), stage)?
  assert invalid_json.check.results == [false], "invalid JSON readable"
  var library_manifest = made.manifest
  library_manifest = library_manifest.set("libraries", support.map_json(r"""{"libavutil":{"file":"lib/libavutil.60.dylib"}}""")?)
  made.manifest_path.write(json.encode(library_manifest)?)?
  let preserved = package_lib.parse_stage_manifest(made.manifest_path)?
  assert common.json_same(preserved, library_manifest), "library without links changed"
  let _ = paths
}

test package_reports_symlinked_stage_and_only_runtime_keeps_symlinks { |ctx|
  let repo = support.repo_root()?
  let root = support.scratch(ctx, "package-links")?
  let paths = temp_paths(repo, root)
  let target = "aarch64-apple-darwin"
  let commit = support.repeated("e", 40)
  let made = create_stage(root, target, "tools", commit, false)?
  let actual = made.stage.parent() / "previous-stage"
  made.stage.rename(to: actual)?
  made.stage.symlink(to: actual)?
  match package_lib.package(paths, target, "tools") {
    Ok(_) => test.fail("symlinked stage packaged")
    Err(failure) => assert failure.message == f"archive source is not a directory: {made.stage}", failure.message
  }
  assert !(paths.dist.exists() ?? false), "dist created"
  made.stage.remove()?
  let tools_stage = create_stage(root, target, "tools", commit, false)?
  let tools_lib = tools_stage.stage / "lib"
  tools_lib.mkdir(parents: true)?
  (tools_lib / "payload").write("fixture")?
  (tools_lib / "alias").symlink(to: Path("payload"))?
  match package_lib.package(paths, target, "tools") {
    Ok(_) => test.fail("tools symlink packaged")
    Err(failure) => assert failure.message == "tools stages carry no symlinks; found lib/alias", failure.message
  }
  assert !(paths.dist.exists() ?? false), "dist created"
  let runtime_stage = create_stage(root, target, "runtime", commit, false)?
  let library = runtime_stage.stage / "lib/libavutil.dylib"
  let versioned = library.parent() / "libavutil.1.dylib"
  library.rename(to: versioned)?
  library.symlink(to: Path("libavutil.1.dylib"))?
  let archive_file = package_lib.package(paths, target, "runtime")?
  let entries = archive.list(archive_file, .Tar, compression: .Xz)? |> collect()
  var found_symlink = false
  for entry in entries {
    if entry.path.display().ends_with("/lib/libavutil.dylib") {
      let link_value = entry.link_name
      let target_path = if link_value == null { "" } else { (link_value ?? Path("")).display() }
      assert target_path == "libavutil.1.dylib", target_path
      found_symlink = true
    }
  }
  assert found_symlink, "runtime symlink missing from archive"
}

type QualifyFixture = {
  root: Path,
  paths: common.Paths,
  archive: Path,
  manifest_path: Path,
  manifest: Map[Any],
  stage: Path,
  target: Str,
  version: Str,
  name: Str,
  tests_dir: Path,
}

proc qualification_fixture(
  ctx: TestContext,
  label: Str,
  status: Str,
  profile_name: Str = "tools",
) -> Result[QualifyFixture, Error] {
  let setup = repo_with_fake_tests(ctx, label, status)?
  let target = targets.native_target()?.triple
  let made = create_stage(setup.root, target, profile_name, support.repeated("e", 40), true)?
  let version = source_lib.find_source(source_lib.load_sources(support.repo_root()?)?, "ffmpeg")?.version
  let name = f"ffmpeg-{profile_name}-{version}-{target}"
  let archive = setup.root / f"{name}.tar.xz"
  let _ = release_assets.create_archive(made.stage, archive, mtime: 0, prefix: name)?
  Ok(QualifyFixture(
    root: setup.root, paths: setup.paths, archive:, manifest_path: made.manifest_path,
    manifest: made.manifest, stage: made.stage, target:, version:, name:,
    tests_dir: setup.root / "tests",
  ))
}

proc rewrite_archive(fixture: QualifyFixture, mtime: Int = 0) -> Result[Unit, Error] {
  fixture.archive.remove(missing_ok: true)?
  let _ = release_assets.create_archive(fixture.stage, fixture.archive, mtime:, prefix: fixture.name)?
  Ok(())
}

proc write_manifest_file(fixture: QualifyFixture, manifest: Map[Any]) -> Result[Unit, Error] {
  fixture.manifest_path.write(json.encode(manifest)? + "\n")?
  Ok(())
}

test qualify_checks_artifact_manifest_and_propagates_script_status { |ctx|
  let fixture = qualification_fixture(ctx, "qualify-ok", "0")?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 0, "accepted fixture rejected"
  assert (fixture.tests_dir / "called").is_file() ?? false, "qualification script did not run"
  (fixture.tests_dir / "status").write("1")?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 1, "failing script status not propagated"
  (fixture.tests_dir / "status").write("0")?
  var manifest = fixture.manifest
  var sources_map = common.field_map(manifest, "sources")
  var dav1d = common.field_map(sources_map, "dav1d")
  dav1d = dav1d.set("sha256", support.repeated("0", 64))
  sources_map = sources_map.set("dav1d", dav1d)
  manifest = manifest.set("sources", sources_map)
  write_manifest_file(fixture, manifest)?
  rewrite_archive(fixture)?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 1, "mismatched source pin accepted"
  fixture.manifest_path.write("{")?
  rewrite_archive(fixture)?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 1, "invalid manifest accepted"
  (fixture.tests_dir / "called").remove(missing_ok: true)?
  write_manifest_file(fixture, fixture.manifest)?
  rewrite_archive(fixture, mtime: 1)?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 1, "non-normalized archive accepted"
  assert !((fixture.tests_dir / "called").exists() ?? false), "rejected archive ran qualification script"
}

test qualify_reports_missing_notices_and_bounded_prefix_leaks { |ctx|
  let fixture = qualification_fixture(ctx, "qualify-leaks", "0")?
  (fixture.stage / "README").remove()?
  for index in range(11) {
    let name = f"leaked-{index:02}.txt"
    (fixture.stage / name).write("fixture from /example/.work/build/ffmpeg")?
  }
  rewrite_archive(fixture)?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 1, "missing notices and leaks accepted"
}

test qualify_requires_xz_content { |ctx|
  let fixture = qualification_fixture(ctx, "qualify-uncompressed", "0")?
  fixture.archive.remove()?
  let plan = process.command_argv("tar", ["tar", "-cf", fixture.archive.display(), "-C", fixture.stage.display(), "."])
  let status = process.run(plan)?
  assert status.ok, "tar failed"
  match qualify_lib.qualify(fixture.archive, fixture.paths) {
    Ok(_) => test.fail("uncompressed archive accepted")
    Err(_) => {}
  }
}

test qualify_rejects_conflicting_manifest_identity { |ctx|
  let fixture = qualification_fixture(ctx, "qualify-identity", "0")?
  let cases = [
    {manifest: fixture.manifest.set("profile", "runtime"), field: "profile"},
    {manifest: fixture.manifest.set("target", "x86_64-unknown-linux-musl"), field: "target"},
    {manifest: fixture.manifest.set("producer", support.map_one("commit", "missing")), field: "producer"},
    {manifest: fixture.manifest.set("release", support.map_one("archive", "old.tar.xz")), field: "release"},
    {manifest: fixture.manifest.remove("toolchain"), field: "toolchain"},
  ]
  for item in cases {
    var changed = item.manifest
    if item.field == "target" and fixture.target == "x86_64-unknown-linux-musl" {
      changed = fixture.manifest.set("target", "aarch64-apple-darwin")
    }
    write_manifest_file(fixture, changed)?
    rewrite_archive(fixture)?
    assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 1, f"{item.field}: accepted"
  }
  var version_changed = common.field_map(fixture.manifest, "sources")
  var ffmpeg = common.field_map(version_changed, "ffmpeg")
  ffmpeg = ffmpeg.set("version", "0.0.0")
  version_changed = version_changed.set("ffmpeg", ffmpeg)
  write_manifest_file(fixture, fixture.manifest.set("sources", version_changed))?
  rewrite_archive(fixture)?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 1, "version mismatch accepted"
}

test qualify_runtime_checks_extracted_library_bytes_and_links { |ctx|
  let setup = repo_with_fake_tests(ctx, "qualify-runtime", "0")?
  let target = targets.native_target()?.triple
  let made = create_stage(setup.root, target, "runtime", support.repeated("e", 40), true)?
  let platform_name = if target.ends_with("darwin") { "macos" } else { "linux" }
  let suffix = if platform_name == "macos" { "dylib" } else { "so" }
  var manifest = made.manifest
  var libraries: Map[Any] = {}
  for library in common.RUNTIME_LIBRARIES {
    let link = f"lib/{library}.{suffix}"
    let file = f"lib/{library}.1.{suffix}"
    (made.stage / link).remove(missing_ok: true)?
    (made.stage / file).write("fixture")?
    (made.stage / link).symlink(to: Path(f"{library}.1.{suffix}"))?
    var entry: Map[Any] = {}
    entry = entry.set("file", file)
    entry = entry.set("links", [link])
    entry = entry.set(common.identity_key(platform_name), f"{library}.1")
    entry = entry.set("sha256", hashing.sha256_file(made.stage / file)?)
    libraries = libraries.set(library, entry)
  }
  if platform_name == "linux" {
    for library in common.RUNTIME_VA_LIBRARIES {
      let path = f"lib/{library}.so.2"
      var entry: Map[Any] = {}
      entry = entry.set("file", path)
      entry = entry.set("links", [])
      entry = entry.set("soname", f"{library}.so.2")
      entry = entry.set("sha256", hashing.sha256_file(made.stage / path)?)
      libraries = libraries.set(library, entry)
    }
  }
  manifest = manifest.set("libraries", libraries)
  let version = source_lib.find_source(source_lib.load_sources(support.repo_root()?)?, "ffmpeg")?.version
  let name = f"ffmpeg-runtime-{version}-{target}"
  let archive = setup.root / f"{name}.tar.xz"
  let fixture = QualifyFixture(
    root: setup.root, paths: setup.paths, archive:, manifest_path: made.manifest_path,
    manifest:, stage: made.stage, target:, version:, name:, tests_dir: setup.root / "tests",
  )
  write_manifest_file(fixture, manifest)?
  rewrite_archive(fixture)?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 0, "complete runtime rejected"
  let avutil_entry = common.field_map(libraries, "libavutil")
  let avutil_file = made.stage / common.field_text(avutil_entry, "file")
  let original = avutil_file.read_bytes()?
  avutil_file.write("changed binary")?
  rewrite_archive(fixture)?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 1, "changed library bytes accepted"
  avutil_file.write(original)?
  let link_path = made.stage / f"lib/libavutil.{suffix}"
  link_path.remove()?
  link_path.symlink(to: Path(f"libavcodec.1.{suffix}"))?
  rewrite_archive(fixture)?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 1, "wrong link accepted"
  link_path.remove()?
  link_path.symlink(to: Path(f"libavutil.1.{suffix}"))?
  write_manifest_file(fixture, manifest.remove("libraries"))?
  rewrite_archive(fixture)?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 1, "missing libraries key accepted"
}

test qualify_test_only_profile_selects_fixture_script { |ctx|
  let native = targets.native_target()?
  if native.os != "linux" {
    test.skip("fixtures profile builds only Linux targets")
    return
  }
  let fixture = qualification_fixture(ctx, "qualify-fixtures", "0", "fixtures")?
  assert qualify_lib.qualify(fixture.archive, fixture.paths)? == 0, "fixtures archive rejected"
  let called = (fixture.tests_dir / "called").read_text()?
  assert "qualify-fixtures.sh" in called, called
}

