##! Source cache acquisition, extraction and profile source validation.

use common
use hashing
use locks
use process_lib
use source_lib
use support

proc source_input(name: Str, filename: Str, archive_root: Str, content: Bytes) -> Result[locks.Input, Error] {
  var extra: Map[Any] = {}
  extra = extra.set("filename", filename)
  extra = extra.set("archive_root", archive_root)
  var digest = ""
  var size = 0
  let working = fs.tempdir()?
  defer working.close()?
  let path = working.host_path()? / "fixture"
  path.write(content)?
  digest = hashing.sha256_file(path)?
  size = fs.stat(path)?.size
  Ok(locks.Input(
    name:, version: "v1", sha256: digest, urls: ["https://127.0.0.1:1/x"],
    size:, role: "source", target: null, license: null, purpose: null, extra:,
  ))
}

test profile_sources_are_validated { |ctx|
  let scratch = support.scratch(ctx, "fetch-errors")?
  let cache = scratch / "cache"
  let sources = source_lib.Sources(order: [], entries: [])
  let cases = [
    {text: "{\"profile\":\"fixture\"}", message: "profile fixture has no sources"},
    {text: "{\"profile\":\"fixture\",\"sources\":\"first\"}", message: "profile fixture has no sources"},
    {text: "{\"profile\":\"fixture\",\"sources\":[]}", message: "profile fixture has no sources"},
    {text: "{\"profile\":\"fixture\",\"sources\":[\"missing\"]}", message: "profile fixture references unknown source missing"},
  ]
  for item in cases {
    let profile = support.map_json(item.text)?
    match source_lib.fetch_profile_sources(profile, sources, cache) {
      Ok(_) => test.fail(f"{item.text}: accepted")
      Err(failure) => assert failure.message == item.message, failure.message
    }
  }
}

test warm_cache_returns_without_fetching { |ctx|
  let scratch = support.scratch(ctx, "fetch-warm")?
  let cache = scratch / "cache"
  cache.mkdir(parents: true)?
  let content = bytes.from_text("source fixture first")
  let input = source_input("first", "first-fixture.tar", "unpacked-first", content)?
  (cache / "first-fixture.tar").write(content)?
  let path = source_lib.fetch_source(input, cache)?
  assert path == cache / "first-fixture.tar", path.display()
  assert path.read_bytes()? == content, "cache changed"
}

test wrong_cache_digest_and_size_fail_and_preserve_cache { |ctx|
  let scratch = support.scratch(ctx, "fetch-wrong")?
  let cache = scratch / "cache"
  cache.mkdir(parents: true)?
  let content = bytes.from_text("source fixture first")
  let input = source_input("first", "first-fixture.tar", "unpacked-first", content)?
  let cases = [bytes.from_text("prior invalid bytes"), bytes.from_text("short")]
  for prior in cases {
    let cached = cache / "first-fixture.tar"
    cached.write(prior)?
    match source_lib.fetch_source(input, cache) {
      Ok(_) => test.fail("corrupt cache was accepted")
      Err(failure) => {
        assert "first: no URL served the pinned bytes" in failure.message, failure.message
      }
    }
    assert cached.read_bytes()? == prior, "failed fetch changed the cache"
  }
}

test fetches_in_profile_order_and_reports_each_source { |ctx|
  let scratch = support.scratch(ctx, "fetch-order")?
  let cache = scratch / "cache"
  cache.mkdir(parents: true)?
  let content = bytes.from_text("same fixture bytes")
  let probe = scratch / "probe"
  probe.write(content)?
  let digest = hashing.sha256_file(probe)?
  (cache / "second-fixture.tar").write(content)?
  (cache / "first-fixture.tar").write(content)?
  let script = support.scratch(ctx, "fetch-order-script")? / "fixture.xsh"
  let repo = support.repo_root()?
  for name in ["source_lib.xsh", "process_lib.xsh", "common.xsh"] {
    let link = script.parent() / name
    link.symlink(to: repo / "scripts" / name)?
  }
  let script_source = "use source_lib\nuse locks\nuse common\nlet cache = Path(args[0])\nvar entries: List[locks.Input] = []\nfor name in [\"second\", \"first\"] {\n  var extra: Map[Any] = {}\n  extra = extra.set(\"filename\", f\"{name}-fixture.tar\")\n  extra = extra.set(\"archive_root\", f\"unpacked-{name}\")\n  entries += [locks.Input(name:, version: \"v1\", sha256: args[1], urls: [\"https://127.0.0.1:1/x\"], size: null, role: \"source\", target: null, license: null, purpose: null, extra:)]\n}\nlet sources = source_lib.Sources(order: [\"second\", \"first\"], entries: entries)\nvar profile_map: Map[Any] = {}\nprofile_map = profile_map.set(\"profile\", \"fixture\")\nprofile_map = profile_map.set(\"sources\", [\"second\", \"first\"])\nsource_lib.fetch_profile_sources(profile_map, sources, cache)?\n"
  script.write(script_source)?
  let result = support.run_catalog(ctx, script, [cache.display(), digest], repo)?
  assert result.code == 0, result.stderr
  let expected = f"fetch second v1 sha256 {digest}\nfetch first v1 sha256 {digest}\n"
  assert result.stdout == expected, result.stdout
}

test extracts_declared_root_and_reports_missing_root { |ctx|
  let scratch = support.scratch(ctx, "extract")?
  let cache = scratch / "cache"
  cache.mkdir(parents: true)?
  let payload = scratch / "payload"
  let readme = payload / "unpacked-first/README"
  readme.parent().mkdir(parents: true)?
  readme.write("source fixture first")?
  let archive = cache / "first-fixture.tar"
  let plan = process.command_argv("tar", ["tar", "-cf", archive.display(), "-C", payload.display(), "unpacked-first"])
  let status = process.run(plan)?
  assert status.ok, "tar failed"
  let input = source_input("first", "first-fixture.tar", "unpacked-first", archive.read_bytes()?)? 
  let destination = scratch / "new/extract"
  let extracted = source_lib.extract_source(input, cache, destination)?
  assert extracted == destination / "unpacked-first", extracted.display()
  assert (extracted / "README").read_text()? == "source fixture first", "extracted bytes changed"
  var missing_extra: Map[Any] = {}
  missing_extra = missing_extra.set("filename", "first-fixture.tar")
  missing_extra = missing_extra.set("archive_root", "missing-root")
  let missing = locks.Input(
    name: "first", version: "v1", sha256: input.sha256, urls: input.urls, size: input.size,
    role: "source", target: null, license: null, purpose: null, extra: missing_extra,
  )
  match source_lib.extract_source(missing, cache, scratch / "ordinary-extraction") {
    Ok(_) => test.fail("missing archive root accepted")
    Err(failure) => assert failure.message == "archive first-fixture.tar did not contain missing-root", failure.message
  }
}
