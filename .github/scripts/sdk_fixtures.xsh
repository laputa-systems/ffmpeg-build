##! Seal and restore the exact data-only native SDK fixture corpus.

use sdk_fixtures_lib

proc main(...arguments: List[Str]) -> Result[Unit, Error] {
  match arguments {
    ["seal", dir, key, commit, build, generator] => sdk_fixtures_lib.seal(Path(dir), key, commit, build, generator)
    ["restore", archive, dir, key, commit] => sdk_fixtures_lib.restore(Path(archive), Path(dir), key, commit)
    else => fail "expected seal DIRECTORY KEY COMMIT BUILD_IMAGE GENERATOR_IMAGE, or restore ARCHIVE DIRECTORY KEY COMMIT"
  }
}
