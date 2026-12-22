##! Shared paths, constants, JSON and audit helpers for the ffmpeg-build controller.

use lock_text
use locks
use python_json

## The source, profile or stage input does not satisfy the controller's contract.
export error BuildFailure = Failed

## The controller's resolved directories for one checkout.
export type Paths = {
  root: Path,
  work: Path,
  build_root: Path,
  stage_root: Path,
  tmp_root: Path,
  dist: Path,
  cache: Path,
}

## One license declaration for an FFmpeg license choice.
export type LicenseSpec = {configure_flags: List[Str], ffmpeg_license: Str, ffmpeg_files: List[Str]}

## One dependency's shipped license files.
export type LicenseEntry = {name: Str, files: List[Str]}

## An audit running total.
export type Audit = {results: List[Bool]}

## ELF dynamic-section facts used by the runtime audit.
export type ElfDynamic = {needed: List[Str], soname: Str?, runpath: List[Str], rpath: List[Str], textrel: Bool}

## Mach-O load-command facts used by the runtime audit.
export type MachoCommands = {id: Str?, rpaths: List[Str], loads: List[Str]}

## A processed archive member checked by `qualify`.
export type ArchiveMemberInfo = {
  name: Str,
  kind: Str,
  linkname: Str,
  uid: Int,
  gid: Int,
  mtime: Int,
}

## The directory where FFmpeg is configured to install.
export const INSTALL_PREFIX = "/opt/ffmpeg-build"
## The musl thread stack size recorded in FFmpeg's link and program flags.
export const MUSL_THREAD_STACK_BYTES = 2097152
## Input devices a producer profile may enable.
export const ALLOWED_INDEVS = ["lavfi"]
## FFmpeg license names and the files each ships.
export const FFMPEG_LICENSES: Map[LicenseSpec] = {
  gpl: LicenseSpec(
    configure_flags: ["--enable-gpl"],
    ffmpeg_license: "GPL version 2 or later",
    ffmpeg_files: ["LICENSE.md", "COPYING.GPLv2", "COPYING.LGPLv2.1", "CREDITS"],
  ),
  lgpl: LicenseSpec(
    configure_flags: [],
    ffmpeg_license: "LGPL version 2.1 or later",
    ffmpeg_files: ["LICENSE.md", "COPYING.LGPLv2.1", "CREDITS"],
  ),
}
## Notice files shipped for each dependency source.
export const DEPENDENCY_LICENSE_FILES: Map[List[Str]] = {
  dav1d: ["COPYING"],
  libva: ["COPYING"],
  libdrm: ["xf86drm.c", "xf86drmHash.c", "xf86drmRandom.c", "xf86drmSL.c", "xf86drmMode.c"],
  zlib: ["LICENSE"],
  x264: ["COPYING"],
  x265: ["COPYING"],
  svtav1: ["LICENSE.md"],
  vpx: ["LICENSE"],
  lame: ["COPYING"],
  opus: ["COPYING"],
  aom: ["LICENSE", "PATENTS"],
  webp: ["COPYING", "PATENTS"],
  ogg: ["COPYING"],
  vorbis: ["COPYING"],
  theora: ["LICENSE", "COPYING"],
}
## FFmpeg `CONFIG_LIB*` feature flags that are not external libraries.
export const FFMPEG_LIBRARY_FEATURES = ["x264_hdr10"]
## The suffix of every shipped archive.
export const ARCHIVE_SUFFIX = ".tar.xz"
## Keys every staged artifact manifest carries.
export const MANIFEST_KEYS = [
  "contract",
  "profile",
  "target",
  "sources",
  "producer",
  "configure_args",
  "components",
  "auto_selected",
  "external_libraries",
  "bundled_dependencies",
  "frameworks",
  "system_libraries",
  "toolchain",
  "license",
]
## Extra keys a runtime manifest carries.
export const RUNTIME_MANIFEST_KEYS = ["libraries"]
## Component categories in configure and audit order.
export const COMPONENT_CATEGORIES = [
  "demuxers",
  "decoders",
  "subtitle_decoders",
  "encoders",
  "muxers",
  "parsers",
  "bsfs",
  "filters",
  "hwaccels",
  "protocols",
  "indevs",
  "devices",
]
## The configure flag for each component category.
export const CONFIGURE_OPTION: Map[Str] = {
  demuxers: "--enable-demuxer",
  decoders: "--enable-decoder",
  subtitle_decoders: "--enable-decoder",
  encoders: "--enable-encoder",
  muxers: "--enable-muxer",
  parsers: "--enable-parser",
  bsfs: "--enable-bsf",
  filters: "--enable-filter",
  hwaccels: "--enable-hwaccel",
  protocols: "--enable-protocol",
  indevs: "--enable-indev",
}
## The static archives a stage ships for each bundled dependency.
export const BUNDLED_LIBRARIES: Map[Str] = {
  dav1d: "libdav1d.a",
  zlib: "libz.a",
  x265: "libx265.a",
  webp: "libwebp.a",
}
## Protocols that reach the network.
export const NETWORK_PROTOCOLS = [
  "http",
  "https",
  "ftp",
  "sftp",
  "ssh",
  "rtsp",
  "rtsps",
  "rtmp",
  "rtmps",
  "rtmpt",
  "rtmpte",
  "rtmpts",
  "hls",
  "dash",
  "smb",
  "gopher",
  "gophers",
  "dav",
  "davs",
  "webdav",
  "webdavs",
  "mms",
  "mmsh",
  "mmst",
  "rtp",
  "srtp",
  "srt",
  "udp",
  "udplite",
  "tcp",
  "tls",
  "ipfs",
  "ipns",
  "sctp",
  "rist",
]
## Programs the tools and runtime artifacts ship.
export const TOOLS_PROGRAMS = ["ffmpeg", "ffprobe"]
## The shared FFmpeg libraries in the runtime artifact.
export const RUNTIME_LIBRARIES = [
  "libavcodec",
  "libavdevice",
  "libavfilter",
  "libavformat",
  "libavutil",
  "libswresample",
  "libswscale",
]
## The bundled VA-API libraries on Linux.
export const RUNTIME_VA_LIBRARIES = ["libva", "libva-drm"]
## The loader path for each Linux architecture.
export const MUSL_LOADER: Map[Str] = {
  x86_64: "/lib/ld-musl-x86_64.so.1",
  aarch64: "/lib/ld-musl-aarch64.so.1",
}
## The response files that carry Linux runtime search paths through configure.
export const LINKER_RESPONSE_FILES: Map[Str] = {program: "ld-program.rsp", library: "ld-library.rsp"}
## The file(1) machine names the audit expects.
export const ELF_MACHINE: Map[Str] = {x86_64: "x86-64", aarch64: "ARM aarch64"}
## The FFmpeg arch defines the audit expects.
export const FFMPEG_ARCH_DEFINE: Map[Str] = {x86_64: "ARCH_X86_64", aarch64: "ARCH_AARCH64"}
## The libvpx configure target for each architecture.
export const VPX_TARGETS: Map[Str] = {x86_64: "x86_64-linux-gcc", aarch64: "arm64-linux-gcc"}
## The hwaccel types each platform's runtime reports.
export const RUNTIME_HWACCEL_TYPES: Map[List[Str]] = {
  linux: ["vaapi"],
  macos: ["videotoolbox"],
}
## The qualification script for each artifact kind.
export const QUALIFY_SCRIPTS: Map[Str] = {
  sdk: "qualify-sdk.sh",
  tools: "qualify-tools.sh",
  runtime: "qualify-runtime.sh",
}
## Directories the pkg-config search includes for system libraries.
export const SYSTEM_PKG_CONFIG_DIRS = ["/usr/lib/pkgconfig", "/usr/share/pkgconfig"]

## Resolve the repository root from the entry script.
export proc root() [fs, process, error] -> Result[Path, Error] {
  match process.script_path() {
    Ok(script) => {
      let resolved = script.resolve()?
      let parent = resolved.parent()
      if parent.name() == "scripts" {
        Ok(parent.parent())
      } else {
        Ok(parent)
      }
    }
    Err(_) => fs.cwd()
  }
}

## Resolve every controller directory for `root`.
export pure paths(root: Path) -> Paths {
  let work = root / ".work"
  Paths(
    root: root,
    work: work,
    build_root: work / "build",
    stage_root: work / "stage",
    tmp_root: work / "tmp",
    dist: root / "dist",
    cache: work / "cache" / "sources",
  )
}

## True when `path` is a regular file after following a final symlink.
export proc is_file(path: Path) -> Bool {
  match fs.stat(path, follow_symlinks: true) {
    Ok(info) => info.kind == "file"
    Err(_) => false
  }
}

## True when `path` is a directory after following a final symlink.
export proc is_dir(path: Path) -> Bool {
  match fs.stat(path, follow_symlinks: true) {
    Ok(info) => info.kind == "dir"
    Err(_) => false
  }
}

## True when `path` exists after following a final symlink.
export proc exists(path: Path) -> Bool {
  path.exists() ?? false
}

## True when an entry exists at `path` even if the link target is missing.
export proc lexists(path: Path) -> Bool {
  path.exists(follow_symlinks: false) ?? false
}

## Read and decode one JSON document.
export proc read_json(path: Path) -> Result[Any, Error] {
  let text = match path.read_text() {
    Ok(value) => value
    Err(failure) => { fail f"cannot read {path}: {failure.message}" }
  }
  match json.decode(text) {
    Ok(value) => Ok(value)
    Err(failure) => { fail f"cannot read {path}: {failure.message}" }
  }
}

## Write JSON with sorted keys, two-space indentation and a trailing newline.
export proc write_json_sorted(path: Path, value: Any) -> Result[Unit, Error] {
  let text = match python_json.render(value) {
    Ok(rendered) => rendered
    Err(failure) => { fail f"cannot write {path}: {failure.message}" }
  }
  path.parent().mkdir(parents: true)?
  path.write(text + "\n")?
  Ok(())
}

## Convert a JSON list value to strings, dropping non-string items.
export pure strings(value: Any) -> List[Str] {
  match value {
    items is List[Any] => {
      var result: List[Str] = []
      for item in items {
        if item is Str {
          result += [item]
        }
      }
      result
    }
    else => []
  }
}

## Read a field from a JSON object, returning `fallback` only when the key is absent.
export pure map_value(map: Map[Any], key: Str, fallback: Any) -> Any {
  if key in map {
    map.get(key) ?? fallback
  } else {
    fallback
  }
}

## Read a string field from a JSON object, returning `fallback` when absent or not text.
export pure field_text(map: Map[Any], key: Str, fallback: Str = "") -> Str {
  match map.get(key) ?? null {
    value is Str => value
    else => fallback
  }
}

## Read a string list field from a JSON object.
export pure field_strings(map: Map[Any], key: Str) -> List[Str] {
  strings(map.get(key) ?? null)
}

## Read an object field from a JSON object, or an empty object.
export pure field_map(map: Map[Any], key: Str) -> Map[Any] {
  match map.get(key) ?? null {
    value is Map[Any] => value
    else => {
      var empty: Map[Any] = {}
      empty
    }
  }
}

## Remove duplicate strings while keeping the first occurrence.
export pure dedupe(values: List[Str]) -> List[Str] {
  var seen: Set[Str] = set.empty()
  var result: List[Str] = []
  for value in values {
    if !(value in seen) {
      seen = seen.add(value)
      result += [value]
    }
  }
  result
}

## Sort strings.
export pure sorted_strings(values: List[Str]) -> List[Str] {
  values |> sort |> collect()
}

## Python-style list rendering used by existing diagnostics.
export pure listed(values: List[Str]) -> Str {
  lock_text.listed(values)
}

## Python-style value rendering used by existing diagnostics.
export proc shown(value: Any) -> Result[Str, Error] {
  locks.python_repr(value)
}

## Python-style rendering for an optional string.
export proc shown_optional(value: Str?) -> Result[Str, Error] {
  if value == null {
    return Ok("None")
  }
  let text = value ?? ""
  shown(text)
}

## Python-style rendering for an optional integer.
export pure optional_int_text(value: Int?) -> Str {
  var text = "None"
  if let number = value {
    text = f"{number}"
  }
  text
}

## Compare two JSON values by their canonical encoded form.
export pure json_same(left: Any, right: Any) -> Bool {
  (json.encode(left) ?? "!") == (json.encode(right) ?? "?")
}

## Render a JSON value with Python's default separators and sorted object keys.
export proc json_default(value: Any) -> Result[Str, Error] {
  match value {
    null => Ok("null")
    flag is Bool => Ok(if flag { "true" } else { "false" })
    number is Int => Ok(f"{number}")
    number is Float => Ok(f"{number}")
    text is Str => Ok(json.encode(text) ?? "\"\"")
    items is List[Any] => {
      var parts: List[Str] = []
      for item in items {
        parts += [json_default(item)?]
      }
      Ok("[" + parts.join(separator: ", ") + "]")
    }
    fields is Map[Any] => {
      var parts: List[Str] = []
      for entry in fields {
        let key = json.encode(entry.key) ?? "\"\""
        parts += [f"{key}: {json_default(entry.value)?}"]
      }
      Ok("{" + parts.join(separator: ", ") + "}")
    }
    else => Ok(json.encode(value) ?? "null")
  }
}

## Begin an audit run.
export pure audit_new() -> Audit {
  Audit(results: [])
}

## Record one audit case, printing its PASS or FAIL line.
export proc audit_case(current: Audit, name: Str, ok: Bool, detail: Str = "") -> Audit {
  let status = if ok { "PASS" } else { "FAIL" }
  var line = f"{status} audit: {name}"
  if detail != "" and !ok {
    line = f"{line}: {detail}"
  }
  print $line
  Audit(results: current.results + [ok])
}

## Print the audit total and return 0 when every case passed.
export proc audit_finish(current: Audit) -> Int {
  var passed = 0
  for result in current.results {
    if result {
      passed += 1
    }
  }
  let failed = current.results.len() - passed
  print f"TOTAL {passed} passed, {failed} failed"
  if failed == 0 { 0 } else { 1 }
}

## The runtime search path for a platform and role.
export pure runtime_search_path(platform_name: Str, role: Str) -> Str {
  if platform_name == "macos" {
    if role == "program" { "@loader_path/../lib" } else { "@loader_path" }
  } else if role == "program" {
    "$ORIGIN/../lib"
  } else {
    "$ORIGIN"
  }
}

## The lifecycle linker response file contents for a search path.
export pure linker_response(search_path: Str) -> Str {
  f"--enable-new-dtags\n-rpath\n{search_path}\n"
}

## The development link name for a runtime library.
export pure development_link(library: Str, platform_name: Str) -> Str {
  if platform_name == "macos" { f"lib/{library}.dylib" } else { f"lib/{library}.so" }
}

## The versioned library regex for one runtime library.
export proc library_pattern(library: Str, platform_name: Str) -> Result[Regex, Error] {
  let escaped = library.replace(".", with: "\\.")
  if platform_name == "macos" {
    regex.compile(f"^{escaped}\\.([0-9]+)\\.[0-9]+\\.[0-9]+\\.dylib$")?
  } else {
    regex.compile(f"^{escaped}\\.so\\.([0-9]+)\\.[0-9]+\\.[0-9]+$")?
  }
}

## The two symlink names that point at one versioned runtime library.
export pure library_link_names(library: Str, major: Int, platform_name: Str) -> List[Str] {
  if platform_name == "macos" {
    [f"{library}.{major}.dylib", f"{library}.dylib"]
  } else {
    [f"{library}.so.{major}", f"{library}.so"]
  }
}

## The identity a runtime library records.
export pure library_identity_name(library: Str, major: Int, platform_name: Str) -> Str {
  if platform_name == "macos" { f"@rpath/{library}.{major}.dylib" } else { f"{library}.so.{major}" }
}

## The manifest key that records a runtime library's identity.
export pure identity_key(platform_name: Str) -> Str {
  if platform_name == "macos" { "install_name" } else { "soname" }
}

## Parse `readelf -dW` output.
export pure elf_dynamic(text: Str) -> ElfDynamic {
  var needed: List[Str] = []
  var soname: Str? = null
  var runpath: List[Str] = []
  var rpath: List[Str] = []
  var textrel = false
  for line in text.lines() {
    let fields = line.fields()
    if fields.len() < 3 {
      continue
    }
    let tag_field = fields[1].replace("(", with: "").replace(")", with: "")
    let bracket_open = line.find("[")
    let bracket_close = line.find("]")
    let bracket = if bracket_open != null and bracket_close != null and bracket_open < bracket_close {
      line.byte_slice(bracket_open + 1, length: bracket_close - bracket_open - 1)
    } else {
      ""
    }
    if tag_field == "NEEDED" and bracket != "" {
      needed += [bracket]
    } else if tag_field == "SONAME" and bracket != "" {
      soname = bracket
    } else if tag_field == "RUNPATH" and bracket != "" {
      runpath += bracket.split(separator: ":")
    } else if tag_field == "RPATH" and bracket != "" {
      rpath += bracket.split(separator: ":")
    } else if tag_field == "TEXTREL" or (tag_field == "FLAGS" and "TEXTREL" in line) {
      textrel = true
    }
  }
  ElfDynamic(needed:, soname:, runpath:, rpath:, textrel:)
}

## Parse `otool -l` load commands.
export pure macho_load_commands(text: Str) -> MachoCommands {
  var id: Str? = null
  var rpaths: List[Str] = []
  var loads: List[Str] = []
  var kind = ""
  var value = ""
  for line in text.lines() {
    let stripped = line.trim()
    if stripped.starts_with("Load command") {
      if kind == "LC_ID_DYLIB" {
        id = value
      } else if kind == "LC_RPATH" {
        rpaths += [value]
      } else if kind in ["LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB", "LC_LAZY_LOAD_DYLIB"] {
        loads += [value]
      }
      kind = ""
      value = ""
      continue
    }
    let space = stripped.find(" ")
    if space == null {
      continue
    }
    let key = stripped.byte_slice(0, length: space)
    let rest = stripped.byte_slice(space + 1).trim()
    if key == "cmd" {
      kind = rest
      value = ""
    } else if key == "name" or key == "path" {
      let offset = rest.find(" (offset ")
      if offset == null {
        value = rest
      } else {
        value = rest.byte_slice(0, length: offset)
      }
    }
  }
  if kind == "LC_ID_DYLIB" {
    id = value
  } else if kind == "LC_RPATH" {
    rpaths += [value]
  } else if kind in ["LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB", "LC_LAZY_LOAD_DYLIB"] {
    loads += [value]
  }
  MachoCommands(id:, rpaths:, loads:)
}

## The size of the GNU_STACK program header, or null when absent.
export proc gnu_stack_size(program_headers: Str) -> Result[Int?, Error] {
  for line in program_headers.lines() {
    let fields = line.fields()
    if fields.len() > 5 and fields[0] == "GNU_STACK" {
      let digits = fields[5]
      var value = 0
      if digits.starts_with("0x") or digits.starts_with("0X") {
        for index in range(2, digits.byte_len()) {
          let byte = digits.byte_at(index) ?? 0
          let nibble = if byte >= 48 and byte <= 57 {
            byte - 48
          } else if byte >= 97 and byte <= 102 {
            byte - 87
          } else if byte >= 65 and byte <= 70 {
            byte - 55
          } else {
            return Err(error.failure(f"invalid GNU_STACK size: {digits}"))
          }
          value = value * 16 + nibble
        }
      } else {
        value = match digits.parse_int() {
          Ok(number) => number
          Err(_) => { return Err(error.failure(f"invalid GNU_STACK size: {digits}")) }
        }
      }
      return Ok(value)
    }
  }
  Ok(null)
}

## Resolve a path that may not exist: symlinks are followed in the part that does.
export proc resolve_loose(input: Path) [fs, error] -> Result[Path, Error] {
  if let Ok(found) = input.resolve() {
    return Ok(found)
  }
  let absolute = path.absolute(input)?
  var pending: List[Str] = []
  var current = absolute
  while true {
    if let Ok(resolved) = current.resolve() {
      var result = resolved
      var index = pending.len()
      while index > 0 {
        index -= 1
        let part = pending[index]
        if part == ".." {
          result = result.parent()
        } else if part != "." and part != "" {
          result = result / part
        }
      }
      return Ok(result)
    }
    let parent = current.parent()
    if parent == current {
      return Ok(absolute)
    }
    pending += [current.name()]
    current = parent
  }
  Ok(absolute)
}

## Compute a POSIX relative path from `start` to `target`.
export proc relative_path(target: Path, start: Path) -> Result[Str, Error] {
  let left = path.absolute(target)?.normalize()
  let right = path.absolute(start)?.normalize()
  let left_parts = [part.display() for part in left.components()]
  let right_parts = [part.display() for part in right.components()]
  var common = 0
  while common < left_parts.len() and common < right_parts.len() and left_parts[common] == right_parts[common] {
    common += 1
  }
  var pieces: List[Str] = []
  for _ in range(common, right_parts.len()) {
    pieces += [".."]
  }
  for index in range(common, left_parts.len()) {
    pieces += [left_parts[index]]
  }
  if pieces.len() == 0 {
    return Ok(".")
  }
  Ok(pieces.join(separator: "/"))
}
