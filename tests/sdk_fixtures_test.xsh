##! The native SDK corpus accepts only exact, provenance-bound media.

use sdk_fixtures_lib as sdk

const KEY = "1111111111111111111111111111111111111111111111111111111111111111"
const COMMIT = "2222222222222222222222222222222222222222"
const IMAGE = "sha256:3333333333333333333333333333333333333333333333333333333333333333"

proc staged(ctx: TestContext) -> Result[Path, Error] {
  let root = test.temp_dir(ctx)?
  let media = root / "media"
  media.mkdir()?
  (media / sdk.NAMES[0]).write("first video")?
  (media / sdk.NAMES[1]).write("second video")?
  sdk.seal(media, KEY, COMMIT, IMAGE, IMAGE)?
  root
}

# ZIP (two deliberately non-video byte strings and their valid receipt), generated
# once with zipfile. XSH can inspect and extract ZIPs without a host zip command.
const ZIP = """UEsDBBQAAAAIAAAAIQAyY/CnDQAAAAsAAAAOAAAAdmlkZW8taDI2NC5tcDRLyywqLlEoy0xJzQcAUEsDBBQAAAAI
AAAAIQBvrFm3DgAAAAwAAAANAAAAdmlkZW8tYXYxLm1wNCtOTc7PS1Eoy0xJzQcAUEsDBBQAAAAIAAAAIQAOqWCu
+gAAAGMCAAAUAAAAZml4dHVyZS1yZWNlaXB0Lmpzb261kd1qwzAMhV+l+LoZkf8S91XGKFIit6axM/LTdSt999nd
1Xo1KDsgJNDRdy50FXN35Ihit4HtRpz4M08CnpTIqG6MMSyFJv+ocrXgdOD71aW1e6urNZ3S+JGqIaT1UsV1HoqN
1jD0+xDxwMU7H1Eau1NPqpAPnHjCZZz+he7DwHNmvl5Fwninn0PPY3WUVr/Ed11Mc/gqGygP+ckuPsNKWaq9Rqe9
4sZb9rW0IA0763KxdL13oKm1Dhm1p16TZuauaxpQ4rbdPKbiGR5D5a/QHimDuW40dWQhkzl3B2TIgNKZbFpDIGtX
s3MGG6eoa2sCAz062Yjb2+0bUEsBAhQDFAAAAAgAAAAhADJj8KcNAAAACwAAAA4AAAAAAAAAAAAAAKSBAAAAAHZp
ZGVvLWgyNjQubXA0UEsBAhQDFAAAAAgAAAAhAG+sWbcOAAAADAAAAA0AAAAAAAAAAAAAAKSBOQAAAHZpZGVvLWF2
MS5tcDRQSwECFAMUAAAACAAAACEADqlgrvoAAABjAgAAFAAAAAAAAAAAAAAApIFyAAAAZml4dHVyZS1yZWNlaXB0
Lmpzb25QSwUGAAAAAAMAAwC5AAAAngEAAAAA"""

test restores_exact_media_with_expected_provenance { |ctx|
  let root = staged(ctx)?
  let zip = root / "corpus.zip"
  zip.write(ZIP.base64_decode()?)?
  sdk.restore(zip, root / "verified", KEY, COMMIT)?
  assert (root / "verified" / sdk.NAMES[0]).read_text()? == "first video"
  assert (root / "verified" / sdk.NAMES[1]).read_text()? == "second video"
}

test refuses_wrong_recipe_and_producer { |ctx|
  let root = staged(ctx)?
  assert sdk.verify(root / "media", IMAGE, COMMIT) is Err(_)
  assert sdk.verify(root / "media", KEY, KEY) is Err(_)
}

test refuses_same_size_substitution { |ctx|
  let root = staged(ctx)?
  (root / "media" / sdk.NAMES[0]).write("other video")?
  assert sdk.verify(root / "media", KEY, COMMIT) is Err(_)
}

test refuses_partial_extra_and_linked_media { |ctx|
  let root = staged(ctx)?
  let missing = root / "media" / sdk.NAMES[1]
  missing.remove()?
  assert sdk.verify(root / "media", KEY, COMMIT) is Err(_)
  missing.write("second video")?
  (root / "media" / "extra").write("not media")?
  assert sdk.seal(root / "media", KEY, COMMIT, IMAGE, IMAGE) is Err(_)
  (root / "media" / "extra").remove()?
  let media = root / "media" / sdk.NAMES[1]
  media.remove()?
  media.symlink(to: root / "media" / sdk.NAMES[0])?
  assert sdk.seal(root / "media", KEY, COMMIT, IMAGE, IMAGE) is Err(_)
}
