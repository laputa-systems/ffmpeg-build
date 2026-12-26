##! Archive naming, member validation, extraction and artifact qualification.

use common
use hashing
use build_lib
use package_lib
use process_lib
use safe_extract
use source_lib

## Parse an archive file name into its profile, version and target.
export proc parse_archive_name(filename: Str) -> Result[Map[Any], Error] {
  let pattern = regex.compile(
    "^ffmpeg-(play-sdk|tools|runtime|fixtures)-([0-9]+(?:\\.[0-9]+)*)-([a-z0-9_]+-[a-z0-9_]+-[a-z0-9_]+(?:-[a-z0-9_]+)?)\\.tar\\.xz$",
  )?
  let capture = pattern.captures(filename)
  if capture.len() < 4 {
    fail f"{filename} is not ffmpeg-<profile>-<version>-<target>.tar.xz"
  }
  var parsed: Map[Any] = {}
  parsed = parsed.set("profile", capture[1])
  parsed = parsed.set("version", capture[2])
  parsed = parsed.set("target", capture[3])
  Ok(parsed)
}

## Check every archive member's path, type, owner and symlinks.
export pure archive_member_problems(members: List[common.ArchiveMemberInfo], root_name: Str) -> List[Str] {
  var problems: List[Str] = []
  var links: Map[Str] = {}
  var regular: Set[Str] = set.empty()
  for member in members {
    let name = member.name
    var relative: Str? = null
    let raw_parts = name.split(separator: "/")
    var parts: List[Str] = []
    var has_parent = false
    for part in raw_parts {
      if part == ".." {
        has_parent = true
      }
      if part != "" and part != "." {
        parts += [part]
      }
    }
    if name.starts_with("/") or has_parent {
      problems += [f"unsafe path {name}"]
    } else if parts.len() == 0 or parts[0] != root_name {
      problems += [f"outside root {name}"]
    } else if parts.len() > 1 {
      relative = parts[1..parts.len()].join(separator: "/")
    } else if member.kind != "dir" {
      problems += [f"archive root is not a directory: {name}"]
    }
    if member.kind == "symlink" {
      if let rel = relative {
        links = links.set(rel, member.linkname)
      }
    } else if member.kind == "file" {
      if let rel = relative {
        regular = regular.add(rel)
      }
    } else if member.kind != "dir" {
      problems += [f"not a file, directory, or symlink: {name}"]
    }
    if member.uid != 0 or member.gid != 0 or member.mtime != 0 {
      problems += [f"non-normalized owner or mtime: {name}"]
    }
  }
  problems += package_lib.symlink_problems(links, regular)
  problems
}

## Whether bytes contain an absolute `.work/build/` or `.work/stage/` path.
export pure absolute_build_tree_marker(data: Bytes) -> Bool {
  for needle in [bytes.from_text("/.work/build/"), bytes.from_text("/.work/stage/")] {
    var offset = 0
    loop {
      let found = data.find(needle, start: offset)
      if found == null {
        break
      }
      let position = found ?? 0
      if position > 0 {
        let before = data.byte_at(position - 1) ?? 0
        if before != 46 {
          return true
        }
      }
      offset = position + 1
    }
  }
  false
}

## Check that a runtime manifest's libraries match the extracted tree.
export proc extracted_library_problems(
  prefix: Path,
  libraries: Map[Any],
  platform_name: Str,
) -> Result[List[Str], Error] {
  var problems: List[Str] = []
  let expected = if platform_name == "linux" {
    common.RUNTIME_LIBRARIES + common.RUNTIME_VA_LIBRARIES
  } else {
    common.RUNTIME_LIBRARIES
  }
  let names = common.sorted_strings(libraries.keys())
  let expected_names = common.sorted_strings(expected)
  if names != expected_names {
    problems += [f"libraries {common.listed(names)}"]
  }
  let key = common.identity_key(platform_name)
  for library in names {
    let entry = common.field_map(libraries, library)
    let file_value: Any = common.map_value(entry, "file", null)
    let file_text = match file_value {
      value is Str => value
      else => ""
    }
    let path = if file_text == "" { prefix / "" } else { prefix / file_text }
    let file_shown = match file_value {
      value is Str => value
      else => "an unrecorded file"
    }
    if !common.is_file(path) or (path.is_symlink() ?? false) {
      problems += [f"{library}: {file_shown} is not a regular file"]
      continue
    }
    let digest = hashing.sha256_file(path)?
    let recorded_sha = common.map_value(entry, "sha256", null)
    let sha_matches = match recorded_sha {
      value is Str => value == digest
      else => false
    }
    if !sha_matches {
      problems += [f"{library}: sha256 mismatch"]
    }
    let identity_value: Any = common.map_value(entry, key, null)
    let identity_present = match identity_value {
      value is Str => value != ""
      null => false
      else => true
    }
    if !identity_present {
      problems += [f"{library}: no {key}"]
    }
    for link in common.field_strings(entry, "links") {
      let link_path = prefix / link
      let is_link = link_path.is_symlink() ?? false
      let target = common.resolve_loose(link_path)?
      let real = common.resolve_loose(path)?
      if !is_link or target != real {
        problems += [f"{library}: {link} does not resolve to {file_text}"]
      }
    }
  }
  Ok(problems)
}

proc archive_members(archive_path: Path) -> Result[List[common.ArchiveMemberInfo], Error] {
  let listed = archive.list(archive_path, .Tar, compression: .Xz)? |> collect()
  var members: List[common.ArchiveMemberInfo] = []
  for entry in listed {
    let name = entry.path.display()
    let kind = match entry.kind {
      archive.EntryKind.File => "file"
      archive.EntryKind.Directory => "dir"
      archive.EntryKind.Symlink => "symlink"
      else => "other"
    }
    let linkname = if let link = entry.link_name { link.display() } else { "" }
    let uid = entry.uid ?? 0
    let gid = entry.gid ?? 0
    let mtime = entry.modified ?? 0
    members += [common.ArchiveMemberInfo(name:, kind:, linkname:, uid:, gid:, mtime:)]
  }
  Ok(members)
}

## Qualify one archive for its target and profile.
export proc qualify(archive_path: Path, paths: common.Paths) -> Result[Int, Error] {
  let resolved_archive = archive_path.resolve()?
  let filename = resolved_archive.name()
  let parsed = parse_archive_name(filename)?
  let profile_name = common.field_text(parsed, "profile")
  let target = common.field_text(parsed, "target")
  let version = common.field_text(parsed, "version")
  let sources = source_lib.load_sources(paths.root)?
  let loaded = source_lib.load_profile(paths.root, profile_name)?
  let profile = loaded.profile
  let config = source_lib.target_config(profile, target)?
  build_lib.require_native_host(config, target)?
  let artifact = common.field_text(profile, "artifact")
  let platform_name = common.field_text(config, "platform")
  let root_name = filename.byte_slice(0, length: filename.byte_len() - common.ARCHIVE_SUFFIX.byte_len())
  var check = common.audit_new()
  let work = paths.tmp_root / "qualify" / root_name / "path with spaces"
  if common.exists(work.parent()) {
    work.parent().remove(missing_ok: true)?
  }
  work.mkdir(parents: true)?
  let members = archive_members(resolved_archive)?
  let problems = archive_member_problems(members, root_name)
  let limited_problems = if problems.len() > 5 { problems[0..5] } else { problems }
  check = common.audit_case(
    check, "archive members are normalized and under the root",
    problems.len() == 0, limited_problems.join(separator: "; "),
  )
  if problems.len() > 0 {
    return Ok(common.audit_finish(check))
  }
  safe_extract.extract(resolved_archive, work)?
  let prefix = work / root_name
  check = common.audit_case(check, f"archive root is {root_name}", common.is_dir(prefix))
  let read = package_lib.read_manifest(check, prefix)?
  check = read.check
  let manifest = read.manifest
  let required_keys = common.MANIFEST_KEYS + (if artifact == "runtime" { common.RUNTIME_MANIFEST_KEYS } else { [] })
  let missing_keys = [key for key in required_keys if !(key in manifest)]
  check = common.audit_case(
    check, "manifest has the contract keys", missing_keys.len() == 0,
    f"missing: {common.listed(missing_keys)}",
  )
  check = common.audit_case(
    check, "manifest profile matches name", common.field_text(manifest, "profile") == profile_name,
  )
  check = common.audit_case(
    check, "manifest target matches name", common.field_text(manifest, "target") == target,
  )
  let recorded_sources = common.field_map(manifest, "sources")
  let recorded_ffmpeg = common.field_map(recorded_sources, "ffmpeg")
  let lock_ffmpeg = source_lib.find_source(sources, "ffmpeg")?
  check = common.audit_case(
    check, "manifest FFmpeg version matches name",
    common.field_text(recorded_ffmpeg, "version") == version and version == lock_ffmpeg.version,
  )
  let mismatched = package_lib.mismatched_source_pins(manifest, profile, sources)?
  check = common.audit_case(check, "manifest sources match the lock", mismatched.len() == 0)
  let producer = common.field_map(manifest, "producer")
  let commit = common.field_text(producer, "commit")
  check = common.audit_case(
    check, "manifest producer commit is a commit hash", rx"^[0-9a-f]{40}$".matches(commit),
  )
  var expected_release: Map[Any] = {}
  expected_release = expected_release.set("archive", filename)
  check = common.audit_case(
    check, "manifest release matches name",
    common.json_same(common.map_value(manifest, "release", null), expected_release),
  )
  let missing_notices = [
    relative for relative in package_lib.notice_paths(profile) if !common.is_file(prefix / relative)
  ]
  check = common.audit_case(
    check, "README and licenses present", missing_notices.len() == 0,
    f"missing: {common.listed(missing_notices)}",
  )
  let entries = fs.walk(prefix, gitignore: false, hidden: true)?.collect()
  var leaked: List[Str] = []
  for entry in entries {
    if entry.kind != "file" {
      continue
    }
    let data = entry.path.read_bytes()?
    if absolute_build_tree_marker(data) {
      leaked += [entry.path.relative_to(prefix).display()]
    }
  }
  leaked = common.sorted_strings(leaked)
  let limited_leaked = if leaked.len() > 10 { leaked[0..10] } else { leaked }
  check = common.audit_case(
    check, "no absolute build-tree path in any file", leaked.len() == 0,
    f"files: {common.listed(limited_leaked)}",
  )
  if artifact == "runtime" {
    let libraries = common.field_map(manifest, "libraries")
    let library_problems = extracted_library_problems(prefix, libraries, platform_name)?
    let limited_library = if library_problems.len() > 5 { library_problems[0..5] } else { library_problems }
    check = common.audit_case(
      check, "manifest libraries match the extracted files and links",
      library_problems.len() == 0, limited_library.join(separator: "; "),
    )
  }
  let test_only = match profile.get("test_only") ?? null {
    flag is Bool => flag
    else => false
  }
  let script_name = if test_only {
    "qualify-fixtures.sh"
  } else {
    common.QUALIFY_SCRIPTS.get(artifact) ?? ""
  }
  let script = paths.root / "tests" / script_name
  let sdk_fixtures = env.get_or("FFMPEG_CI_SDK_FIXTURES", "")?
  guard sdk_fixtures == "" or (profile_name == "play-sdk" and target == "x86_64-unknown-linux-musl"
    and sdk_fixtures == "/work/.work/sdk-ci-fixtures") else { fail "unexpected SDK CI fixture directory" }
  let command: List[Any] = if sdk_fixtures != "" {
    ["bash", script, prefix, target, sdk_fixtures]
  } else { ["bash", script, prefix, target] }
  let status = process_lib.status_inherited(command)?
  check = common.audit_case(check, f"{script.name()} passes", status == 0)
  Ok(common.audit_finish(check))
}
