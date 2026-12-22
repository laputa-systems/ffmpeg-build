##! Audit policy, binary inspection and end-to-end audit tests.

use audit_lib
use build_lib
use common
use hashing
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

## Run an audit snippet on a host whose `ldd` reports musl.
proc run_musl_snippet(ctx: TestContext, bin: Path, source: Str, script_args: List[Str]) -> Result[support.RunResult, Error] {
  bin.mkdir(parents: true)?
  write_fake_command(bin / "ldd", ["#!/bin/sh", r"""printf 'musl libc\nVersion 1.2.6\n'"""])?
  let path_env = support.path_with(bin)?
  env ({PATH: path_env}) {
    support.run_snippet(ctx, source, script_args)?
  }
}

proc runtime_program_lines() -> List[Str] {
  [
    "#!/bin/sh",
    r"""name=$(basename "$0")""",
    r"""case "$1:$2" in""",
    r"""  -hide_banner:-version) printf '%s version 9.0.2 fixture\n' "$name" ;;""",
    r"""  -hide_banner:-buildconf) cat "$AUDIT_ROOT/buildconf" ;;""",
    r"""  -hide_banner:-protocols) cat "$AUDIT_ROOT/protocols" ;;""",
    r"""  -hide_banner:-encoders) cat "$AUDIT_ROOT/encoders" ;;""",
    r"""  -hide_banner:-hwaccels) cat "$AUDIT_ROOT/hwaccels" ;;""",
    "  *) exit 1 ;;",
    "esac",
  ]
}

type RuntimeFixture = {
  base: Path,
  stage: Path,
  fake_root: Path,
  fake_bin: Path,
  config: Map[Any],
  requested: Map[Any],
  resolved: Map[Any],
  manifest: Map[Any],
  library_paths: Map[Str],
  library_identities: Map[Str],
}

type AuditCase = {
  label: Str,
  manifest: Map[Any],
  config: Str,
  components: Str,
  expected: List[Str],
}

proc audit_failure_names(output: Str) -> List[Str] {
  let prefix = "FAIL audit: "
  var names: List[Str] = []
  for line in output.lines() {
    if line.starts_with(prefix) {
      let rest = line.byte_slice(prefix.byte_len())
      let split = rest.find(": ") ?? rest.byte_len()
      let name = rest.byte_slice(0, length: split)
      names += [name]
    }
  }
  names
}

proc write_runtime_audit_tools(bin: Path) -> Result[Unit, Error] {
  bin.mkdir(parents: true)?
  let _ = write_fake_command(bin / "file", [
    "#!/bin/sh",
    r"""for arg in "$@"; do path=$arg; done""",
    r"""name=$(basename "$path")""",
    r"""case "$name" in""",
    r"""  ffmpeg|ffprobe) cat "$AUDIT_ROOT/file-program" ;;""",
    r"""  *) cat "$AUDIT_ROOT/file-library" ;;""",
    r"""esac""",
  ])?
  let _ = write_fake_command(bin / "readelf", [
    "#!/bin/sh",
    r"""flag=$1; path=$2; name=$(basename "$path")""",
    r"""if [ "$flag" = "-dW" ]; then""",
    r"""  case "$name" in""",
    r"""    ffmpeg|ffprobe) cat "$AUDIT_ROOT/dynamic-program" ;;""",
    r"""    *)""",
    r"""      printf ' 0x1 (NEEDED) Shared library: [libc.musl-%s.so.1]\n' "$(cat "$AUDIT_ROOT/arch")" """,
    r"""      printf ' 0x1 (SONAME) Library soname: [%s]\n' "$(cat "$AUDIT_ROOT/id/$name")" """,
    r"""      cat "$AUDIT_ROOT/dynamic-library-tail" ;;""",
    r"""  esac""",
    r"""elif [ "$flag" = "-lW" ]; then""",
    r"""  cat "$AUDIT_ROOT/headers" """,
    r"""fi""",
  ])?
  let _ = write_fake_command(bin / "nm", [
    "#!/bin/sh",
    r"""cat "$AUDIT_ROOT/symbols" """,
  ])?
  let _ = write_fake_command(bin / "otool", [
    "#!/bin/sh",
    r"""flag=$1; path=$2; name=$(basename "$path")""",
    r"""if [ "$flag" = "-l" ]; then""",
    r"""  case "$name" in""",
    r"""    ffmpeg|ffprobe) cat "$AUDIT_ROOT/otool-program" ;;""",
    r"""    *)""",
    r"""      printf 'Load command 0\n cmd LC_ID_DYLIB\n name %s (offset 24)\n' "$(cat "$AUDIT_ROOT/id/$name")" """,
    r"""      cat "$AUDIT_ROOT/otool-library-tail" ;;""",
    r"""  esac""",
    r"""elif [ "$flag" = "-L" ]; then""",
    r"""  printf '%s:\n' "$path" """,
    r"""  cat "$AUDIT_ROOT/otool-loads" """,
    r"""fi""",
  ])?
  let _ = write_fake_command(bin / "codesign", [
    "#!/bin/sh",
    r"""code=$(cat "$AUDIT_ROOT/signature")""",
    r"""if [ "$code" != "0" ]; then printf 'signature invalid\n' >&2; fi""",
    r"""exit "$code" """,
  ])?
  Ok(())
}

proc setup_runtime_fixture(base: Path, platform_name: Str) -> Result[RuntimeFixture, Error] {
  let stage = base / "stage"
  let fake_root = base / "audit-root"
  let fake_bin = base / "bin"
  let id_dir = fake_root / "id"
  id_dir.mkdir(parents: true)?
  let _ = write_runtime_audit_tools(fake_bin)?
  let bin_dir = stage / "bin"
  bin_dir.mkdir(parents: true)?
  let program_lines = runtime_program_lines()
  for name in common.TOOLS_PROGRAMS {
    let _ = write_fake_command(bin_dir / name, program_lines)?
  }
  let pc_dir = stage / "lib" / "pkgconfig"
  pc_dir.mkdir(parents: true)?
  let lib_dir = stage / "lib"
  let key = common.identity_key(platform_name)
  var library_paths: Map[Str] = {}
  var library_identities: Map[Str] = {}
  var expected: Map[Any] = {}
  for library in common.RUNTIME_LIBRARIES {
    let header = stage / "include" / library / f"{library.byte_slice(3)}.h"
    header.parent().mkdir(parents: true)?
    header.write("runtime header fixture")?
    (pc_dir / f"{library}.pc").write(r"""prefix=${pcfiledir}/../..""" + "\n")?
    let major = 63
    let file_name = if platform_name == "macos" { f"{library}.{major}.1.2.dylib" } else { f"{library}.so.{major}.1.2" }
    let major_link = if platform_name == "macos" { f"{library}.{major}.dylib" } else { f"{library}.so.{major}" }
    let developer_link = if platform_name == "macos" { f"{library}.dylib" } else { f"{library}.so" }
    let identity = common.library_identity_name(library, major, platform_name)
    let real = lib_dir / file_name
    real.write(library)?
    (lib_dir / major_link).symlink(to: Path(file_name))?
    (lib_dir / developer_link).symlink(to: Path(major_link))?
    (id_dir / file_name).write(identity)?
    library_paths = library_paths.set(library, real.display())
    library_identities = library_identities.set(library, identity)
    var entry: Map[Any] = {}
    entry = entry.set("file", f"lib/{file_name}")
    entry = entry.set("links", common.sorted_strings([f"lib/{major_link}", f"lib/{developer_link}"]))
    entry = entry.set(key, identity)
    entry = entry.set("sha256", hashing.sha256_file(real)?)
    expected = expected.set(library, entry)
  }
  if platform_name == "linux" {
    for library in common.RUNTIME_VA_LIBRARIES {
      let file_name = f"{library}.so.2"
      let real = lib_dir / file_name
      real.write(library)?
      (id_dir / file_name).write(file_name)?
      library_paths = library_paths.set(library, real.display())
      library_identities = library_identities.set(library, file_name)
      var entry: Map[Any] = {}
      entry = entry.set("file", f"lib/{file_name}")
      let empty_links: List[Str] = []
      entry = entry.set("links", empty_links)
      entry = entry.set(key, file_name)
      entry = entry.set("sha256", hashing.sha256_file(real)?)
      expected = expected.set(library, entry)
    }
  }
  (fake_root / "arch").write("aarch64")?
  let program_kind = if platform_name == "macos" {
    "Mach-O 64-bit executable arm64"
  } else {
    "ELF 64-bit pie executable, ARM aarch64"
  }
  let library_kind = if platform_name == "macos" {
    "Mach-O 64-bit dynamically linked shared library arm64"
  } else {
    "ELF 64-bit shared object, ARM aarch64"
  }
  (fake_root / "file-program").write(program_kind)?
  (fake_root / "file-library").write(library_kind)?
  (fake_root / "dynamic-program").write(" 0x1 (NEEDED) Shared library: [libc.musl-aarch64.so.1]\n 0x1 (RUNPATH) Library runpath: [$ORIGIN/../lib]\n")?
  (fake_root / "dynamic-library-tail").write(" 0x1 (RUNPATH) Library runpath: [$ORIGIN]\n")?
  (fake_root / "headers").write(" GNU_STACK 0x0 0x0 0x0 0x0 0x200000 RW 0x4\n [Requesting program interpreter: /lib/ld-musl-aarch64.so.1]\n")?
  (fake_root / "symbols").write("0000000000001000 T avcodec_open2\n")?
  (fake_root / "otool-program").write("Load command 0\n cmd LC_RPATH\n path @loader_path/../lib (offset 12)\nLoad command 1\n cmd LC_LOAD_DYLIB\n name /usr/lib/libSystem.B.dylib (offset 24)\n")?
  (fake_root / "otool-library-tail").write("Load command 1\n cmd LC_RPATH\n path @loader_path (offset 12)\nLoad command 2\n cmd LC_LOAD_DYLIB\n name /usr/lib/libSystem.B.dylib (offset 24)\n")?
  (fake_root / "otool-loads").write(" /usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n")?
  (fake_root / "signature").write("0")?
  (fake_root / "buildconf").write("--disable-network\n")?
  (fake_root / "protocols").write("Input:\n  file\nOutput:\n  file\n")?
  (fake_root / "encoders").write("------\n V..... aac\n")?
  let hwaccel = if platform_name == "macos" { "videotoolbox" } else { "vaapi" }
  (fake_root / "hwaccels").write(f"Hardware acceleration methods:\n{hwaccel}\n")?
  let config = support.map_two("platform", platform_name, "arch", "aarch64")
  let requested = support.map_one("encoders", ["aac"])
  let resolved = support.map_one("protocols", ["file"])
  var manifest: Map[Any] = {}
  manifest = manifest.set("libraries", expected)
  Ok(RuntimeFixture(
    base:, stage:, fake_root:, fake_bin:, config:, requested:, resolved:, manifest:,
    library_paths:, library_identities:,
  ))
}

proc run_runtime_audit(
  ctx: TestContext,
  fixture: RuntimeFixture,
  config: Map[Any],
  requested: Map[Any],
  resolved: Map[Any],
  manifest: Map[Any],
) -> Result[support.RunResult, Error] {
  let config_path = fixture.base / "config.json"
  let requested_path = fixture.base / "requested.json"
  let resolved_path = fixture.base / "resolved.json"
  let manifest_path = fixture.base / "manifest.json"
  config_path.write(json.encode(config)?)?
  requested_path.write(json.encode(requested)?)?
  resolved_path.write(json.encode(resolved)?)?
  manifest_path.write(json.encode(manifest)?)?
  let source = [
    "use audit_lib",
    "use common",
    "let stage = Path(args[0])",
    "let config = json.decode(Path(args[1]).read_text()?)?.require(Map[Any])?",
    "let requested = json.decode(Path(args[2]).read_text()?)?.require(Map[Any])?",
    "let resolved = json.decode(Path(args[3]).read_text()?)?.require(Map[Any])?",
    "let manifest = json.decode(Path(args[4]).read_text()?)?.require(Map[Any])?",
    r"""let result = audit_lib.audit_runtime(common.audit_new(), config, stage, "9.0.2", requested, resolved, manifest)?""",
    "exit common.audit_finish(result)",
  ].join(separator: "\n") + "\n"
  let path_env = support.path_with(fixture.fake_bin)?
  let overlay = {PATH: path_env, AUDIT_ROOT: fixture.fake_root.display()}
  let result = env (overlay) {
    support.run_snippet(ctx, source, [
      fixture.stage.display(), config_path.display(), requested_path.display(), resolved_path.display(), manifest_path.display(),
    ])
  }?
  result
}

proc write_build_audit_tools(bin: Path, platform_name: Str) -> Result[Unit, Error] {
  let _ = write_runtime_audit_tools(bin)?
  let _ = write_fake_command(bin / "cc", [
    "#!/bin/sh",
    r"""if [ "$1" = "--version" ]; then printf 'GCC fixture\nTarget: x86-64\n'; exit 0; fi""",
    r"""if [ "$1" = "-print-sysroot" ]; then printf '/'; exit 0; fi""",
    "exit 1",
  ])?
  let _ = write_fake_command(bin / "ldd", [
    "#!/bin/sh",
    r"""printf 'musl libc (x86_64)\nVersion 1.2.6\n'""",
  ])?
  let _ = write_fake_command(bin / "xcrun", [
    "#!/bin/sh",
    r"""if [ "$3" = "--show-sdk-path" ]; then printf '/fixture/sdk\n'; exit 0; fi""",
    r"""if [ "$3" = "--show-sdk-version" ]; then printf '27.1\n'; exit 0; fi""",
    "exit 1",
  ])?
  let _ = platform_name
  Ok(())
}

type CaseOutput = {code: Int, names: List[Str]}

proc parse_case_outputs(output: Str) -> List[CaseOutput] {
  var results: List[CaseOutput] = []
  var current_code = -1
  var names: List[Str] = []
  var index = 0
  var seen = false
  for line in output.lines() {
    if line == f"CASE {index}" {
      if seen {
        results += [CaseOutput(code: current_code, names: names)]
      }
      seen = true
      names = []
      current_code = -1
      index += 1
    } else if line.starts_with("CODE ") {
      current_code = line.byte_slice(5).parse_int() ?? -1
    } else if line.starts_with("FAIL audit: ") {
      let rest = line.byte_slice("FAIL audit: ".byte_len())
      let split = rest.find(": ") ?? rest.byte_len()
      names += [rest.byte_slice(0, length: split)]
    }
  }
  if seen {
    results += [CaseOutput(code: current_code, names: names)]
  }
  results
}

proc run_tools_audit(
  ctx: TestContext,
  root: Path,
  target: Str,
  fake_bin: Path,
  fake_root: Path,
) -> Result[support.RunResult, Error] {
  let source = [
    "use audit_lib",
    "use common",
    "let root = Path(args[0])",
    "let target = args[1]",
    r"""let paths = common.Paths(root: root, work: root / ".work", build_root: root / ".work/build", stage_root: root / ".work/stage", tmp_root: root / ".work/tmp", dist: root / "dist", cache: root / ".work/cache/sources")""",
    r"""let code = audit_lib.audit(paths, target, "tools")?""",
    "exit code",
  ].join(separator: "\n") + "\n"
  let path_env = support.path_with(fake_bin)?
  let overlay = {PATH: path_env, AUDIT_ROOT: fake_root.display()}
  let result = env (overlay) {
    support.run_snippet(ctx, source, [root.display(), target])
  }?
  result
}

proc run_tools_audit_cases(
  ctx: TestContext,
  root: Path,
  target: Str,
  fake_bin: Path,
  fake_root: Path,
  cases_path: Path,
) -> Result[support.RunResult, Error] {
  let source = [
    "use audit_lib",
    "use common",
    "let root = Path(args[0])",
    "let target = args[1]",
    r"""let cases = json.decode(Path(args[2]).read_text()?)?.require(List[Any])?""",
    r"""let paths = common.Paths(root: root, work: root / ".work", build_root: root / ".work/build", stage_root: root / ".work/stage", tmp_root: root / ".work/tmp", dist: root / "dist", cache: root / ".work/cache/sources")""",
    r"""let manifest_path = root / ".work/stage" / target / "tools/share/ffmpeg-build/manifest.json" """,
    r"""let ffmpeg = root / ".work/build" / target / "tools/ffmpeg" """,
    "var index = 0",
    "for item in cases {",
    "  let entry = item.require(Map[Any])?",
    r"""  manifest_path.write(json.encode(entry.get("manifest") ?? null)? + "\n")?""",
    r"""  (ffmpeg / "ffbuild/config.mak").write(common.field_text(entry, "config"))?""",
    r"""  (ffmpeg / "config_components.h").write(common.field_text(entry, "components"))?""",
    r"""  print f"CASE {index}" """,
    r"""  let code = audit_lib.audit(paths, target, "tools")?""",
    r"""  print f"CODE {code}" """,
    "  index += 1",
    "}",
  ].join(separator: "\n") + "\n"
  let path_env = support.path_with(fake_bin)?
  let overlay = {PATH: path_env, AUDIT_ROOT: fake_root.display()}
  let result = env (overlay) {
    support.run_snippet(ctx, source, [root.display(), target, cases_path.display()])
  }?
  result
}

proc run_sdk_audit(
  ctx: TestContext,
  root: Path,
  tmp_root: Path,
  stage: Path,
  target: Str,
  profile_name: Str,
  config: Map[Any],
  fake_bin: Path,
) -> Result[support.RunResult, Error] {
  let config_path = root / "sdk-config.json"
  config_path.write(json.encode(config)?)?
  let source = [
    "use audit_lib",
    "use common",
    "let root = Path(args[0])",
    "let tmp_root = Path(args[1])",
    "let stage = Path(args[2])",
    "let target = args[3]",
    "let profile_name = args[4]",
    "let config = json.decode(Path(args[5]).read_text()?)?.require(Map[Any])?",
    r"""let paths = common.Paths(root: root, work: root / ".work", build_root: root / ".work/build", stage_root: root / ".work/stage", tmp_root:, dist: root / "dist", cache: root / ".work/cache/sources")""",
    "let result = audit_lib.audit_sdk(common.audit_new(), target, profile_name, config, stage, \"9.0.2\", paths)?",
    "exit common.audit_finish(result)",
  ].join(separator: "\n") + "\n"
  let path_env = support.path_with(fake_bin)?
  let result = env ({PATH: path_env}) {
    support.run_snippet(ctx, source, [
      root.display(), tmp_root.display(), stage.display(), target, profile_name, config_path.display(),
    ])
  }?
  result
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
  assert audit_lib.foreign_elf_needed(allowed, ["libavutil.so.61", "libavcodec.so.63"], config) == ["libva-drm.so.2", "libva.so.2"], "missing siblings"
  let foreign = ["libgcc_s.so.1", "libstdc++.so.6", "libz.so.1", "libdav1d.so.7", "libc.musl-aarch64.so.1", "libdrm.so.2"]
  assert audit_lib.foreign_elf_needed(allowed + foreign, siblings, config) == common.sorted_strings(foreign), "foreign needed"
  let macos = support.map_json(r"""{"platform":"macos","arch":"aarch64","frameworks":["AudioToolbox","VideoToolbox"]}""")?
  let siblings_mac = ["@rpath/libavutil.61.dylib"]
  let loads = ["@rpath/libavutil.61.dylib", "/usr/lib/libSystem.B.dylib", "/System/Library/Frameworks/AudioToolbox.framework/Versions/A/AudioToolbox"]
  assert audit_lib.foreign_macho_loads(loads, siblings_mac, macos).len() == 0, "allowed loads"
  let no_frameworks: Map[Any] = {}
  assert audit_lib.foreign_macho_loads(loads, siblings_mac, no_frameworks) == ["/System/Library/Frameworks/AudioToolbox.framework/Versions/A/AudioToolbox"], "missing framework declaration"
  let foreign_loads = ["/usr/lib/libz.1.dylib", "/opt/homebrew/lib/libdav1d.7.dylib", "@rpath/libdav1d.7.dylib", "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"]
  assert audit_lib.foreign_macho_loads(loads + foreign_loads, siblings_mac, macos) == common.sorted_strings(foreign_loads), "foreign loads"
  let protocols = audit_lib.ffmpeg_protocols("Supported file protocols:\nInput:\n  fd\n  file\n  pipe\nOutput:\n  fd\n  file\n  pipe\n")
  assert protocols == ["fd", "file", "pipe"], "protocols"
  assert audit_lib.ffmpeg_protocols("Supported file protocols:\n  unknown\nInput:\n  file\n") == ["file"], "partial protocols"
  assert audit_lib.ffmpeg_protocols("Output:\n  pipe\n") == ["pipe"], "output protocols"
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
  file_output.write("ELF 64-bit LSB executable, ARM aarch64, statically linked")?
  let classic = env (overlay) {
    audit_lib.audit_tools(common.audit_new(), linux_config, stage, "9.0.2")?
  }?
  assert all_true(classic.results) and classic.results.len() == 21, "classic static tools audit failed"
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

test audit_tools_reports_version_and_buildconf_failures { |ctx|
  let scratch = support.scratch(ctx, "audit-tools-version")?
  let stage = scratch / "stage"
  let _ = make_audit_binaries(stage)?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let encoders = scratch / "encoders"
  encoders.write("")?
  let file = scratch / "file"
  file.write("ELF 64-bit LSB pie executable, ARM aarch64, static-pie linked")?
  let headers = scratch / "headers"
  headers.write(" GNU_STACK 0x0 0x0 0x0 0x0 0x200000 RW 0x4\n")?
  let dynamic = scratch / "dynamic"
  dynamic.write("")?
  let otool = scratch / "otool"
  otool.write("")?
  let _ = write_fake_command(bin / "file", [r"""#!/bin/sh""", r"""cat "$AUDIT_FILE";"""])?
  let _ = write_fake_command(bin / "readelf", [
    "#!/bin/sh",
    r"""case "$1" in""",
    r"""  -lW) cat "$AUDIT_HEADERS" ;;""",
    r"""  -dW) cat "$AUDIT_DYNAMIC" ;;""",
    "  *) exit 1 ;;",
    "esac",
  ])?
  let path_env = support.path_with(bin)?
  let overlay = {
    PATH: path_env,
    AUDIT_ENCODERS: encoders.display(),
    AUDIT_FILE: file.display(),
    AUDIT_HEADERS: headers.display(),
    AUDIT_DYNAMIC: dynamic.display(),
    AUDIT_OTOOL: otool.display(),
  }
  let config_path = scratch / "config.json"
  config_path.write(json.encode(support.map_two("platform", "linux", "arch", "aarch64"))?)?
  let source = [
    "use audit_lib",
    "use common",
    "let stage = Path(args[0])",
    r"""let config = json.decode(Path(args[1]).read_text()?)?.require(Map[Any])?""",
    r"""let result = audit_lib.audit_tools(common.audit_new(), config, stage, "9.0.2")?""",
    "exit common.audit_finish(result)",
  ].join(separator: "\n") + "\n"
  let ffmpeg = stage / "bin/ffmpeg"
  let _ = write_fake_command(ffmpeg, [
    "#!/bin/sh",
    r"""case "$1:$2" in""",
    r"""  -hide_banner:-version) printf 'ffmpeg version 9.0.1 fixture\n' ;;""",
    r"""  -hide_banner:-buildconf) printf '%s\n' "--enable-network" ;;""",
    r"""  -hide_banner:-encoders) cat "$AUDIT_ENCODERS" 2>/dev/null ;;""",
    "  *) exit 1 ;;",
    "esac",
  ])?
  let mismatch = env (overlay) {
    support.run_snippet(ctx, source, [stage.display(), config_path.display()])
  }?
  assert mismatch.code == 1, mismatch.stdout + mismatch.stderr
  assert audit_failure_names(mismatch.stdout) == [
    "ffmpeg reports 9.0.2", "ffmpeg -buildconf has --disable-network",
  ], mismatch.stdout
  let _ = write_fake_command(ffmpeg, [
    "#!/bin/sh",
    r"""case "$1:$2" in""",
    r"""  -hide_banner:-version) printf 'ffmpeg version 9.0.2 fixture\n'; exit 7 ;;""",
    r"""  -hide_banner:-buildconf) printf '%s\n' "--disable-network"; exit 7 ;;""",
    r"""  -hide_banner:-encoders) cat "$AUDIT_ENCODERS" 2>/dev/null ;;""",
    "  *) exit 1 ;;",
    "esac",
  ])?
  let exited = env (overlay) {
    support.run_snippet(ctx, source, [stage.display(), config_path.display()])
  }?
  assert exited.code == 1, exited.stdout + exited.stderr
  assert audit_failure_names(exited.stdout) == [
    "ffmpeg reports 9.0.2", "ffmpeg -buildconf has --disable-network",
  ], exited.stdout
  let _ = write_fake_command(ffmpeg, [
    "#!/bin/sh",
    r"""case "$1:$2" in""",
    r"""  -hide_banner:-version) exit 0 ;;""",
    r"""  -hide_banner:-buildconf) printf '%s\n' "--disable-network" ;;""",
    r"""  -hide_banner:-encoders) cat "$AUDIT_ENCODERS" 2>/dev/null ;;""",
    "  *) exit 1 ;;",
    "esac",
  ])?
  let empty = env (overlay) {
    support.run_snippet(ctx, source, [stage.display(), config_path.display()])
  }?
  assert empty.code == 1, empty.stdout + empty.stderr
  assert audit_failure_names(empty.stdout) == ["ffmpeg reports 9.0.2"], empty.stdout
  for forbidden in ["aac_at", "audiotoolbox"] {
    let _ = write_fake_command(ffmpeg, [
      "#!/bin/sh",
      r"""case "$1:$2" in""",
      r"""  -hide_banner:-version) printf 'ffmpeg version 9.0.2 fixture\n' ;;""",
      r"""  -hide_banner:-buildconf) printf '%s\n' "--disable-network" ;;""",
      r"""  -hide_banner:-encoders) cat "$AUDIT_ENCODERS" 2>/dev/null ;;""",
      "  *) exit 1 ;;",
      "esac",
    ])?
    encoders.write(forbidden + "\n")?
    let apple = env (overlay) {
      support.run_snippet(ctx, source, [stage.display(), config_path.display()])
    }?
    assert apple.code == 1, apple.stdout + apple.stderr
    assert f"FAIL audit: ffmpeg has no Apple encoders: found: {forbidden}" in apple.stdout, apple.stdout
  }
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

test audit_runtime_binds_stage_libraries_and_command_results { |ctx|
  for platform_name in ["linux", "macos"] {
    let scratch = support.scratch(ctx, f"runtime-bind-{platform_name}")?
    let fixture = setup_runtime_fixture(scratch, platform_name)?
    let key = common.identity_key(platform_name)
    let hwaccel = if platform_name == "macos" { "videotoolbox" } else { "vaapi" }
    let result = run_runtime_audit(ctx, fixture, fixture.config, fixture.requested, fixture.resolved, fixture.manifest)?
    assert result.code == 0, result.stdout + result.stderr
    let codec_identity = fixture.library_identities.get("libavcodec") ?? ""
    assert f"PASS audit: libavcodec {key} is {codec_identity}" in result.stdout, result.stdout
    assert "PASS audit: manifest libraries match the stage" in result.stdout, result.stdout
    assert "PASS audit: ffmpeg -protocols lists exactly the profile protocols" in result.stdout, result.stdout
    assert "PASS audit: ffmpeg -encoders lists exactly the profile encoders" in result.stdout, result.stdout
    assert f"PASS audit: ffmpeg -hwaccels is {hwaccel}" in result.stdout, result.stdout

    let ffprobe = fixture.stage / "bin/ffprobe"
    let original_ffprobe = ffprobe.read_bytes()?
    let _ = write_fake_command(ffprobe, [
      "#!/bin/sh",
      r"""printf 'ffprobe version 9.0.2 fixture\n'""",
      r"""printf 'fixture command failure\n' >&2""",
      "exit 7",
    ])?
    let failed = run_runtime_audit(ctx, fixture, fixture.config, fixture.requested, fixture.resolved, fixture.manifest)?
    assert failed.code == 1, failed.stdout + failed.stderr
    assert audit_failure_names(failed.stdout) == ["ffprobe runs from the stage and reports 9.0.2"], failed.stdout
    assert r"""FAIL audit: ffprobe runs from the stage and reports 9.0.2: exit 7; found "ffprobe version 9.0.2 fixture" fixture command failure""" in failed.stdout, failed.stdout

    let _ = write_fake_command(ffprobe, ["#!/bin/sh", "exit 0"])?
    let ffmpeg = fixture.stage / "bin/ffmpeg"
    let original_ffmpeg = ffmpeg.read_bytes()?
    ffmpeg.remove()?
    let missing = run_runtime_audit(ctx, fixture, fixture.config, fixture.requested, fixture.resolved, fixture.manifest)?
    assert missing.code == 1, missing.stdout + missing.stderr
    assert audit_failure_names(missing.stdout) == [
      "programs are ffmpeg and ffprobe",
      "ffmpeg present",
      "ffprobe runs from the stage and reports 9.0.2",
    ], missing.stdout
    ffmpeg.write(original_ffmpeg)?
    ffmpeg.chmod(0o755)?
    ffprobe.write(original_ffprobe)?
    ffprobe.chmod(0o755)?

    let avutil_identity = fixture.library_identities.get("libavutil") ?? ""
    let avutil_display = fixture.library_paths.get("libavutil") ?? ""
    let avutil_path = Path(avutil_display)
    (fixture.stage / "include/zlib.h").write("bundled header")?
    (fixture.stage / "include/device.h").symlink(to: Path("libavdevice/avdevice.h"))?
    (fixture.stage / "include/libavcodec/avcodec.h").remove()?
    (fixture.stage / "lib/unlisted.txt").write("unexpected library payload")?
    let codec_link = if platform_name == "macos" { "libavcodec.dylib" } else { "libavcodec.so" }
    (fixture.stage / "lib" / codec_link).remove()?
    (fixture.stage / "lib/pkgconfig/libavfilter.pc").remove()?
    (fixture.stage / "lib/pkgconfig/libavutil.pc").write("prefix=/fixture/nonrelocatable\n")?
    (fixture.stage / "bin/ffprobe").remove()?
    avutil_path.write("changed runtime payload")?
    (fixture.fake_root / "id" / avutil_path.name()).write("libunexpected")?
    (fixture.fake_root / "buildconf").write("--enable-network\n")?
    (fixture.fake_root / "protocols").write("Input:\n  file\n  http\nOutput:\n  file\n  http\n")?
    (fixture.fake_root / "encoders").write("------\n")?
    (fixture.fake_root / "hwaccels").write("Hardware acceleration methods:\nunsupported\n")?
    let resolved_network = support.map_one("protocols", ["file", "http"])
    let mutated = run_runtime_audit(ctx, fixture, fixture.config, fixture.requested, resolved_network, fixture.manifest)?
    assert mutated.code == 1, mutated.stdout + mutated.stderr
    assert audit_failure_names(mutated.stdout) == [
      "programs are ffmpeg and ffprobe",
      "FFmpeg headers present",
      "no dav1d, zlib or libwebp headers",
      "symlinks are relative, inside lib/, and resolve",
      "lib/ holds exactly the runtime libraries and their links",
      "pkg-config files are the seven libraries",
      "libavutil.pc relocatable and shared-only",
      f"libavutil {key} is {avutil_identity}",
      "manifest libraries match the stage",
      "ffprobe present",
      "ffmpeg -buildconf has --disable-network",
      "ffmpeg -protocols lists exactly the profile protocols",
      "ffmpeg -encoders lists exactly the profile encoders",
      f"ffmpeg -hwaccels is {hwaccel}",
    ], mutated.stdout
    assert f"FAIL audit: libavutil {key} is {avutil_identity}: found libunexpected" in mutated.stdout, mutated.stdout
    assert f"FAIL audit: lib/ holds exactly the runtime libraries and their links: libavcodec: missing symlink lib/{codec_link}; unexpected files in lib/: lib/unlisted.txt" in mutated.stdout, mutated.stdout
  }
}

test audit_runtime_reports_missing_stage_files_without_invoking_tools { |ctx|
  let scratch = support.scratch(ctx, "runtime-missing")?
  let stage = scratch / "stage"
  stage.mkdir(parents: true)?
  let fake_root = scratch / "audit-root"
  fake_root.mkdir(parents: true)?
  let fake_bin = scratch / "bin"
  fake_bin.mkdir(parents: true)?
  let log = scratch / "tool-calls"
  let log_display = log.display()
  for tool in ["file", "readelf", "nm", "otool", "codesign"] {
    let _ = write_fake_command(fake_bin / tool, [
      "#!/bin/sh",
      f"printf '%s\\n' \"{tool}\" >> \"{log_display}\"",
      "exit 1",
    ])?
  }
  let config = support.map_two("platform", "linux", "arch", "aarch64")
  let empty: Map[Any] = {}
  let manifest = support.map_one("libraries", empty)
  var empty_paths: Map[Str] = {}
  var empty_identities: Map[Str] = {}
  let fixture = RuntimeFixture(
    base: scratch, stage:, fake_root:, fake_bin:, config:, requested: empty, resolved: empty, manifest:,
    library_paths: empty_paths, library_identities: empty_identities,
  )
  let result = run_runtime_audit(ctx, fixture, config, empty, empty, manifest)?
  assert result.code == 1, result.stdout + result.stderr
  assert !(log.exists() ?? false), "the empty runtime audit invoked inspection tools"
  assert audit_failure_names(result.stdout) == [
    "programs are ffmpeg and ffprobe",
    "FFmpeg headers present",
    "lib/ holds exactly the runtime libraries and their links",
    "pkg-config files are the seven libraries",
    "ffmpeg present",
    "ffprobe present",
  ], result.stdout
}

test audit_runtime_reports_bundled_headers_and_empty_capability_lists { |ctx|
  let scratch = support.scratch(ctx, "runtime-bundled")?
  let stage = scratch / "stage"
  let fake_root = scratch / "audit-root"
  let fake_bin = scratch / "bin"
  let id_dir = fake_root / "id"
  id_dir.mkdir(parents: true)?
  let _ = write_runtime_audit_tools(fake_bin)?
  let _ = write_fake_command(stage / "bin/ffmpeg", runtime_program_lines())?
  for name in ["dav1d", "webp", "sharpyuv"] {
    (stage / "include" / name).mkdir(parents: true)?
  }
  (stage / "include/zconf.h").write("unexpected header")?
  (fake_root / "arch").write("aarch64")?
  (fake_root / "file-program").write("ELF 64-bit pie executable, ARM aarch64")?
  (fake_root / "file-library").write("ELF 64-bit shared object, ARM aarch64")?
  (fake_root / "dynamic-program").write(" 0x1 (NEEDED) Shared library: [libc.musl-aarch64.so.1]\n 0x1 (RUNPATH) Library runpath: [$ORIGIN/../lib]\n")?
  (fake_root / "dynamic-library-tail").write(" 0x1 (RUNPATH) Library runpath: [$ORIGIN]\n")?
  (fake_root / "headers").write(" GNU_STACK 0x0 0x0 0x0 0x0 0x200000 RW 0x4\n [Requesting program interpreter: /lib/ld-musl-aarch64.so.1]\n")?
  (fake_root / "symbols").write("0000000000001000 T avcodec_open2\n")?
  (fake_root / "otool-program").write("Load command 0\n cmd LC_RPATH\n path @loader_path/../lib (offset 12)\nLoad command 1\n cmd LC_LOAD_DYLIB\n name /usr/lib/libSystem.B.dylib (offset 24)\n")?
  (fake_root / "otool-library-tail").write("Load command 1\n cmd LC_RPATH\n path @loader_path (offset 12)\nLoad command 2\n cmd LC_LOAD_DYLIB\n name /usr/lib/libSystem.B.dylib (offset 24)\n")?
  (fake_root / "otool-loads").write(" /usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n")?
  (fake_root / "signature").write("0")?
  (fake_root / "buildconf").write("--disable-network\n")?
  (fake_root / "protocols").write("Input:\nOutput:\n")?
  (fake_root / "encoders").write("------\n")?
  (fake_root / "hwaccels").write("Hardware acceleration methods:\nvaapi\n")?
  let config = support.map_two("platform", "linux", "arch", "aarch64")
  let empty: Map[Any] = {}
  let manifest = support.map_one("libraries", empty)
  var empty_paths: Map[Str] = {}
  var empty_identities: Map[Str] = {}
  let fixture = RuntimeFixture(
    base: scratch, stage:, fake_root:, fake_bin:, config:, requested: empty, resolved: empty, manifest:,
    library_paths: empty_paths, library_identities: empty_identities,
  )
  let result = run_runtime_audit(ctx, fixture, config, empty, empty, manifest)?
  assert result.code == 1, result.stdout + result.stderr
  assert "FAIL audit: no dav1d, zlib or libwebp headers: found: include/dav1d, include/zconf.h, include/webp, include/sharpyuv" in result.stdout, result.stdout
  assert "PASS audit: ffmpeg -protocols lists exactly the profile protocols" in result.stdout, result.stdout
  assert "PASS audit: ffmpeg -encoders lists exactly the profile encoders" in result.stdout, result.stdout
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
  let result = run_musl_snippet(ctx, root / "bin", script, [repo.display(), root.display(), target])?
  assert !("FAIL audit: shared libraries only" in result.stdout), result.stdout
  assert "FAIL audit: programs are ffmpeg and ffprobe" in result.stdout, result.stdout + result.stderr
  (ffmpeg_build / "ffbuild/config.mak").write(shared_config.replace("CONFIG_SHARED=yes\n", with: ""))?
  let bad = run_musl_snippet(ctx, root / "bin", script, [repo.display(), root.display(), target])?
  assert "FAIL audit: shared libraries only" in bad.stdout, bad.stdout
  (ffmpeg_build / "ffbuild/config.mak").write(shared_config + "CONFIG_STATIC=yes\n")?
  let bad_static = run_musl_snippet(ctx, root / "bin", script, [repo.display(), root.display(), target])?
  assert "FAIL audit: shared libraries only" in bad_static.stdout, bad_static.stdout
  (ffmpeg_build / "ffbuild/config.mak").write(shared_config)?
  (ffmpeg_build / "config_components.h").write("#define CONFIG_FILE_PROTOCOL 1\n#define CONFIG_MPEG2_VAAPI_HWACCEL 1\n")?
  let extra = run_musl_snippet(ctx, root / "bin", script, [repo.display(), root.display(), target])?
  assert r"""FAIL audit: no unrequested hwaccels: hwaccels: ["mpeg2_vaapi"]""" in extra.stdout, extra.stdout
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

test audit_reports_inconsistent_build_tree_and_stage { |ctx|
  let repo = support.repo_root()?
  let root = support.scratch(ctx, "audit-consistency")?
  let target = targets.native_target()?.triple
  let original_profile = source_lib.load_profile(repo, "tools")?.profile
  let original_scope = common.field_map(original_profile, "targets")
  var config = common.field_map(original_scope, target)
  let platform_name = common.field_text(config, "platform")
  let arch = common.field_text(config, "arch")
  var empty_components: Map[Any] = {}
  config = config.set("components", empty_components)
  config = config.set("system_libraries", ["fixture-system"])
  var scope: Map[Any] = {}
  scope = scope.set(target, config)
  let custom_components = support.map_json(
    r"""{"protocols":["file"],"indevs":["lavfi"],"encoders":["aac"],"subtitle_decoders":["mov_text"]}""",
  )?
  var profile = original_profile
  profile = profile.set("components", custom_components)
  profile = profile.set("targets", scope)
  let profiles_dir = root / "profiles"
  profiles_dir.mkdir(parents: true)?
  support.write_text(profiles_dir / "tools.json", json.encode(profile)?)?
  let _ = fs.copy_file(repo / "sources.lock.json", root / "sources.lock.json", overwrite: true)?
  let fake_bin = root / "fakebin"
  let fake_root = root / "audit-root"
  let id_dir = fake_root / "id"
  id_dir.mkdir(parents: true)?
  let _ = write_build_audit_tools(fake_bin, platform_name)?
  let path_env = support.path_with(fake_bin)?
  let toolchain = env ({PATH: path_env}) {
    build_lib.platform_toolchain(config)?
  }?
  let build_dir = root / ".work/build" / target / "tools"
  let deps = build_dir / "deps"
  let stage = root / ".work/stage" / target / "tools"
  let ffmpeg_build = build_dir / "ffmpeg"
  (ffmpeg_build / "ffbuild").mkdir(parents: true)?
  stage.mkdir(parents: true)?
  (stage / "share/ffmpeg-build").mkdir(parents: true)?
  let args = build_lib.configure_args_for(profile, target, build_dir, deps, toolchain)?
  let sources = source_lib.load_sources(repo)?
  var source_map: Map[Any] = {}
  for name in common.field_strings(profile, "sources") {
    let input = source_lib.find_source(sources, name)?
    var entry: Map[Any] = {}
    entry = entry.set("version", input.version)
    entry = entry.set("sha256", input.sha256)
    entry = entry.set("url", input.urls[0])
    source_map = source_map.set(name, entry)
  }
  let _ = write_fake_command(stage / "bin/ffmpeg", runtime_program_lines())?
  let _ = write_fake_command(stage / "bin/ffprobe", runtime_program_lines())?
  for relative in package_lib.notice_paths(profile) {
    support.write_text(stage / relative, "fixture notice")?
  }
  let machine = common.ELF_MACHINE.get(arch) ?? ""
  let program_kind = if platform_name == "macos" {
    "Mach-O 64-bit executable arm64"
  } else {
    f"ELF 64-bit LSB pie executable, {machine}, static-pie linked"
  }
  (fake_root / "arch").write(arch)?
  (fake_root / "file-program").write(program_kind)?
  (fake_root / "file-library").write("fixture library")?
  (fake_root / "dynamic-program").write("")?
  (fake_root / "dynamic-library-tail").write("")?
  (fake_root / "headers").write(" GNU_STACK 0x0 0x0 0x0 0x0 0x200000 RW 0x4\n")?
  (fake_root / "symbols").write("")?
  (fake_root / "otool-program").write("Load command 0\n cmd LC_RPATH\n path @loader_path/../lib (offset 12)\nLoad command 1\n cmd LC_LOAD_DYLIB\n name /usr/lib/libSystem.B.dylib (offset 24)\n")?
  (fake_root / "otool-library-tail").write("")?
  (fake_root / "otool-loads").write(" /usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n")?
  (fake_root / "signature").write("0")?
  (fake_root / "buildconf").write("--disable-network\n")?
  (fake_root / "protocols").write("Input:\nOutput:\n")?
  (fake_root / "encoders").write("")?
  (fake_root / "hwaccels").write("Hardware acceleration methods:\n")?
  let cpu_baseline = common.field_text(config, "cpu_baseline")
  let effective_config = "--disable-network --enable-avdevice"
  let good_config = f"FFMPEG_CONFIGURATION={effective_config}\nCONFIG_ZLIB=yes\nCONFIG_GPL=yes\nCFLAGS=-fPIC -march={cpu_baseline}\n"
  let good_components = "#define CONFIG_FILE_PROTOCOL 1\n#define CONFIG_LAVFI_INDEV 1\n#define CONFIG_AAC_ENCODER 1\n#define CONFIG_MOVTEXT_DECODER 1\n"
  let arch_define = common.FFMPEG_ARCH_DEFINE.get(arch) ?? ""
  (ffmpeg_build / "config.h").write(f"#define {arch_define} 1\n")?
  let resolved_components = support.map_json(
    r"""{"protocols":["file"],"indevs":["lavfi"],"encoders":["aac"],"decoders":["movtext"]}""",
  )?
  let empty_list: List[Any] = []
  var base_manifest: Map[Any] = {}
  base_manifest = base_manifest.set("contract", 1)
  base_manifest = base_manifest.set("profile", "tools")
  base_manifest = base_manifest.set("target", target)
  base_manifest = base_manifest.set("sources", source_map)
  base_manifest = base_manifest.set("producer", support.map_one("commit", support.repeated("e", 40)))
  base_manifest = base_manifest.set("configure_args", args)
  base_manifest = base_manifest.set("configure", effective_config)
  base_manifest = base_manifest.set("components", resolved_components)
  base_manifest = base_manifest.set("auto_selected", empty_components)
  base_manifest = base_manifest.set("external_libraries", empty_list)
  base_manifest = base_manifest.set("bundled_dependencies", common.field_strings(config, "bundled_dependencies"))
  base_manifest = base_manifest.set("frameworks", common.field_strings(config, "frameworks"))
  base_manifest = base_manifest.set("system_libraries", common.field_strings(config, "system_libraries"))
  base_manifest = base_manifest.set("toolchain", toolchain)
  base_manifest = base_manifest.set("license", "GPL version 2 or later")
  let no_failures: List[Str] = []
  var cases: List[AuditCase] = []
  cases += [AuditCase(label: "valid", manifest: base_manifest, config: good_config, components: good_components, expected: no_failures)]
  let empty_manifest: Map[Any] = {}
  cases += [AuditCase(label: "empty manifest", manifest: empty_manifest, config: good_config, components: good_components, expected: ["manifest readable"])]
  cases += [AuditCase(label: "wrong commit", manifest: base_manifest.set("producer", support.map_one("commit", "local")), config: good_config, components: good_components, expected: ["manifest producer commit"])]
  cases += [AuditCase(label: "absent producer", manifest: base_manifest.remove("producer"), config: good_config, components: good_components, expected: ["manifest producer commit"])]
  cases += [AuditCase(label: "empty producer", manifest: base_manifest.set("producer", empty_components), config: good_config, components: good_components, expected: ["manifest producer commit"])]
  cases += [AuditCase(label: "nonobject toolchain", manifest: base_manifest.set("toolchain", empty_list), config: good_config, components: good_components, expected: ["manifest readable"])]
  let base_toolchain = common.field_map(base_manifest, "toolchain")
  cases += [AuditCase(label: "null toolchain libc", manifest: base_manifest.set("toolchain", base_toolchain.set("libc", null)), config: good_config, components: good_components, expected: ["manifest readable"])]
  let expected_missing_toolchain: List[Str] = if platform_name == "linux" {
    ["manifest toolchain", "manifest libc is musl"]
  } else {
    ["manifest toolchain"]
  }
  cases += [AuditCase(label: "absent toolchain", manifest: base_manifest.remove("toolchain"), config: good_config, components: good_components, expected: expected_missing_toolchain)]
  if platform_name == "linux" {
    cases += [AuditCase(label: "absent toolchain libc", manifest: base_manifest.set("toolchain", base_toolchain.remove("libc")), config: good_config, components: good_components, expected: ["manifest libc is musl"])]
    cases += [AuditCase(label: "glibc toolchain", manifest: base_manifest.set("toolchain", base_toolchain.set("libc", "glibc")), config: good_config, components: good_components, expected: ["manifest libc is musl"])]
  }
  cases += [AuditCase(label: "bad contract", manifest: base_manifest.set("contract", 2), config: good_config, components: good_components, expected: ["manifest contract"])]
  cases += [AuditCase(label: "manifest profile", manifest: base_manifest.set("profile", "runtime"), config: good_config, components: good_components, expected: ["manifest profile and target"])]
  var other_target = ""
  for triple in targets.TRIPLES {
    if triple != target {
      other_target = triple
    }
  }
  cases += [AuditCase(label: "manifest target", manifest: base_manifest.set("target", other_target), config: good_config, components: good_components, expected: ["manifest profile and target"])]
  let base_sources = common.field_map(base_manifest, "sources")
  let ffmpeg_source = common.field_map(base_sources, "ffmpeg")
  let bad_ffmpeg_source = ffmpeg_source.set("sha256", support.repeated("0", 64))
  let bad_sources = base_sources.set("ffmpeg", bad_ffmpeg_source)
  cases += [AuditCase(label: "manifest sources", manifest: base_manifest.set("sources", bad_sources), config: good_config, components: good_components, expected: ["manifest sources"])]
  let no_network_config = good_config.replace("--disable-network ", with: "")
  cases += [AuditCase(label: "network config", manifest: base_manifest, config: no_network_config, components: good_components, expected: ["network disabled in configure", "manifest effective configure"])]
  cases += [AuditCase(label: "lto flags", manifest: base_manifest, config: good_config.replace(" -march=", with: " -flto -march="), components: good_components, expected: ["no LTO flags"])]
  if platform_name == "linux" {
    let bad_baseline = good_config.replace(f"-march={cpu_baseline}", with: "-march=fixture-baseline")
    cases += [AuditCase(label: "cpu baseline", manifest: base_manifest, config: bad_baseline, components: good_components, expected: [f"CPU baseline -march={cpu_baseline}"])]
  }
  cases += [AuditCase(label: "zlib disabled", manifest: base_manifest, config: good_config.replace("CONFIG_ZLIB=yes", with: "CONFIG_ZLIB=no"), components: good_components, expected: ["zlib enabled"])]
  cases += [AuditCase(label: "pic disabled", manifest: base_manifest, config: good_config.replace("CFLAGS=-fPIC ", with: "CFLAGS="), components: good_components, expected: ["PIC enabled"])]
  cases += [AuditCase(label: "gpl disabled", manifest: base_manifest, config: good_config.replace("CONFIG_GPL=yes", with: "CONFIG_GPL=no"), components: good_components, expected: ["FFmpeg license flags match gpl"])]
  cases += [AuditCase(
    label: "avdevice mismatch", manifest: base_manifest.set("configure", "--disable-network"),
    config: good_config.replace(" --enable-avdevice", with: ""), components: good_components,
    expected: ["libavdevice only for requested input devices"],
  )]
  cases += [AuditCase(label: "external vorbis", manifest: base_manifest.set("external_libraries", ["vorbis"]), config: good_config + "CONFIG_LIBVORBIS=yes\n", components: good_components, expected: ["external libraries allowed"])]
  cases += [AuditCase(label: "external dav1d", manifest: base_manifest.set("external_libraries", ["dav1d"]), config: good_config + "CONFIG_LIBDAV1D=yes\n", components: good_components, expected: no_failures)]
  var manifest_outdevs = base_manifest.set("components", resolved_components.set("outdevs", ["null"]))
  manifest_outdevs = manifest_outdevs.set("auto_selected", empty_components.set("outdevs", ["null"]))
  cases += [AuditCase(label: "outdevs", manifest: manifest_outdevs, config: good_config, components: good_components + "#define CONFIG_NULL_OUTDEV 1\n", expected: ["no devices or output devices"])]
  var manifest_indevs = base_manifest.set("components", resolved_components.set("indevs", ["lavfi", "v4l2"]))
  manifest_indevs = manifest_indevs.set("auto_selected", empty_components.set("indevs", ["v4l2"]))
  cases += [AuditCase(label: "indevs", manifest: manifest_indevs, config: good_config, components: good_components + "#define CONFIG_V4L2_INDEV 1\n", expected: ["input devices limited to lavfi"])]
  var manifest_hwaccel = base_manifest.set("components", resolved_components.set("hwaccels", ["h264_vaapi"]))
  manifest_hwaccel = manifest_hwaccel.set("auto_selected", empty_components.set("hwaccels", ["h264_vaapi"]))
  cases += [AuditCase(label: "hwaccel", manifest: manifest_hwaccel, config: good_config, components: good_components + "#define CONFIG_H264_VAAPI_HWACCEL 1\n", expected: ["no hardware decode"])]
  var manifest_devices = base_manifest.set("components", resolved_components.set("devices", ["null"]))
  manifest_devices = manifest_devices.set("auto_selected", empty_components.set("devices", ["null"]))
  cases += [AuditCase(label: "devices", manifest: manifest_devices, config: good_config, components: good_components + "#define CONFIG_NULL_DEVICE 1\n", expected: ["no devices or output devices"])]
  var manifest_muxers = base_manifest.set("components", resolved_components.set("muxers", ["mp4"]))
  manifest_muxers = manifest_muxers.set("auto_selected", empty_components.set("muxers", ["mp4"]))
  cases += [AuditCase(label: "muxers", manifest: manifest_muxers, config: good_config, components: good_components + "#define CONFIG_MP4_MUXER 1\n", expected: ["no unrequested muxers"])]
  var manifest_protocols = base_manifest.set("components", resolved_components.set("protocols", ["file", "pipe"]))
  manifest_protocols = manifest_protocols.set("auto_selected", empty_components.set("protocols", ["pipe"]))
  cases += [AuditCase(label: "protocols", manifest: manifest_protocols, config: good_config, components: good_components + "#define CONFIG_PIPE_PROTOCOL 1\n", expected: ["protocols allowed"])]
  cases += [AuditCase(
    label: "missing protocol", manifest: base_manifest.set("components", resolved_components.remove("protocols")),
    config: good_config, components: good_components.replace("#define CONFIG_FILE_PROTOCOL 1\n", with: ""),
    expected: ["requested protocols present"],
  )]
  cases += [AuditCase(
    label: "wrong encoder", manifest: base_manifest, config: good_config,
    components: good_components.replace("CONFIG_AAC_ENCODER", with: "CONFIG_MP3_ENCODER"),
    expected: ["no unrequested encoders", "requested encoders present", "manifest components match build tree", "manifest auto-selected match build tree"],
  )]
  cases += [AuditCase(label: "manifest components", manifest: base_manifest.set("components", empty_components), config: good_config, components: good_components, expected: ["manifest components match build tree"])]
  cases += [AuditCase(label: "manifest auto-selected", manifest: base_manifest.set("auto_selected", support.map_one("encoders", ["aac"])), config: good_config, components: good_components, expected: ["manifest auto-selected match build tree"])]
  cases += [AuditCase(label: "manifest external", manifest: base_manifest.set("external_libraries", ["dav1d"]), config: good_config, components: good_components, expected: ["manifest external libraries"])]
  cases += [AuditCase(label: "manifest bundled", manifest: base_manifest.set("bundled_dependencies", empty_list), config: good_config, components: good_components, expected: ["manifest bundled dependencies"])]
  cases += [AuditCase(label: "manifest frameworks", manifest: base_manifest.set("frameworks", ["FixtureFramework"]), config: good_config, components: good_components, expected: ["manifest frameworks"])]
  cases += [AuditCase(label: "manifest system libraries", manifest: base_manifest.set("system_libraries", ["libva"]), config: good_config, components: good_components, expected: ["manifest system libraries"])]
  cases += [AuditCase(label: "manifest configure args", manifest: base_manifest.set("configure_args", empty_list), config: good_config, components: good_components, expected: ["manifest configure arguments"])]
  cases += [AuditCase(label: "manifest configure", manifest: base_manifest.set("configure", "--disable-network"), config: good_config, components: good_components, expected: ["manifest effective configure"])]
  cases += [AuditCase(label: "manifest license", manifest: base_manifest.set("license", "LGPL version 2.1 or later"), config: good_config, components: good_components, expected: ["manifest license is GPL version 2 or later"])]
  cases += [AuditCase(label: "toolchain cc", manifest: base_manifest.set("toolchain", base_toolchain.set("cc", "")), config: good_config, components: good_components, expected: ["manifest toolchain"])]
  cases += [AuditCase(label: "toolchain sysroot", manifest: base_manifest.set("toolchain", base_toolchain.set("sysroot", "")), config: good_config, components: good_components, expected: ["manifest toolchain"])]
  cases += [AuditCase(label: "toolchain baseline", manifest: base_manifest.set("toolchain", base_toolchain.set("cpu_baseline", "")), config: good_config, components: good_components, expected: ["manifest toolchain"])]

  var payload: List[Any] = []
  for item in cases {
    var entry: Map[Any] = {}
    entry = entry.set("manifest", item.manifest)
    entry = entry.set("config", item.config)
    entry = entry.set("components", item.components)
    payload += [entry]
  }
  let cases_path = root / "cases.json"
  support.write_text(cases_path, json.encode(payload)?)?
  let batch = run_tools_audit_cases(ctx, root, target, fake_bin, fake_root, cases_path)?
  assert batch.code == 0, batch.stderr
  let outputs = parse_case_outputs(batch.stdout)
  assert outputs.len() == cases.len(), f"parsed {outputs.len()} of {cases.len()} cases\n{batch.stdout}"
  var index = 0
  for item in cases {
    let actual = outputs[index]
    let expected_code = if item.expected.len() == 0 { 0 } else { 1 }
    assert actual.code == expected_code, f"{item.label}: code {actual.code}, expected {expected_code}\n{batch.stdout}"
    let actual_names = actual.names.join(separator: ", ")
    let expected_names = item.expected.join(separator: ", ")
    assert actual.names == item.expected, f"{item.label}: {actual_names} != {expected_names}\n{batch.stdout}"
    index += 1
  }

  support.write_text(profiles_dir / "tools.json", json.encode(profile)?)?
  support.write_text(stage / "share/ffmpeg-build/manifest.json", json.encode(base_manifest)? + "\n")?
  (ffmpeg_build / "ffbuild/config.mak").write(good_config)?
  (ffmpeg_build / "config_components.h").write(good_components)?
  let notices = package_lib.notice_paths(profile)
  for relative in [notices[0], notices[notices.len() - 1]] {
    let notice = stage / relative
    let content = notice.read_bytes()?
    notice.remove()?
    let result = run_tools_audit(ctx, root, target, fake_bin, fake_root)?
    assert result.code == 1, result.stdout + result.stderr
    assert audit_failure_names(result.stdout) == ["README and licenses present"], result.stdout
    assert f"FAIL audit: README and licenses present: missing: {relative}" in result.stdout, result.stdout
    notice.write(content)?
  }

  let net_components = support.map_json(
    r"""{"protocols":["file","http"],"indevs":["lavfi"],"encoders":["aac"],"subtitle_decoders":["mov_text"]}""",
  )?
  let net_profile = original_profile.set("components", net_components).set("targets", scope)
  support.write_text(profiles_dir / "tools.json", json.encode(net_profile)?)?
  let net_args = build_lib.configure_args_for(net_profile, target, build_dir, deps, toolchain)?
  let net_resolved = support.map_json(
    r"""{"protocols":["file","http"],"indevs":["lavfi"],"encoders":["aac"],"decoders":["movtext"]}""",
  )?
  var net_manifest = base_manifest.set("configure_args", net_args)
  net_manifest = net_manifest.set("components", net_resolved)
  support.write_text(stage / "share/ffmpeg-build/manifest.json", json.encode(net_manifest)? + "\n")?
  (ffmpeg_build / "config_components.h").write(good_components + "#define CONFIG_HTTP_PROTOCOL 1\n")?
  let net_result = run_tools_audit(ctx, root, target, fake_bin, fake_root)?
  assert net_result.code == 1, net_result.stdout + net_result.stderr
  assert audit_failure_names(net_result.stdout) == ["no network protocols"], net_result.stdout
  assert "FAIL audit: no network protocols: network: http" in net_result.stdout, net_result.stdout

  support.write_text(profiles_dir / "tools.json", json.encode(profile)?)?
  support.write_text(stage / "share/ffmpeg-build/manifest.json", json.encode(base_manifest)? + "\n")?
  (ffmpeg_build / "config_components.h").write(good_components)?
  let wrong_arch_define = if arch == "aarch64" { "ARCH_X86_64" } else { "ARCH_AARCH64" }
  (ffmpeg_build / "config.h").write(f"#define {wrong_arch_define} 1\n")?
  let leak = stage / "leak.txt"
  leak.write(f"{root.display()}/.work/build/ffmpeg/x.c")?
  let leak_result = run_tools_audit(ctx, root, target, fake_bin, fake_root)?
  assert leak_result.code == 1, leak_result.stdout + leak_result.stderr
  let expected_leaks: List[Str] = if platform_name == "linux" {
    [f"FFmpeg configured for {arch}", "no absolute build prefix in artifact"]
  } else {
    ["no absolute build prefix in artifact"]
  }
  assert audit_failure_names(leak_result.stdout) == expected_leaks, leak_result.stdout
  assert "FAIL audit: no absolute build prefix in artifact" in leak_result.stdout, leak_result.stdout
  leak.remove()?
  (ffmpeg_build / "config.h").write(f"#define {arch_define} 1\n")?

  var reduced_config = config
  for key in ["bundled_dependencies", "frameworks", "system_libraries", "external_libraries"] {
    reduced_config = reduced_config.remove(key)
  }
  var reduced_scope: Map[Any] = {}
  reduced_scope = reduced_scope.set(target, reduced_config)
  let reduced_profile_components = custom_components.remove("protocols")
  let reduced_profile = original_profile.set("components", reduced_profile_components).set("targets", reduced_scope)
  support.write_text(profiles_dir / "tools.json", json.encode(reduced_profile)?)?
  let reduced_args = build_lib.configure_args_for(reduced_profile, target, build_dir, deps, toolchain)?
  let reduced_resolved = resolved_components.remove("protocols")
  var reduced_manifest = base_manifest.set("configure_args", reduced_args)
  reduced_manifest = reduced_manifest.set("components", reduced_resolved)
  reduced_manifest = reduced_manifest.set("bundled_dependencies", empty_list)
  reduced_manifest = reduced_manifest.set("frameworks", empty_list)
  reduced_manifest = reduced_manifest.set("system_libraries", empty_list)
  support.write_text(stage / "share/ffmpeg-build/manifest.json", json.encode(reduced_manifest)? + "\n")?
  (ffmpeg_build / "ffbuild/config.mak").write(good_config)?
  (ffmpeg_build / "config_components.h").write(good_components.replace("#define CONFIG_FILE_PROTOCOL 1\n", with: ""))?
  let reduced_result = run_tools_audit(ctx, root, target, fake_bin, fake_root)?
  assert reduced_result.code == 0, reduced_result.stdout + reduced_result.stderr
  assert audit_failure_names(reduced_result.stdout) == no_failures, reduced_result.stdout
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
  let stale_work = tmp_root / "audit-aarch64-unknown-linux-musl-play-sdk-libavutil.a"
  stale_work.mkdir(parents: true)?
  (stale_work / "obsolete.o").write("discarded")?
  let clean_run = run_sdk_audit(ctx, scratch, tmp_root, stage, "aarch64-unknown-linux-musl", "play-sdk", config, bin)?
  assert clean_run.code == 0, clean_run.stdout + clean_run.stderr
  assert !(stale_work.exists() ?? false), "stale audit scratch was not removed"
  assert fs.children(tmp_root)?.collect().len() == 0, "the audit left scratch files behind"
  let original_pc = pc.read_text()?
  pc.write(f"prefix=${{pcfiledir}}/../..\nLibs.private: -lva -lva-drm\nCflags: -I{stage.display()}\n")?
  let pc_leak = run_sdk_audit(ctx, scratch, tmp_root, stage, "aarch64-unknown-linux-musl", "play-sdk", config, bin)?
  assert pc_leak.code == 1, pc_leak.stdout + pc_leak.stderr
  assert audit_failure_names(pc_leak.stdout) == ["libavutil.pc relocatable"], pc_leak.stdout
  assert "leaked=true" in pc_leak.stdout, pc_leak.stdout
  pc.write("Libs.private: -lva -lva-drm\n")?
  let empty_prefix = run_sdk_audit(ctx, scratch, tmp_root, stage, "aarch64-unknown-linux-musl", "play-sdk", config, bin)?
  assert empty_prefix.code == 1, empty_prefix.stdout + empty_prefix.stderr
  assert audit_failure_names(empty_prefix.stdout) == ["libavutil.pc relocatable"], empty_prefix.stdout
  assert r"""FAIL audit: libavutil.pc relocatable: prefix="" leaked=false""" in empty_prefix.stdout, empty_prefix.stdout
  pc.write(original_pc)?
  let _ = write_fake_command(bin / "file", [r"""#!/bin/sh""", "printf 'LLVM bitcode\\nLLVM bitcode\\n' ;"])?
  let bitcode = run_sdk_audit(ctx, scratch, tmp_root, stage, "aarch64-unknown-linux-musl", "play-sdk", config, bin)?
  assert bitcode.code == 1, bitcode.stdout + bitcode.stderr
  assert audit_failure_names(bitcode.stdout) == ["archives contain object code, not bitcode"], bitcode.stdout
  assert "libavutil.a: LTO bitcode" in bitcode.stdout, bitcode.stdout
  let _ = write_fake_command(bin / "file", [r"""#!/bin/sh""", "printf 'ELF 64-bit LSB relocatable, ARM aarch64\\n' ;"])?
  pc.write("prefix=/fixture/nonrelocatable\nLibs.private: -lva -lva-drm\n")?
  (stage / "lib/libz.a").remove()?
  (stage / "lib/libavutil.a").write("fixture GLIBC_ symbol version")?
  (stage / "bin").mkdir(parents: true)?
  (stage / "bin/ffprobe").write("unexpected program")?
  let invalid = env ({PATH: path_env}) {
    audit_lib.audit_sdk(common.audit_new(), "aarch64-unknown-linux-musl", "play-sdk", config, stage, "9.0.2", paths)?
  }?
  assert false_count(invalid.results) == 4, f"{false_count(invalid.results)}"
  version_file.write("#define OTHER_VERSION 1\n")?
  (stage / "include/zlib.h").remove()?
  pc.write(r"""prefix=${pcfiledir}/../..""" + "\nLibs.private: -lva\n")?
  let named_result = run_sdk_audit(ctx, scratch, tmp_root, stage, "aarch64-unknown-linux-musl", "play-sdk", config, bin)?
  assert named_result.code == 1, named_result.stdout + named_result.stderr
  assert audit_failure_names(named_result.stdout) == [
    "ffversion is 9.0.2",
    "no programs installed",
    "headers present",
    "bundled zlib archive",
    "no glibc symbol versions",
    "pkg-config declares libva-drm",
  ], named_result.stdout
}

test audit_sdk_reports_an_empty_stage_without_running_tools { |ctx|
  let scratch = support.scratch(ctx, "audit-sdk-empty")?
  let stage = scratch / "stage"
  stage.mkdir(parents: true)?
  let tmp_root = scratch / "fresh/objects"
  let fake_bin = scratch / "bin"
  fake_bin.mkdir(parents: true)?
  let log = scratch / "tool-calls"
  let log_display = log.display()
  for tool in ["ar", "file"] {
    let _ = write_fake_command(fake_bin / tool, [
      "#!/bin/sh",
      f"printf '%s\\n' \"{tool}\" >> \"{log_display}\"",
      "exit 1",
    ])?
  }
  let config = support.map_two("platform", "macos", "arch", "aarch64")
  let result = run_sdk_audit(
    ctx, scratch, tmp_root, stage, "aarch64-apple-darwin", "play-sdk", config, fake_bin,
  )?
  assert result.code == 1, result.stdout + result.stderr
  assert !(log.exists() ?? false), "the empty SDK audit invoked tools"
  assert audit_failure_names(result.stdout) == [
    "ffversion is 9.0.2",
    "headers present",
    "pkg-config files present",
    "static archives present",
  ], result.stdout
}

test audit_sdk_rejects_an_archive_without_objects { |ctx|
  let scratch = support.scratch(ctx, "audit-sdk-empty-archive")?
  let stage = scratch / "stage"
  let archive = stage / "lib/libempty.a"
  archive.parent().mkdir(parents: true)?
  archive.write("fixture archive")?
  let tmp_root = scratch / "fresh/objects"
  let target = "aarch64-unknown-linux-musl"
  let profile_name = "play-sdk"
  let expected_work = tmp_root / f"audit-{target}-{profile_name}-libempty.a"
  let fake_bin = scratch / "bin"
  fake_bin.mkdir(parents: true)?
  let log = scratch / "tool-calls"
  let log_display = log.display()
  let _ = write_fake_command(fake_bin / "ar", [
    "#!/bin/sh",
    f"printf 'ar %s %s\\n' \"$*\" \"$PWD\" >> \"{log_display}\"",
    r"""printf 'no object members' > note.txt""",
    "exit 0",
  ])?
  let _ = write_fake_command(fake_bin / "file", [
    "#!/bin/sh",
    f"printf 'file %s\\n' \"$*\" >> \"{log_display}\"",
    "exit 1",
  ])?
  let config = support.map_json(
    r"""{"platform":"linux","arch":"aarch64","bundled_dependencies":["unlisted","zlib"]}""",
  )?
  let result = run_sdk_audit(ctx, scratch, tmp_root, stage, target, profile_name, config, fake_bin)?
  assert result.code == 1, result.stdout + result.stderr
  assert "FAIL audit: bundled dependency unlisted: unknown bundled dependency" in result.stdout, result.stdout
  assert "FAIL audit: bundled zlib archive" in result.stdout, result.stdout
  assert "FAIL audit: archives contain object code, not bitcode: libempty.a: no objects" in result.stdout, result.stdout
  let calls = log.read_text()?.lines()
  assert calls.len() == 1, calls.join(separator: "; ")
  let expected_call = f"ar x {archive.display()} {expected_work.display()}"
  assert calls[0] == expected_call, calls[0]
  assert common.is_dir(tmp_root), "the audit did not keep its scratch root"
  assert fs.children(tmp_root)?.collect().len() == 0, "the audit left scratch files behind"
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
  let clean = run_musl_snippet(ctx, root / "bin", script, [repo.display(), root.display(), target])?
  assert "PASS audit: no encoders" in clean.stdout, clean.stdout + clean.stderr
  assert "PASS audit: no muxers" in clean.stdout, clean.stdout
  (ffmpeg_build / "config_components.h").write("#define CONFIG_FILE_PROTOCOL 1\n#define CONFIG_AAC_ENCODER 1\n#define CONFIG_MP4_MUXER 1\n")?
  let noisy = run_musl_snippet(ctx, root / "bin", script, [repo.display(), root.display(), target])?
  assert "FAIL audit: no encoders" in noisy.stdout, noisy.stdout
  assert "FAIL audit: no muxers" in noisy.stdout, noisy.stdout
}
