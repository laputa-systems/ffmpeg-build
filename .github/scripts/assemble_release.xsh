##! Assemble a release directory from collected FFmpeg artifacts.

use assemble_release_lib
use hashing

if args.len() != 4 {
  eprint "usage: assemble_release.xsh <artifacts-dir> <release-dir> <version> <commit>"
  exit 2
}

proc collect_assets(source: Path) -> Result[List[Path], Error] {
  let entries = fs.walk(source, gitignore: false, hidden: true)?.collect()
  var found: List[Path] = []
  for entry in entries {
    if entry.kind != "file" {
      continue
    }
    if entry.name.ends_with(assemble_release_lib.ARCHIVE_SUFFIX)
       or entry.name.ends_with(assemble_release_lib.MANIFEST_SUFFIX) {
      found += [entry.path]
    }
  }
  Ok(found |> sort-by { |path| path.display() } |> collect())
}

let source = Path(args[0])
let destination = Path(args[1])
let version = args[2]
let commit = args[3]
match collect_assets(source) {
  Ok(found) => {
    match hashing.sha256_file(Path("sources.lock.json")) {
      Ok(lock_sha256) => {
        match assemble_release_lib.assemble(found, destination, version, commit, lock_sha256) {
          Ok(assets) => {
            for asset in assets {
              print $asset
            }
            exit 0
          }
          Err(failure) => {
            eprint f"assemble failed: {failure.message}"
            exit 1
          }
        }
      }
      Err(failure) => {
        eprint f"assemble failed: {failure.message}"
        exit 1
      }
    }
  }
  Err(failure) => {
    eprint f"assemble failed: {failure.message}"
    exit 1
  }
}
