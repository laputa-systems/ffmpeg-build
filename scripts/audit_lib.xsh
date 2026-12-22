##! FFmpeg build-tree, stage and binary audits.

use common
use hashing
use package_lib
use build_lib
use process_lib
use source_lib

proc bool_text(value: Bool) -> Str {
  if value { "True" } else { "False" }
}

## License flags incompatible with a profile's license choice.
export pure license_problems(license_name: Str, config_mak: Str) -> List[Str] {
  var enabled: List[Str] = []
  for line in config_mak.lines() {
    if line == "CONFIG_GPL=yes" {
      enabled += ["GPL"]
    } else if line == "CONFIG_NONFREE=yes" {
      enabled += ["NONFREE"]
    } else if line == "CONFIG_VERSION3=yes" {
      enabled += ["VERSION3"]
    }
  }
  var problems: List[Str] = []
  for name in ["NONFREE", "VERSION3"] {
    if name in enabled {
      problems += [f"CONFIG_{name}=yes"]
    }
  }
  let gpl = "GPL" in enabled
  if gpl != (license_name == "gpl") {
    let state = if gpl { "yes" } else { "off" }
    problems += [f"CONFIG_GPL is {state} for a {license_name} profile"]
  }
  problems
}

## Files in a stage that record the absolute checkout path.
export proc build_prefix_leaks(stage: Path, root: Path) -> Result[List[Str], Error] {
  let needle = bytes.from_text(root.display() + "/")
  var leaked: List[Str] = []
  let entries = fs.walk(stage, gitignore: false, hidden: true)?.collect()
  for entry in entries {
    if entry.kind != "file" {
      continue
    }
    let data = entry.path.read_bytes()?
    if data.find(needle) != null {
      leaked += [entry.path.relative_to(stage).display()]
    }
  }
  Ok(common.sorted_strings(leaked))
}

proc compile_flag_values(config_mak: Str) -> List[Str] {
  var values: List[Str] = []
  for line in config_mak.lines() {
    for name in ["CPPFLAGS", "CFLAGS", "CXXFLAGS", "ASFLAGS", "LDFLAGS", "LDEXEFLAGS"] {
      let prefix = f"{name}="
      if line.starts_with(prefix) {
        values += [line.byte_slice(prefix.byte_len())]
      }
    }
  }
  values
}

## Host-specific or cross-architecture flags in FFmpeg's compile variables.
export proc host_cpu_flag_problems(config_mak: Str, arch: Str) -> List[Str] {
  let flags = compile_flag_values(config_mak).join(separator: " ")
  var problems: List[Str] = []
  if rx"-m(?:arch|cpu|tune)=native\b".matches(flags) {
    problems += ["host-specific -march/-mcpu/-mtune=native"]
  }
  if arch == "aarch64" and rx"-m(?:sse|avx|mmx|64\b)".matches(flags) {
    problems += ["x86 code-generation flag on aarch64"]
  }
  problems
}

## Whether pkg-config files declare a system library through Requires or Libs.
export proc pc_declares(pc_texts: List[Str], library: Str) -> Result[Bool, Error] {
  let requires = regex.compile(f"(?:^|[\\s,:]){library}(?:[\\s,]|$)")?
  let short = if library.starts_with("lib") { library.byte_slice(3) } else { library }
  let libs = regex.compile(f"(?:^|\\s)-l{short}(?:\\s|$)")?
  for text in pc_texts {
    for line in text.lines() {
      let colon = line.find(":") ?? line.byte_len()
      let key = line.byte_slice(0, length: colon)
      if key == "Requires" or key == "Requires.private" {
        if requires.matches(line) {
          return Ok(true)
        }
      }
      if key == "Libs" or key == "Libs.private" {
        if libs.matches(line) {
          return Ok(true)
        }
      }
    }
  }
  Ok(false)
}

## Why an archive member is not a valid native object, or null when it is.
export pure object_kind_problem(config: Map[Any], line: Str) -> Str? {
  if "bitcode" in line.lower() {
    return "LTO bitcode"
  }
  let platform_name = common.field_text(config, "platform")
  if platform_name == "macos" and !("Mach-O" in line) {
    return line
  }
  if platform_name == "linux" {
    let arch = common.field_text(config, "arch")
    let machine = common.ELF_MACHINE.get(arch) ?? ""
    if !("ELF" in line) or !(machine in line) {
      return line
    }
  }
  null
}

## The libraries `otool -L` reports for a macOS binary.
export proc macos_linked_libraries(binary: Path) -> Result[List[Str], Error] {
  let lines = process_lib.output(["otool", "-L", binary])?.lines()
  var libraries: List[Str] = []
  if lines.len() > 1 {
    for line in lines[1..lines.len()] {
      let trimmed = line.trim()
      if trimmed == "" {
        continue
      }
      let split = trimmed.find(" (")
      if split == null {
        libraries += [trimmed]
      } else {
        libraries += [trimmed.byte_slice(0, length: split)]
      }
    }
  }
  Ok(libraries)
}

## Validate FFmpeg's Linux architecture and compile flags.
export proc audit_linux_config(
  check: common.Audit,
  config: Map[Any],
  ffmpeg_build: Path,
  config_mak: Str,
) -> Result[common.Audit, Error] {
  let arch = common.field_text(config, "arch")
  let config_h = (ffmpeg_build / "config.h").read_text()?
  let define = common.FFMPEG_ARCH_DEFINE.get(arch) ?? ""
  var updated = common.audit_case(
    check, f"FFmpeg configured for {arch}", f"#define {define} 1" in config_h,
  )
  let problems = host_cpu_flag_problems(config_mak, arch)?
  updated = common.audit_case(updated, "no host-specific CPU flags", problems.len() == 0, problems.join(separator: "; "))
  let baseline = common.field_text(config, "cpu_baseline")
  let flags = compile_flag_values(config_mak).join(separator: " ")
  updated = common.audit_case(updated, f"CPU baseline -march={baseline}", f"-march={baseline}" in flags)
  Ok(updated)
}

## The symbols `nm` lists.
export pure exported_symbols(nm_output: Str) -> List[Str] {
  var symbols: List[Str] = []
  for line in nm_output.lines() {
    let fields = line.fields()
    if fields.len() > 0 {
      symbols += [fields[fields.len() - 1]]
    }
  }
  symbols
}

## The exported symbols that belong to bundled dav1d, zlib or libwebp.
export pure bundled_symbol_exports(symbols: List[Str]) -> List[Str] {
  let pattern = rx"^_?(?:dav1d_[A-Za-z0-9_]*|WebP[A-Za-z0-9_]*|SharpYuv[A-Za-z0-9_]*|VP8[A-Za-z0-9_]*|inflate[A-Za-z0-9_]*|deflate[A-Za-z0-9_]*|zlibVersion|zError|crc32[A-Za-z0-9_]*|adler32[A-Za-z0-9_]*|compress[A-Za-z0-9_]*|uncompress[A-Za-z0-9_]*|gz[a-z][A-Za-z0-9_]*|get_crc_table)$"
  let leaked = [symbol for symbol in symbols if pattern.matches(symbol)]
  common.sorted_strings(leaked)
}

## Protocol names reported by `ffmpeg -protocols`.
export pure ffmpeg_protocols(text: Str) -> List[Str] {
  var names: List[Str] = []
  var in_section = false
  for line in text.lines() {
    let trimmed = line.trim()
    if trimmed == "Input:" or trimmed == "Output:" {
      in_section = true
    } else if in_section and line.starts_with(" ") and trimmed != "" {
      if !(trimmed in names) {
        names += [trimmed]
      }
    }
  }
  common.sorted_strings(names)
}

## Encoder names reported by `ffmpeg -encoders`.
export pure ffmpeg_codec_names(text: Str) -> List[Str] {
  var names: List[Str] = []
  var listing = false
  for line in text.lines() {
    let fields = line.fields()
    if fields.len() > 0 {
      let first = fields[0]
      var dashes = true
      if first.byte_len() == 0 {
        dashes = false
      }
      for index in range(first.byte_len()) {
        if (first.byte_at(index) ?? 0) != 45 {
          dashes = false
        }
      }
      if dashes {
        listing = true
        continue
      }
    }
    if listing and fields.len() >= 2 {
      if !(fields[1] in names) {
        names += [fields[1]]
      }
    }
  }
  names
}

## Hardware acceleration types reported by `ffmpeg -hwaccels`.
export pure ffmpeg_hwaccel_types(text: Str) -> List[Str] {
  var lines: List[Str] = []
  for line in text.lines() {
    let trimmed = line.trim()
    if trimmed != "" {
      lines += [trimmed]
    }
  }
  var names: List[Str] = []
  if lines.len() > 0 and lines[0].ends_with(":") {
    for line in lines[1..lines.len()] {
      if !(line in names) {
        names += [line]
      }
    }
  } else {
    for line in lines {
      if !(line in names) {
        names += [line]
      }
    }
  }
  names
}

## Problems with a runtime pkg-config file.
export pure pc_problems(text: Str) -> List[Str] {
  var problems: List[Str] = []
  var fields: Map[Str] = {}
  let assignment = rx"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$"
  for line in text.lines() {
    let capture = assignment.captures(line)
    if capture.len() >= 3 {
      fields = fields.set(capture[1], capture[2])
    }
  }
  let prefix = fields.get("prefix") ?? ""
  if prefix != r"""${pcfiledir}/../..""" {
    let rendered = json.encode(prefix) ?? "\"\""
    problems += [f"prefix={rendered}"]
  }
  let bundled = rx"(?:^|\s)-l(?:dav1d|z|webp|sharpyuv)(?:\s|$)"
  for line in text.lines() {
    let capture = assignment.captures(line)
    let value = if capture.len() >= 3 {
      capture[2]
    } else {
      let colon = line.find(":")
      if colon == null {
        ""
      } else {
        let index = colon ?? 0
        if index + 1 <= line.byte_len() {
          line.byte_slice(index + 1)
        } else {
          ""
        }
      }
    }
    var absolute_flag = false
    for token in value.fields() {
      if token.starts_with("/") or token.starts_with("-I/") or token.starts_with("-L/") {
        absolute_flag = true
      }
    }
    if absolute_flag {
      let rendered = json.encode(line) ?? "\"\""
      problems += [f"absolute path in {rendered}"]
    }
    if line.starts_with("Libs.private:") and value.trim() != "" {
      let rendered = json.encode(value.trim()) ?? "\"\""
      problems += [f"static link flags {rendered}"]
    }
    if line.starts_with("Libs:") and bundled.matches(value) {
      let rendered = json.encode(line) ?? "\"\""
      problems += [f"bundled library flag in {rendered}"]
    }
  }
  problems
}

# A processed archive member checked by `qualify`.
type ObjectEntry = {path: Path, role: Str}

## The FFmpeg SDK audit cases.
export proc audit_sdk(
  check: common.Audit,
  target: Str,
  profile_name: Str,
  config: Map[Any],
  stage: Path,
  version: Str,
  paths: common.Paths,
) -> Result[common.Audit, Error] {
  var current = check
  let ffversion_path = stage / "include" / "libavutil" / "ffversion.h"
  var ffversion = ""
  if common.is_file(ffversion_path) {
    let pattern = regex.compile("#define FFMPEG_VERSION \"([^\"]+)\"")?
    let capture = pattern.captures(ffversion_path.read_text()?)
    if capture.len() >= 2 {
      ffversion = capture[1]
    }
  }
  let ffversion_shown = json.encode(ffversion) ?? "\"\""
  current = common.audit_case(current, f"ffversion is {version}", ffversion == version, f"found {ffversion_shown}")
  var programs: List[Str] = []
  let bin_dir = stage / "bin"
  if common.is_dir(bin_dir) {
    let children = fs.children(bin_dir)?.collect()
    for child in children {
      programs += [child.name]
    }
    programs = common.sorted_strings(programs)
  }
  current = common.audit_case(current, "no programs installed", programs.len() == 0, f"programs: {common.listed(programs)}")
  let headers = [
    "include/libavcodec/avcodec.h",
    "include/libavformat/avformat.h",
    "include/libavfilter/avfilter.h",
    "include/libavutil/avutil.h",
    "include/libswresample/swresample.h",
    "include/libswscale/swscale.h",
    "include/dav1d/dav1d.h",
    "include/zlib.h",
  ]
  let missing_headers = [header for header in headers if !common.is_file(stage / header)]
  current = common.audit_case(current, "headers present", missing_headers.len() == 0, f"missing: {common.listed(missing_headers)}")
  for dependency in common.field_strings(config, "bundled_dependencies") {
    let library = common.BUNDLED_LIBRARIES.get(dependency) ?? ""
    if library == "" {
      current = common.audit_case(current, f"bundled dependency {dependency}", false, "unknown bundled dependency")
    } else {
      current = common.audit_case(current, f"bundled {dependency} archive", common.is_file(stage / "lib" / library))
    }
  }
  let pc_dir = stage / "lib" / "pkgconfig"
  let pc_files = if common.is_dir(pc_dir) {
    pc_dir.glob("*.pc")? |> sort-by { |pc| pc.display() } |> collect()
  } else {
    []
  }
  current = common.audit_case(current, "pkg-config files present", pc_files.len() > 0, f"found {pc_files.len()}")
  let root_text = paths.root.display()
  let stage_text = stage.display()
  for pc in pc_files {
    let text = pc.read_text()?
    var prefix = ""
    for line in text.lines() {
      if line.starts_with("prefix=") {
        prefix = line
        break
      }
    }
    let leaked = stage_text in text or root_text in text
    let shown_prefix = json.encode(prefix) ?? "\"\""
    let detail = f"prefix={shown_prefix} leaked={bool_text(leaked)}"
    current = common.audit_case(
      current, f"{pc.name()} relocatable", r"""${pcfiledir}""" in prefix and !leaked, detail,
    )
  }
  var archive_problems: List[Str] = []
  let archives = (stage / "lib").glob("*.a")? |> sort-by { |archive| archive.display() } |> collect()
  current = common.audit_case(current, "static archives present", archives.len() > 0, f"found {archives.len()}")
  let platform_name = common.field_text(config, "platform")
  for archive in archives {
    let work = paths.tmp_root / f"audit-{target}-{profile_name}-{archive.name()}"
    if common.exists(work) {
      work.remove(missing_ok: true)?
    }
    work.mkdir(parents: true)?
    defer { let _ = work.remove(missing_ok: true) }
    process_lib.run_command(["ar", "x", archive], cwd: work, quiet: true)?
    let entries = fs.walk(work, gitignore: false, hidden: true)?.collect()
    var objects: List[Path] = []
    for entry in entries {
      if entry.kind == "file" and (entry.name.ends_with(".o") or entry.name.ends_with(".obj")) {
        objects += [entry.path]
      }
    }
    objects = objects |> sort-by { |path| path.display() } |> collect()
    if objects.len() == 0 {
      archive_problems += [f"{archive.name()}: no objects"]
      continue
    }
    var file_command: List[Any] = ["file", "-b"]
    for object in objects {
      file_command += [object]
    }
    let kinds = process_lib.run_capture(file_command, quiet: true)?
    for line in kinds.lines() {
      if let problem = object_kind_problem(config, line) {
        archive_problems += [f"{archive.name()}: {problem}"]
        break
      }
    }
  }
  let limited_problems = if archive_problems.len() > 5 { archive_problems[0..5] } else { archive_problems }
  current = common.audit_case(
    current, "archives contain object code, not bitcode", archive_problems.len() == 0,
    limited_problems.join(separator: "; "),
  )
  if platform_name == "linux" {
    var glibc: List[Str] = []
    for archive in archives {
      let data = archive.read_bytes()?
      if data.find(bytes.from_text("GLIBC_")) != null {
        glibc += [archive.name()]
      }
    }
    current = common.audit_case(current, "no glibc symbol versions", glibc.len() == 0, f"archives: {common.listed(glibc)}")
    let pc_texts = [
      (stage / "lib" / "pkgconfig").glob("libav*.pc")? |> sort-by { |pc| pc.display() } |> collect()
    ]
    var texts: List[Str] = []
    for pc in pc_texts[0] {
      texts += [pc.read_text()?]
    }
    for library in common.field_strings(config, "system_libraries") {
      current = common.audit_case(current, f"pkg-config declares {library}", pc_declares(texts, library)?)
    }
    let system_names = common.field_strings(config, "system_libraries")
    print f"abi: static archives for musl; no symbol versioning; system libraries linked by the consumer: {common.listed(system_names)}"
  }
  Ok(current)
}

## The tools FFmpeg pair audit cases.
export proc audit_tools(
  check: common.Audit,
  config: Map[Any],
  stage: Path,
  version: Str,
) -> Result[common.Audit, Error] {
  var current = check
  let bin_dir = stage / "bin"
  var programs: List[Str] = []
  if common.is_dir(bin_dir) {
    let children = fs.children(bin_dir)?.collect()
    for child in children {
      programs += [child.name]
    }
    programs = common.sorted_strings(programs)
  }
  let expected_programs = common.sorted_strings(common.TOOLS_PROGRAMS)
  current = common.audit_case(
    current, "programs are ffmpeg and ffprobe", programs == expected_programs, f"programs: {common.listed(programs)}",
  )
  for relative in ["include", "lib"] {
    current = common.audit_case(
      current, f"no {relative}/ in tools stage", !common.exists(stage / relative),
    )
  }
  let platform_name = common.field_text(config, "platform")
  for name in common.TOOLS_PROGRAMS {
    let binary = bin_dir / name
    if !common.is_file(binary) {
      current = common.audit_case(current, f"{name} present", false)
      continue
    }
    let result = process_lib.capture_status([binary, "-hide_banner", "-version"])?
    let lines = result.stdout.lines()
    let first = if lines.len() > 0 { lines[0] } else { "" }
    let first_shown = json.encode(first) ?? "\"\""
    current = common.audit_case(
      current, f"{name} reports {version}",
      result.code == 0 and first.starts_with(f"{name} version {version} "),
      f"exit {result.code}; found {first_shown}",
    )
    let buildconf = process_lib.capture_status([binary, "-hide_banner", "-buildconf"])?
    current = common.audit_case(
      current, f"{name} -buildconf has --disable-network",
      buildconf.code == 0 and "--disable-network" in buildconf.stdout,
      f"exit {buildconf.code}",
    )
    let data = binary.read_bytes()?
    let kind = process_lib.output(["file", "-b", binary])?
    if platform_name == "macos" {
      current = common.audit_case(
        current, f"{name} is Mach-O arm64", "Mach-O 64-bit executable arm64" in kind, kind,
      )
      let libraries = macos_linked_libraries(binary)?
      let foreign = [
        library for library in libraries
        if !rx"^(?:/usr/lib/|/System/Library/Frameworks/)".matches(library)
      ]
      current = common.audit_case(
        current, f"{name} links only system libraries", foreign.len() == 0, f"foreign: {common.listed(foreign)}",
      )
      current = common.audit_case(
        current, f"{name} links no dynamic zlib",
        [library for library in libraries if "libz." in library].len() == 0,
      )
    } else {
      let arch = common.field_text(config, "arch")
      let machine = common.ELF_MACHINE.get(arch) ?? ""
      current = common.audit_case(
        current, f"{name} is {machine} ELF", "ELF" in kind and machine in kind, kind,
      )
      let statically = "static-pie linked" in kind or "statically linked" in kind
      current = common.audit_case(current, f"{name} is statically linked", statically, kind)
      let headers = process_lib.output(["readelf", "-lW", binary])?
      current = common.audit_case(current, f"{name} has no INTERP", !("INTERP" in headers))
      let stack = common.gnu_stack_size(headers)?
      let stack_text = common.optional_int_text(stack)
      current = common.audit_case(
        current, f"{name} thread stack is {common.MUSL_THREAD_STACK_BYTES} B",
        stack == common.MUSL_THREAD_STACK_BYTES,
        f"PT_GNU_STACK size {stack_text}",
      )
      let dynamic = process_lib.output(["readelf", "-dW", binary])?
      current = common.audit_case(current, f"{name} has no NEEDED", !("(NEEDED)" in dynamic), dynamic)
      current = common.audit_case(
        current, f"{name} has no glibc symbol versions",
        data.find(bytes.from_text("GLIBC_")) == null,
      )
      let encoders = process_lib.output([binary, "-hide_banner", "-encoders"])?
      var apple: List[Str] = []
      for word in ["videotoolbox", "aac_at", "audiotoolbox"] {
        if word in encoders {
          apple += [word]
        }
      }
      current = common.audit_case(
        current, f"{name} has no Apple encoders", apple.len() == 0, f"found: {common.listed(apple)}",
      )
    }
  }
  Ok(current)
}

proc runtime_manifest_order(platform_name: Str) -> List[Str] {
  if platform_name == "linux" {
    common.RUNTIME_LIBRARIES + common.RUNTIME_VA_LIBRARIES
  } else {
    common.RUNTIME_LIBRARIES
  }
}

## NEEDED entries outside the runtime's allowed libraries.
export pure foreign_elf_needed(needed: List[Str], siblings: List[Str], config: Map[Any]) -> List[Str] {
  let arch = common.field_text(config, "arch")
  let allowed = siblings + [f"libc.musl-{arch}.so.1"]
  common.sorted_strings([name for name in needed if !(name in allowed)])
}

## Mach-O loads outside libav*, libSystem and the profile frameworks.
export pure foreign_macho_loads(loads: List[Str], siblings: List[Str], config: Map[Any]) -> List[Str] {
  let frameworks = common.field_strings(config, "frameworks")
  var foreign: List[Str] = []
  for load in loads {
    if load in siblings {
      continue
    }
    let capture = rx"^/System/Library/Frameworks/([A-Za-z0-9]+)\.framework/".captures(load)
    if capture.len() >= 2 and capture[1] in frameworks {
      continue
    }
    if load.starts_with("/usr/lib/") and !("libz." in load) {
      continue
    }
    foreign += [load]
  }
  common.sorted_strings(foreign)
}

## Audit one ELF runtime program or library.
export proc audit_runtime_elf(
  check: common.Audit,
  config: Map[Any],
  path: Path,
  role: Str,
  siblings: List[Str],
) -> Result[common.Audit, Error] {
  var current = check
  let name = path.name()
  let arch = common.field_text(config, "arch")
  let machine = common.ELF_MACHINE.get(arch) ?? ""
  let kind = process_lib.output(["file", "-b", path])?
  let wanted_kind = if role == "program" { "pie executable" } else { "shared object" }
  current = common.audit_case(
    current, f"{name} is an {machine} ELF {wanted_kind}",
    "ELF" in kind and machine in kind and wanted_kind in kind,
    kind,
  )
  let dynamic = common.elf_dynamic(process_lib.output(["readelf", "-dW", path])?)
  let foreign = foreign_elf_needed(dynamic.needed, siblings, config)
  current = common.audit_case(
    current, f"{name} NEEDED only libav*, musl, and system libraries",
    foreign.len() == 0, f"foreign: {common.listed(foreign)}",
  )
  let search = common.runtime_search_path("linux", role)
  let runpath_shown = match common.shown(dynamic.runpath) {
    Ok(text) => text
    Err(_) => "[]"
  }
  current = common.audit_case(
    current, f"{name} RUNPATH is {search}", dynamic.runpath == [search], f"RUNPATH {runpath_shown}",
  )
  let rpath_shown = match common.shown(dynamic.rpath) {
    Ok(text) => text
    Err(_) => "[]"
  }
  current = common.audit_case(current, f"{name} has no RPATH", dynamic.rpath.len() == 0, f"RPATH {rpath_shown}")
  current = common.audit_case(current, f"{name} has no text relocations", !dynamic.textrel)
  let headers = process_lib.output(["readelf", "-lW", path])?
  let stack = common.gnu_stack_size(headers)?
  let stack_text = common.optional_int_text(stack)
  current = common.audit_case(
    current, f"{name} thread stack is {common.MUSL_THREAD_STACK_BYTES} B",
    stack == common.MUSL_THREAD_STACK_BYTES,
    f"PT_GNU_STACK size {stack_text}",
  )
  if role == "program" {
    let found: Str? = {
      let capture = rx"Requesting program interpreter: ([^\]]+)\]".captures(headers)
      if capture.len() >= 2 { capture[1] } else { null }
    }
    let loader = common.MUSL_LOADER.get(arch) ?? ""
    let found_shown = match common.shown_optional(found) {
      Ok(text) => text
      Err(_) => "None"
    }
    current = common.audit_case(
      current, f"{name} interpreter is {loader}", found == loader, f"found {found_shown}",
    )
  } else {
    let leaks = bundled_symbol_exports(exported_symbols(
      process_lib.output(["nm", "-D", "--defined-only", path])?,
    ))
    let limited = if leaks.len() > 10 { leaks[0..10] } else { leaks }
    current = common.audit_case(
      current, f"{name} exports no dav1d, zlib or libwebp symbols",
      leaks.len() == 0, f"exports: {common.listed(limited)}",
    )
  }
  let data = path.read_bytes()?
  current = common.audit_case(
    current, f"{name} has no glibc symbol versions",
    data.find(bytes.from_text("GLIBC_")) == null,
  )
  Ok(current)
}

## Audit one Mach-O runtime program or library.
export proc audit_runtime_macho(
  check: common.Audit,
  config: Map[Any],
  path: Path,
  role: Str,
  siblings: List[Str],
) -> Result[common.Audit, Error] {
  var current = check
  let name = path.name()
  let kind = process_lib.output(["file", "-b", path])?
  let wanted_kind = if role == "program" { "executable" } else { "dynamically linked shared library" }
  current = common.audit_case(
    current, f"{name} is a Mach-O arm64 {wanted_kind}",
    "Mach-O 64-bit" in kind and wanted_kind in kind and "arm64" in kind,
    kind,
  )
  let commands = common.macho_load_commands(process_lib.output(["otool", "-l", path])?)
  let foreign = foreign_macho_loads(commands.loads, siblings, config)
  current = common.audit_case(
    current, f"{name} loads only libav*, libSystem, and profile frameworks",
    foreign.len() == 0, f"foreign: {common.listed(foreign)}",
  )
  let search = common.runtime_search_path("macos", role)
  let rpaths_shown = match common.shown(commands.rpaths) {
    Ok(text) => text
    Err(_) => "[]"
  }
  current = common.audit_case(
    current, f"{name} LC_RPATH is {search}", commands.rpaths == [search], f"LC_RPATH {rpaths_shown}",
  )
  current = common.audit_case(
    current, f"{name} links no dynamic zlib",
    [load for load in commands.loads if "libz." in load].len() == 0,
  )
  let signature = process_lib.capture_status(["codesign", "--verify", "--strict", path])?
  current = common.audit_case(
    current, f"{name} code signature verifies", signature.code == 0, signature.stderr.trim(),
  )
  if role == "library" {
    let leaks = bundled_symbol_exports(exported_symbols(process_lib.output(["nm", "-gU", path])?))
    let limited = if leaks.len() > 10 { leaks[0..10] } else { leaks }
    current = common.audit_case(
      current, f"{name} exports no dav1d, zlib or libwebp symbols",
      leaks.len() == 0, f"exports: {common.listed(limited)}",
    )
  }
  Ok(current)
}

## The runtime audit cases.
export proc audit_runtime(
  check: common.Audit,
  config: Map[Any],
  stage: Path,
  version: Str,
  requested: Map[Any],
  resolved: Map[Any],
  manifest: Map[Any],
) -> Result[common.Audit, Error] {
  var current = check
  let platform_name = common.field_text(config, "platform")
  let bin_dir = stage / "bin"
  var programs: List[Str] = []
  if common.is_dir(bin_dir) {
    let children = fs.children(bin_dir)?.collect()
    for child in children {
      programs += [child.name]
    }
    programs = common.sorted_strings(programs)
  }
  let expected_programs = common.sorted_strings(common.TOOLS_PROGRAMS)
  current = common.audit_case(
    current, "programs are ffmpeg and ffprobe", programs == expected_programs, f"programs: {common.listed(programs)}",
  )
  let headers = [
    "include/libavcodec/avcodec.h",
    "include/libavdevice/avdevice.h",
    "include/libavformat/avformat.h",
    "include/libavfilter/avfilter.h",
    "include/libavutil/avutil.h",
    "include/libswresample/swresample.h",
    "include/libswscale/swscale.h",
  ]
  let missing_headers = [header for header in headers if !common.is_file(stage / header)]
  current = common.audit_case(
    current, "FFmpeg headers present", missing_headers.len() == 0, f"missing: {common.listed(missing_headers)}",
  )
  var bundled_headers: List[Str] = []
  for relative in ["include/dav1d", "include/zlib.h", "include/zconf.h", "include/webp", "include/sharpyuv"] {
    if common.exists(stage / relative) {
      bundled_headers += [relative]
    }
  }
  current = common.audit_case(
    current, "no dav1d, zlib or libwebp headers", bundled_headers.len() == 0,
    f"found: {common.listed(bundled_headers)}",
  )
  let tree = package_lib.stage_tree(stage)?
  let regular: Set[Str] = tree.regular.keys().to_set()
  let symlinks = package_lib.symlink_problems(tree.links, regular)
  let limited_symlinks = if symlinks.len() > 5 { symlinks[0..5] } else { symlinks }
  current = common.audit_case(
    current, "symlinks are relative, inside lib/, and resolve", symlinks.len() == 0,
    limited_symlinks.join(separator: "; "),
  )
  let layout = package_lib.library_layout(regular, tree.links, platform_name)?
  current = common.audit_case(
    current, "lib/ holds exactly the runtime libraries and their links",
    layout.problems.len() == 0, layout.problems.join(separator: "; "),
  )
  let pc_dir = stage / "lib" / "pkgconfig"
  let pc_paths = if common.is_dir(pc_dir) {
    pc_dir.glob("*.pc")? |> sort-by { |pc| pc.display() } |> collect()
  } else {
    []
  }
  var pc_names: List[Str] = []
  for pc in pc_paths {
    pc_names += [pc.name()]
  }
  let expected_pc = common.sorted_strings([f"{library}.pc" for library in common.RUNTIME_LIBRARIES])
  current = common.audit_case(
    current, "pkg-config files are the seven libraries", pc_names == expected_pc, f"found: {common.listed(pc_names)}",
  )
  for pc in pc_paths {
    let name = pc.name()
    let problems = pc_problems(pc.read_text()?)
    current = common.audit_case(
      current, f"{name} relocatable and shared-only", problems.len() == 0, problems.join(separator: "; "),
    )
  }
  let key = common.identity_key(platform_name)
  let order = runtime_manifest_order(platform_name)
  var expected_identity: Map[Str] = {}
  for library in order {
    if !(library in layout.entries) {
      continue
    }
    let entry = layout.entries.get(library) ?? package_lib.LayoutEntry(file: "", links: [], major: 0)
    expected_identity = expected_identity.set(
      library, common.library_identity_name(library, entry.major, platform_name),
    )
  }
  for library in order {
    if !(library in layout.entries) {
      continue
    }
    let entry = layout.entries.get(library) ?? package_lib.LayoutEntry(file: "", links: [], major: 0)
    let desired = expected_identity.get(library) ?? ""
    let found = package_lib.library_identity(stage / entry.file, platform_name)?
    let found_shown = match common.shown_optional(found) {
      Ok(text) => text
      Err(_) => "None"
    }
    current = common.audit_case(
      current, f"{library} {key} is {desired}", found == desired, f"found {found_shown}",
    )
  }
  var expected_manifest: Map[Any] = {}
  for library in order {
    if !(library in layout.entries) {
      continue
    }
    let entry = layout.entries.get(library) ?? package_lib.LayoutEntry(file: "", links: [], major: 0)
    var item: Map[Any] = {}
    item = item.set("file", entry.file)
    item = item.set("links", entry.links)
    item = item.set(key, expected_identity.get(library) ?? "")
    item = item.set("sha256", hashing.sha256_file(stage / entry.file)?)
    expected_manifest = expected_manifest.set(library, item)
  }
  let manifest_libraries = manifest.get("libraries") ?? null
  current = common.audit_case(
    current, "manifest libraries match the stage", common.json_same(manifest_libraries, expected_manifest),
  )
  var objects: List[ObjectEntry] = []
  for name in common.TOOLS_PROGRAMS {
    objects += [{path: bin_dir / name, role: "program"}]
  }
  for library in order {
    if library in layout.entries {
      let entry = layout.entries.get(library) ?? package_lib.LayoutEntry(file: "", links: [], major: 0)
      objects += [{path: stage / entry.file, role: "library"}]
    }
  }
  var siblings: List[Str] = []
  for library in order {
    let value = expected_identity.get(library) ?? ""
    if value != "" {
      siblings += [value]
    }
  }
  for item in objects {
    let path = item.path
    let role = item.role
    if !common.is_file(path) {
      current = common.audit_case(current, f"{path.name()} present", false)
      continue
    }
    if platform_name == "macos" {
      current = audit_runtime_macho(current, config, path, role, siblings)?
    } else {
      current = audit_runtime_elf(current, config, path, role, siblings)?
    }
  }
  for name in common.TOOLS_PROGRAMS {
    let binary = bin_dir / name
    if !common.is_file(binary) {
      continue
    }
    let result = process_lib.capture_status([binary, "-hide_banner", "-version"])?
    let lines = result.stdout.lines()
    let first = if lines.len() > 0 { lines[0] } else { "" }
    let stderr_trim = result.stderr.trim()
    let stderr_limited = if stderr_trim.byte_len() > 200 { stderr_trim.byte_slice(0, length: 200) } else { stderr_trim }
    let first_shown = json.encode(first) ?? "\"\""
    current = common.audit_case(
      current, f"{name} runs from the stage and reports {version}",
      result.code == 0 and first.starts_with(f"{name} version {version} "),
      f"exit {result.code}; found {first_shown} {stderr_limited}",
    )
  }
  let ffmpeg = bin_dir / "ffmpeg"
  if common.is_file(ffmpeg) {
    let buildconf = process_lib.output([ffmpeg, "-hide_banner", "-buildconf"])?
    current = common.audit_case(
      current, "ffmpeg -buildconf has --disable-network", "--disable-network" in buildconf,
    )
    let protocols = ffmpeg_protocols(process_lib.output([ffmpeg, "-hide_banner", "-protocols"])?)
    let expected_protocols = common.sorted_strings(common.dedupe(common.field_strings(resolved, "protocols")))
    let network_protocols = [name for name in protocols if name in common.NETWORK_PROTOCOLS]
    current = common.audit_case(
      current, "ffmpeg -protocols lists exactly the profile protocols",
      protocols == expected_protocols and network_protocols.len() == 0,
      f"found: {common.listed(protocols)}",
    )
    let encoders = ffmpeg_codec_names(process_lib.output([ffmpeg, "-hide_banner", "-encoders"])?)
    let expected_encoders = common.sorted_strings(common.dedupe(common.field_strings(requested, "encoders")))
    current = common.audit_case(
      current, "ffmpeg -encoders lists exactly the profile encoders",
      encoders == expected_encoders,
      f"found: {common.listed(encoders)}",
    )
    let hwaccels = ffmpeg_hwaccel_types(process_lib.output([ffmpeg, "-hide_banner", "-hwaccels"])?)
    let expected_hwaccels = common.sorted_strings(
      common.RUNTIME_HWACCEL_TYPES.get(platform_name) ?? [],
    )
    current = common.audit_case(
      current, f"ffmpeg -hwaccels is {common.listed(expected_hwaccels)}",
      hwaccels == expected_hwaccels,
      f"found: {common.listed(hwaccels)}",
    )
  }
  if platform_name == "linux" {
    let system_names = common.field_strings(config, "system_libraries")
    print f"abi: shared libraries for musl; system libraries: {common.listed(system_names)}"
  }
  Ok(current)
}

## Run the full audit for one target and profile.
export proc audit(paths: common.Paths, target: Str, profile_name: Str) -> Result[Int, Error] {
  let sources = source_lib.load_sources(paths.root)?
  let loaded = source_lib.load_profile(paths.root, profile_name)?
  let profile = loaded.profile
  let config = source_lib.target_config(profile, target)?
  build_lib.require_native_host(config, target)?
  let artifact = common.field_text(profile, "artifact")
  let platform_name = common.field_text(config, "platform")
  let resolved_paths = package_lib.build_paths(paths, profile, target)?
  let stage = resolved_paths.stage
  let build_dir = resolved_paths.build_dir
  let deps = resolved_paths.deps
  var check = common.audit_new()
  if !common.is_dir(build_dir) {
    fail f"missing build tree {build_dir}; run build first"
  }
  if !common.is_dir(stage) {
    fail f"missing stage {stage}; run build first"
  }
  let ffmpeg_build = build_dir / "ffmpeg"
  let resolved = package_lib.parse_components(ffmpeg_build)?
  let config_mak = package_lib.parse_config_mak(ffmpeg_build)?
  let requested = source_lib.requested_components(profile, target)?
  let toolchain = build_lib.platform_toolchain(config)?
  let args = build_lib.configure_args_for(profile, target, build_dir, deps, toolchain)?
  let configuration = package_lib.parse_configuration(config_mak)
  let external_libraries = package_lib.parse_external_libraries(config_mak)
  let selected = package_lib.auto_selected(requested, resolved)
  let devices = common.sorted_strings(common.dedupe(
    common.field_strings(resolved, "devices") + common.field_strings(resolved, "outdevs"),
  ))
  check = common.audit_case(
    check, "no devices or output devices", devices.len() == 0, f"devices: {common.listed(devices)}",
  )
  let extra_indevs = source_lib.device_problems(requested, resolved)
  check = common.audit_case(
    check, f"input devices limited to {common.listed(common.ALLOWED_INDEVS)}",
    extra_indevs.len() == 0, f"indevs: {common.listed(extra_indevs)}",
  )
  let requested_indevs = common.field_strings(requested, "indevs")
  let has_avdevice = "--enable-avdevice" in configuration
  let wants_avdevice = requested_indevs.len() > 0
  let avdevice_ok = has_avdevice == wants_avdevice
  let requested_indevs_value: Any = if requested_indevs.len() > 0 { requested_indevs } else { null }
  let requested_indevs_shown = match common.shown(requested_indevs_value) {
    Ok(text) => text
    Err(_) => "None"
  }
  check = common.audit_case(
    check, "libavdevice only for requested input devices", avdevice_ok,
    f"indevs requested: {requested_indevs_shown}",
  )
  if artifact == "sdk" {
    for category in ["encoders", "muxers"] {
      let names = common.field_strings(resolved, category)
      check = common.audit_case(
        check, f"no {category}", names.len() == 0, f"{category}: {common.listed(names)}",
      )
    }
  } else {
    for category in ["encoders", "muxers"] {
      let extra = common.field_strings(selected, category)
      check = common.audit_case(
        check, f"no unrequested {category}", extra.len() == 0, f"{category}: {common.listed(extra)}",
      )
    }
  }
  if artifact == "tools" {
    let hwaccels_value: Any = common.map_value(resolved, "hwaccels", null)
    let hwaccels_shown = match common.shown(hwaccels_value) {
      Ok(text) => text
      Err(_) => "None"
    }
    check = common.audit_case(
      check, "no hardware decode", common.field_strings(resolved, "hwaccels").len() == 0,
      f"hwaccels: {hwaccels_shown}",
    )
  }
  if artifact == "runtime" {
    let selected_hwaccels: Any = common.map_value(selected, "hwaccels", null)
    let selected_shown = match common.shown(selected_hwaccels) {
      Ok(text) => text
      Err(_) => "None"
    }
    check = common.audit_case(
      check, "no unrequested hwaccels", common.field_strings(selected, "hwaccels").len() == 0,
      f"hwaccels: {selected_shown}",
    )
    let shared = rx"(?m)^CONFIG_SHARED=yes$".matches(config_mak)
    let is_static = rx"(?m)^CONFIG_STATIC=yes$".matches(config_mak)
    check = common.audit_case(check, "shared libraries only", shared and !is_static)
  }
  let protocols = common.dedupe(common.field_strings(resolved, "protocols"))
  let allowed_protocols = common.field_strings(requested, "protocols")
  let extra_protocols = common.sorted_strings([name for name in protocols if !(name in allowed_protocols)])
  check = common.audit_case(
    check, "protocols allowed", extra_protocols.len() == 0, f"extra: {common.listed(extra_protocols)}",
  )
  let network_protocols = common.sorted_strings([name for name in protocols if name in common.NETWORK_PROTOCOLS])
  check = common.audit_case(
    check, "no network protocols", network_protocols.len() == 0, f"network: {common.listed(network_protocols)}",
  )
  check = common.audit_case(
    check, "network disabled in configure", "--disable-network" in configuration,
    "configuration lacks --disable-network",
  )
  for category in common.COMPONENT_CATEGORIES {
    let names = common.field_strings(requested, category)
    if names.len() == 0 {
      continue
    }
    let resolved_names = common.field_strings(resolved, category)
    var missing: List[Str] = []
    for name in names {
      let wanted = source_lib.configure_component(category, name)
      if !(wanted in resolved_names) and !(wanted in missing) {
        missing += [wanted]
      }
    }
    missing = common.sorted_strings(missing)
    check = common.audit_case(
      check, f"requested {category} present", missing.len() == 0, f"missing: {common.listed(missing)}",
    )
  }
  let selected_text = match common.json_default(selected) {
    Ok(text) => text
    Err(_) => "{}"
  }
  print f"auto-selected: {selected_text}"
  let read = package_lib.read_manifest(check, stage)?
  check = read.check
  let manifest = read.manifest
  if manifest.keys().len() > 0 {
    let contract = manifest.get("contract") ?? null
    let contract_ok = match contract {
      number is Int => number == 1
      flag is Bool => flag
      else => false
    }
    check = common.audit_case(check, "manifest contract", contract_ok)
    let producer = common.field_map(manifest, "producer")
    let commit = common.field_text(producer, "commit")
    check = common.audit_case(check, "manifest producer commit", rx"^[0-9a-f]{40}$".matches(commit))
    check = common.audit_case(
      check, "manifest profile and target",
      common.field_text(manifest, "profile") == profile_name and common.field_text(manifest, "target") == target,
    )
    let mismatched = package_lib.mismatched_source_pins(manifest, profile, sources)?
    check = common.audit_case(check, "manifest sources", mismatched.len() == 0)
    check = common.audit_case(
      check, "manifest components match build tree",
      common.json_same(manifest.get("components") ?? null, resolved),
    )
    check = common.audit_case(
      check, "manifest auto-selected match build tree",
      common.json_same(manifest.get("auto_selected") ?? null, selected),
    )
    check = common.audit_case(
      check, "manifest external libraries",
      common.json_same(manifest.get("external_libraries") ?? null, external_libraries),
    )
    check = common.audit_case(
      check, "manifest bundled dependencies",
      common.json_same(
        manifest.get("bundled_dependencies") ?? null,
        common.field_strings(config, "bundled_dependencies"),
      ),
    )
    check = common.audit_case(
      check, "manifest frameworks",
      common.json_same(manifest.get("frameworks") ?? null, common.field_strings(config, "frameworks")),
    )
    check = common.audit_case(
      check, "manifest system libraries",
      common.json_same(
        manifest.get("system_libraries") ?? null,
        common.field_strings(config, "system_libraries"),
      ),
    )
    let toolchain_map = common.field_map(manifest, "toolchain")
    let toolchain_shown = match common.shown(toolchain_map) {
      Ok(text) => text
      Err(_) => "{}"
    }
    check = common.audit_case(
      check, "manifest toolchain",
      common.field_text(toolchain_map, "cc") != ""
        and common.field_text(toolchain_map, "sysroot") != ""
        and common.field_text(toolchain_map, "cpu_baseline") != "",
      f"toolchain: {toolchain_shown}",
    )
    if platform_name == "linux" {
      let libc = common.field_text(toolchain_map, "libc")
      let libc_shown = json.encode(libc) ?? "\"\""
      check = common.audit_case(
        check, "manifest libc is musl", libc.starts_with("musl "), f"libc: {libc_shown}",
      )
    }
    check = common.audit_case(
      check, "manifest configure arguments",
      common.json_same(manifest.get("configure_args") ?? null, args),
    )
    let effective = match manifest.get("configure") ?? null {
      value is Str => value
      else => ""
    }
    let effective_ok = (manifest.get("configure") ?? null) is Str and effective == configuration
    check = common.audit_case(check, "manifest effective configure", effective_ok)
    let license_name = common.field_text(profile, "license")
    let license_spec = match common.FFMPEG_LICENSES.get(license_name) {
      Ok(spec) => spec
      Err(_) => common.LicenseSpec(configure_flags: [], ffmpeg_license: "", ffmpeg_files: [])
    }
    let expected_license = license_spec.ffmpeg_license
    let recorded_license: Any = manifest.get("license") ?? null
    let recorded_shown = match common.shown(recorded_license) {
      Ok(text) => text
      Err(_) => "\"\""
    }
    check = common.audit_case(
      check, f"manifest license is {expected_license}",
      common.field_text(manifest, "license") == expected_license,
      f"license: {recorded_shown}",
    )
  }
  let configured_external = common.field_strings(config, "external_libraries")
  let extra_external = common.sorted_strings([name for name in external_libraries if !(name in configured_external)])
  check = common.audit_case(
    check, "external libraries allowed", extra_external.len() == 0, f"extra: {common.listed(extra_external)}",
  )
  check = common.audit_case(check, "zlib enabled", "CONFIG_ZLIB=yes" in config_mak)
  check = common.audit_case(
    check, "PIC enabled",
    "--enable-pic" in args and rx"-fPIC\b|-fpic\b".matches(config_mak),
  )
  check = common.audit_case(check, "no LTO flags", !("-flto" in config_mak))
  if platform_name == "linux" {
    check = audit_linux_config(check, config, ffmpeg_build, config_mak)?
  }
  let missing_notices = [
    relative for relative in package_lib.notice_paths(profile) if !common.is_file(stage / relative)
  ]
  check = common.audit_case(
    check, "README and licenses present", missing_notices.len() == 0,
    f"missing: {common.listed(missing_notices)}",
  )
  let license_name = common.field_text(profile, "license")
  let problems = license_problems(license_name, config_mak)
  check = common.audit_case(
    check, f"FFmpeg license flags match {license_name}", problems.len() == 0,
    problems.join(separator: "; "),
  )
  let leaked = build_prefix_leaks(stage, paths.root)?
  let limited_leaked = if leaked.len() > 10 { leaked[0..10] } else { leaked }
  check = common.audit_case(
    check, "no absolute build prefix in artifact", leaked.len() == 0,
    f"files: {common.listed(limited_leaked)}",
  )
  let ffmpeg_version = source_lib.find_source(sources, "ffmpeg")?.version
  if artifact == "sdk" {
    check = audit_sdk(check, target, profile_name, config, stage, ffmpeg_version, paths)?
  } else if artifact == "runtime" {
    check = audit_runtime(check, config, stage, ffmpeg_version, requested, resolved, manifest)?
  } else {
    check = audit_tools(check, config, stage, ffmpeg_version)?
  }
  Ok(common.audit_finish(check))
}

proc build_lib_toolchain(config: Map[Any]) -> Result[Map[Any], Error] {
  let uname = system.uname()?
  let host = f"{uname.sysname}-{uname.release}-{uname.machine}"
  let cpu_baseline = common.field_text(config, "cpu_baseline")
  let deployment_target = common.field_text(config, "deployment_target")
  let cc = common.field_text(config, "cc", "cc")
  let cc_output = process_lib.output([cc, "--version"])?
  let cc_lines = cc_output.lines()
  let cc_version = if cc_lines.len() > 0 { cc_lines[0] } else { "" }
  var info: Map[Any] = {}
  info = info.set("host", host)
  info = info.set("cpu_baseline", cpu_baseline)
  info = info.set("deployment_target", deployment_target)
  info = info.set("cc", cc_version)
  if common.field_text(config, "platform") == "macos" {
    let sdk = process_lib.output(["xcrun", "--sdk", "macosx", "--show-sdk-path"])?
    let sdk_version = process_lib.output(["xcrun", "--sdk", "macosx", "--show-sdk-version"])?
    info = info.set("sdk", sdk)
    info = info.set("sdk_version", sdk_version)
    info = info.set("sysroot", sdk)
  } else {
    let os_release = Path("/etc/alpine-release")
    let sdk_version = if common.is_file(os_release) { os_release.read_text()?.trim() } else { "" }
    let printed_sysroot = process_lib.output([cc, "-print-sysroot"])?
    let sysroot = if printed_sysroot == "" { "/" } else { printed_sysroot }
    info = info.set("sdk", "alpine")
    info = info.set("sdk_version", sdk_version)
    info = info.set("sysroot", sysroot)
    let ldd = process_lib.capture_status(["ldd", "--version"])?
    let text = ldd.stdout + ldd.stderr
    var version = ""
    let capture = rx"Version ([0-9][0-9.]*)".captures(text)
    if capture.len() >= 2 {
      version = capture[1]
    }
    info = info.set("libc", f"musl {version}")
  }
  Ok(info)
}

proc configure_args_for_audit(
  profile: Map[Any],
  target: Str,
  build_dir: Path,
  deps: Path,
  toolchain: Map[Any],
) -> Result[List[Str], Error] {
  let config = source_lib.target_config(profile, target)?
  let requested = source_lib.requested_components(profile, target)?
  let cc = common.field_text(config, "cc", "cc")
  let artifact = common.field_text(profile, "artifact")
  let platform_name = common.field_text(config, "platform")
  var programs = ["--disable-programs"]
  if artifact == "tools" or artifact == "runtime" {
    for name in common.TOOLS_PROGRAMS {
      programs += [f"--enable-{name}"]
    }
    programs += ["--pkg-config-flags=--static"]
  }
  let linkage = if artifact == "runtime" {
    ["--enable-shared", "--disable-static"]
  } else {
    ["--disable-shared", "--enable-static"]
  }
  var args: List[Str] = [f"--prefix={common.INSTALL_PREFIX}"]
  args += linkage
  args += programs
  args += ["--disable-doc", "--disable-network"]
  if common.field_strings(requested, "indevs").len() > 0 {
    args += ["--enable-avdevice"]
  } else {
    args += ["--disable-avdevice"]
  }
  let license_name = common.field_text(profile, "license")
  let license_spec = match common.FFMPEG_LICENSES.get(license_name) {
    Ok(spec) => spec
    Err(_) => { fail f"unknown license {license_name}" }
  }
  args += license_spec.configure_flags
  args += ["--disable-autodetect", "--disable-everything"]
  for library in common.field_strings(config, "external_libraries") {
    args += [f"--enable-lib{library}"]
  }
  args += ["--enable-zlib", "--enable-pic", f"--cc={cc}"]
  var extra_cflags = ["-O2", "-fPIC"]
  var extra_ldflags: List[Str] = []
  if platform_name == "macos" {
    let sysroot = common.field_text(toolchain, "sysroot")
    args += [f"--sysroot={sysroot}"]
    let target_version = common.field_text(config, "deployment_target")
    if target_version == "" {
      fail f"macOS target {target} lacks deployment_target"
    }
    extra_cflags += [f"-mmacosx-version-min={target_version}"]
    extra_ldflags += [f"-mmacosx-version-min={target_version}"]
  } else {
    let arch = common.field_text(config, "arch")
    let cpu_baseline = common.field_text(config, "cpu_baseline")
    args += [f"--arch={arch}"]
    extra_cflags += [f"-march={cpu_baseline}"]
  }
  let relative_deps = common.relative_path(deps, build_dir / "ffmpeg")?
  extra_cflags += [f"-I{relative_deps}/include"]
  extra_ldflags += [f"-L{relative_deps}/lib"]
  let extra_cflags_text = extra_cflags.join(separator: " ")
  let extra_ldflags_text = extra_ldflags.join(separator: " ")
  args += [f"--extra-cflags={extra_cflags_text}"]
  args += [f"--extra-ldflags={extra_ldflags_text}"]
  if artifact == "tools" and platform_name == "linux" {
    args += [f"--extra-ldexeflags=-static-pie -Wl,-z,stack-size={common.MUSL_THREAD_STACK_BYTES}"]
  }
  if artifact == "runtime" {
    if platform_name == "macos" {
      args += [
        "--install-name-dir=@rpath",
        "--extra-ldexeflags=-Wl,-rpath,@loader_path/../lib",
        "--extra-ldsoflags=-Wl,-rpath,@loader_path",
      ]
    } else {
      let stack = f"-Wl,-z,stack-size={common.MUSL_THREAD_STACK_BYTES}"
      let program = common.LINKER_RESPONSE_FILES.get("program") ?? "ld-program.rsp"
      let library = common.LINKER_RESPONSE_FILES.get("library") ?? "ld-library.rsp"
      args += [
        f"--extra-ldexeflags=-Wl,@../{program} {stack} -static-libgcc",
        f"--extra-ldsoflags=-Wl,@../{library} {stack} -static-libgcc",
      ]
    }
  }
  args += common.field_strings(config, "configure_flags")
  for category in common.COMPONENT_CATEGORIES {
    let names = common.field_strings(requested, category)
    if names.len() == 0 {
      continue
    }
    let option = common.CONFIGURE_OPTION.get(category) ?? ""
    for name in names {
      let component = source_lib.configure_component(category, name)
      args += [f"{option}={component}"]
    }
  }
  Ok(args)
}
