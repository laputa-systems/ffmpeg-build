##! Release assembly library and command behavior.

use assemble_release_lib
use common
use hashing
use qualify_lib
use release_assets
use support

const COMMIT = "cccccccccccccccccccccccccccccccccccccccc"
const VERSION = "9.0.2"
const ARCHIVE_MANIFEST = "share/ffmpeg-build/manifest.json"

proc write_json_file(path: Path, value: Any) -> Result[Unit, Error] {
  path.parent().mkdir(parents: true)?
  path.write(json.encode(value)? + "\n")?
  Ok(())
}

proc write_archive_fixture(
  ctx: TestContext,
  dir: Path,
  stem: Str,
  commit: Str,
) -> Result[Unit, Error] {
  let tree = dir / "tree"
  let manifest = tree / ARCHIVE_MANIFEST
  manifest.parent().mkdir(parents: true)?
  var producer: Map[Any] = {}
  producer = producer.set("commit", commit)
  var document: Map[Any] = {}
  document = document.set("producer", producer)
  manifest.write(json.encode(document)?)?
  let _ = release_assets.create_archive(tree, dir / f"{stem}.tar.xz", mtime: 0, prefix: stem)?
  tree.remove(missing_ok: true)?
  Ok(())
}

proc write_assets(
  ctx: TestContext,
  root: Path,
  stems: List[Str],
  archive_commit: Str,
  lock: Str,
) -> Result[List[Path], Error] {
  var paths: List[Path] = []
  var index = 0
  for stem in stems {
    let directory = root / f"{index}"
    directory.mkdir(parents: true)?
    write_archive_fixture(ctx, directory, stem, archive_commit)?
    var rest = stem
    if rest.starts_with("ffmpeg-") {
      rest = rest.byte_slice(7)
    }
    let marker = f"-{VERSION}-"
    let split = rest.find(marker) ?? 0
    let profile = rest.byte_slice(0, length: split)
    let target = rest.byte_slice(split + marker.byte_len())
    var sidecar: Map[Any] = {}
    sidecar = sidecar.set("schema_version", 1)
    sidecar = sidecar.set("product", f"ffmpeg-{profile}")
    sidecar = sidecar.set("version", VERSION)
    sidecar = sidecar.set("target", target)
    sidecar = sidecar.set("source_revision", COMMIT)
    sidecar = sidecar.set("sources_lock_sha256", lock)
    write_json_file(directory / f"{stem}.manifest.json", sidecar)?
    paths += [directory / f"{stem}.tar.xz"]
    paths += [directory / f"{stem}.manifest.json"]
    index += 1
  }
  Ok(paths)
}

proc repo_lock_sha() -> Result[Str, Error] {
  let root = support.repo_root()?
  hashing.sha256_file(root / "sources.lock.json")
}

test command_assembles_ten_products_with_manifests_and_sorted_sums { |ctx|
  let root = support.repo_root()?
  let scratch = support.scratch(ctx, "assemble-ok")?
  let source = scratch / "artifacts"
  source.mkdir(parents: true)?
  let stems = assemble_release_lib.expected_stems(VERSION)
  assert stems.len() == 10, f"{stems.len()}"
  assert "ffmpeg-fixtures-9.0.2-x86_64-unknown-linux-musl" in stems
  let lock = repo_lock_sha()?
  let assets = write_assets(ctx, source, stems, COMMIT, lock)?
  let destination = scratch / "new" / "release"
  let result = support.run_cli(
    ctx,
    ".github/scripts/assemble_release.xsh",
    [source.display(), destination.display(), VERSION, COMMIT],
    root,
  )?
  assert result.code == 0, result.stderr
  assert result.stderr == "", result.stderr
  let expected_names = [path.name() for path in assets] |> sort |> collect()
  assert result.stdout.lines() == expected_names, result.stdout
  let sums = (destination / "SHA256SUMS").read_text()?.lines()
  let names_from_sums = [line.split(separator: "  ")[1] for line in sums]
  assert names_from_sums == expected_names, names_from_sums.join(separator: ",")
  let digest = hashing.sha256_file(destination / expected_names[0])?
  assert sums[0] == f"{digest}  {expected_names[0]}", sums[0]
}

test command_displays_usage_on_missing_arguments { |ctx|
  let root = support.repo_root()?
  let result = support.run_cli(ctx, ".github/scripts/assemble_release.xsh", [], root)?
  assert result.code == 2, result.stderr
  assert result.stdout == "", result.stdout
  assert result.stderr == "usage: assemble_release.xsh <artifacts-dir> <release-dir> <version> <commit>\n", result.stderr
}

test reports_missing_and_extra_assets { |ctx|
  let scratch = support.scratch(ctx, "assemble-missing")?
  let source = scratch / "artifacts"
  source.mkdir(parents: true)?
  let stems = assemble_release_lib.expected_stems(VERSION)
  let paths = write_assets(ctx, source, stems, COMMIT, support.repeated("a", 64))?
  let missing = paths[0]
  let rest = paths[1..paths.len()]
  let unexpected = source / "unexpected.tar.xz"
  unexpected.write("fixture")?
  var found = rest
  found += [unexpected]
  match assemble_release_lib.assemble(found, scratch / "release", VERSION, COMMIT, support.repeated("a", 64)) {
    Ok(_) => test.fail("missing and extra assets were accepted")
    Err(failure) => {
      let expected = f"asset set mismatch: missing {common.listed([missing.name()])}, unexpected {common.listed([unexpected.name()])}"
      assert failure.message == expected, failure.message
    }
  }
}

test reports_duplicate_asset_name { |ctx|
  let scratch = support.scratch(ctx, "assemble-dup")?
  let source = scratch / "artifacts"
  source.mkdir(parents: true)?
  let stems = assemble_release_lib.expected_stems(VERSION)
  let paths = write_assets(ctx, source, stems, COMMIT, support.repeated("a", 64))?
  var found = paths
  found += [paths[0]]
  match assemble_release_lib.assemble(found, scratch / "release", VERSION, COMMIT, support.repeated("a", 64)) {
    Ok(_) => test.fail("a duplicate asset was accepted")
    Err(failure) => assert failure.message == f"duplicate asset {paths[0].name()}", failure.message
  }
}

test rejects_archive_from_other_commit { |ctx|
  let scratch = support.scratch(ctx, "assemble-commit")?
  let source = scratch / "artifacts"
  source.mkdir(parents: true)?
  let stems = assemble_release_lib.expected_stems(VERSION)
  let wrong = support.repeated("d", 40)
  let paths = write_assets(ctx, source, stems, wrong, support.repeated("a", 64))?
  match assemble_release_lib.assemble(paths, scratch / "release", VERSION, COMMIT, support.repeated("a", 64)) {
    Ok(_) => test.fail("an archive from another commit was accepted")
    Err(failure) => {
      assert failure.message == f"{stems[0]}.tar.xz was built from {wrong}, not {COMMIT}", failure.message
    }
  }
}

test command_reports_manifest_for_other_lock { |ctx|
  let root = support.repo_root()?
  let scratch = support.scratch(ctx, "assemble-lock")?
  let source = scratch / "artifacts"
  source.mkdir(parents: true)?
  let stems = assemble_release_lib.expected_stems(VERSION)
  let wrong = support.repeated("b", 64)
  let _ = write_assets(ctx, source, stems, COMMIT, wrong)?
  let lock = repo_lock_sha()?
  let destination = scratch / "release"
  let result = support.run_cli(
    ctx,
    ".github/scripts/assemble_release.xsh",
    [source.display(), destination.display(), VERSION, COMMIT],
    root,
  )?
  assert result.code == 1, result.stderr
  assert result.stdout == "", result.stdout
  let expected = f"assemble failed: {stems[0]}.manifest.json: sources_lock_sha256 is \"{wrong}\", expected \"{lock}\"\n"
  assert result.stderr == expected, result.stderr
  assert !(destination.exists() ?? false), "destination was published"
}

test command_reports_non_object_manifest_without_publishing { |ctx|
  let root = support.repo_root()?
  let scratch = support.scratch(ctx, "assemble-nonobject")?
  let source = scratch / "artifacts"
  source.mkdir(parents: true)?
  let lock = repo_lock_sha()?
  let stems = assemble_release_lib.expected_stems(VERSION)
  let paths = write_assets(ctx, source, stems, COMMIT, lock)?
  var sidecar = paths[1]
  for path in paths {
    if path.name() == f"{stems[0]}.manifest.json" {
      sidecar = path
    }
  }
  sidecar.write("[]")?
  let destination = scratch / "release"
  let result = support.run_cli(
    ctx,
    ".github/scripts/assemble_release.xsh",
    [source.display(), destination.display(), VERSION, COMMIT],
    root,
  )?
  assert result.code == 1, result.stderr
  assert result.stdout == "", result.stdout
  assert result.stderr == f"assemble failed: {sidecar.name()}: invalid release manifest\n", result.stderr
  assert !(destination.exists() ?? false), "destination was published"
}

test leaves_existing_destination_intact { |ctx|
  let scratch = support.scratch(ctx, "assemble-existing")?
  let source = scratch / "artifacts"
  source.mkdir(parents: true)?
  let stems = assemble_release_lib.expected_stems(VERSION)
  let assets = write_assets(ctx, source, stems, COMMIT, support.repeated("a", 64))?
  let destination = scratch / "release"
  destination.mkdir(parents: true)?
  let sentinel = destination / "preexisting"
  sentinel.write("existing release")?
  match assemble_release_lib.assemble(assets, destination, VERSION, COMMIT, support.repeated("a", 64)) {
    Ok(_) => test.fail("packaging accepted an existing destination")
    Err(_) => {}
  }
  assert sentinel.read_text()? == "existing release", "sentinel changed"
  let entries = fs.children(destination)?.collect()
  assert entries.len() == 1 and entries[0].name == "preexisting", "destination gained files"
}

test archive_commit_rejects_invalid_manifest_fields { |ctx|
  let scratch = support.scratch(ctx, "archive-invalid")?
  let cases = [
    {text: "[]", message: "invalid archive manifest"},
    {text: "{\"producer\": []}", message: "invalid producer"},
    {text: "{\"producer\": {\"commit\": 42}}", message: "invalid commit"},
  ]
  var index = 0
  for item in cases {
    let directory = scratch / f"{index}"
    let tree = directory / "tree"
    let manifest = tree / ARCHIVE_MANIFEST
    manifest.parent().mkdir(parents: true)?
    manifest.write(item.text)?
    let archive = directory / "asset.tar.xz"
    let _ = release_assets.create_archive(tree, archive, mtime: 0, prefix: "asset")?
    match assemble_release_lib.archive_commit(archive) {
      Ok(_) => test.fail(f"{item.text}: invalid manifest was accepted")
      Err(failure) => assert item.message in failure.message, failure.message
    }
    index += 1
  }
}

test archive_commit_returns_none_for_absent_commit { |ctx|
  let scratch = support.scratch(ctx, "archive-absent")?
  let cases = ["{}", "{\"producer\": {}}", "{\"producer\": {\"commit\": null}}"]
  var index = 0
  for text in cases {
    let directory = scratch / f"{index}"
    let tree = directory / "tree"
    let manifest = tree / ARCHIVE_MANIFEST
    manifest.parent().mkdir(parents: true)?
    manifest.write(text)?
    let archive = directory / "asset.tar.xz"
    let _ = release_assets.create_archive(tree, archive, mtime: 0, prefix: "asset")?
    match assemble_release_lib.archive_commit(archive) {
      Ok(value) => assert value == null, f"{text}: expected no commit"
      Err(failure) => test.fail(failure.message)
    }
    index += 1
  }
}

test archive_commit_identifies_missing_or_non_file_manifest { |ctx|
  let scratch = support.scratch(ctx, "archive-member")?
  let missing_dir = scratch / "missing"
  let tree = missing_dir / "tree"
  let other = tree / "other.txt"
  other.parent().mkdir(parents: true)?
  other.write("fixture")?
  let missing_archive = missing_dir / "asset.tar.xz"
  let _ = release_assets.create_archive(tree, missing_archive, mtime: 0, prefix: "asset")?
  match assemble_release_lib.archive_commit(missing_archive) {
    Ok(_) => test.fail("missing manifest was accepted")
    Err(failure) => assert f"has no asset/{ARCHIVE_MANIFEST}" in failure.message, failure.message
  }
  let directory_dir = scratch / "directory"
  let dir_tree = directory_dir / "tree"
  let manifest_dir = dir_tree / ARCHIVE_MANIFEST
  manifest_dir.mkdir(parents: true)?
  let directory_archive = directory_dir / "asset.tar.xz"
  let _ = release_assets.create_archive(dir_tree, directory_archive, mtime: 0, prefix: "asset")?
  match assemble_release_lib.archive_commit(directory_archive) {
    Ok(_) => test.fail("directory manifest was accepted")
    Err(failure) => assert f"asset/{ARCHIVE_MANIFEST} is not a file" in failure.message, failure.message
  }
}

test archive_commit_rejects_non_xz_compression { |ctx|
  let scratch = support.scratch(ctx, "archive-gzip")?
  let tree = scratch / "tree"
  let manifest = tree / "asset" / ARCHIVE_MANIFEST
  manifest.parent().mkdir(parents: true)?
  manifest.write("{\"producer\": {\"commit\": \"cccccccccccccccccccccccccccccccccccccccc\"}}")?
  let archive = scratch / "asset.tar.xz"
  let plan = process.command_argv("tar", ["tar", "-czf", archive.display(), "-C", tree.display(), "asset"])
  let status = process.run(plan)?
  assert status.ok, "tar failed"
  match assemble_release_lib.archive_commit(archive) {
    Ok(_) => test.fail("a gzip-compressed archive was accepted")
    Err(_) => {}
  }
}

test names_match_build_naming { |ctx|
  for stem in assemble_release_lib.expected_stems(VERSION) {
    let parsed = qualify_lib.parse_archive_name(f"{stem}.tar.xz")?
    assert common.field_text(parsed, "version") == VERSION, stem
  }
}
