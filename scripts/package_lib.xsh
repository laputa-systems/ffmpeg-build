##! Stage synthesis, manifest generation, library layout and archive packaging.

use common
use hashing
use process_lib
use release_assets
use source_lib
use targets

## The stage and build directories of one profile target.
export type BuildPaths = {stage: Path, build_dir: Path, deps: Path}

## One runtime library's layout in `lib/`.
export type LayoutEntry = {file: Str, links: List[Str], major: Int}

## The runtime library layout and any problems found.
export type LibraryLayout = {entries: Map[LayoutEntry], problems: List[Str]}

## A stage tree's regular files by relative name and its symlink targets.
export type StageTree = {regular: Map[Path], links: Map[Str]}

## The audit state after reading a stage manifest.
export type ManifestRead = {check: common.Audit, manifest: Map[Any]}

## Resolve the stage, build and dependency directories for one profile target.
export proc build_paths(paths: common.Paths, profile: Map[Any], target: Str) -> Result[BuildPaths, Error] {
  let profile_name = common.field_text(profile, "profile")
  let stage = paths.stage_root / target / profile_name
  let build_dir = paths.build_root / target / profile_name
  let deps = if common.field_text(profile, "artifact") == "sdk" { stage } else { build_dir / "deps" }
  Ok(BuildPaths(stage:, build_dir:, deps:))
}

## The license file lists shipped for a profile, in profile source order.
export pure license_files(profile: Map[Any]) -> List[common.LicenseEntry] {
  let license_name = common.field_text(profile, "license")
  var entries: List[common.LicenseEntry] = []
  let ffmpeg_files = match common.FFMPEG_LICENSES.get(license_name) {
    Ok(spec) => spec.ffmpeg_files
    Err(_) => []
  }
  entries += [common.LicenseEntry(name: "ffmpeg", files: ffmpeg_files)]
  for name in common.field_strings(profile, "sources") {
    if name == "ffmpeg" {
      continue
    }
    let files = match common.DEPENDENCY_LICENSE_FILES.get(name) {
      Ok(found) => found
      Err(_) => []
    }
    entries += [common.LicenseEntry(name:, files:)]
  }
  entries
}

## Every path an artifact must carry for its README and licenses.
export pure notice_paths(profile: Map[Any]) -> List[Str] {
  var result = ["README"]
  for entry in license_files(profile) {
    for filename in entry.files {
      result += [f"share/licenses/{entry.name}/{filename}"]
    }
  }
  result
}

proc stage_has(stage: Path, relative: Str) -> Bool {
  common.is_file(stage / relative)
}

proc all_stage_files(stage: Path, relatives: List[Str]) -> Bool {
  for relative in relatives {
    if !common.is_file(stage / relative) {
      return false
    }
  }
  true
}

## Whether a stage holds every file its profile and artifact require.
export proc stage_complete(stage: Path, profile: Map[Any], platform_name: Str) -> Bool {
  let artifact = common.field_text(profile, "artifact")
  if !all_stage_files(stage, notice_paths(profile)) {
    return false
  }
  if artifact == "tools" {
    var required: List[Str] = []
    for name in common.TOOLS_PROGRAMS {
      required += [f"bin/{name}"]
    }
    required += ["share/ffmpeg-build/manifest.json"]
    return all_stage_files(stage, required)
  }
  if artifact == "runtime" {
    var required: List[Str] = []
    for name in common.TOOLS_PROGRAMS {
      required += [f"bin/{name}"]
    }
    required += ["include/libavutil/ffversion.h"]
    for library in common.RUNTIME_LIBRARIES {
      required += [common.development_link(library, platform_name)]
    }
    for library in common.RUNTIME_LIBRARIES {
      required += [f"lib/pkgconfig/{library}.pc"]
    }
    if platform_name == "linux" {
      for library in common.RUNTIME_VA_LIBRARIES {
        required += [f"lib/{library}.so.2"]
      }
    }
    required += ["share/ffmpeg-build/manifest.json"]
    return all_stage_files(stage, required)
  }
  let required = [
    "include/libavutil/ffversion.h",
    "lib/libavcodec.a",
    "lib/libavformat.a",
    "lib/libavfilter.a",
    "lib/libavutil.a",
    "lib/libswresample.a",
    "lib/libswscale.a",
    "lib/libdav1d.a",
    "lib/libz.a",
    "lib/pkgconfig/libavcodec.pc",
    "lib/pkgconfig/libavfilter.pc",
    "lib/pkgconfig/libavformat.pc",
    "lib/pkgconfig/libavutil.pc",
    "lib/pkgconfig/libswresample.pc",
    "lib/pkgconfig/libswscale.pc",
    "lib/pkgconfig/dav1d.pc",
    "lib/pkgconfig/zlib.pc",
    "include/dav1d/dav1d.h",
    "include/zlib.h",
    "share/ffmpeg-build/manifest.json",
  ]
  all_stage_files(stage, required)
}

## Remove the unshipped files and trees from a stage.
export proc prune_stage(stage: Path, artifact: Str) -> Result[Unit, Error] {
  var trees = ["share/man", "share/ffmpeg", "share/doc", "share/examples"]
  var files: List[Str] = []
  if artifact == "sdk" {
    for name in common.TOOLS_PROGRAMS {
      files += [f"bin/{name}"]
    }
    files += ["bin/ffplay"]
  } else if artifact == "runtime" {
    files += ["bin/ffplay"]
  } else {
    trees += ["include", "lib"]
  }
  for relative in trees {
    let path = stage / relative
    if common.exists(path) {
      path.remove(missing_ok: true)?
    }
  }
  for relative in files {
    let path = stage / relative
    if common.exists(path) {
      path.remove(missing_ok: true)?
    }
  }
  let bin_dir = stage / "bin"
  if common.is_dir(bin_dir) {
    let children = fs.children(bin_dir)?.collect()
    if children.len() == 0 {
      bin_dir.remove_dir()?
    }
  }
  Ok(())
}

## Rewrite every .pc file to use a relocatable prefix.
export proc normalize_pc(stage: Path) -> Result[Unit, Error] {
  let pc_dir = stage / "lib" / "pkgconfig"
  if !common.is_dir(pc_dir) {
    fail f"no pkg-config directory in {stage}"
  }
  let stage_prefix = r"""${pcfiledir}/../.."""
  let stage_text = stage.display()
  let files = pc_dir.glob("*.pc")? |> sort-by { |pc| pc.display() } |> collect()
  for pc in files {
    var text = pc.read_text()?
    text = text.replace(stage_text, with: stage_prefix)
    text = text.replace(common.INSTALL_PREFIX, with: stage_prefix)
    var lines: List[Str] = []
    for line in text.lines() {
      if line.starts_with("prefix=") {
        lines += [f"prefix={stage_prefix}"]
      } else if line.starts_with("exec_prefix=") {
        lines += [r"""exec_prefix=${prefix}"""]
      } else if line.starts_with("libdir=") {
        lines += [r"""libdir=${prefix}/lib"""]
      } else if line.starts_with("includedir=") {
        lines += [r"""includedir=${prefix}/include"""]
      } else if line.starts_with("sharedlibdir=") {
        lines += [r"""sharedlibdir=${libdir}"""]
      } else {
        lines += [line]
      }
    }
    pc.write(lines.join(separator: "\n") + "\n")?
  }
  Ok(())
}

## Drop every static link flag from a stage's .pc files.
export proc drop_static_link_flags(stage: Path) -> Result[Unit, Error] {
  let pc_dir = stage / "lib" / "pkgconfig"
  let files = pc_dir.glob("*.pc")? |> sort-by { |pc| pc.display() } |> collect()
  for pc in files {
    var lines: List[Str] = []
    for line in pc.read_text()?.lines() {
      if line.starts_with("Libs.private:") {
        lines += ["Libs.private:"]
      } else {
        lines += [line]
      }
    }
    pc.write(lines.join(separator: "\n") + "\n")?
  }
  Ok(())
}

## Copy upstream license notices into the stage and write the artifact README.
export proc install_notices(
  profile: Map[Any],
  target: Str,
  source_dirs: Map[Path],
  stage: Path,
) -> Result[Unit, Error] {
  let entries = license_files(profile)
  for entry in entries {
    let destination = stage / "share" / "licenses" / entry.name
    destination.mkdir(parents: true)?
    let source = match source_dirs.get(entry.name) {
      Ok(found) => found
      Err(_) => { fail f"missing extracted source {entry.name}" }
    }
    for filename in entry.files {
      let _ = fs.copy_file(source / filename, destination / filename, overwrite: true, mode: 0o644)?
    }
  }
  let artifact = common.field_text(profile, "artifact")
  let profile_name = common.field_text(profile, "profile")
  let test_only = match profile.get("test_only") ?? null {
    flag is Bool => flag
    else => false
  }
  let contents = if artifact == "sdk" {
    "include/            FFmpeg, dav1d, and zlib headers\n"
      + "lib/*.a             static FFmpeg libraries, libdav1d.a, libz.a\n"
      + "lib/pkgconfig/      relocatable pkg-config files; use pkg-config --static\n"
  } else if artifact == "runtime" {
    "bin/ffmpeg, bin/ffprobe   headless; no network protocols; lavfi is the only device; load lib/ relative to bin/\n"
      + "lib/                shared libavcodec, libavdevice, libavformat, libavfilter, libavutil, libswresample, libswscale\n"
      + "                    with dav1d and zlib linked in; keep the version symlinks\n"
      + "include/            FFmpeg headers\n"
      + r"""lib/pkgconfig/      relocatable pkg-config files for shared linking (prefix=${pcfiledir}/../..)
"""
  } else if test_only {
    "bin/ffmpeg, bin/ffprobe   static, test-only fixture generator; not a runtime; GPL\n"
  } else {
    "bin/ffmpeg, bin/ffprobe   static, headless; no network protocols; lavfi is the only device\n"
  }
  var names: List[Str] = []
  for entry in entries {
    names += [entry.name]
  }
  var separator = ", "
  let names_list = names.join(separator: separator)
  let text = f"FFmpeg {profile_name} for {target}\n"
    + "Built by https://github.com/laputa-systems/ffmpeg-build from pinned upstream sources.\n\n"
    + contents
    + "share/ffmpeg-build/manifest.json   sources, configuration, components, toolchain\n"
    + f"share/licenses/     upstream licenses and notices for {names_list}\n"
  (stage / "README").write(text)?
  Ok(())
}

## Write a stage's manifest with sorted keys.
export proc write_manifest(stage: Path, manifest: Map[Any]) -> Result[Unit, Error] {
  let path = stage / "share" / "ffmpeg-build" / "manifest.json"
  common.write_json_sorted(path, manifest)?
  print f"wrote {path}"
  Ok(())
}

## Validate and read a stage manifest's JSON shape.
export proc parse_stage_manifest(path: Path) -> Result[Map[Any], Error] {
  let text = path.read_text()?
  let raw = match json.decode(text) {
    Ok(value) => value
    Err(failure) => { fail f"{failure.message}" }
  }
  let manifest = match raw {
    object is Map[Any] => object
    else => { fail "manifest root must be an object" }
  }
  var empty: Map[Any] = {}
  if manifest.keys().len() == 0 {
    fail "manifest root must not be empty"
  }
  let sources = match common.map_value(manifest, "sources", empty) {
    object is Map[Any] => object
    else => { fail "manifest sources must be an object" }
  }
  for entry in sources {
    let name = entry.key
    if !(entry.value is Map[Any]) {
      fail f"manifest source {name} must be an object"
    }
  }
  let producer = match common.map_value(manifest, "producer", empty) {
    object is Map[Any] => object
    else => { fail "manifest producer must be an object" }
  }
  let commit = common.map_value(producer, "commit", "")
  if !(commit is Str) {
    fail "manifest producer.commit must be a string"
  }
  let toolchain = match common.map_value(manifest, "toolchain", empty) {
    object is Map[Any] => object
    else => { fail "manifest toolchain must be an object" }
  }
  for field in ["cc", "sysroot", "cpu_baseline", "libc"] {
    let value = common.map_value(toolchain, field, "")
    if !(value is Str) {
      fail f"manifest toolchain.{field} must be a string"
    }
  }
  let libraries = match common.map_value(manifest, "libraries", empty) {
    object is Map[Any] => object
    else => { fail "manifest libraries must be an object" }
  }
  for entry in libraries {
    let name = entry.key
    let library = match entry.value {
      object is Map[Any] => object
      else => { fail f"manifest libraries.{name} must be an object" }
    }
    let file = common.map_value(library, "file", "")
    if !(file is Str) {
      fail f"manifest libraries.{name}.file must be a string"
    }
    let links = common.map_value(library, "links", [])
    let links_ok = match links {
      items is List[Any] => {
        var valid = true
        for item in items {
          if !(item is Str) {
            valid = false
          }
        }
        valid
      }
      else => false
    }
    if !links_ok {
      fail f"manifest libraries.{name}.links must be a list of strings"
    }
  }
  Ok(manifest)
}

## Read and audit a stage manifest, recording the manifest-readable case.
export proc read_manifest(check: common.Audit, stage: Path) -> Result[ManifestRead, Error] {
  let path = stage / "share" / "ffmpeg-build" / "manifest.json"
  if !common.is_file(path) {
    let updated = common.audit_case(check, "manifest readable", false, f"missing {path}")
    return Ok(ManifestRead(check: updated, manifest: {}))
  }
  match parse_stage_manifest(path) {
    Ok(manifest) => Ok(ManifestRead(check: common.audit_case(check, "manifest readable", true), manifest:))
    Err(failure) => {
      let updated = common.audit_case(check, "manifest readable", false, failure.message)
      Ok(ManifestRead(check: updated, manifest: {}))
    }
  }
}

## Profile sources whose manifest pin disagrees with `sources.lock.json`.
export proc mismatched_source_pins(manifest: Map[Any], profile: Map[Any], sources: source_lib.Sources) -> Result[List[Str], Error] {
  let recorded = common.field_map(manifest, "sources")
  var mismatched: List[Str] = []
  for name in common.field_strings(profile, "sources") {
    let input = source_lib.find_source(sources, name)?
    let entry = common.field_map(recorded, name)
    let sha = match entry.get("sha256") ?? null {
      value is Str => value
      else => ""
    }
    if sha != input.sha256 {
      mismatched += [name]
    }
  }
  Ok(mismatched)
}

## Parse FFmpeg's generated component header.
export proc parse_components(build_dir: Path) -> Result[Map[Any], Error] {
  let path = build_dir / "config_components.h"
  if !common.is_file(path) {
    fail f"missing {path}"
  }
  let kind_map: Map[Str] = {
    DECODER: "decoders",
    DEMUXER: "demuxers",
    PARSER: "parsers",
    BSF: "bsfs",
    FILTER: "filters",
    HWACCEL: "hwaccels",
    PROTOCOL: "protocols",
    ENCODER: "encoders",
    MUXER: "muxers",
    DEVICE: "devices",
    INDEV: "indevs",
    OUTDEV: "outdevs",
  }
  let pattern = rx"^#define CONFIG_([A-Za-z0-9_]+)_(DECODER|DEMUXER|PARSER|BSF|FILTER|HWACCEL|PROTOCOL|ENCODER|MUXER|DEVICE|INDEV|OUTDEV) 1$"
  var found: Map[Any] = {}
  for line in path.read_text()?.lines() {
    let capture = pattern.captures(line)
    if capture.len() < 3 {
      continue
    }
    let name = capture[1].lower()
    let kind = capture[2]
    let category = kind_map.get(kind) ?? ""
    let existing = common.field_strings(found, category)
    found = found.set(category, existing + [name])
  }
  var result: Map[Any] = {}
  for category in found.keys() {
    let names = common.field_strings(found, category)
    result = result.set(category, common.sorted_strings(common.dedupe(names)))
  }
  Ok(result)
}

## Read FFmpeg's generated config.mak.
export proc parse_config_mak(build_dir: Path) -> Result[Str, Error] {
  let path = build_dir / "ffbuild" / "config.mak"
  if !common.is_file(path) {
    fail f"missing {path}"
  }
  path.read_text()
}

## The external libraries enabled by config.mak.
export pure parse_external_libraries(config_mak: Str) -> List[Str] {
  let pattern = rx"^CONFIG_LIB([A-Z0-9_]+)=yes$"
  var libraries: List[Str] = []
  for line in config_mak.lines() {
    let capture = pattern.captures(line)
    if capture.len() < 2 {
      continue
    }
    let name = capture[1].lower()
    if name.ends_with("_decoder") or name.ends_with("_encoder") or name.ends_with("_parser")
       or name.ends_with("_bsf") or name.ends_with("_filter") or name.ends_with("_demuxer")
       or name.ends_with("_muxer") or name.ends_with("_hwaccel") or name.ends_with("_protocol") {
      continue
    }
    if name in common.FFMPEG_LIBRARY_FEATURES {
      continue
    }
    let library = if name.starts_with("lib") { name.byte_slice(3) } else { name }
    libraries += [library]
  }
  common.sorted_strings(common.dedupe(libraries))
}

## The effective FFmpeg configure string.
export pure parse_configuration(config_mak: Str) -> Str {
  for line in config_mak.lines() {
    if line.starts_with("FFMPEG_CONFIGURATION=") {
      let equals = line.find("=") ?? 0
      return line.byte_slice(equals + 1)
    }
  }
  ""
}

## The components configure added beyond the profile request.
export pure auto_selected(requested: Map[Any], resolved: Map[Any]) -> Map[Any] {
  var selected: Map[Any] = {}
  for category in resolved.keys() {
    let names = common.field_strings(resolved, category)
    let requested_names = common.field_strings(requested, category)
    var wanted: List[Str] = []
    for name in requested_names {
      wanted += [source_lib.configure_component(category, name)]
    }
    let extra = common.sorted_strings([name for name in names if !(name in wanted)])
    if extra.len() > 0 {
      selected = selected.set(category, extra)
    }
  }
  selected
}

## The FFmpeg license config.h records.
export proc parse_license(build_dir: Path) -> Result[Str, Error] {
  let path = build_dir / "config.h"
  let pattern = regex.compile("#define FFMPEG_LICENSE \"([^\"]+)\"")?
  let capture = pattern.captures(path.read_text()?)
  if capture.len() < 2 {
    fail f"no FFMPEG_LICENSE in {path}"
  }
  Ok(capture[1])
}

## The current checkout commit hash.
export proc git_commit(root: Path) -> Result[Str, Error] {
  let commit = process_lib.output(["git", "-C", root, "rev-parse", "HEAD"])?
  if !rx"^[0-9a-f]{40}$".matches(commit) {
    fail f"git rev-parse HEAD returned {targets.quoted(commit)}, not a commit hash"
  }
  Ok(commit)
}

## Assemble a stage manifest from the build tree and lock.
export proc manifest_for(
  paths: common.Paths,
  profile: Map[Any],
  target: Str,
  build_dir: Path,
  stage: Path,
  args: List[Str],
  toolchain: Map[Any],
) -> Result[Map[Any], Error] {
  let config = source_lib.target_config(profile, target)?
  let requested = source_lib.requested_components(profile, target)?
  let resolved = parse_components(build_dir)?
  let config_mak = parse_config_mak(build_dir)?
  let sources = source_lib.load_sources(paths.root)?
  var source_map: Map[Any] = {}
  for name in common.field_strings(profile, "sources") {
    let source = source_lib.find_source(sources, name)?
    var entry: Map[Any] = {}
    entry = entry.set("version", source.version)
    entry = entry.set("sha256", source.sha256)
    entry = entry.set("url", source.urls[0])
    source_map = source_map.set(name, entry)
  }
  var producer: Map[Any] = {}
  producer = producer.set("repository", "laputa-systems/ffmpeg-build")
  producer = producer.set("commit", git_commit(paths.root)?)
  var manifest: Map[Any] = {}
  manifest = manifest.set("contract", 1)
  manifest = manifest.set("profile", common.field_text(profile, "profile"))
  manifest = manifest.set("target", target)
  manifest = manifest.set("sources", source_map)
  manifest = manifest.set("producer", producer)
  manifest = manifest.set("configure_args", args)
  manifest = manifest.set("configure", parse_configuration(config_mak))
  manifest = manifest.set("components", resolved)
  manifest = manifest.set("requested_components", requested)
  manifest = manifest.set("auto_selected", auto_selected(requested, resolved))
  manifest = manifest.set("external_libraries", parse_external_libraries(config_mak))
  manifest = manifest.set("bundled_dependencies", common.field_strings(config, "bundled_dependencies"))
  manifest = manifest.set("frameworks", common.field_strings(config, "frameworks"))
  manifest = manifest.set("system_libraries", common.field_strings(config, "system_libraries"))
  manifest = manifest.set("toolchain", toolchain)
  manifest = manifest.set("license", parse_license(build_dir)?)
  if common.field_text(profile, "artifact") == "runtime" {
    manifest = manifest.set(
      "libraries",
      runtime_libraries_manifest(stage, common.field_text(config, "platform"))?,
    )
  }
  Ok(manifest)
}

## Record every regular file and symlink in a stage without following links.
export proc stage_tree(stage: Path) -> Result[StageTree, Error] {
  var regular: Map[Path] = {}
  var links: Map[Str] = {}
  let base = if stage.is_symlink() ?? false { stage.resolve()? } else { stage }
  let entries = fs.walk(base, gitignore: false, hidden: true)?.collect()
  for entry in entries {
    if entry.kind == "dir" {
      continue
    }
    let relative = entry.path.relative_to(base).display()
    if entry.kind == "symlink" {
      let target = entry.path.readlink()?
      links = links.set(relative, target.display())
    } else if entry.kind == "file" {
      regular = regular.set(relative, entry.path)
    } else {
      fail f"stage contains a special file: {entry.path}"
    }
  }
  Ok(StageTree(regular:, links:))
}

pure sibling_name(target: Str) -> Bool {
  target != "" and !("/" in target) and !("\\" in target) and target != "." and target != ".."
}

## Problems with a stage's or archive's symlinks.
export pure symlink_problems(links: Map[Str], regular_files: Set[Str]) -> List[Str] {
  var problems: List[Str] = []
  for link in common.sorted_strings(links.keys()) {
    let target = links.get(link) ?? ""
    let parts = link.split(separator: "/")
    if parts.len() != 2 or parts[0] != "lib" {
      problems += [f"{link}: symlinks are allowed only directly in lib/"]
      continue
    }
    if target.starts_with("/") {
      problems += [f"{link} -> {target}: absolute target"]
      continue
    }
    var current = link
    var seen: Set[Str] = set.empty()
    seen = seen.add(link)
    var finished = false
    var problem = ""
    loop {
      if !(current in links) {
        finished = true
        break
      }
      let step = links.get(current) ?? ""
      if !sibling_name(step) {
        problem = f"{link} -> {target}: {current} -> {step} is not a sibling in lib/"
        break
      }
      current = f"lib/{step}"
      if current in seen {
        problem = f"{link} -> {target}: symlink cycle"
        break
      }
      seen = seen.add(current)
    }
    if problem != "" {
      problems += [problem]
    } else if finished and !(current in regular_files) {
      problems += [f"{link} -> {target}: dangling"]
    }
  }
  problems
}

## Follow a symlink chain within `links` to its final relative path.
export pure resolve_link(relative: Str, links: Map[Str]) -> Str {
  var current = relative
  while current in links {
    let step = links.get(current) ?? ""
    current = f"lib/{step}"
  }
  current
}

## Return the stage's validated symlinks or fail on unsafe links.
export proc stage_links(stage: Path) -> Result[Map[Str], Error] {
  let tree = stage_tree(stage)?
  let regular: Set[Str] = tree.regular.keys().to_set()
  let problems = symlink_problems(tree.links, regular)
  if problems.len() > 0 {
    let separator = "; "
    fail f"unsafe symlinks in stage: {problems.join(separator: separator)}"
  }
  Ok(tree.links)
}

## Compute the runtime library layout and report every problem.
export proc library_layout(
  regular_files: Set[Str],
  links: Map[Str],
  platform_name: Str,
) -> Result[LibraryLayout, Error] {
  var lib_files: List[Str] = []
  for path in regular_files.to_list() {
    let parts = path.split(separator: "/")
    if parts.len() == 2 and parts[0] == "lib" {
      lib_files += [path]
    }
  }
  var entries: Map[LayoutEntry] = {}
  var problems: List[Str] = []
  var claimed_files: Set[Str] = set.empty()
  var claimed_links: Set[Str] = set.empty()
  for library in common.RUNTIME_LIBRARIES {
    let pattern = common.library_pattern(library, platform_name)?
    var matches: List[Str] = []
    for path in lib_files {
      let parts = path.split(separator: "/")
      let filename = parts[parts.len() - 1]
      let capture = pattern.captures(filename)
      if capture.len() >= 2 {
        matches += [path]
      }
    }
    matches = common.sorted_strings(matches)
    if matches.len() != 1 {
      problems += [f"{library}: expected one versioned library file, found {common.listed(matches)}"]
      continue
    }
    let real = matches[0]
    let parts = real.split(separator: "/")
    let pattern_capture = pattern.captures(parts[parts.len() - 1])
    let major = match pattern_capture[1].parse_int() {
      Ok(number) => number
      Err(_) => 0
    }
    var names: List[Str] = []
    for link_name in common.library_link_names(library, major, platform_name) {
      names += [f"lib/{link_name}"]
    }
    for name in names {
      if !(name in links) {
        problems += [f"{library}: missing symlink {name}"]
      } else if resolve_link(name, links) != real {
        problems += [f"{library}: {name} does not resolve to {real}"]
      }
    }
    claimed_files = claimed_files.add(real)
    for name in names {
      claimed_links = claimed_links.add(name)
    }
    entries = entries.set(library, LayoutEntry(file: real, links: common.sorted_strings(names), major:))
  }
  if platform_name == "linux" {
    for library in common.RUNTIME_VA_LIBRARIES {
      let path = f"lib/{library}.so.2"
      if !(path in lib_files) {
        problems += [f"{library}: missing {path}"]
        continue
      }
      claimed_files = claimed_files.add(path)
      entries = entries.set(library, LayoutEntry(file: path, links: [], major: 2))
    }
  }
  let extra_files = common.sorted_strings([path for path in lib_files if !(path in claimed_files)])
  if extra_files.len() > 0 {
    problems += [f"unexpected files in lib/: {common.listed(extra_files)}"]
  }
  let extra_links = common.sorted_strings([name for name in links.keys() if !(name in claimed_links)])
  if extra_links.len() > 0 {
    problems += [f"unexpected symlinks: {common.listed(extra_links)}"]
  }
  Ok(LibraryLayout(entries:, problems:))
}

## Read a runtime library's SONAME or install name.
export proc library_identity(path: Path, platform_name: Str) -> Result[Str?, Error] {
  if platform_name == "macos" {
    let commands = common.macho_load_commands(process_lib.output(["otool", "-l", path])?)
    return Ok(commands.id)
  }
  let dynamic = common.elf_dynamic(process_lib.output(["readelf", "-dW", path])?)
  Ok(dynamic.soname)
}

## Build the runtime manifest's `libraries` map from the stage.
export proc runtime_libraries_manifest(stage: Path, platform_name: Str) -> Result[Map[Any], Error] {
  let tree = stage_tree(stage)?
  let regular: Set[Str] = tree.regular.keys().to_set()
  let symlink_problems = symlink_problems(tree.links, regular)
  if symlink_problems.len() > 0 {
    let separator = "; "
    fail f"unsafe symlinks in stage: {symlink_problems.join(separator: separator)}"
  }
  let layout = library_layout(regular, tree.links, platform_name)?
  if layout.problems.len() > 0 {
    let separator = "; "
    fail f"runtime library layout: {layout.problems.join(separator: separator)}"
  }
  let key = common.identity_key(platform_name)
  var result: Map[Any] = {}
  for library in common.RUNTIME_LIBRARIES + (if platform_name == "linux" { common.RUNTIME_VA_LIBRARIES } else { [] }) {
    let entry = layout.entries.get(library) ?? LayoutEntry(file: "", links: [], major: 0)
    let path = stage / entry.file
    let identity = library_identity(path, platform_name)? ?? ""
    var item: Map[Any] = {}
    item = item.set("file", entry.file)
    item = item.set("links", entry.links)
    item = item.set(key, identity)
    item = item.set("sha256", hashing.sha256_file(path)?)
    result = result.set(library, item)
  }
  Ok(result)
}

proc create_compatible_archive(stage: Path, destination: Path, name: Str) -> Result[Path, Error] {
  let compressed = fs.temp_sibling(destination)?
  defer compressed.remove(missing_ok: true)
  let _ = release_assets.create_archive(stage, compressed, mtime: 0, prefix: name)?
  let tar = fs.temp_sibling(destination)?
  defer tar.remove(missing_ok: true)
  archive.decompress(compressed, tar, format: .Xz)?
  let staged = fs.temp_sibling(destination)?
  defer staged.remove(missing_ok: true)
  process_lib.run_to_file(["xz", "-T1", "-6", "--check=crc64", "-c", tar], staged)?
  fs.fsync(staged)?
  staged.chmod(0o644)?
  staged.rename(to: destination, overwrite: true)?
  Ok(destination)
}

## Package one completed stage into `dist/` with its archive manifest.
export proc package(paths: common.Paths, target: Str, profile_name: Str) -> Result[Path, Error] {
  let sources = source_lib.load_sources(paths.root)?
  let loaded = source_lib.load_profile(paths.root, profile_name)?
  let profile = loaded.profile
  let config = source_lib.target_config(profile, target)?
  let resolved_paths = build_paths(paths, profile, target)?
  let stage = resolved_paths.stage
  let platform_name = common.field_text(config, "platform")
  if !stage_complete(stage, profile, platform_name) {
    fail f"stage {stage} is incomplete; run build first"
  }
  let manifest_path = stage / "share" / "ffmpeg-build" / "manifest.json"
  let manifest = match parse_stage_manifest(manifest_path) {
    Ok(found) => found
    Err(failure) => { fail f"stage manifest is unreadable: {failure.message}" }
  }
  let ffmpeg = source_lib.find_source(sources, "ffmpeg")?
  let version = ffmpeg.version
  if common.field_text(manifest, "profile") != profile_name or common.field_text(manifest, "target") != target {
    let recorded_profile = common.field_text(manifest, "profile")
    let recorded_target = common.field_text(manifest, "target")
    fail f"stage manifest is for {recorded_profile}/{recorded_target}"
  }
  let recorded_sources = common.field_map(manifest, "sources")
  let recorded_ffmpeg = common.field_map(recorded_sources, "ffmpeg")
  if common.field_text(recorded_ffmpeg, "version") != version {
    fail "stage manifest FFmpeg version disagrees with sources.lock.json"
  }
  let producer = common.field_map(manifest, "producer")
  let commit = common.field_text(producer, "commit")
  if !rx"^[0-9a-f]{40}$".matches(commit) {
    fail "stage manifest producer commit is not a commit hash"
  }
  let mismatched = mismatched_source_pins(manifest, profile, sources)?
  if mismatched.len() > 0 {
    let separator = ", "
    fail f"stage manifest sources disagree with sources.lock.json: {mismatched.join(separator: separator)}"
  }
  let product = f"ffmpeg-{profile_name}"
  let archive_file = release_assets.archive_name(product, version, target)?
  let name = archive_file.byte_slice(0, length: archive_file.byte_len() - common.ARCHIVE_SUFFIX.byte_len())
  var release_entry: Map[Any] = {}
  release_entry = release_entry.set("archive", archive_file)
  var updated = manifest.set("release", release_entry)
  let links = stage_links(stage)?
  let artifact = common.field_text(profile, "artifact")
  if links.keys().len() > 0 and artifact != "runtime" {
    fail f"{artifact} stages carry no symlinks; found {common.listed(common.sorted_strings(links.keys()))}"
  }
  write_manifest(stage, updated)?
  let destination = create_compatible_archive(stage, paths.dist / archive_file, name)?
  var empty_extra: Map[Any] = {}
  let sidecar = release_assets.build_manifest(
    product:, version:, target:, source_revision: commit,
    sources_lock_sha256: hashing.sha256_file(paths.root / "sources.lock.json")?,
    extra: empty_extra,
  )?
  let _ = release_assets.write_manifest(paths.dist, sidecar)?
  let digest = hashing.sha256_file(destination)?
  print f"{digest}  {destination.name()}"
  let _ = updated
  Ok(destination)
}
