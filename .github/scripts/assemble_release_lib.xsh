##! Release assembly checks: expected assets, archive manifests and checksums.

use hashing
use lock_text
use locks
use release_assets
use safe_extract
use targets

## Every target a release covers.
export const TARGETS = ["aarch64-apple-darwin", "x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"]
## The profiles every target releases.
export const PROFILES = ["play-sdk", "tools", "runtime"]
## The test-only assets released beside the target archives.
export const TEST_ONLY_ASSETS = [["x86_64-unknown-linux-musl", "fixtures"]]
## The suffix of every released archive.
export const ARCHIVE_SUFFIX = ".tar.xz"
## The suffix of every released sidecar manifest.
export const MANIFEST_SUFFIX = ".manifest.json"

## The archive stems a release expects for `version`, sorted.
export pure expected_stems(version: Str) -> List[Str] {
  var stems: List[Str] = []
  for target in TARGETS {
    for profile in PROFILES {
      stems += [f"ffmpeg-{profile}-{version}-{target}"]
    }
  }
  for pair in TEST_ONLY_ASSETS {
    stems += [f"ffmpeg-{pair[1]}-{version}-{pair[0]}"]
  }
  stems |> sort |> collect()
}

## The archive and manifest file names a release expects for `version`, sorted.
export pure expected_assets(version: Str) -> List[Str] {
  var assets: List[Str] = []
  for stem in expected_stems(version) {
    assets += [f"{stem}{ARCHIVE_SUFFIX}"]
    assets += [f"{stem}{MANIFEST_SUFFIX}"]
  }
  assets |> sort |> collect()
}

proc strip_suffix(name: Str, suffix: Str) -> Str {
  if name.ends_with(suffix) {
    name.byte_slice(0, length: name.byte_len() - suffix.byte_len())
  } else {
    name
  }
}

proc json_same(left: Any, right: Any) -> Bool {
  (json.encode(left) ?? "!") == (json.encode(right) ?? "?")
}

## Return the producer commit recorded inside one archive's manifest.
export proc archive_commit(path: Path) -> Result[Str?, Error] {
  let member = f"{strip_suffix(path.name(), ARCHIVE_SUFFIX)}/share/ffmpeg-build/manifest.json"
  let entries = archive.list(path, .Tar, compression: .Xz)? |> collect()
  var exists = false
  var is_file = false
  for entry in entries {
    let spelled = entry.path.display()
    let entry_name = if spelled.ends_with("/") {
      spelled.byte_slice(0, length: spelled.byte_len() - 1)
    } else {
      spelled
    }
    if entry_name == member {
      exists = true
      is_file = match entry.kind {
        archive.EntryKind.File => true
        else => false
      }
    }
  }
  if !exists {
    fail f"{path.name()} has no {member}"
  }
  if !is_file {
    fail f"{path.name()}: {member} is not a file"
  }
  let working = fs.tempdir()?
  defer working.close()?
  let base = working.host_path()?
  let unpacked = base / "unpacked"
  safe_extract.extract(path, unpacked)?
  let raw = match json.decode((unpacked / member).read_text()?) {
    Ok(value) => value
    Err(failure) => { fail f"{path.name()}: invalid archive manifest: {failure.message}" }
  }
  let manifest = match raw {
    object is Map[Any] => object
    else => { fail f"{path.name()}: invalid archive manifest" }
  }
  var empty: Map[Any] = {}
  let producer = match common_value(manifest, "producer", empty) {
    object is Map[Any] => object
    else => { fail f"{path.name()}: invalid producer" }
  }
  let commit = common_value(producer, "commit", null)
  if commit == null {
    return Ok(null)
  }
  if commit is Str {
    return Ok(commit ?? "")
  }
  fail f"{path.name()}: invalid commit"
}

proc common_value(map: Map[Any], key: Str, fallback: Any) -> Any {
  if key in map {
    map.get(key) ?? fallback
  } else {
    fallback
  }
}

## Check one sidecar manifest against the release identity.
export proc check_manifest(
  path: Path,
  stem: Str,
  version: Str,
  commit: Str,
  lock_sha256: Str,
) -> Result[Unit, Error] {
  let raw = match json.decode(path.read_text()?) {
    Ok(value) => value
    Err(failure) => { fail f"{path.name()}: invalid release manifest: {failure.message}" }
  }
  let manifest = match raw {
    object is Map[Any] => object
    else => { fail f"{path.name()}: invalid release manifest" }
  }
  let rest = stem.byte_slice(7)
  let marker = f"-{version}-"
  let split = rest.find(marker) ?? 0
  let profile = rest.byte_slice(0, length: split)
  let target = rest.byte_slice(split + marker.byte_len())
  var extra: Map[Any] = {}
  let expected = release_assets.build_manifest(
    product: f"ffmpeg-{profile}",
    version: version,
    target: target,
    source_revision: commit,
    sources_lock_sha256: lock_sha256,
    extra: extra,
  )?
  for key in release_assets.REQUIRED_MANIFEST_FIELDS {
    let actual = common_value(manifest, key, null)
    let wanted = common_value(expected, key, null)
    if !json_same(actual, wanted) {
      let actual_shown = match locks.python_repr(actual) {
        Ok(text) => text
        Err(_) => "?"
      }
      let wanted_shown = match locks.python_repr(wanted) {
        Ok(text) => text
        Err(_) => "?"
      }
      fail f"{path.name()}: {key} is {actual_shown}, expected {wanted_shown}"
    }
  }
  Ok(())
}

## Validate and publish one complete release asset set.
export proc assemble(
  found: List[Path],
  destination: Path,
  version: Str,
  commit: Str,
  lock_sha256: Str,
) -> Result[List[Str], Error] {
  let wanted = expected_assets(version)
  var by_name: Map[Path] = {}
  for path in found {
    let name = path.name()
    if name in by_name {
      fail f"duplicate asset {name}"
    }
    by_name = by_name.set(name, path)
  }
  let names = common_sorted(by_name.keys())
  var wanted_sorted = wanted |> sort |> collect()
  if names != wanted_sorted {
    let missing = common_sorted([name for name in wanted_sorted if !(name in by_name)])
    let extra = common_sorted([name for name in names if !(name in wanted_sorted)])
    fail f"asset set mismatch: missing {lock_text.listed(missing)}, unexpected {lock_text.listed(extra)}"
  }
  for stem in expected_stems(version) {
    let manifest_path = by_name.get(f"{stem}{MANIFEST_SUFFIX}") ?? destination
    check_manifest(manifest_path, stem, version, commit, lock_sha256)?
    let archive_path = by_name.get(f"{stem}{ARCHIVE_SUFFIX}") ?? destination
    let found_commit = archive_commit(archive_path)?
    let matches = found_commit != null and (found_commit ?? "") == commit
    if !matches {
      let shown = if found_commit == null { "None" } else { targets.quoted(found_commit ?? "") }
      fail f"{stem}{ARCHIVE_SUFFIX} was built from {shown}, not {commit}"
    }
  }
  if destination.exists() ?? false {
    fail f"destination already exists: {destination}"
  }
  destination.parent().mkdir(parents: true)?
  destination.mkdir()?
  for name in wanted_sorted {
    let source = by_name.get(name) ?? destination
    let _ = fs.copy_file(source, destination / name, overwrite: true)?
  }
  let _ = release_assets.write_sha256sums(destination)?
  Ok(wanted_sorted)
}

proc common_sorted(values: List[Str]) -> List[Str] {
  values |> sort |> collect()
}
