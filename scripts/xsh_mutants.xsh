##! XSH mutation check: disable one refusal at a time and require a native test to fail.
##! ffmpeg-build profile-validation refusals in scripts/source_lib.xsh.
##!
##! Each row names a module under src/buildlib/xsh, a substring found on exactly
##! one refusal line, and the xsht test file that must catch the mutation.
##! The refusal line is commented out, the test runs, and the file is restored.
##! A mutation whose test still passes has survived and fails this script.
##! With BASE set, only rows whose module changed since BASE run.

proc changed(root: Path, base: Str, mod_file: Str) -> Bool {
if base == "" {
  return true
}
let ran = run.capture --text --timeout=30s git -C $root diff --name-only $base HEAD
if ! ran.status.ok {
  return true
}
return "scripts/" + mod_file in ran.stdout.split("\n")
}

cli main(...args: List[Str]) {
  let root = process.script_path()?.resolve()?.parent().parent()
  let module_dir = fp"{root}/scripts"
  let xsht = env.get_or("XSHT", f"sh {root}/bootstrap/xsht") ?? f"sh {root}/bootstrap/xsht"
  let base = env.get_or("BASE", "") ?? ""

  let table = [
  ["source_lib.xsh", "does not declare profile", "profile_test.xsh"],
  ["source_lib.xsh", "artifact must be sdk, tools or runtime", "profile_test.xsh"],
  ["source_lib.xsh", "license must be gpl or lgpl", "profile_test.xsh"],
  ["source_lib.xsh", "must contain an object", "profile_test.xsh"],
  ["source_lib.xsh", "is not in profile", "profile_test.xsh"],
                ]

  var survivors = []
  var killed = 0
  for row in table {
    let mod_file = row[0]
    let needle = row[1]
    let test_file = row[2]
    if ! changed(root, base, mod_file) {
      continue
    }
    let file_path = fp"{module_dir}/{mod_file}"
    let original = file_path.read_text()?
    var lines = original.split("\n")
    var hits = 0
    var at = -1
    for index, line in lines {
      if needle in line {
        hits += 1
        at = index
      }
    }
    if hits != 1 {
      survivors += [f"{mod_file}: needle matched {hits} lines: {needle}"]
      continue
    }
    var mutated = []
    for index, line in lines {
      if index == at {
        mutated += ["#" + line]
      } else {
        mutated += [line]
      }
    }
    file_path.write(mutated.join("\n"))
    var xsht_words = ""
      for word in xsht.split(" ") {
        xsht_words += shlex.quote(word) + " "
      }
      let ran = run.capture --text --timeout=300s sh -c f"cd {shlex.quote(f"{root}")} && {xsht_words}test tests/{test_file}"
    file_path.write(original)
    if ran.status.ok {
      survivors += [mod_file + ": survived disabling: " + needle]
    } else {
      killed += 1
      print (mod_file + ": killed: " + needle)
    }
  }
  print (f"killed={killed} survivors={survivors.len()}")
  if ! survivors.is_empty() {
    for survivor in survivors {
      print (survivor)
    }
    exit 1
  }

}
