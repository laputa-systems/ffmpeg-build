##! Audit policy, binary inspection and end-to-end audit tests.

use audit_lib
use build_lib
use common
use package_lib
use process_lib
use source_lib
use support
use targets

proc all_true(values: List[Bool]) -> Bool {
  for value in values {
    if !value {
      return false
    }
  }
  true
}

proc false_count(values: List[Bool]) -> Int {
  var count = 0
  for value in values {
    if !value {
      count += 1
    }
  }
  count
}

proc write_fake_command(path: Path, lines: List[Str]) -> Result[Unit, Error] {
  support.write_text(path, lines.join(separator: "\n") + "\n")?
  path.chmod(0o755)?
  Ok(())
}

test elf_and_macho_parsers_classify_links_and_symbols { |ctx|
  let dynamic = common.elf_dynamic(
    " 0x0000000000000001 (NEEDED)             Shared library: [libavutil.so.61]\n"
    + " 0x0000000000000001 (NEEDED)             Shared library: [libva.so.2]\n"
    + " 0x0000000000000001 (NEEDED)             Shared library: [libc.musl-x86_64.so.1]\n"
    + " 0x000000000000000e (SONAME)             Library soname: [libavcodec.so.63]\n"
    + " 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]\n"
    + " 0x000000000000001e (FLAGS)              BIND_NOW\n",
  )
  assert dynamic.needed == ["libavutil.so.61", "libva.so.2", "libc.musl-x86_64.so.1"], "needed"
  assert dynamic.soname == "libavcodec.so.63", "soname"
  assert dynamic.runpath == ["$ORIGIN"] and dynamic.rpath.len() == 0, "runpath"
  assert !dynamic.textrel, "textrel"
  let legacy = common.elf_dynamic(
    " 0x000A (RPATH) Library rpath: [$ORIGIN:$ORIGIN/lib]\n 0x000B (TEXTREL) 0x0\n 0x000C (AUXILIARY) Auxiliary library: [fixture.so]\n",
  )
  assert legacy.rpath == ["$ORIGIN", "$ORIGIN/lib"] and legacy.textrel, "legacy rpath"
  assert common.elf_dynamic(" 0x001e (FLAGS) TEXTREL BIND_NOW\n").textrel, "flags textrel"
  let commands = common.macho_load_commands(
    "bin/ffmpeg:\n"
    + "Load command 0\n      cmd LC_SEGMENT_64\n  segname __PAGEZERO\n"
    + "Load command 4\n          cmd LC_ID_DYLIB\n         name @rpath/libavcodec.63.dylib (offset 24)\n"
    + "Load command 12\n          cmd LC_LOAD_DYLIB\n         name @rpath/libavutil.61.dylib (offset 24)\n"
    + "Load command 13\n          cmd LC_LOAD_DYLIB\n         name /System/Library/Frameworks/VideoToolbox.framework/Versions/A/VideoToolbox (offset 24)\n"
    + "Load command 14\n          cmd LC_RPATH\n         path @loader_path (offset 12)\n",
  )
  assert commands.id == "@rpath/libavcodec.63.dylib", "install name"
  assert commands.rpaths == ["@loader_path"], "rpaths"
  assert commands.loads.len() == 2 and commands.loads[0] == "@rpath/libavutil.61.dylib", "loads"
  let executable = common.macho_load_commands(
    "Load command 0\n          cmd LC_LOAD_DYLIB\n         name /usr/lib/libSystem.B.dylib (offset 24)\n",
  )
  assert executable.id == null and executable.loads == ["/usr/lib/libSystem.B.dylib"], "executable loads"
  let symbols = audit_lib.exported_symbols(
    "0000000000001000 T avcodec_open2\n0000000000000000 A LIBAVCODEC_63\n0000000000002000 T dav1d_open\n0000000000003000 T inflateInit2_\n",
  )
  assert audit_lib.bundled_symbol_exports(symbols) == ["dav1d_open", "inflateInit2_"], "symbols"
  assert audit_lib.bundled_symbol_exports(["_av_malloc", "_swr_alloc", "_dav1d_version"]) == ["_dav1d_version"], "underscore"
  assert audit_lib.bundled_symbol_exports(
    ["avcodec_open2", "WebPEncode", "_WebPMalloc", "SharpYuvConvert", "VP8LDecodeImage", "ff_vp8_decoder"],
  ) == ["SharpYuvConvert", "VP8LDecodeImage", "WebPEncode", "_WebPMalloc"], "webp symbols"
}

test foreign_dependencies_and_ffmpeg_listings { |ctx|
  let config = support.map_two("platform", "linux", "arch", "x86_64")
  let siblings = ["libavutil.so.61", "libavcodec.so.63", "libva.so.2", "libva-drm.so.2"]
  let allowed = ["libavutil.so.61", "libc.musl-x86_64.so.1", "libva.so.2", "libva-drm.so.2"]
  assert audit_lib.foreign_elf_needed(allowed, siblings, config).len() == 0, "allowed needed"
  let foreign = ["libgcc_s.so.1", "libstdc++.so.6", "libz.so.1", "libdav1d.so.7", "libc.musl-aarch64.so.1", "libdrm.so.2"]
  assert audit_lib.foreign_elf_needed(allowed + foreign, siblings, config) == common.sorted_strings(foreign), "foreign needed"
  let macos = support.map_json(r"""{"platform":"macos","arch":"aarch64","frameworks":["AudioToolbox","VideoToolbox"]}""")?
  let siblings_mac = ["@rpath/libavutil.61.dylib"]
  let loads = ["@rpath/libavutil.61.dylib", "/usr/lib/libSystem.B.dylib", "/System/Library/Frameworks/AudioToolbox.framework/Versions/A/AudioToolbox"]
  assert audit_lib.foreign_macho_loads(loads, siblings_mac, macos).len() == 0, "allowed loads"
  let foreign_loads = ["/usr/lib/libz.1.dylib", "/opt/homebrew/lib/libdav1d.7.dylib", "@rpath/libdav1d.7.dylib", "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"]
  assert audit_lib.foreign_macho_loads(loads + foreign_loads, siblings_mac, macos) == common.sorted_strings(foreign_loads), "foreign loads"
  let protocols = audit_lib.ffmpeg_protocols("Supported file protocols:\nInput:\n  fd\n  file\n  pipe\nOutput:\n  fd\n  file\n  pipe\n")
  assert protocols == ["fd", "file", "pipe"], "protocols"
  assert audit_lib.ffmpeg_protocols("Supported file protocols:\n  unknown\nInput:\n  file\n") == ["file"], "partial protocols"
  let encoders = audit_lib.ffmpeg_codec_names(
    "Encoders:\n V..... = Video\n A..... = Audio\n ------\n V....D png                  PNG image\n S..... mov_text             3GPP Timed Text subtitle\n",
  )
  assert common.sorted_strings(encoders) == ["mov_text", "png"], "encoders"
  assert audit_lib.ffmpeg_hwaccel_types("Hardware acceleration methods:\nvaapi\n\n") == ["vaapi"], "hwaccels"
  assert audit_lib.ffmpeg_hwaccel_types("vaapi\n") == ["vaapi"], "hwaccels no header"
  assert audit_lib.ffmpeg_hwaccel_types("\n").len() == 0, "empty hwaccels"
}

proc make_audit_binaries(stage: Path) -> Result[Unit, Error] {
  let bin_dir = stage / "bin"
  bin_dir.mkdir(parents: true)?
  for name in ["ffmpeg", "ffprobe"] {
    let script = [
      "#!/bin/sh",
      r"""name=$(basename "$0")""",
      r"""case "$1:$2" in""",
      r"""  -hide_banner:-version) printf '%s version 9.0.2 fixture\n' "$name" ;;""",
      r"""  -hide_banner:-buildconf) printf '%s\n' "--disable-network" ;;""",
      r"""  -hide_banner:-encoders) cat "$AUDIT_ENCODERS" 2>/dev/null ;;""",
      "  *) exit 1 ;;",
      "esac",
    ].join(separator: "\n") + "\n"
    let path = bin_dir / name
    support.write_text(path, script)?
    path.chmod(0o755)?
  }
  Ok(())
}

test audit_tools_accepts_valid_and_reports_invalid { |ctx|
  let scratch = support.scratch(ctx, "audit-tools-2")?
  let stage = scratch / "stage"
  let _ = make_audit_binaries(stage)?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let encoders = scratch / "encoders"
  encoders.write("")?
  let file_output = scratch / "file-output"
  let headers = scratch / "headers"
  let dynamic = scratch / "dynamic"
  let otool = scratch / "otool"
  let _ = write_fake_command(bin / "file", [r"""#!/bin/sh""", r"""cat "$AUDIT_FILE";"""])?
  let _ = write_fake_command(bin / "readelf", [
    "#!/bin/sh",
    r"""case "$1" in""",
    r"""  -lW) cat "$AUDIT_HEADERS" ;;""",
    r"""  -dW) cat "$AUDIT_DYNAMIC" ;;""",
    "  *) exit 1 ;;",
    "esac",
  ])?
  let _ = write_fake_command(bin / "otool", [r"""#!/bin/sh""", r"""cat "$AUDIT_OTOOL";"""])?
  let path_env = support.path_with(bin)?
  let current = process_lib.current_environment()?
  var environment = current
  environment = process_lib.environment_set(environment, "PATH", path_env)
  environment = process_lib.environment_set(environment, "AUDIT_ENCODERS", encoders.display())
  environment = process_lib.environment_set(environment, "AUDIT_FILE", file_output.display())
  environment = process_lib.environment_set(environment, "AUDIT_HEADERS", headers.display())
  environment = process_lib.environment_set(environment, "AUDIT_DYNAMIC", dynamic.display())
  environment = process_lib.environment_set(environment, "AUDIT_OTOOL", otool.display())
  file_output.write("ELF 64-bit LSB pie executable, ARM aarch64, static-pie linked")?
  headers.write(" GNU_STACK 0x0 0x0 0x0 0x0 0x200000 RW 0x4\n")?
  dynamic.write("")?
  let linux_config = support.map_two("platform", "linux", "arch", "aarch64")
  let overlay = {
    PATH: path_env,
    AUDIT_ENCODERS: encoders.display(),
    AUDIT_FILE: file_output.display(),
    AUDIT_HEADERS: headers.display(),
    AUDIT_DYNAMIC: dynamic.display(),
    AUDIT_OTOOL: otool.display(),
  }
  let linux_result = env (overlay) {
    audit_lib.audit_tools(common.audit_new(), linux_config, stage, "9.0.2")?
  }?
  assert all_true(linux_result.results), "valid linux tools audit failed"
  assert linux_result.results.len() == 21, f"{linux_result.results.len()}"
  file_output.write("Mach-O 64-bit executable arm64")?
  otool.write("/stage/bin/ffmpeg:\n /usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n")?
  let macos_config = support.map_two("platform", "macos", "arch", "aarch64")
  let macos_result = env (overlay) {
    audit_lib.audit_tools(common.audit_new(), macos_config, stage, "9.0.2")?
  }?
  assert false_count(macos_result.results) == 0, "valid macos tools audit failed"
  assert macos_result.results.len() == 13, f"{macos_result.results.len()}"
  file_output.write("Mach-O 64-bit executable x86_64")?
  otool.write("/stage/bin/ffmpeg:\n /opt/local/lib/libz.1.dylib (compatibility version 1.0.0)\n")?
  let invalid_macos = env (overlay) {
    audit_lib.audit_tools(common.audit_new(), macos_config, stage, "9.0.2")?
  }?
  assert false_count(invalid_macos.results) == 6, f"{false_count(invalid_macos.results)}"
  let empty = support.scratch(ctx, "audit-tools-empty")?
  let empty_result = audit_lib.audit_tools(common.audit_new(), linux_config, empty, "9.0.2")?
  assert false_count(empty_result.results) == 3, f"{empty_result.results.len()}"
  file_output.write("ELF 64-bit LSB pie executable, x86-64, dynamically linked")?
  headers.write("INTERP\n GNU_STACK 0x0 0x0 0x0 0x0 0x100000 RW 0x4\n")?
  dynamic.write(" 0x1 (NEEDED) Shared library: [libc.so.6]\n")?
  encoders.write("V..... h264_videotoolbox\n")?
  for name in ["ffmpeg", "ffprobe"] {
    let path = stage / f"bin/{name}"
    path.write(path.read_text()? + "# GLIBC_2.17\n")?
    path.chmod(0o755)?
  }
  let invalid_result = env (overlay) {
    audit_lib.audit_tools(common.audit_new(), linux_config, stage, "9.0.2")?
  }?
  assert false_count(invalid_result.results) == 14, f"{false_count(invalid_result.results)}"
  let _ = environment
}

test audit_runtime_elf_and_macho_contracts { |ctx|
  let scratch = support.scratch(ctx, "audit-runtime-el")?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let file_output = scratch / "file"
  let dynamic = scratch / "dynamic"
  let headers = scratch / "headers"
  let symbols = scratch / "symbols"
  let otool = scratch / "otool"
  let signature = scratch / "signature"
  let binary = scratch / "fixture"
  let _ = write_fake_command(bin / "file", [r"""#!/bin/sh""", r"""cat "$AUDIT_FILE";"""])?
  let _ = write_fake_command(bin / "readelf", [
    "#!/bin/sh",
    r"""case "$1" in""",
    r"""  -dW) cat "$AUDIT_DYNAMIC" ;;""",
    r"""  -lW) cat "$AUDIT_HEADERS" ;;""",
    "  *) exit 1 ;;",
    "esac",
  ])?
  let _ = write_fake_command(bin / "nm", [r"""#!/bin/sh""", r"""cat "$AUDIT_SYMBOLS";"""])?
  let _ = write_fake_command(bin / "otool", [r"""#!/bin/sh""", r"""cat "$AUDIT_OTOOL";"""])?
  let _ = write_fake_command(bin / "codesign", [r"""#!/bin/sh""", r"""exit $(cat "$AUDIT_SIGNATURE");"""])?
  let path_env = support.path_with(bin)?
  let linux_config = support.map_two("platform", "linux", "arch", "x86_64")
  let macos_config = support.map_json(r"""{"platform":"macos","arch":"aarch64","frameworks":["AudioToolbox"]}""")?
  file_output.write("ELF 64-bit pie executable, x86-64")?
  dynamic.write(" 0x1 (NEEDED) Shared library: [libc.musl-x86_64.so.1]\n 0x1 (RUNPATH) Library runpath: [$ORIGIN/../lib]\n")?
  headers.write(" GNU_STACK 0x0 0x0 0x0 0x0 0x200000 RW 0x4\n [Requesting program interpreter: /lib/ld-musl-x86_64.so.1]\n")?
  symbols.write("0000000000001000 T avcodec_open2\n")?
  otool.write("Load command 0\n cmd LC_RPATH\n path @loader_path/../lib (offset 12)\nLoad command 1\n cmd LC_LOAD_DYLIB\n name /usr/lib/libSystem.B.dylib (offset 24)\nLoad command 2\n cmd LC_LOAD_DYLIB\n name /System/Library/Frameworks/AudioToolbox.framework/AudioToolbox (offset 24)\n")?
  signature.write("0")?
  binary.write("fixture")?
  let overlay = {
    PATH: path_env,
    AUDIT_FILE: file_output.display(),
    AUDIT_DYNAMIC: dynamic.display(),
    AUDIT_HEADERS: headers.display(),
    AUDIT_SYMBOLS: symbols.display(),
    AUDIT_OTOOL: otool.display(),
    AUDIT_SIGNATURE: signature.display(),
  }
  let linux_program = env (overlay) {
    audit_lib.audit_runtime_elf(common.audit_new(), linux_config, binary, "program", [])?
  }?
  assert all_true(linux_program.results) and linux_program.results.len() == 8, "linux program valid"
  dynamic.write(" 0x1 (NEEDED) Shared library: [libforeign.so]\n 0x1 (RUNPATH) Library runpath: [$ORIGIN]\n")?
  headers.write(" GNU_STACK 0x0 0x0 0x0 0x0 0x200000 RW 0x4\n")?
  binary.write("GLIBC_fixture")?
  let linux_program_bad = env (overlay) {
    audit_lib.audit_runtime_elf(common.audit_new(), linux_config, binary, "program", [])?
  }?
  assert false_count(linux_program_bad.results) == 4, f"{false_count(linux_program_bad.results)}"
  file_output.write("ELF 64-bit shared object, x86-64")?
  dynamic.write(" 0x1 (RUNPATH) Library runpath: [$ORIGIN]\n")?
  headers.write(" GNU_STACK 0x0 0x0 0x0 0x0 0x200000 RW 0x4\n")?
  symbols.write("0000000000001000 T avcodec_open2\n")?
  binary.write("fixture")?
  let linux_library = env (overlay) {
    audit_lib.audit_runtime_elf(common.audit_new(), linux_config, binary, "library", [])?
  }?
  assert all_true(linux_library.results) and linux_library.results.len() == 8, "linux library valid"
  symbols.write("0000000000002000 T dav1d_open\n")?
  let linux_library_bad = env (overlay) {
    audit_lib.audit_runtime_elf(common.audit_new(), linux_config, binary, "library", [])?
  }?
  assert false_count(linux_library_bad.results) == 1, f"{false_count(linux_library_bad.results)}"
  file_output.write("Mach-O 64-bit executable arm64")?
  binary.write("fixture")?
  let mac_program = env (overlay) {
    audit_lib.audit_runtime_macho(common.audit_new(), macos_config, binary, "program", [])?
  }?
  assert all_true(mac_program.results) and mac_program.results.len() == 5, "mac program valid"
  file_output.write("Mach-O 64-bit executable x86_64")?
  otool.write("Load command 0\n cmd LC_RPATH\n path /wrong (offset 12)\nLoad command 1\n cmd LC_LOAD_DYLIB\n name /usr/lib/libz.1.dylib (offset 24)\n")?
  signature.write("1")?
  let mac_program_bad = env (overlay) {
    audit_lib.audit_runtime_macho(common.audit_new(), macos_config, binary, "program", [])?
  }?
  assert false_count(mac_program_bad.results) == 5, f"{false_count(mac_program_bad.results)}"
  symbols.write("0000000000002000 T _dav1d_open\n")?
  let mac_library_bad = env (overlay) {
    audit_lib.audit_runtime_macho(common.audit_new(), macos_config, binary, "library", [])?
  }?
  assert false_count(mac_library_bad.results) == 6, f"{false_count(mac_library_bad.results)}"
}

test audit_runtime_checks_shared_configuration_and_dispatches { |ctx|
  let repo = support.repo_root()?
  let root = support.scratch(ctx, "audit-runtime-top")?
  let target = targets.native_target()?.triple
  let stage = root / f".work/stage/{target}/runtime"
  let build_dir = root / f".work/build/{target}/runtime"
  let ffmpeg_build = build_dir / "ffmpeg"
  (ffmpeg_build / "ffbuild").mkdir(parents: true)?
  stage.mkdir(parents: true)?
  (ffmpeg_build / "config_components.h").write("#define CONFIG_FILE_PROTOCOL 1\n")?
  let arch_define = if target.starts_with("aarch64") { "ARCH_AARCH64" } else { "ARCH_X86_64" }
  (ffmpeg_build / "config.h").write(f"#define {arch_define} 1\n#define FFMPEG_LICENSE \"GPL version 2 or later\"\n")?
  let shared_config = "FFMPEG_CONFIGURATION=--disable-network --enable-avdevice\nCONFIG_ZLIB=yes\nCONFIG_GPL=yes\nCONFIG_SHARED=yes\nCFLAGS=-fPIC -march=fixture\n"
  (ffmpeg_build / "ffbuild/config.mak").write(shared_config)?
  let script = "use audit_lib\nuse common\nlet root = Path(args[0])\nlet paths = common.Paths(root: root, work: Path(args[1]) / \".work\", build_root: Path(args[1]) / \".work/build\", stage_root: Path(args[1]) / \".work/stage\", tmp_root: Path(args[1]) / \".work/tmp\", dist: Path(args[1]) / \"dist\", cache: root / \".work/cache/sources\")\nmatch audit_lib.audit(paths, args[2], \"runtime\") {\n  Ok(code) => { exit code }\n  Err(failure) => { eprint $failure.message; exit 1 }\n}\n"
  let result = support.run_snippet(ctx, script, [repo.display(), root.display(), target])?
  assert !("FAIL audit: shared libraries only" in result.stdout), result.stdout
  assert "FAIL audit: programs are ffmpeg and ffprobe" in result.stdout, result.stdout
  (ffmpeg_build / "ffbuild/config.mak").write(shared_config.replace("CONFIG_SHARED=yes\n", with: ""))?
  let bad = support.run_snippet(ctx, script, [repo.display(), root.display(), target])?
  assert "FAIL audit: shared libraries only" in bad.stdout, bad.stdout
  (ffmpeg_build / "ffbuild/config.mak").write(shared_config + "CONFIG_STATIC=yes\n")?
  let bad_static = support.run_snippet(ctx, script, [repo.display(), root.display(), target])?
  assert "FAIL audit: shared libraries only" in bad_static.stdout, bad_static.stdout
}

test audit_requires_native_host_build_tree_and_stage { |ctx|
  let repo = support.repo_root()?
  let root = support.scratch(ctx, "audit-errors")?
  let paths = common.Paths(
    root: repo, work: root / ".work", build_root: root / ".work/build", stage_root: root / ".work/stage",
    tmp_root: root / ".work/tmp", dist: root / "dist", cache: repo / ".work/cache/sources",
  )
  let native = targets.native_target()?
  var other = ""
  for triple in targets.TRIPLES {
    if triple != native.triple {
      other = triple
    }
  }
  match audit_lib.audit(paths, other, "tools") {
    Ok(_) => test.fail("mismatched host accepted")
    Err(failure) => assert "builds natively" in failure.message, failure.message
  }
  match audit_lib.audit(paths, native.triple, "tools") {
    Ok(_) => test.fail("missing build tree accepted")
    Err(failure) => {
      let expected_stage = root / ".work/build" / native.triple / "tools"
      assert failure.message == f"missing build tree {expected_stage}; run build first", failure.message
    }
  }
  let build_dir = root / ".work/build" / native.triple / "tools"
  build_dir.mkdir(parents: true)?
  match audit_lib.audit(paths, native.triple, "tools") {
    Ok(_) => test.fail("missing stage accepted")
    Err(failure) => {
      let expected_stage = root / ".work/stage" / native.triple / "tools"
      assert failure.message == f"missing stage {expected_stage}; run build first", failure.message
    }
  }
  (root / ".work/stage" / native.triple / "tools").mkdir(parents: true)?
  match audit_lib.audit(paths, native.triple, "tools") {
    Ok(_) => test.fail("missing component header accepted")
    Err(failure) => {
      let expected_path = build_dir / "ffmpeg" / "config_components.h"
      assert failure.message == f"missing {expected_path}", failure.message
    }
  }
}

test audit_sdk_checks_files_abi_and_object_scratch { |ctx|
  let scratch = support.scratch(ctx, "audit-sdk")?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let _ = write_fake_command(bin / "ar", [
    r"""#!/bin/sh""",
    r"""mkdir -p objects""",
    r"""printf fixture > objects/first.o""",
    r"""printf fixture > objects/second.obj""",
    r"""printf note > objects/note.txt""",
    "exit 0",
  ])?
  let _ = write_fake_command(bin / "file", [r"""#!/bin/sh""", "printf 'ELF 64-bit LSB relocatable, ARM aarch64\\n' ;"])?
  let path_env = support.path_with(bin)?
  let stage = scratch / "stage"
  let headers = [
    "include/libavcodec/avcodec.h", "include/libavformat/avformat.h", "include/libavfilter/avfilter.h",
    "include/libavutil/avutil.h", "include/libswresample/swresample.h", "include/libswscale/swscale.h",
    "include/dav1d/dav1d.h", "include/zlib.h",
  ]
  for header in headers {
    let path = stage / header
    path.parent().mkdir(parents: true)?
    path.write("fixture header")?
  }
  let version_file = stage / "include/libavutil/ffversion.h"
  version_file.write("#define FFMPEG_VERSION \"9.0.2\"\n")?
  let pc = stage / "lib/pkgconfig/libavutil.pc"
  pc.parent().mkdir(parents: true)?
  pc.write([
    r"""prefix=${pcfiledir}/../..""",
    r"""Libs.private: -lva -lva-drm""",
  ].join(separator: "\n") + "\n")?
  for name in ["libavutil.a", "libdav1d.a", "libz.a"] {
    let path = stage / f"lib/{name}"
    path.parent().mkdir(parents: true)?
    path.write("fixture archive")?
  }
  let tmp_root = scratch / "objects"
  let config = support.map_json(
    r"""{"platform":"linux","arch":"aarch64","bundled_dependencies":["dav1d","zlib"],"system_libraries":["libva","libva-drm"]}""",
  )?
  let paths = common.Paths(
    root: scratch, work: scratch / ".work", build_root: scratch / ".work/build", stage_root: scratch / ".work/stage",
    tmp_root:, dist: scratch / "dist", cache: scratch / ".work/cache/sources",
  )
  let valid = env ({PATH: path_env}) {
    audit_lib.audit_sdk(common.audit_new(), "aarch64-unknown-linux-musl", "play-sdk", config, stage, "9.0.2", paths)?
  }?
  assert all_true(valid.results) and valid.results.len() > 10, "valid sdk audit failed"
  let left = fs.children(tmp_root)?.collect()
  assert left.len() == 0, "audit scratch was not cleaned"
  pc.write("prefix=/fixture/nonrelocatable\nLibs.private: -lva -lva-drm\n")?
  (stage / "lib/libz.a").remove()?
  (stage / "lib/libavutil.a").write("fixture GLIBC_ symbol version")?
  (stage / "bin").mkdir(parents: true)?
  (stage / "bin/ffprobe").write("unexpected program")?
  let invalid = env ({PATH: path_env}) {
    audit_lib.audit_sdk(common.audit_new(), "aarch64-unknown-linux-musl", "play-sdk", config, stage, "9.0.2", paths)?
  }?
  assert false_count(invalid.results) == 4, f"{false_count(invalid.results)}"
}

test audit_sdk_rejects_effective_encoders_and_muxers { |ctx|
  let repo = support.repo_root()?
  let root = support.scratch(ctx, "audit-sdk-top")?
  let target = targets.native_target()?.triple
  let stage = root / ".work/stage" / target / "play-sdk"
  let build_dir = root / ".work/build" / target / "play-sdk"
  let ffmpeg_build = build_dir / "ffmpeg"
  (ffmpeg_build / "ffbuild").mkdir(parents: true)?
  stage.mkdir(parents: true)?
  (ffmpeg_build / "config_components.h").write("#define CONFIG_FILE_PROTOCOL 1\n")?
  let arch_define = if target.starts_with("aarch64") { "ARCH_AARCH64" } else { "ARCH_X86_64" }
  (ffmpeg_build / "config.h").write(f"#define {arch_define} 1\n#define FFMPEG_LICENSE \"LGPL version 2.1 or later\"\n")?
  let config_mak = "FFMPEG_CONFIGURATION=--disable-network\nCONFIG_ZLIB=yes\nCFLAGS=-fPIC -march=fixture\n"
  (ffmpeg_build / "ffbuild/config.mak").write(config_mak)?
  let script = "use audit_lib\nuse common\nlet root = Path(args[0])\nlet paths = common.Paths(root: root, work: Path(args[1]) / \".work\", build_root: Path(args[1]) / \".work/build\", stage_root: Path(args[1]) / \".work/stage\", tmp_root: Path(args[1]) / \".work/tmp\", dist: Path(args[1]) / \"dist\", cache: root / \".work/cache/sources\")\nmatch audit_lib.audit(paths, args[2], \"play-sdk\") {\n  Ok(code) => { exit code }\n  Err(failure) => { eprint $failure.message; exit 1 }\n}\n"
  let clean = support.run_snippet(ctx, script, [repo.display(), root.display(), target])?
  assert "PASS audit: no encoders" in clean.stdout, clean.stdout
  assert "PASS audit: no muxers" in clean.stdout, clean.stdout
  (ffmpeg_build / "config_components.h").write("#define CONFIG_FILE_PROTOCOL 1\n#define CONFIG_AAC_ENCODER 1\n#define CONFIG_MP4_MUXER 1\n")?
  let noisy = support.run_snippet(ctx, script, [repo.display(), root.display(), target])?
  assert "FAIL audit: no encoders" in noisy.stdout, noisy.stdout
  assert "FAIL audit: no muxers" in noisy.stdout, noisy.stdout
}
