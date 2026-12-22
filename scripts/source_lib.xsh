##! Source locks, profile admission, component policy and source fetching.

use common
use locks
use process_lib

## The validated sources lock in file order and with lookups.
export type Sources = {order: List[Str], entries: List[locks.Input]}

## A loaded profile document and its path.
export type ProfileFile = {profile: Map[Any], path: Path}

proc source_extra(input: locks.Input, key: Str) -> Result[Str, Error] {
  match input.extra.get(key) ?? null {
    value is Str if value != "" => Ok(value)
    else => fail f"source {input.name} lacks {key}"
  }
}

## Load `sources.lock.json` and require filename and archive_root on every source input.
export proc load_sources(root: Path) -> Result[Sources, Error] {
  let lock = match locks.load_sources(root / "sources.lock.json") {
    Ok(value) => value
    Err(failure) => { fail f"{failure.message}" }
  }
  var order: List[Str] = []
  for item in lock.inputs {
    order += [item.name]
    let is_source = (item.role ?? "") == "source"
    if is_source {
      let _ = source_extra(item, "filename")?
      let _ = source_extra(item, "archive_root")?
    }
  }
  Ok(Sources(order:, entries: lock.inputs))
}

## Find a source by name.
export proc find_source(sources: Sources, name: Str) -> Result[locks.Input, Error] {
  for item in sources.entries {
    if item.name == name {
      return Ok(item)
    }
  }
  fail f"no source {name}"
}

proc profile_source(sources: Sources, name: Str) -> Result[locks.Input, Error] {
  for item in sources.entries {
    if item.name == name {
      return Ok(item)
    }
  }
  fail f"missing source {name}"
}

## Fetch one locked source into the cache and return its cache path.
export proc fetch_source(input: locks.Input, cache: Path) -> Result[Path, Error] {
  let filename = source_extra(input, "filename")?
  print f"fetch {input.name} {input.version} sha256 {input.sha256}"
  let destination = cache / filename
  match locks.fetch_input(input, destination) {
    Ok(_) => {}
    Err(failure) => { fail f"{failure.message}" }
  }
  Ok(destination)
}

## Fetch every source listed by a profile, in profile order.
export proc fetch_profile_sources(profile: Map[Any], sources: Sources, cache: Path) -> Result[Unit, Error] {
  let name = common.field_text(profile, "profile")
  let names = match profile.get("sources") ?? null {
    items is List[Any] => common.strings(items)
    else => { fail f"profile {name} has no sources" }
  }
  if names.len() == 0 {
    fail f"profile {name} has no sources"
  }
  for source_name in names {
    let input = match profile_source(sources, source_name) {
      Ok(found) => found
      Err(_) => { fail f"profile {name} references unknown source {source_name}" }
    }
    let _ = fetch_source(input, cache)?
  }
  Ok(())
}

## Extract one cached source archive and return its declared root.
export proc extract_source(input: locks.Input, cache: Path, destination: Path) -> Result[Path, Error] {
  destination.mkdir(parents: true)?
  let filename = source_extra(input, "filename")?
  let archive_root = source_extra(input, "archive_root")?
  process_lib.run_command(["tar", "-xf", cache / filename, "-C", destination])?
  let root = destination / archive_root
  if !common.is_dir(root) {
    fail f"archive {filename} did not contain {archive_root}"
  }
  Ok(root)
}

## Test-only profile rules.
export pure profile_target_problems(profile: Map[Any]) -> List[Str] {
  let test_only = match profile.get("test_only") ?? null {
    flag is Bool => flag
    else => false
  }
  if !test_only {
    return []
  }
  var problems: List[Str] = []
  if common.field_text(profile, "artifact") != "tools" {
    problems += ["a test-only profile must use the tools artifact"]
  }
  var non_linux: List[Str] = []
  let scope = common.field_map(profile, "targets")
  for entry in scope {
    let target = entry.key
    let config = match entry.value {
      object is Map[Any] => object
      else => {
        var empty: Map[Any] = {}
        empty
      }
    }
    if common.field_text(config, "platform") != "linux" {
      non_linux += [target]
    }
  }
  non_linux = common.sorted_strings(non_linux)
  if non_linux.len() > 0 {
    problems += [f"a test-only profile builds only Linux targets, not {common.listed(non_linux)}"]
  }
  problems
}

## Load and validate one profile from the repository's `profiles/` directory.
export proc load_profile(root: Path, name: Str) -> Result[ProfileFile, Error] {
  let path = root / "profiles" / f"{name}.json"
  let raw = common.read_json(path)?
  let profile = match raw {
    object is Map[Any] => object
    else => { fail f"{path} must contain a profile object" }
  }
  if common.field_text(profile, "profile") != name {
    fail f"{path} does not declare profile {name}"
  }
  let artifact = common.field_text(profile, "artifact")
  if artifact not in ["sdk", "tools", "runtime"] {
    fail f"{path} artifact must be one of ('sdk', 'tools', 'runtime')"
  }
  let license_name = match profile.get("license") ?? null {
    value is Str => value
    else => ""
  }
  if !(license_name in ["gpl", "lgpl"]) {
    fail f"{path} license must be one of ['gpl', 'lgpl']"
  }
  let scope = match profile.get("targets") ?? null {
    object is Map[Any] if object.keys().len() > 0 => object
    else => { fail f"{path} has no target scope" }
  }
  for entry in scope {
    let target = entry.key
    if !(entry.value is Map[Any]) {
      fail f"{path} target {target} must contain an object"
    }
  }
  let problems = profile_target_problems(profile)
  if problems.len() > 0 {
    let separator = "; "
    fail f"{path}: {problems.join(separator: separator)}"
  }
  Ok(ProfileFile(profile:, path:))
}

## Read the target configuration of a profile, rejecting unknown or incomplete targets.
export proc target_config(profile: Map[Any], target: Str) -> Result[Map[Any], Error] {
  let scope = common.field_map(profile, "targets")
  if !(target in scope) {
    let profile_name = common.field_text(profile, "profile")
    fail f"target {target} is not in profile {profile_name}"
  }
  let config = common.field_map(scope, target)
  let platform_name = match config.get("platform") ?? null {
    value is Str if value != "" => value
    else => { fail f"target {target} lacks a platform" }
  }
  let _ = platform_name
  let architecture = match config.get("arch") ?? null {
    value is Str if value != "" => value
    else => { fail f"target {target} lacks an architecture" }
  }
  let _ = architecture
  Ok(config)
}

## Merge profile-level and target-level components, preserving list order.
export proc merged_components(profile: Map[Any], target: Str) -> Result[Map[Any], Error] {
  let target_values = target_config(profile, target)?
  var merged: Map[Any] = {}
  for layer in [common.field_map(profile, "components"), common.field_map(target_values, "components")] {
    for entry in layer {
      let category = entry.key
      if !(category in common.COMPONENT_CATEGORIES) {
        fail f"unknown component category {category}"
      }
      let names = match entry.value {
        items is List[Any] => items
        else => { fail f"component category {category} must be a list" }
      }
      var additions: List[Str] = []
      for item in names {
        match item {
          value is Str => { additions += [value] }
          else => {}
        }
      }
      let existing = common.field_strings(merged, category)
      merged = merged.set(category, existing + additions)
    }
  }
  var result: Map[Any] = {}
  for category in common.COMPONENT_CATEGORIES {
    if category in merged {
      let unique = common.dedupe(common.field_strings(merged, category))
      if unique.len() > 0 {
        result = result.set(category, unique)
      }
    }
  }
  Ok(result)
}

## The components a profile requests for one target, after alias and device policy.
export proc requested_components(profile: Map[Any], target: Str) -> Result[Map[Any], Error] {
  let merged = merged_components(profile, target)?
  let devices = common.field_strings(merged, "devices")
  if devices.len() > 0 {
    fail "producer profiles cannot request devices"
  }
  let indevs = common.field_strings(merged, "indevs")
  var disallowed: List[Str] = []
  for name in indevs {
    if !(name in common.ALLOWED_INDEVS) {
      disallowed += [name]
    }
  }
  disallowed = common.sorted_strings(common.dedupe(disallowed))
  if disallowed.len() > 0 {
    fail f"producer profiles may request only the ('lavfi',) input devices, not {common.listed(disallowed)}"
  }
  var requested: Map[Any] = {}
  var decoders = common.field_strings(merged, "decoders")
  if decoders.len() > 0 {
    requested = requested.set("decoders", decoders)
  }
  for category in common.COMPONENT_CATEGORIES {
    if category == "subtitle_decoders" {
      let subtitles = common.field_strings(merged, category)
      if subtitles.len() > 0 {
        let current = common.field_strings(requested, "decoders")
        decoders = current + subtitles
        requested = requested.set("decoders", decoders)
      }
    } else if category != "decoders" {
      let names = common.field_strings(merged, category)
      if names.len() > 0 {
        requested = requested.set(category, names)
      }
    }
  }
  if decoders.len() > 0 {
    requested = requested.set("decoders", common.dedupe(decoders))
  }
  Ok(requested)
}

## The FFmpeg configure component name for a profile component.
export pure configure_component(category: Str, name: Str) -> Str {
  if name == "mov_text" and category in ["decoders", "subtitle_decoders", "encoders"] {
    "movtext"
  } else {
    name
  }
}

## Resolved input devices outside the allowed set.
export pure device_problems(requested: Map[Any], resolved: Map[Any]) -> List[Str] {
  let allowed_requested = common.field_strings(requested, "indevs")
  let allowed_resolved = common.field_strings(resolved, "indevs")
  var problems: List[Str] = []
  for name in allowed_resolved {
    if !(name in allowed_requested) or !(name in common.ALLOWED_INDEVS) {
      problems += [name]
    }
  }
  common.sorted_strings(problems)
}

## Every incompatible resolved feature the audit reports for a component set.
export pure component_problems(requested: Map[Any], resolved: Map[Any]) -> List[Str] {
  var problems: List[Str] = []
  for category in ["encoders", "muxers", "devices", "outdevs"] {
    let names = common.sorted_strings(common.field_strings(resolved, category))
    if names.len() > 0 {
      problems += [f"{category} enabled: {common.listed(names)}"]
    }
  }
  for name in device_problems(requested, resolved) {
    problems += [f"input device enabled: {name}"]
  }
  var protocols: List[Str] = []
  for name in common.field_strings(resolved, "protocols") {
    if !(name in protocols) {
      protocols += [name]
    }
  }
  let allowed = common.field_strings(requested, "protocols")
  let extra = common.sorted_strings([name for name in protocols if !(name in allowed)])
  if extra.len() > 0 {
    problems += [f"protocols outside profile: {common.listed(extra)}"]
  }
  let network = common.sorted_strings([name for name in protocols if name in common.NETWORK_PROTOCOLS])
  if network.len() > 0 {
    problems += [f"network protocols enabled: {common.listed(network)}"]
  }
  for category in common.COMPONENT_CATEGORIES {
    let names = common.field_strings(requested, category)
    if names.len() == 0 {
      continue
    }
    let resolved_names = common.field_strings(resolved, category)
    var missing: List[Str] = []
    for name in names {
      let wanted = configure_component(category, name)
      if !(wanted in resolved_names) and !(wanted in missing) {
        missing += [wanted]
      }
    }
    missing = common.sorted_strings(missing)
    if missing.len() > 0 {
      problems += [f"missing {category}: {common.listed(missing)}"]
    }
  }
  problems
}
