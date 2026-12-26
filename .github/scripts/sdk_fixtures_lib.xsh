##! Verify the bounded, data-only corpus for the native SDK CI gate.

use hashing

## The only media consumed by the SDK smoke test.
export const NAMES = ["video-h264.mp4", "video-av1.mp4"]

## The inventory file carried with the two media files.
export const RECEIPT = "fixture-receipt.json"

## The largest size admitted for either video or the artifact carrying both.
export const MAX_BYTES = 4 * 1024 * 1024

type Item = {name: Str, size: Int, sha256: Str}
type Receipt = {schema: Int, key: Str, commit: Str, target: Str,
  build_image: Str, generator_image: Str, files: List[Item]}

proc describe(directory: Path, name: Str) -> Result[Item, Error] {
  let path = directory / name
  let info = fs.stat(path, follow_symlinks: false)?
  let size = info.size ?? 0
  guard info.kind == "file" and size > 0 and size <= MAX_BYTES else {
    fail f"invalid fixture file: {name}"
  }
  {name: name, size: size, sha256: hashing.sha256_file(path)?}
}

proc checked_names(directory: Path) -> Result[Unit, Error] {
  let names = [entry.name for entry in fs.children(directory)?.collect()] |> sort()
  guard names == ([RECEIPT] + NAMES |> sort()) else { fail "unexpected fixture directory contents" }
}

pure image_id(value: Str) -> Bool { rx"^sha256:[0-9a-f]{64}$".matches(value) }

## Record exactly the staged media emitted by the already audited fixture producer.
export proc seal(directory: Path, key: Str, commit: Str, build: Str, generator: Str) -> Result[Unit, Error] {
  guard image_id(build) and image_id(generator) else { fail "invalid producer image IDs" }
  let receipt: Receipt = {schema: 1, key: key, commit: commit, target: "x86_64-unknown-linux-musl",
    build_image: build, generator_image: generator, files: [describe(directory, name)? for name in NAMES]}
  (directory / RECEIPT).write(json.encode(receipt)?)
  checked_names(directory)
}

## Extract regular files only, then bind every byte to the expected producer and recipe.
export proc restore(asset: Path, destination: Path, key: Str, commit: Str) -> Result[Unit, Error] {
  let members = archive.list(asset, .Zip)? |> collect()
  guard members.len() == 3 else { fail "unexpected fixture archive inventory" }
  var names: List[Str] = []
  for member in members {
    let name = member.path.display()
    let size = member.size ?? 0
    guard member.kind == .File and size > 0 and size <= MAX_BYTES and name in [RECEIPT, @NAMES] else {
      fail f"unexpected fixture member: {name}"
    }
    names += [name]
  }
  guard (names |> sort()) == ([RECEIPT] + NAMES |> sort()) else { fail "duplicate or missing fixture member" }
  let _ = archive.extract(asset, destination, .Zip, collision: .Refuse, links: .Refuse, special: .Refuse)?
  verify(destination, key, commit)
}

## Verify the bounded inventory and content of a staged media directory.
export proc verify(destination: Path, key: Str, commit: Str) -> Result[Unit, Error] {
  checked_names(destination)?
  let path = destination / RECEIPT
  let _ = describe(destination, RECEIPT)?
  let got = json.decode(path.read_text()?)?.require(Receipt)?
  guard got.schema == 1 and got.key == key and got.commit == commit
    and got.target == "x86_64-unknown-linux-musl" else { fail "fixture provenance mismatch" }
  guard image_id(got.build_image) and image_id(got.generator_image) else { fail "invalid producer image IDs" }
  let actual = [describe(destination, name)? for name in NAMES]
  guard got.files == actual else { fail "fixture size or hash mismatch" }
}
