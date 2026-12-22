##! Stage synthesis, layout, symlink and filesystem tests.

use audit_lib
use build_lib
use common
use hashing
use package_lib
use process_lib
use qualify_lib
use release_assets
use source_lib
use support

proc write_source_tree(root: Path, files: List[Str], marker: Str) -> Result[Map[Path], Error] {
  var result: Map[Path] = {}
  for name in files {
    let path = root / name
    path.parent().mkdir(parents: true)?
    path.write(f"{name} notice\n")?
    result = result.set(name, path)
  }
  let _ = marker
  Ok(result)
}

type Pair = {key: Str, value: Str}
type RuntimeTree = {regular: List[Str], links: List[Pair]}

test manifest_matches_generated_configuration_and_source_lock { |ctx|
  let repo = support.repo_root()?
  let scratch = support.scratch(ctx, "manifest")?
  let work = scratch / "work"
  let stage = scratch / "stage"
  let ffbuild = work / "ffbuild"
  ffbuild.mkdir(parents: true)?
  (ffbuild / "config.mak").write("FFMPEG_CONFIGURATION=--enable-libdav1d --prefix=/opt/ffmpeg-build\nCONFIG_LIBDAV1D=yes\n")?
  (work / "config_components.h").write("#define CONFIG_MOVTEXT_DECODER 1\n#define CONFIG_AV1_DECODER 1\n#define CONFIG_FILE_PROTOCOL 1\n")?
  (work / "config.h").write("#define FFMPEG_LICENSE \"LGPL version 2.1 or later\"\n")?
  let target = "aarch64-apple-darwin"
  let profile = support.map_json(
    r"""{"profile":"fixture","artifact":"sdk","license":"lgpl","sources":["zlib","ffmpeg","dav1d"],"components":{"decoders":["mov_text"],"protocols":["file"]},"targets":{"aarch64-apple-darwin":{"platform":"macos","arch":"aarch64","bundled_dependencies":["zlib","dav1d"],"frameworks":["CoreMedia"],"system_libraries":["fixture-system"]}}}""",
  )?
  let args = ["--enable-libdav1d", "--prefix=/opt/ffmpeg-build"]
  let toolchain = support.map_one("cc", "Apple Clang fixture")
  let paths = common.paths(repo)
  let manifest = package_lib.manifest_for(paths, profile, target, work, stage, args, toolchain)?
  let commit = package_lib.git_commit(repo)?
  let sources = source_lib.load_sources(repo)?
  let expected = support.map_json(
    f"""{{\"contract\":1,\"profile\":\"fixture\",\"target\":\"aarch64-apple-darwin\",\"producer\":{{\"repository\":\"laputa-systems/ffmpeg-build\",\"commit\":\"{commit}\"}},\"configure\":\"--enable-libdav1d --prefix=/opt/ffmpeg-build\",\"configure_args\":[\"--enable-libdav1d\",\"--prefix=/opt/ffmpeg-build\"],\"components\":{{\"decoders\":[\"av1\",\"movtext\"],\"protocols\":[\"file\"]}},\"requested_components\":{{\"decoders\":[\"mov_text\"],\"protocols\":[\"file\"]}},\"auto_selected\":{{\"decoders\":[\"av1\"]}},\"external_libraries\":[\"dav1d\"],\"bundled_dependencies\":[\"zlib\",\"dav1d\"],\"frameworks\":[\"CoreMedia\"],\"system_libraries\":[\"fixture-system\"],\"toolchain\":{{\"cc\":\"Apple Clang fixture\"}},\"license\":\"LGPL version 2.1 or later\"}}""",
  )?
  var source_map: Map[Any] = {}
  for name in ["zlib", "ffmpeg", "dav1d"] {
    let input = source_lib.find_source(sources, name)?
    var entry: Map[Any] = {}
    entry = entry.set("version", input.version)
    entry = entry.set("sha256", input.sha256)
    entry = entry.set("url", input.urls[0])
    source_map = source_map.set(name, entry)
  }
  var wanted: Map[Any] = expected
  wanted = wanted.set("sources", source_map)
  assert common.json_same(manifest, wanted), "manifest fields changed"
  assert !("libraries" in manifest), "sdk manifest gained libraries"
}

test manifest_for_runtime_records_libraries_and_sdk_omits_them { |ctx|
  let repo = support.repo_root()?
  let scratch = support.scratch(ctx, "manifest-runtime")?
  let work = scratch / "work"
  let stage = scratch / "stage"
  let ffbuild = work / "ffbuild"
  ffbuild.mkdir(parents: true)?
  (ffbuild / "config.mak").write("FFMPEG_CONFIGURATION=--disable-network\n")?
  (work / "config_components.h").write("#define CONFIG_FILE_PROTOCOL 1\n")?
  (work / "config.h").write("#define FFMPEG_LICENSE \"LGPL version 2.1 or later\"\n")?
  let target = "aarch64-apple-darwin"
  let profile = support.map_json(
    r"""{"profile":"fixture","artifact":"runtime","license":"lgpl","sources":["ffmpeg"],"components":{"protocols":["file"]},"targets":{"aarch64-apple-darwin":{"platform":"macos","arch":"aarch64","bundled_dependencies":[],"frameworks":[],"system_libraries":[]}}}""",
  )?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let otool = bin / "otool"
  support.write_text(otool, [
    "#!/bin/sh",
    r"""for arg in "$@"; do file=$arg; done""",
    r"""name=$(basename "$file" | sed 's/\.\([0-9][0-9]*\)\.[0-9]*\.[0-9]*\.dylib/.\1.dylib/')""",
    r"""printf 'Load command 0\n cmd LC_ID_DYLIB\n name @rpath/%s (offset 24)\n' "$name" """,
  ].join(separator: "\n") + "\n")?
  otool.chmod(0o755)?
  let lib_dir = stage / "lib"
  lib_dir.mkdir(parents: true)?
  for library in common.RUNTIME_LIBRARIES {
    let file_name = f"{library}.63.4.100.dylib"
    let major = f"{library}.63.dylib"
    let developer = f"{library}.dylib"
    (lib_dir / file_name).write(library)?
    (lib_dir / major).symlink(to: Path(file_name))?
    (lib_dir / developer).symlink(to: Path(file_name))?
  }
  let path_env = support.path_with(bin)?
  let manifest = env ({PATH: path_env}) {
    package_lib.manifest_for(
      common.paths(repo), profile, target, work, stage, ["--disable-network"], support.map_one("cc", "fixture"),
    )?
  }?
  let libraries = common.field_map(manifest, "libraries")
  assert libraries.keys().len() == common.RUNTIME_LIBRARIES.len(), "runtime libraries"
  let codec = common.field_map(libraries, "libavcodec")
  assert common.field_text(codec, "file") == "lib/libavcodec.63.4.100.dylib", "library file"
  assert common.field_text(codec, "install_name") == "@rpath/libavcodec.63.dylib", "install name"
  assert common.field_strings(codec, "links") == ["lib/libavcodec.63.dylib", "lib/libavcodec.dylib"], "links"
}

test producer_identity_and_configured_license_must_be_present { |ctx|
  let scratch = support.scratch(ctx, "identity")?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let git = bin / "git"
  support.write_text(git, [
    r"""#!/bin/sh""",
    r"""printf '%s\n' "$GIT_FIXTURE";""",
  ].join(separator: "\n") + "\n")?
  git.chmod(0o755)?
  let path_env = support.path_with(bin)?
  let invalid_cases = ["", "A" + support.repeated("a", 39), support.repeated("a", 39), support.repeated("a", 40) + " more"]
  for invalid in invalid_cases {
    env ({PATH: path_env, GIT_FIXTURE: invalid}) {
      match package_lib.git_commit(scratch) {
        Ok(_) => test.fail(f"{invalid}: invalid commit accepted")
        Err(failure) => assert ", not a commit hash" in failure.message, failure.message
      }
    }?
  }
  let root = scratch / "root"
  let config = root / "config.h"
  config.parent().mkdir(parents: true)?
  config.write("#define FFMPEG_LICENSE \"\"\n#define OTHER_LICENSE \"GPL\"\n")?
  match package_lib.parse_license(root) {
    Ok(_) => test.fail("missing FFMPEG_LICENSE accepted")
    Err(failure) => assert failure.message == f"no FFMPEG_LICENSE in {config}", failure.message
  }
  let repo = support.repo_root()?
  let commit = package_lib.git_commit(repo)?
  assert rx"^[0-9a-f]{40}$".matches(commit), commit
}

test writes_canonical_manifest_to_consumer_path { |ctx|
  let scratch = support.scratch(ctx, "write-manifest")?
  let manifest = support.map_json(r"""{"z":[1],"a":"fixture"}""")?
  package_lib.write_manifest(scratch, manifest)?
  let relative = scratch / "share/ffmpeg-build/manifest.json"
  let expected = "{\n  \"a\": \"fixture\",\n  \"z\": [\n    1\n  ]\n}\n"
  assert relative.read_text()? == expected, relative.read_text()?
}

test installs_source_notices_and_labels_the_artifact { |ctx|
  let scratch = support.scratch(ctx, "notices")?
  let source_root = scratch / "sources"
  let ffmpeg_files = ["LICENSE.md", "COPYING.GPLv2", "COPYING.LGPLv2.1", "CREDITS"]
  let zlib_files = ["LICENSE"]
  let ffmpeg_dir = source_root / "ffmpeg"
  let zlib_dir = source_root / "zlib"
  for name in ffmpeg_files {
    ffmpeg_dir.mkdir(parents: true)?
    (ffmpeg_dir / name).write(f"ffmpeg:{name} notice\n")?
  }
  zlib_dir.mkdir(parents: true)?
  (zlib_dir / "LICENSE").write("zlib:LICENSE notice\n")?
  var source_dirs: Map[Path] = {}
  source_dirs = source_dirs.set("ffmpeg", ffmpeg_dir)
  source_dirs = source_dirs.set("zlib", zlib_dir)
  let cases = [
    {artifact: "sdk", test_only: false, details: [
      "include/            FFmpeg, dav1d, and zlib headers",
      "lib/*.a             static FFmpeg libraries, libdav1d.a, libz.a",
      "lib/pkgconfig/      relocatable pkg-config files; use pkg-config --static",
    ]},
    {artifact: "runtime", test_only: false, details: [
      "bin/ffmpeg, bin/ffprobe   headless; no network protocols; lavfi is the only device; load lib/ relative to bin/",
      "lib/                shared libavcodec, libavdevice, libavformat, libavfilter, libavutil, libswresample, libswscale",
      "                    with dav1d and zlib linked in; keep the version symlinks",
      "include/            FFmpeg headers",
      r"""lib/pkgconfig/      relocatable pkg-config files for shared linking (prefix=${pcfiledir}/../..)""",
    ]},
    {artifact: "tools", test_only: true, details: [
      "bin/ffmpeg, bin/ffprobe   static, test-only fixture generator; not a runtime; GPL",
    ]},
    {artifact: "tools", test_only: false, details: [
      "bin/ffmpeg, bin/ffprobe   static, headless; no network protocols; lavfi is the only device",
    ]},
  ]
  var index = 0
  for item in cases {
    let license_name = if item.artifact == "sdk" { "lgpl" } else { "gpl" }
    var profile_text = ""
    if item.test_only {
      profile_text = f"{{\"profile\":\"{item.artifact}\",\"artifact\":\"{item.artifact}\",\"license\":\"{license_name}\",\"test_only\":true,\"sources\":[\"ffmpeg\",\"zlib\"]}}"
    } else {
      profile_text = f"{{\"profile\":\"{item.artifact}\",\"artifact\":\"{item.artifact}\",\"license\":\"{license_name}\",\"sources\":[\"ffmpeg\",\"zlib\"]}}"
    }
    let profile = support.map_json(profile_text)?
    let stage = scratch / f"stage-{item.artifact}-{item.test_only}"
    if item.artifact == "tools" and !item.test_only {
      let placeholder = stage / "share/licenses/ffmpeg"
      placeholder.mkdir(parents: true)?
    }
    package_lib.install_notices(profile, "x86_64-unknown-linux-musl", source_dirs, stage)?
    let entries = fs.walk(stage, gitignore: false, hidden: true)?.collect()
    var files: List[Str] = []
    for entry in entries {
      if entry.kind == "file" {
        files += [entry.path.relative_to(stage).display()]
      }
    }
    var expected_files = ["README", "share/licenses/ffmpeg/LICENSE.md", "share/licenses/ffmpeg/CREDITS", "share/licenses/ffmpeg/COPYING.LGPLv2.1", "share/licenses/zlib/LICENSE"]
    if license_name == "gpl" {
      expected_files += ["share/licenses/ffmpeg/COPYING.GPLv2"]
    }
    assert common.sorted_strings(files) == common.sorted_strings(expected_files), f"{item.artifact}/{item.test_only}: {files.join(separator: ", ")}"
    var expected_lines = [
      f"FFmpeg {item.artifact} for x86_64-unknown-linux-musl",
      "Built by https://github.com/laputa-systems/ffmpeg-build from pinned upstream sources.",
      "",
    ]
    expected_lines += item.details
    expected_lines += [
      "share/ffmpeg-build/manifest.json   sources, configuration, components, toolchain",
      "share/licenses/     upstream licenses and notices for ffmpeg, zlib",
    ]
    let expected_readme = expected_lines.join(separator: "\n") + "\n"
    assert (stage / "README").read_text()? == expected_readme, f"README mismatch for {item.artifact}/{item.test_only}"
    index += 1
  }
}

test prunes_only_the_unshipped_files_for_each_stage { |ctx|
  let scratch = support.scratch(ctx, "prune")?
  let paths = [
    ["share/man/manual", ""], ["share/ffmpeg/preset", ""], ["share/doc/readme", ""], ["share/examples/example", ""],
    ["include/header", "header"], ["lib/library", "library"], ["bin/ffplay", "unsupported"],
    ["bin/ffmpeg", "tool"], ["bin/ffprobe", "tool"], ["share/licenses/notice", "license"],
  ]
  let cases = [
    {artifact: "sdk", retained: ["include/header", "lib/library"]},
    {artifact: "runtime", retained: ["include/header", "lib/library", "bin/ffmpeg", "bin/ffprobe"]},
    {artifact: "tools", retained: ["bin/ffmpeg", "bin/ffprobe"]},
  ]
  for item in cases {
    let stage = scratch / item.artifact
    for entry in paths {
      let relative = entry[0]
      let payload = entry[1]
      if item.artifact == "tools" and relative == "bin/ffplay" {
        continue
      }
      let path = stage / relative
      path.parent().mkdir(parents: true)?
      path.write(payload)?
    }
    package_lib.prune_stage(stage, item.artifact)?
    let entries = fs.walk(stage, gitignore: false, hidden: true)?.collect()
    var files: List[Str] = []
    for entry in entries {
      if entry.kind == "file" {
        files += [entry.path.relative_to(stage).display()]
      }
    }
    var retained = common.sorted_strings(item.retained)
    retained += ["share/licenses/notice"]
    retained = common.sorted_strings(retained)
    assert common.sorted_strings(files) == retained, f"{item.artifact}: {files.join(separator: ", ")}"
    assert common.is_dir(stage / "bin") == (item.artifact != "sdk"), f"{item.artifact} bin dir"
  }
}

proc write_logging_tool(path: Path, log: Path) -> Result[Unit, Error] {
  let log_path = log.display()
  let lines = [
    "#!/bin/sh",
    f"printf '%s %s\\n' \"$0\" \"$*\" >> \"{log_path}\"",
    "exit 0",
  ]
  support.write_text(path, lines.join(separator: "\n") + "\n")?
  path.chmod(0o755)?
  Ok(())
}

test finishes_programs_and_signs_only_real_macos_libraries { |ctx|
  let scratch = support.scratch(ctx, "finish")?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let log = scratch / "log"
  let _ = write_logging_tool(bin / "strip", log)?
  let _ = write_logging_tool(bin / "codesign", log)?
  let path_env = support.path_with(bin)?
  let stage = scratch / "stage"
  (stage / "bin").mkdir(parents: true)?
  let ffmpeg = stage / "bin/ffmpeg"
  let ffprobe = stage / "bin/ffprobe"
  ffmpeg.write("program")?
  ffprobe.write("program")?
  for platform_name in ["macos", "linux"] {
    log.write("")?
    env ({PATH: path_env}) {
      build_lib.finish_programs(support.map_one("platform", platform_name), stage)?
    }?
    let text = log.read_text()?
    if platform_name == "macos" {
      assert f"strip {ffmpeg.display()}" in text, text
      assert f"codesign --force --sign - {ffmpeg.display()}" in text, text
      assert f"strip {ffprobe.display()}" in text, text
    } else {
      assert f"strip --strip-all {ffmpeg.display()}" in text, text
      assert !("codesign" in text), text
    }
  }
  let library_dir = stage / "lib"
  library_dir.mkdir(parents: true)?
  let library = library_dir / "libavcodec.60.1.dylib"
  library.write("library")?
  let link = library_dir / "libavcodec.dylib"
  link.symlink(to: Path(library.name()))?
  (library_dir / "libavcodec.a").write("static")?
  log.write("")?
  env ({PATH: path_env}) {
    build_lib.sign_libraries(support.map_one("platform", "macos"), stage)?
  }?
  let signed = log.read_text()?
  assert f"codesign --force --sign - {library.display()}" in signed, signed
  assert !(link.display() in signed), signed
  log.write("")?
  env ({PATH: path_env}) {
    build_lib.sign_libraries(support.map_one("platform", "linux"), stage)?
  }?
  assert log.read_text()? == "", "linux signed libraries"
}

test normalizes_pkg_config_keys_without_rewriting_other_files { |ctx|
  let scratch = support.scratch(ctx, "normalize-pc")?
  match package_lib.normalize_pc(scratch) {
    Ok(_) => test.fail("missing pkgconfig directory accepted")
    Err(failure) => assert failure.message == f"no pkg-config directory in {scratch}", failure.message
  }
  let pc_dir = scratch / "lib/pkgconfig"
  pc_dir.mkdir(parents: true)?
  let pc = pc_dir / "libavcodec.pc"
  let unrelated = pc_dir / "README"
  unrelated.write("keep\n")?
  let stage_text = scratch.display()
  pc.write(f"prefix={stage_text}\nexec_prefix=/opt/ffmpeg-build\nlibdir=/lib\nincludedir=/include\nsharedlibdir=/lib64\nCflags: -I{stage_text}/include -I/opt/ffmpeg-build/include\nLibs: -lavcodec\nLibs.private: -lm -lz\n")?
  package_lib.normalize_pc(scratch)?
  let normalized = [
    r"""prefix=${pcfiledir}/../..""",
    r"""exec_prefix=${prefix}""",
    r"""libdir=${prefix}/lib""",
    r"""includedir=${prefix}/include""",
    r"""sharedlibdir=${libdir}""",
    r"""Cflags: -I${pcfiledir}/../../include -I${pcfiledir}/../../include""",
    "Libs: -lavcodec",
    "Libs.private: -lm -lz",
  ].join(separator: "\n") + "\n"
  assert pc.read_text()? == normalized, pc.read_text()?
  package_lib.drop_static_link_flags(scratch)?
  let dropped = normalized.replace("Libs.private: -lm -lz", with: "Libs.private:")
  assert pc.read_text()? == dropped, pc.read_text()?
  assert unrelated.read_bytes()? == bytes.from_text("keep\n"), "unrelated file changed"
}

test normalize_pc_removes_build_prefix { |ctx|
  let scratch = support.scratch(ctx, "normalize-pc-2")?
  let pc_dir = scratch / "lib/pkgconfig"
  pc_dir.mkdir(parents: true)?
  let pc = pc_dir / "libavcodec.pc"
  pc.write([
    "prefix=/build/prefix",
    r"""exec_prefix=${prefix}""",
    r"""libdir=${exec_prefix}/lib""",
    r"""includedir=${prefix}/include""",
    "",
    "Name: libavcodec",
    "Version: 1",
    r"""Libs: -L${libdir} -lavcodec""",
    r"""Cflags: -I${includedir}""",
  ].join(separator: "\n") + "\n")?
  package_lib.normalize_pc(scratch)?
  let text = pc.read_text()?
  assert r"""prefix=${pcfiledir}/../..""" in text, text
  assert !("/build/prefix" in text), text
  assert r"""libdir=${prefix}/lib""" in text, text
}

test prune_stage_keeps_manifest_and_tools_stage_keeps_only_programs { |ctx|
  let scratch = support.scratch(ctx, "prune-manifest")?
  let stage = scratch / "stage"
  (stage / "share/man").mkdir(parents: true)?
  (stage / "share/ffmpeg/examples").mkdir(parents: true)?
  let manifest = stage / "share/ffmpeg-build/manifest.json"
  manifest.parent().mkdir(parents: true)?
  manifest.write("{\"contract\": 1}")?
  package_lib.prune_stage(stage, "sdk")?
  assert !((stage / "share/man").exists() ?? false), "man removed"
  assert !((stage / "share/ffmpeg").exists() ?? false), "ffmpeg examples removed"
  assert manifest.is_file() ?? false, "manifest removed"
  let tools_stage = scratch / "tools"
  for relative in ["bin/ffmpeg", "bin/ffprobe", "lib/libavcodec.a", "include/libavutil/avutil.h"] {
    let path = tools_stage / relative
    path.parent().mkdir(parents: true)?
    path.write("")?
  }
  package_lib.prune_stage(tools_stage, "tools")?
  assert (tools_stage / "bin/ffmpeg").is_file() ?? false, "ffmpeg"
  assert (tools_stage / "bin/ffprobe").is_file() ?? false, "ffprobe"
  assert !((tools_stage / "lib").exists() ?? false), "lib"
  assert !((tools_stage / "include").exists() ?? false), "include"
}

test build_prefix_leaks { |ctx|
  let root = support.scratch(ctx, "leaks")?
  let stage = support.scratch(ctx, "leaks-stage")?
  let clean = stage / "lib/clean.a"
  let dirty = stage / "lib/dirty.a"
  clean.parent().mkdir(parents: true)?
  clean.write("./libavutil/log.c")?
  let root_text = root.display()
  dirty.write(f"{root_text}/.work/build/x.c")?
  let leaked = audit_lib.build_prefix_leaks(stage, root)?
  assert leaked == ["lib/dirty.a"], leaked.join(separator: ", ")
}

test linker_responses_write_expected_files { |ctx|
  let scratch = support.scratch(ctx, "responses")?
  build_lib.write_linker_responses(scratch)?
  assert (scratch / "ld-program.rsp").read_text()? == common.linker_response("$ORIGIN/../lib"), "program"
  assert (scratch / "ld-library.rsp").read_text()? == common.linker_response("$ORIGIN"), "library"
}

test stage_complete_requires_every_artifact_file { |ctx|
  let repo = support.repo_root()?
  let scratch = support.scratch(ctx, "complete")?
  let runtime_profile = source_lib.load_profile(repo, "runtime")?.profile
  let runtime_stage = scratch / "runtime"
  let _ = write_stage_notices(runtime_profile, runtime_stage)?
  for relative in ["bin/ffmpeg", "bin/ffprobe", "include/libavutil/ffversion.h", "share/ffmpeg-build/manifest.json"] {
    let path = runtime_stage / relative
    path.parent().mkdir(parents: true)?
    path.write("fixture")?
  }
  for library in common.RUNTIME_LIBRARIES {
    let pc = runtime_stage / f"lib/pkgconfig/{library}.pc"
    pc.parent().mkdir(parents: true)?
    pc.write("fixture")?
    let versioned = runtime_stage / f"lib/{library}.so.1.0.0"
    versioned.parent().mkdir(parents: true)?
    versioned.write("fixture")?
  }
  assert !package_lib.stage_complete(runtime_stage, runtime_profile, "linux"), "linux runtime accepted without development links"
  for library in common.RUNTIME_LIBRARIES {
    let link = runtime_stage / f"lib/{library}.so"
    link.symlink(to: Path(f"{library}.so.1.0.0"))?
  }
  for library in common.RUNTIME_VA_LIBRARIES {
    let path = runtime_stage / f"lib/{library}.so.2"
    path.write("fixture")?
  }
  assert package_lib.stage_complete(runtime_stage, runtime_profile, "linux"), "complete linux runtime rejected"
  for library in common.RUNTIME_VA_LIBRARIES {
    let path = runtime_stage / f"lib/{library}.so.2"
    path.remove()?
    assert !package_lib.stage_complete(runtime_stage, runtime_profile, "linux"), f"missing {library} accepted"
    path.write("fixture")?
  }
  assert !package_lib.stage_complete(runtime_stage, runtime_profile, "macos"), "macos complete without dylibs"
  (runtime_stage / "share/licenses/ffmpeg/COPYING.GPLv2").remove()?
  assert !package_lib.stage_complete(runtime_stage, runtime_profile, "linux"), "missing notice accepted"
}

proc write_stage_notices(profile: Map[Any], stage: Path) -> Result[Unit, Error] {
  for relative in package_lib.notice_paths(profile) {
    let path = stage / relative
    path.parent().mkdir(parents: true)?
    path.write("fixture")?
  }
  Ok(())
}

test stage_tree_preserves_links_and_rejects_special_files { |ctx|
  let stage = support.scratch(ctx, "stage-tree")?
  let library_dir = stage / "lib"
  let nested = library_dir / "objects"
  nested.mkdir(parents: true)?
  let binary = nested / "object"
  binary.write("object bytes")?
  let objects_link = library_dir / "objects-link"
  objects_link.symlink(to: Path("objects"))?
  let object_link = library_dir / "object-link"
  object_link.symlink(to: Path("objects/object"))?
  let tree = package_lib.stage_tree(stage)?
  assert tree.regular.keys() == ["lib/objects/object"], tree.regular.keys().join(separator: ", ")
  var links = tree.links
  assert links.get("lib/objects-link")? == "objects", "dir link"
  assert links.get("lib/object-link")? == "objects/object", "file link"
  let pipe = stage / "pipe"
  fs.mkfifo(pipe, 0o600)?
  match package_lib.stage_tree(stage) {
    Ok(_) => test.fail("special file accepted")
    Err(failure) => assert f"stage contains a special file: {pipe.display()}" in failure.message, failure.message
  }
}

test stage_links_rejects_all_bad_links_in_sorted_order { |ctx|
  let stage = support.scratch(ctx, "stage-links")?
  (stage / "lib").mkdir(parents: true)?
  let z = stage / "lib/z"
  z.symlink(to: Path("missing"))?
  let a = stage / "lib/a"
  a.symlink(to: Path("missing"))?
  match package_lib.stage_links(stage) {
    Ok(_) => test.fail("bad links accepted")
    Err(failure) => assert failure.message == "unsafe symlinks in stage: lib/a -> missing: dangling; lib/z -> missing: dangling", failure.message
  }
}

test runtime_manifest_reads_library_identities_and_hashes { |ctx|
  let scratch = support.scratch(ctx, "runtime-manifest")?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let readelf = bin / "readelf"
  support.write_text(readelf, [
    r"""#!/bin/sh""",
    r"""for arg in "$@"; do file=$arg; done""",
    r"""base=$(basename "$file")""",
    r"""case "$base" in *.so.*.*.*) name=$(printf '%s' "$base" | sed 's/\.so\..*/.so.60/') ;; *) name=$base ;; esac""",
    r"""printf ' 0x1 (SONAME) Library soname: [%s]\n' "$name";""",
  ].join(separator: "\n") + "\n")?
  readelf.chmod(0o755)?
  let otool = bin / "otool"
  support.write_text(otool, [
    r"""#!/bin/sh""",
    r"""for arg in "$@"; do file=$arg; done""",
    r"""name=$(basename "$file" | sed 's/\.\([0-9][0-9]*\)\.[0-9]*\.[0-9]*\.dylib/.\1.dylib/')""",
    r"""printf 'Load command 0\n cmd LC_ID_DYLIB\n name @rpath/%s (offset 24)\n' "$name";""",
  ].join(separator: "\n") + "\n")?
  otool.chmod(0o755)?
  let path_env = support.path_with(bin)?
  for platform_name in ["linux", "macos"] {
    let stage = support.scratch(ctx, f"runtime-stage-{platform_name}")?
    let library_dir = stage / "lib"
    library_dir.mkdir(parents: true)?
    var expected: Map[Any] = {}
    for library in common.RUNTIME_LIBRARIES {
      if platform_name == "linux" {
        let file_name = f"{library}.so.60.1.100"
        let major_link = f"{library}.so.60"
        let developer_link = f"{library}.so"
        let identity = major_link
        let field_name = "soname"
        let binary = library_dir / file_name
        binary.write(file_name)?
        (library_dir / major_link).symlink(to: Path(file_name))?
        (library_dir / developer_link).symlink(to: Path(major_link))?
        var item: Map[Any] = {}
        item = item.set("file", f"lib/{file_name}")
        item = item.set("links", common.sorted_strings([f"lib/{major_link}", f"lib/{developer_link}"]))
        item = item.set(field_name, identity)
        item = item.set("sha256", hashing.sha256_file(binary)?)
        expected = expected.set(library, item)
      } else {
        let file_name = f"{library}.60.1.100.dylib"
        let major_link = f"{library}.60.dylib"
        let developer_link = f"{library}.dylib"
        let identity = f"@rpath/{major_link}"
        let field_name = "install_name"
        let binary = library_dir / file_name
        binary.write(file_name)?
        (library_dir / major_link).symlink(to: Path(file_name))?
        (library_dir / developer_link).symlink(to: Path(major_link))?
        var item: Map[Any] = {}
        item = item.set("file", f"lib/{file_name}")
        item = item.set("links", common.sorted_strings([f"lib/{major_link}", f"lib/{developer_link}"]))
        item = item.set(field_name, identity)
        item = item.set("sha256", hashing.sha256_file(binary)?)
        expected = expected.set(library, item)
      }
    }
    if platform_name == "linux" {
      for library in common.RUNTIME_VA_LIBRARIES {
        let binary = library_dir / f"{library}.so.2"
        binary.write(binary.name())?
        var item: Map[Any] = {}
        item = item.set("file", f"lib/{binary.name()}")
        item = item.set("links", [])
        item = item.set("soname", binary.name())
        item = item.set("sha256", hashing.sha256_file(binary)?)
        expected = expected.set(library, item)
      }
    }
    let actual = env ({PATH: path_env}) {
      package_lib.runtime_libraries_manifest(stage, platform_name)?
    }?
    assert common.json_same(actual, expected), f"{platform_name}: {json.encode(actual)?}"
  }
}

test runtime_manifest_reports_invalid_links_and_incomplete_layout { |ctx|
  let stage = support.scratch(ctx, "runtime-invalid")?
  (stage / "lib").mkdir(parents: true)?
  let first = stage / "lib/a"
  first.symlink(to: Path("missing"))?
  let second = stage / "lib/z"
  second.symlink(to: Path("missing"))?
  match package_lib.runtime_libraries_manifest(stage, "linux") {
    Ok(_) => test.fail("dangling links accepted")
    Err(failure) => assert failure.message == "unsafe symlinks in stage: lib/a -> missing: dangling; lib/z -> missing: dangling", failure.message
  }
  first.remove()?
  second.remove()?
  match package_lib.runtime_libraries_manifest(stage, "linux") {
    Ok(_) => test.fail("empty layout accepted")
    Err(failure) => {
      var expected_problems: List[Str] = []
      for library in common.RUNTIME_LIBRARIES {
        expected_problems += [f"{library}: expected one versioned library file, found none"]
      }
      expected_problems += ["libva: missing lib/libva.so.2", "libva-drm: missing lib/libva-drm.so.2"]
      let separator = "; "
      let expected = f"runtime library layout: {expected_problems.join(separator: separator)}"
      assert failure.message == expected, failure.message
    }
  }
}

proc linux_runtime_tree() -> RuntimeTree {
  var regular: List[Str] = []
  var links: List[Pair] = []
  var index = 60
  for library in common.RUNTIME_LIBRARIES {
    let real = f"{library}.so.{index}.1.100"
    regular += [f"lib/{real}"]
    links += [{key: f"lib/{library}.so.{index}", value: real}]
    links += [{key: f"lib/{library}.so", value: f"{library}.so.{index}"}]
    index += 1
  }
  for library in common.RUNTIME_VA_LIBRARIES {
    regular += [f"lib/{library}.so.2"]
  }
  RuntimeTree(regular: regular, links: links)
}

test linux_requires_bundled_va_libraries_and_layout { |ctx|
  let tree = linux_runtime_tree()
  let links = support.str_map(tree.links)
  let regular = tree.regular.to_set()
  let layout = package_lib.library_layout(regular, links, "linux")?
  assert layout.problems.len() == 0, layout.problems.join(separator: "; ")
  let entry = layout.entries.get("libavcodec") ?? package_lib.LayoutEntry(file: "", links: [], major: 0)
  assert entry == package_lib.LayoutEntry(file: "lib/libavcodec.so.60.1.100", links: ["lib/libavcodec.so", "lib/libavcodec.so.60"], major: 60), "layout entry"
  assert common.library_identity_name("libavcodec", 60, "linux") == "libavcodec.so.60", "identity"
  var reduced_regular = regular
  reduced_regular = reduced_regular.remove("lib/libva-drm.so.2")
  let missing = package_lib.library_layout(reduced_regular, links, "linux")?
  assert missing.problems.len() == 1 and "libva-drm" in missing.problems[0], missing.problems.join(separator: "; ")
}

test macos_layout { |ctx|
  var regular: List[Str] = []
  var pairs: List[Pair] = []
  for library in common.RUNTIME_LIBRARIES {
    regular += [f"lib/{library}.61.2.100.dylib"]
    pairs += [{key: f"lib/{library}.61.dylib", value: f"{library}.61.2.100.dylib"}]
    pairs += [{key: f"lib/{library}.dylib", value: f"{library}.61.2.100.dylib"}]
  }
  let layout = package_lib.library_layout(regular.to_set(), support.str_map(pairs), "macos")?
  assert layout.problems.len() == 0, layout.problems.join(separator: "; ")
  let entry = layout.entries.get("libswscale") ?? package_lib.LayoutEntry(file: "", links: [], major: 0)
  assert entry.links == ["lib/libswscale.61.dylib", "lib/libswscale.dylib"], entry.links.join(separator: ", ")
  assert common.library_identity_name("libswscale", 61, "macos") == "@rpath/libswscale.61.dylib", "identity"
}

test layout_rejects_missing_links_extra_libraries_wrong_target_and_duplicates { |ctx|
  let tree = linux_runtime_tree()
  var links = support.str_map(tree.links)
  var regular = tree.regular
  links = links.remove("lib/libavutil.so")
  regular += ["lib/libdav1d.so.7.0.0", "lib/libavcodec.a"]
  let bad = package_lib.library_layout(regular.to_set(), links, "linux")?
  assert bad.problems.len() == 2, bad.problems.join(separator: "; ")
  assert "missing symlink lib/libavutil.so" in bad.problems[0], bad.problems[0]
  assert "lib/libdav1d.so.7.0.0" in bad.problems[1] and "lib/libavcodec.a" in bad.problems[1], bad.problems[1]
  var wrong_links = support.str_map(tree.links)
  wrong_links = wrong_links.set("lib/libavcodec.so", "libavutil.so.63.1.100")
  let wrong = package_lib.library_layout(tree.regular.to_set(), wrong_links, "linux")?
  assert wrong.problems == ["libavcodec: lib/libavcodec.so does not resolve to lib/libavcodec.so.60.1.100"], wrong.problems.join(separator: "; ")
  var duplicate_regular = tree.regular
  duplicate_regular += ["lib/libavcodec.so.60.2.100"]
  var duplicate_links = support.str_map(tree.links)
  duplicate_links = duplicate_links.set("lib/libdav1d.so", "libdav1d.so.7.0.0")
  let duplicate = package_lib.library_layout(duplicate_regular.to_set(), duplicate_links, "linux")?
  let separator = "; "
  let expected = "libavcodec: expected one versioned library file, found lib/libavcodec.so.60.1.100, lib/libavcodec.so.60.2.100"
    + separator + "unexpected files in lib/: lib/libavcodec.so.60.1.100, lib/libavcodec.so.60.2.100"
    + separator + "unexpected symlinks: lib/libavcodec.so, lib/libavcodec.so.60, lib/libdav1d.so"
  assert duplicate.problems.join(separator: separator) == expected, duplicate.problems.join(separator: separator)
}

test symlink_problems_accepts_chains_and_rejects_each_violation { |ctx|
  let soname_chain = support.str_map([
    {key: "lib/libavcodec.so", value: "libavcodec.so.63.4.100"},
    {key: "lib/libavcodec.so.63", value: "libavcodec.so.63.4.100"},
  ])
  assert package_lib.symlink_problems(soname_chain, ["lib/libavcodec.so.63.4.100"].to_set()).len() == 0, "soname chain"
  let chain = support.str_map([
    {key: "lib/libavcodec.so", value: "libavcodec.so.63"},
    {key: "lib/libavcodec.so.63", value: "libavcodec.so.63.4.100"},
  ])
  assert package_lib.symlink_problems(chain, ["lib/libavcodec.so.63.4.100"].to_set()).len() == 0, "chain"
  assert package_lib.resolve_link("lib/libavcodec.so", chain) == "lib/libavcodec.so.63.4.100", "resolve"
  let absolute = support.str_map([{key: "lib/libz.so", value: "/usr/lib/libz.so.1"}])
  let absolute_problems = package_lib.symlink_problems(absolute, set.empty())
  assert absolute_problems.len() == 1 and "absolute" in absolute_problems[0], "absolute"
  for target in ["../share/x", "..", ".", "pkgconfig/libavcodec.pc", "pkgconfig\\libavcodec.pc", "./libavcodec.so.63"] {
    let links = support.str_map([{key: "lib/libavcodec.so", value: target}])
    let problems = package_lib.symlink_problems(links, ["share/x", "lib/pkgconfig/libavcodec.pc"].to_set())
    assert problems.len() == 1 and "not a sibling in lib/" in problems[0], f"{target}: {problems.len()}"
  }
  let dangling = support.str_map([{key: "lib/libavcodec.so", value: "libavcodec.so.63.4.100"}])
  let dangling_problems = package_lib.symlink_problems(dangling, set.empty())
  assert dangling_problems.len() == 1 and "dangling" in dangling_problems[0], "dangling"
  for link in ["bin/ffmpeg", "lib/pkgconfig/libavcodec.pc", "libavcodec.so"] {
    let links = support.str_map([{key: link, value: "libavcodec.so.63.4.100"}])
    let problems = package_lib.symlink_problems(links, ["lib/libavcodec.so.63.4.100"].to_set())
    assert problems.len() == 1 and "only directly in lib/" in problems[0], f"{link}: {problems.len()}"
  }
  let cycle = support.str_map([{key: "lib/a.so", value: "b.so"}, {key: "lib/b.so", value: "a.so"}])
  let cycle_problems = package_lib.symlink_problems(cycle, set.empty())
  assert cycle_problems.len() == 2 and [problem for problem in cycle_problems if "cycle" in problem].len() == 2, "cycle"
  let mixed = support.str_map([
    {key: "bin/item", value: "libcodec.so"},
    {key: "lib/absolute", value: "/usr/lib/libcodec.so"},
    {key: "lib/other", value: "missing"},
  ])
  assert package_lib.symlink_problems(mixed, set.empty()) == [
    "bin/item: symlinks are allowed only directly in lib/",
    "lib/absolute -> /usr/lib/libcodec.so: absolute target",
    "lib/other -> missing: dangling",
  ], "mixed"
  let joined = support.str_map([
    {key: "lib/a", value: "b"}, {key: "lib/b", value: "c"}, {key: "lib/c", value: "b"},
  ])
  assert package_lib.symlink_problems(joined, set.empty()) == [
    "lib/a -> b: symlink cycle", "lib/b -> c: symlink cycle", "lib/c -> b: symlink cycle",
  ], "joined cycle"
  let leaves = support.str_map([
    {key: "lib/libavcodec.so", value: "libavcodec.so.63"},
    {key: "lib/libavcodec.so.63", value: "../escape"},
  ])
  let leaves_problems = package_lib.symlink_problems(leaves, ["escape"].to_set())
  assert leaves_problems.len() == 2 and [problem for problem in leaves_problems if "not a sibling in lib/" in problem].len() == 2, "leaves"
}

test stage_links_keeps_soname_links_and_rejects_unsafe_links { |ctx|
  let stage = support.scratch(ctx, "stage-soname")?
  (stage / "lib").mkdir(parents: true)?
  (stage / "lib/libavcodec.so.63.4.100").write("elf")?
  let link1 = stage / "lib/libavcodec.so"
  link1.symlink(to: Path("libavcodec.so.63.4.100"))?
  let link2 = stage / "lib/libavcodec.so.63"
  link2.symlink(to: Path("libavcodec.so.63.4.100"))?
  let links = package_lib.stage_links(stage)?
  assert links.get("lib/libavcodec.so")? == "libavcodec.so.63.4.100", "soname"
  let outside = stage.parent() / "outside.so"
  outside.write("outside")?
  let cases = support.str_map([
    {key: "lib/libz.so", value: outside.display()},
    {key: "lib/libescape.so", value: "../../outside.so"},
    {key: "lib/libdangling.so", value: "libmissing.so.1"},
    {key: "bin/ffmpeg", value: "../lib/libavcodec.so.63.4.100"},
  ])
  for entry in cases {
    let link = stage / entry.key
    link.parent().mkdir(parents: true)?
    link.symlink(to: Path(entry.value))?
    match package_lib.stage_links(stage) {
      Ok(_) => test.fail(f"{entry.key}: accepted")
      Err(_) => {}
    }
    link.remove()?
  }
  let linked_dir = stage / "lib/linked"
  linked_dir.symlink(to: Path("real"))?
  (stage / "lib/real").mkdir(parents: true)?
  (stage / "lib/real/libavcodec.so.63.4.100").write("elf")?
  match package_lib.stage_links(stage) {
    Ok(_) => test.fail("symlinked directory accepted")
    Err(_) => {}
  }
}

test pc_problems_and_shared_only_runtime_pc { |ctx|
  let runtime_pc = [
    r"""prefix=${pcfiledir}/../..""",
    r"""exec_prefix=${prefix}""",
    r"""libdir=${prefix}/lib""",
    r"""includedir=${prefix}/include""",
    "",
    "Name: libavcodec",
    "Description: FFmpeg codec library",
    "Version: 63.4.100",
    "Requires:",
    "Requires.private: libswresample >= 6.4.100, libavutil >= 61.3.100",
    "Conflicts:",
    r"""Libs: -L${libdir}  -lavcodec""",
    "Libs.private:",
    r"""Cflags: -I${includedir}""",
  ].join(separator: "\n") + "\n"
  assert audit_lib.pc_problems(runtime_pc).len() == 0, "valid pc"
  let scratch = support.scratch(ctx, "pc-problems")?
  let stage = scratch / "stage"
  let pc = stage / "lib/pkgconfig/libavcodec.pc"
  pc.parent().mkdir(parents: true)?
  let root_text = scratch.display()
  pc.write(f"prefix=/opt/ffmpeg-build\nLibs.private: -L{root_text}/deps/lib -ldav1d -lz -lm -lva\n")?
  package_lib.normalize_pc(stage)?
  package_lib.drop_static_link_flags(stage)?
  assert audit_lib.pc_problems(pc.read_text()?).len() == 0, pc.read_text()?
  assert "Libs.private:\n" in pc.read_text()?, pc.read_text()?
  assert "Requires.private: libswresample" in runtime_pc, "requires"
  let bad_prefix = audit_lib.pc_problems("prefix=/sdk=a\nCflags: -I/usr/include:unused\n")
  assert bad_prefix.len() == 3, bad_prefix.join(separator: "; ")
  let resource = audit_lib.pc_problems(runtime_pc + "resource=some=label /opt/sdk\n")
  assert resource.len() == 1 and "absolute path" in resource[0], resource.join(separator: "; ")
  let flags = audit_lib.pc_problems(runtime_pc + "Libs.private: -lz\nLibs: -ldav1d\n")
  assert flags.len() == 2, flags.join(separator: "; ")
  let webp = audit_lib.pc_problems(runtime_pc + "Libs: -lwebp -lsharpyuv\n")
  assert webp.len() == 1 and "bundled library flag" in webp[0], webp.join(separator: "; ")
}

test runtime_stage_prunes_keeps_libraries_and_headers { |ctx|
  let stage = support.scratch(ctx, "runtime-prune")?
  for relative in ["bin/ffmpeg", "bin/ffprobe", "lib/libavcodec.so.63.4.100", "include/libavutil/avutil.h", "share/man/man1/ffmpeg.1"] {
    let path = stage / relative
    path.parent().mkdir(parents: true)?
    path.write("x")?
  }
  let link = stage / "lib/libavcodec.so"
  link.symlink(to: Path("libavcodec.so.63.4.100"))?
  package_lib.prune_stage(stage, "runtime")?
  assert (stage / "bin/ffmpeg").is_file() ?? false, "ffmpeg"
  assert (stage / "lib/libavcodec.so").is_symlink() ?? false, "link"
  assert (stage / "include/libavutil/avutil.h").is_file() ?? false, "header"
  assert !((stage / "share/man").exists() ?? false), "man"
}

test archive_round_trips_soname_links { |ctx|
  let scratch = support.scratch(ctx, "archive-links")?
  let stage = scratch / "stage"
  (stage / "lib").mkdir(parents: true)?
  (stage / "lib/libavcodec.so.63.4.100").write("elf")?
  let bin = stage / "bin"
  bin.mkdir(parents: true)?
  (bin / "ffmpeg").write("exe")?
  let link = stage / "lib/libavcodec.so"
  link.symlink(to: Path("libavcodec.so.63.4.100"))?
  let archive_path = release_assets.create_archive(stage, scratch / "first.tar.xz", mtime: 0, prefix: "root")?
  let destination = scratch / "out"
  let _ = archive.extract(archive_path, destination, .Tar)?
  let extracted = destination / "root/lib/libavcodec.so"
  assert (extracted.is_symlink() ?? false) and extracted.read_bytes()? == bytes.from_text("elf"), "symlink lost"
}

test archive_member_problems_and_extracted_library_problems { |ctx|
  let escape = common.ArchiveMemberInfo(name: "root/../evil", kind: "file", linkname: "", uid: 0, gid: 0, mtime: 0)
  let link = common.ArchiveMemberInfo(name: "root/link", kind: "symlink", linkname: "missing", uid: 0, gid: 0, mtime: 0)
  let outside = common.ArchiveMemberInfo(name: "other/file", kind: "file", linkname: "", uid: 0, gid: 0, mtime: 0)
  assert qualify_lib.archive_member_problems([escape, link, outside], "root") == [
    "unsafe path root/../evil", "outside root other/file", "link: symlinks are allowed only directly in lib/",
  ], "member problems"
  let wrong_owner = common.ArchiveMemberInfo(name: "root/owner", kind: "file", linkname: "", uid: 1, gid: 0, mtime: 0)
  let wrong_group = common.ArchiveMemberInfo(name: "root/group", kind: "file", linkname: "", uid: 0, gid: 1, mtime: 0)
  let unsupported = common.ArchiveMemberInfo(name: "root/fifo", kind: "other", linkname: "", uid: 0, gid: 0, mtime: 0)
  let outside_link = common.ArchiveMemberInfo(name: "other/lib/alias", kind: "symlink", linkname: "missing", uid: 0, gid: 0, mtime: 0)
  assert qualify_lib.archive_member_problems([wrong_owner, wrong_group, unsupported, outside_link], "root") == [
    "non-normalized owner or mtime: root/owner", "non-normalized owner or mtime: root/group",
    "not a file, directory, or symlink: root/fifo", "outside root other/lib/alias",
  ], "metadata problems"
  let unnamed = common.ArchiveMemberInfo(name: ".", kind: "dir", linkname: "", uid: 0, gid: 0, mtime: 0)
  let wrong_type = common.ArchiveMemberInfo(name: "root", kind: "file", linkname: "", uid: 0, gid: 0, mtime: 0)
  assert qualify_lib.archive_member_problems([unnamed, wrong_type], "root") == [
    "outside root .", "archive root is not a directory: root",
  ], "root problems"
  let real = common.ArchiveMemberInfo(name: "root/lib/libavcodec.so.63.4.100", kind: "file", linkname: "", uid: 0, gid: 0, mtime: 0)
  for target in ["/usr/lib/libavcodec.so.63", "../../../etc/passwd", "libavcodec.so.62.0.0"] {
    let bad_link = common.ArchiveMemberInfo(name: "root/lib/libavcodec.so", kind: "symlink", linkname: target, uid: 0, gid: 0, mtime: 0)
    let problems = qualify_lib.archive_member_problems([real, bad_link], "root")
    assert problems.len() == 1, target
  }
  let hardlink = common.ArchiveMemberInfo(name: "root/lib/libavcodec.so", kind: "other", linkname: "root/lib/libavcodec.so.63.4.100", uid: 0, gid: 0, mtime: 0)
  assert qualify_lib.archive_member_problems([real, hardlink], "root").len() == 1, "hardlink"
}

test extracted_library_problems_reports_each_diagnostic { |ctx|
  let stage = support.scratch(ctx, "extracted-probs")?
  let payload = stage / "lib/payload.dylib"
  payload.parent().mkdir(parents: true)?
  payload.write("fixture library")?
  let alias = stage / "lib/alias.dylib"
  alias.symlink(to: Path(payload.name()))?
  let unrelated = stage / "XXXX"
  unrelated.write("unrelated archive file")?
  let libraries = support.map_json(
    f"""{{\"libavcodec\":{{\"file\":\"lib/missing.dylib\"}},\"libavdevice\":{{\"sha256\":\"{hashing.sha256_file(unrelated)?}\",\"install_name\":\"@rpath/libavdevice.dylib\"}},\"libavutil\":{{\"file\":\"lib/payload.dylib\",\"sha256\":\"{hashing.sha256_file(payload)?}\"}},\"libswscale\":{{\"file\":\"lib/alias.dylib\"}}}}""",
  )?
  assert qualify_lib.extracted_library_problems(stage, libraries, "macos")? == [
    "libraries libavcodec, libavdevice, libavutil, libswscale",
    "libavcodec: lib/missing.dylib is not a regular file",
    "libavdevice: an unrecorded file is not a regular file",
    "libavutil: no install_name",
    "libswscale: lib/alias.dylib is not a regular file",
  ], "problems"
  let valid_stage = support.scratch(ctx, "extracted-valid")?
  var valid_libraries: Map[Any] = {}
  for library in common.RUNTIME_LIBRARIES {
    let file = f"lib/{library}.so.63.4.100"
    let real = valid_stage / file
    real.parent().mkdir(parents: true)?
    real.write("elf")?
    let link = f"lib/{library}.so"
    (valid_stage / link).symlink(to: Path(f"{library}.so.63.4.100"))?
    var entry: Map[Any] = {}
    entry = entry.set("file", file)
    entry = entry.set("links", [link])
    entry = entry.set("soname", f"{library}.so.63")
    entry = entry.set("sha256", hashing.sha256_file(real)?)
    valid_libraries = valid_libraries.set(library, entry)
  }
  for library in common.RUNTIME_VA_LIBRARIES {
    let file = f"lib/{library}.so.2"
    let real = valid_stage / file
    real.write("elf va")?
    var entry: Map[Any] = {}
    entry = entry.set("file", file)
    let no_links: List[Str] = []
    entry = entry.set("links", no_links)
    entry = entry.set("soname", f"{library}.so.2")
    entry = entry.set("sha256", hashing.sha256_file(real)?)
    valid_libraries = valid_libraries.set(library, entry)
  }
  assert qualify_lib.extracted_library_problems(valid_stage, valid_libraries, "linux")? == [], "valid extracted libraries"
  let bad_codec = common.field_map(valid_libraries, "libavcodec").set("sha256", support.repeated("0", 64))
  let bad_util = common.field_map(valid_libraries, "libavutil").set("links", ["lib/libavutil.so.63"])
  var changed = valid_libraries
  changed = changed.set("libavcodec", bad_codec)
  changed = changed.set("libavutil", bad_util)
  let mismatch = qualify_lib.extracted_library_problems(valid_stage, changed, "linux")?
  assert mismatch == [
    "libavcodec: sha256 mismatch",
    "libavutil: lib/libavutil.so.63 does not resolve to lib/libavutil.so.63.4.100",
  ], mismatch.join(separator: "; ")
}
