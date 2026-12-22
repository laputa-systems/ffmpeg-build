##! Profile configuration, component policy and lock-contract tests.

use audit_lib
use build_lib
use common
use package_lib
use qualify_lib
use release_assets
use source_lib
use support

test profiles_declare_target_scope { |ctx|
  let root = support.repo_root()?
  for name in ["play-sdk", "tools", "runtime"] {
    let loaded = source_lib.load_profile(root, name)?
    let scope = common.field_map(loaded.profile, "targets")
    assert scope.keys().len() > 0, name
  }
}

test profiles_build_for_the_fleet_cpu_floor { |ctx|
  let root = support.repo_root()?
  let floors = [
    {platform: "linux", arch: "x86_64", baseline: "x86-64-v3 -madx -maes -mpclmul"},
    {platform: "linux", arch: "aarch64", baseline: "armv8-a+crypto"},
    {platform: "macos", arch: "aarch64", baseline: "apple-m1"},
  ]
  for name in ["play-sdk", "tools", "runtime", "fixtures"] {
    let loaded = source_lib.load_profile(root, name)?
    let scope = common.field_map(loaded.profile, "targets")
    for entry in scope {
      let config = common.field_map(scope, entry.key)
      let platform_name = common.field_text(config, "platform")
      let arch = common.field_text(config, "arch")
      var expected = ""
      for floor in floors {
        if floor.platform == platform_name and floor.arch == arch {
          expected = floor.baseline
        }
      }
      assert common.field_text(config, "cpu_baseline") == expected, f"{name}/{entry.key}"
    }
  }
}

test x86_floor_flags_reach_configure_and_audit_as_one_baseline { |ctx|
  let config = support.map_three(
    "platform", "linux", "arch", "x86_64", "cpu_baseline", "x86-64-v3 -madx -maes -mpclmul",
  )
  var profile: Map[Any] = {}
  profile = profile.set("profile", "play-sdk")
  profile = profile.set("artifact", "sdk")
  profile = profile.set("license", "lgpl")
  var components: Map[Any] = {}
  components = components.set("protocols", ["file"])
  profile = profile.set("components", components)
  var targets_map: Map[Any] = {}
  targets_map = targets_map.set("x86_64-unknown-linux-musl", config)
  profile = profile.set("targets", targets_map)
  let work = Path("/fixture/job")
  let arguments = build_lib.configure_args_for(profile, "x86_64-unknown-linux-musl", work, work / "deps", {})?
  let wanted = "--extra-cflags=-O2 -fPIC -march=x86-64-v3 -madx -maes -mpclmul -I../deps/include"
  assert wanted in arguments, arguments.join(separator: " ")
  let scratch = support.scratch(ctx, "x86-floor")?
  let config_h = scratch / "config.h"
  let cases = [
    {flags: "-O2 -fPIC -march=x86-64-v3 -madx -maes -mpclmul -I../deps/include", reached: true},
    {flags: "-O2 -fPIC -march=x86-64-v3 -I../deps/include", reached: false},
  ]
  config_h.write("#define ARCH_X86_64 1\n")?
  for item in cases {
    let audit = common.audit_new()
    let result = audit_lib.audit_linux_config(audit, config, scratch, f"CFLAGS={item.flags}\n")?
    assert result.results == [true, true, item.reached], f"{item.flags}"
  }
}

test profile_admission_reports_nonobjects_and_unreadable_files { |ctx|
  let repo = support.repo_root()?
  let root = support.scratch(ctx, "profile-admission")?
  let path = root / "profiles" / "tools.json"
  path.parent().mkdir(parents: true)?
  let valid_text = "{\"profile\":\"tools\",\"artifact\":\"tools\",\"license\":\"gpl\",\"description\":\"vidéo locale\",\"targets\":{\"x86_64-unknown-linux-musl\":{\"arch\":\"x86_64\",\"platform\":\"linux\"}}}"
  let valid = json.decode(valid_text)?.require(Map[Any])?
  let parsed = source_lib.load_profile(root, "tools")
  match parsed {
    Ok(_) => test.fail("missing profile was accepted")
    Err(_) => {}
  }
  let cases = [
    {text: "[]", message: "must contain a profile object"},
    {text: "null", message: "must contain a profile object"},
    {text: "{", message: "cannot read"},
    {text: "{\"profile\":\"tools\",\"artifact\":\"tools\",\"license\":[],\"targets\":{\"x86_64-unknown-linux-musl\":{}}}", message: "license must be gpl or lgpl"},
    {text: "{\"profile\":\"different\",\"artifact\":\"tools\",\"license\":\"gpl\",\"targets\":{\"x86_64-unknown-linux-musl\":{}}}", message: "does not declare profile tools"},
    {text: "{\"profile\":\"tools\",\"artifact\":\"unknown\",\"license\":\"gpl\",\"targets\":{\"x86_64-unknown-linux-musl\":{}}}", message: "artifact must be sdk, tools or runtime"},
    {text: "{\"profile\":\"tools\",\"artifact\":\"tools\",\"license\":\"gpl\",\"targets\":[]}", message: "has no target scope"},
    {text: "{\"profile\":\"tools\",\"artifact\":\"tools\",\"license\":\"gpl\",\"targets\":{}}", message: "has no target scope"},
    {text: "{\"profile\":\"tools\",\"artifact\":\"sdk\",\"license\":\"gpl\",\"test_only\":true,\"targets\":{\"aarch64-apple-darwin\":{\"arch\":\"aarch64\",\"platform\":\"macos\"}}}", message: "a test-only profile must use the tools artifact; a test-only profile builds only Linux targets"},
    {text: "{\"profile\":\"tools\",\"artifact\":\"tools\",\"license\":\"gpl\",\"targets\":{\"x86_64-unknown-linux-musl\":null}}", message: "target x86_64-unknown-linux-musl must contain an object"},
  ]
  for item in cases {
    path.write(item.text)?
    let result = source_lib.load_profile(root, "tools")
    match result {
      Ok(_) => test.fail(f"{item.text}: accepted")
      Err(failure) => assert item.message in failure.message, failure.message
    }
  }
  path.write(bytes.from_ints([255])?)?
  match source_lib.load_profile(root, "tools") {
    Ok(_) => test.fail("invalid UTF-8 profile accepted")
    Err(failure) => assert "cannot read" in failure.message, failure.message
  }
  path.write(valid_text)?
  let loaded = source_lib.load_profile(root, "tools")?
  assert loaded.profile == valid, "profile content changed"
  assert loaded.path == path, "profile path changed"
  let target = "x86_64-unknown-linux-musl"
  let config_value = source_lib.target_config(loaded.profile, target)?
  assert common.field_text(config_value, "arch") == "x86_64", "arch changed"
  match source_lib.target_config(loaded.profile, "unknown") {
    Ok(_) => test.fail("unknown target accepted")
    Err(failure) => assert failure.message == "target unknown is not in profile tools", failure.message
  }
  let scope = common.field_map(loaded.profile, "targets")
  for field in ["arch", "platform"] {
    var changed_config: Map[Any] = common.field_map(scope, target)
    changed_config = changed_config.set(field, 7)
    var changed_scope: Map[Any] = {}
    changed_scope = changed_scope.set(target, changed_config)
    var changed: Map[Any] = loaded.profile
    changed = changed.set("targets", changed_scope)
    match source_lib.target_config(changed, target) {
      Ok(_) => test.fail(f"{field}=7: accepted")
      Err(failure) => assert f"target {target} lacks" in failure.message, failure.message
    }
    changed_config = common.field_map(scope, target)
    changed_config = changed_config.set(field, "")
    changed_scope = {}
    changed_scope = changed_scope.set(target, changed_config)
    changed = loaded.profile
    changed = changed.set("targets", changed_scope)
    match source_lib.target_config(changed, target) {
      Ok(_) => test.fail(f"{field} empty: accepted")
      Err(failure) => assert f"target {target} lacks" in failure.message, failure.message
    }
  }
  let _ = repo
}

test play_sdk_macos_components { |ctx|
  let root = support.repo_root()?
  let loaded = source_lib.load_profile(root, "play-sdk")?
  let requested = source_lib.requested_components(loaded.profile, "aarch64-apple-darwin")?
  assert common.field_strings(requested, "protocols") == ["file"], "protocols"
  let decoders = common.field_strings(requested, "decoders")
  assert "libdav1d" in decoders, "decoders"
  let hwaccels = common.field_strings(requested, "hwaccels")
  assert "h264_videotoolbox" in hwaccels and "hevc_videotoolbox" in hwaccels, "hwaccels"
  assert !("encoders" in requested), "encoders requested"
  assert !("muxers" in requested), "muxers requested"
}

test source_pins_have_sha256_and_follow_the_lock_contract { |ctx|
  let root = support.repo_root()?
  let paths = common.paths(root)
  let raw = common.read_json(root / "sources.lock.json")?.require(Map[Any])?
  assert raw.get("schema_version")?.require(Int)? == 1, "schema_version"
  let inputs = raw.get("inputs")?.require(List[Any])?
  var names: List[Str] = []
  for item in inputs {
    let entry = item.require(Map[Any])?
    let name = common.field_text(entry, "name")
    names += [name]
    assert rx"^[0-9a-f]{64}$".matches(common.field_text(entry, "sha256")), name
    assert "url" in entry or "urls" in entry, name
  }
  assert names.len() == common.dedupe(names).len(), "duplicate input"
  let sources = source_lib.load_sources(root)?
  assert sources.order == names, "lock order changed"
  assert !("laputa-buildlib" in names), "the Python buildlib wheel is still pinned"
}

test source_lock_requires_package_fields_on_each_source { |ctx|
  let root = support.scratch(ctx, "lock-fields")?
  let lock = root / "sources.lock.json"
  lock.write("{")?
  match source_lib.load_sources(root) {
    Ok(_) => test.fail("invalid lock JSON was accepted")
    Err(failure) => assert "sources.lock.json" in failure.message, failure.message
  }
  for field in ["filename", "archive_root"] {
    for omit in [true, false] {
      var entry: Map[Any] = {}
      entry = entry.set("name", "ffmpeg")
      entry = entry.set("version", "9.0.2")
      entry = entry.set("url", "https://example.invalid/a")
      entry = entry.set("sha256", support.repeated("a", 64))
      entry = entry.set("role", "source")
      if field == "filename" {
        entry = entry.set("archive_root", "root")
        if !omit {
          entry = entry.set("filename", "")
        }
      } else {
        entry = entry.set("filename", "a.tar")
        if !omit {
          entry = entry.set("archive_root", "")
        }
      }
      var inputs: List[Any] = [entry]
      var document: Map[Any] = {}
      document = document.set("schema_version", 1)
      document = document.set("inputs", inputs)
      lock.write(json.encode(document)?)?
      match source_lib.load_sources(root) {
        Ok(_) => test.fail(f"{field} omit={omit} accepted")
        Err(failure) => assert failure.message == f"source ffmpeg lacks {field}", failure.message
      }
    }
  }
}

test mov_text_configure_alias { |ctx|
  assert source_lib.configure_component("decoders", "mov_text") == "movtext", "decoder alias"
  assert source_lib.configure_component("subtitle_decoders", "mov_text") == "movtext", "subtitle alias"
  assert source_lib.configure_component("encoders", "mov_text") == "movtext", "encoder alias"
  assert source_lib.configure_component("decoders", "h264") == "h264", "other component"
  let _ = ctx
}

test component_problems_and_auto_selected { |ctx|
  var requested: Map[Any] = {}
  requested = requested.set("decoders", ["h264"])
  requested = requested.set("protocols", ["file"])
  var resolved: Map[Any] = {}
  resolved = resolved.set("decoders", ["h263", "h264"])
  resolved = resolved.set("protocols", ["file", "http"])
  resolved = resolved.set("encoders", ["aac"])
  let problems = source_lib.component_problems(requested, resolved)
  assert [problem for problem in problems if "encoders" in problem].len() > 0, "encoders"
  assert [problem for problem in problems if "network protocols" in problem].len() > 0, "network"
  let selected = package_lib.auto_selected(requested, resolved)
  assert common.field_strings(selected, "decoders") == ["h263"], "auto selected"
  let expected = ["encoders enabled: aac", "protocols outside profile: http", "network protocols enabled: http"]
  assert problems == expected, problems.join(separator: "; ")
}

test host_cpu_flags_only_in_compile_variables { |ctx|
  let config_mak = "CFLAGS=-O2 -march=armv8-a+crypto\nNVCCFLAGS=--cuda-gpu-arch=sm_30 -m64\n"
  let none = audit_lib.host_cpu_flag_problems(config_mak, "aarch64")?
  assert none.len() == 0, none.join(separator: "; ")
  let avx = audit_lib.host_cpu_flag_problems("CFLAGS=-O2 -mavx2\n", "aarch64")?
  assert avx.len() == 1 and "x86 code-generation flag" in avx[0], avx.join(separator: "; ")
  let native = audit_lib.host_cpu_flag_problems("CFLAGS=-march=native\n", "x86_64")?
  assert native == ["host-specific -march/-mcpu/-mtune=native"], native.join(separator: "; ")
  let both = audit_lib.host_cpu_flag_problems("CFLAGS=-mcpu=native\nCXXFLAGS=-mavx2\n", "x86_64")?
  assert both == ["host-specific -march/-mcpu/-mtune=native"], both.join(separator: "; ")
}

test pc_declares_system_library { |ctx|
  let texts = ["Libs.private: -lva-drm -lva -lm\n"]
  assert audit_lib.pc_declares(texts, "libva")?, "libva"
  assert audit_lib.pc_declares(texts, "libva-drm")?, "libva-drm"
  assert !audit_lib.pc_declares(["Libs.private: -lva-drm\n"], "libva")?, "libva negative"
  let positive = [
    "Requires: libva >= 2", "Requires.private:libva,libdrm", "Libs: -L/opt/sdk:a -lva", "Libs.private:\t-lva -lm",
  ]
  let negative = [
    "Name: libva", "Requires: libva-drm", "Requires: alibva", "Requires: libva_extra",
    "Libs: -lva-drm", "Libs: X-lva", "Libs: -lva_extra",
  ]
  for declaration in positive {
    assert audit_lib.pc_declares(["Name: ignored", declaration], "libva")?, declaration
  }
  for declaration in negative {
    assert !audit_lib.pc_declares([declaration], "libva")?, declaration
  }
}

test gnu_stack_size { |ctx|
  let headers = "  Type           Offset   VirtAddr           PhysAddr           FileSiz  MemSiz   Flg Align\n  GNU_STACK      0x000000 0x0000000000000000 0x0000000000000000 0x000000 0x200000 RW  0x10\n"
  assert common.gnu_stack_size(headers)? == 2097152, "stack size"
  assert common.gnu_stack_size("  LOAD 0x0 0x0 0x0 0x10 0x10 R 0x1000\n")? == null, "absent stack"
  let _ = ctx
}

test parse_archive_name { |ctx|
  let parsed = qualify_lib.parse_archive_name("ffmpeg-play-sdk-9.0.2-x86_64-unknown-linux-musl.tar.xz")?
  assert common.field_text(parsed, "profile") == "play-sdk", "profile"
  assert common.field_text(parsed, "version") == "9.0.2", "version"
  assert common.field_text(parsed, "target") == "x86_64-unknown-linux-musl", "target"
  let second = qualify_lib.parse_archive_name("ffmpeg-tools-9.0.2-aarch64-apple-darwin.tar.xz")?
  assert common.field_text(second, "target") == "aarch64-apple-darwin", "target 2"
  let runtime = qualify_lib.parse_archive_name("ffmpeg-runtime-9.0.2-aarch64-unknown-linux-musl.tar.xz")?
  assert common.field_text(runtime, "profile") == "runtime", "runtime"
  for name in [
    "ffmpeg-9.0.2+20261104-aarch64-apple-darwin-tools.tar.gz",
    "ffmpeg-tools-9.0.2-aarch64-apple-darwin.tar.gz",
    "ffmpeg-9.0.2-aarch64-apple-darwin.tar.xz",
  ] {
    match qualify_lib.parse_archive_name(name) {
      Ok(_) => test.fail(f"{name}: accepted")
      Err(_) => {}
    }
  }
  let _ = ctx
}

test absolute_build_tree_marker { |ctx|
  assert qualify_lib.absolute_build_tree_marker(bytes.from_text("/home/runner/x/.work/build/a.c")), "absolute build"
  assert qualify_lib.absolute_build_tree_marker(bytes.from_text("/home/runner/x/.work/stage/a.c")), "absolute stage"
  assert !qualify_lib.absolute_build_tree_marker(bytes.from_text("./.work/build/a.c")), "relative build"
  let _ = ctx
}

test merges_profile_and_target_components_without_duplicates { |ctx|
  let target = "x86_64-unknown-linux-musl"
  var target_components: Map[Any] = {}
  target_components = target_components.set("subtitle_decoders", ["mov_text", "srt"])
  target_components = target_components.set("decoders", ["av1", "aac"])
  var config: Map[Any] = {}
  config = config.set("arch", "x86_64")
  config = config.set("platform", "linux")
  config = config.set("components", target_components)
  var targets_map: Map[Any] = {}
  targets_map = targets_map.set(target, config)
  var components: Map[Any] = {}
  components = components.set("decoders", ["av1", "mov_text"])
  components = components.set("filters", [])
  components = components.set("indevs", ["lavfi"])
  var profile: Map[Any] = {}
  profile = profile.set("profile", "runtime")
  profile = profile.set("components", components)
  profile = profile.set("targets", targets_map)
  let requested = source_lib.requested_components(profile, target)?
  assert common.field_strings(requested, "decoders") == ["av1", "mov_text", "aac", "srt"], "decoders"
  assert common.field_strings(requested, "indevs") == ["lavfi"], "indevs"
  assert requested.keys().len() == 2, "requested categories"
  var empty_profile: Map[Any] = {}
  empty_profile = empty_profile.set("profile", "sdk")
  var empty_config: Map[Any] = {}
  empty_config = empty_config.set("arch", "x86_64")
  empty_config = empty_config.set("platform", "linux")
  var empty_targets: Map[Any] = {}
  empty_targets = empty_targets.set(target, empty_config)
  empty_profile = empty_profile.set("targets", empty_targets)
  let none = source_lib.requested_components(empty_profile, target)?
  assert none.keys().len() == 0, "expected no components"
  let cases = [
    {components: "{\"unknown\":[\"av1\"]}", message: "unknown component category unknown"},
    {components: "{\"filters\":\"not a list\"}", message: "component category filters must be a list"},
    {components: "{\"devices\":[\"alsa\"]}", message: "producer profiles cannot request devices"},
    {components: "{\"indevs\":[\"alsa\"]}", message: "producer profiles may request only the lavfi input device, not alsa"},
  ]
  for item in cases {
    var changed: Map[Any] = profile
    changed = changed.set("components", json.decode(item.components)?.require(Map[Any])?)
    match source_lib.requested_components(changed, target) {
      Ok(_) => test.fail(f"{item.components}: accepted")
      Err(failure) => assert failure.message == item.message, failure.message
    }
  }
}

test license_policy_reports_each_incompatible_setting { |ctx|
  let config = "CONFIG_GPL=yes\nCONFIG_NONFREE=yes\nCONFIG_VERSION3=yes\n"
  assert audit_lib.license_problems("lgpl", config) == [
    "CONFIG_NONFREE=yes", "CONFIG_VERSION3=yes", "CONFIG_GPL is yes for a lgpl profile",
  ], "lgpl"
  assert audit_lib.license_problems("gpl", "CONFIG_GPL=no\nCONFIG_NONFREE=no\n") == [
    "CONFIG_GPL is off for a gpl profile",
  ], "gpl off"
  assert audit_lib.license_problems("gpl", "CONFIG_GPL=yes\n") == [], "gpl yes"
  assert audit_lib.license_problems("lgpl", "IGNORED_CONFIG_GPL=yes\nCONFIG_VERSION3=no\n") == [], "ignored"
  assert audit_lib.license_problems("gpl", "CONFIG_GPL=yes\nCONFIG_NONFREE=yes\nCONFIG_VERSION3=yes\n") == [
    "CONFIG_NONFREE=yes", "CONFIG_VERSION3=yes",
  ], "gpl nonfree"
}

test audits_linux_compiler_flags_and_architecture_independently { |ctx|
  let scratch = support.scratch(ctx, "audit-linux-config")?
  let path = scratch / "config.h"
  let config = support.map_two("arch", "aarch64", "cpu_baseline", "armv8-a+crypto")
  path.write("#define ARCH_AARCH64 1\n")?
  let first = audit_lib.audit_linux_config(common.audit_new(), config, scratch, "CFLAGS=-march=armv8-a+crypto\nUNRELATED=-march=native\n")?
  assert first.results == [true, true, true], "first audit"
  path.write("#define ARCH_X86_64 1\n")?
  let second = audit_lib.audit_linux_config(common.audit_new(), config, scratch, "CFLAGS=-mcpu=native -m64 -mavx2 -march=armv8-a\n")?
  assert second.results == [false, false, false], "second audit"
}

test native_object_kind_and_macos_loader_parsing { |ctx|
  let cases = [
    {config: support.map_two("platform", "macos", "arch", "aarch64"), valid: "file: Mach-O 64-bit arm64 object", wrong: "file: ELF aarch64"},
    {config: support.map_two("platform", "linux", "arch", "aarch64"), valid: "file: ELF 64-bit object, ARM aarch64", wrong: "file: ELF x86-64"},
    {config: support.map_two("platform", "linux", "arch", "x86_64"), valid: "file: ELF 64-bit object, x86-64", wrong: "file: Mach-O 64-bit x86_64 object"},
  ]
  for item in cases {
    assert audit_lib.object_kind_problem(item.config, item.valid) == null, item.valid
    assert audit_lib.object_kind_problem(item.config, item.wrong) == item.wrong, item.wrong
    assert audit_lib.object_kind_problem(item.config, "file: LLVM IR BITCODE") == "LTO bitcode", "bitcode"
  }
  let scratch = support.scratch(ctx, "macos-otool")?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let otool = bin / "otool"
  let output = "/stage/bin/ffmpeg:\n\t/System/Library/Frameworks/Media Support.framework/Media Support (compatibility version 1.0.0)\n  \n\t@rpath/libavcodec.63.dylib (compatibility version 63.0.0)\n"
  support.write_text(otool, f"#!/bin/sh\nprintf '{output}'\n")?
  otool.chmod(0o755)?
  let current_path = env.get_or("PATH", "")?
  let path_env = f"{bin.display()}:{current_path}"
  let binary = Path("/stage/bin/ffmpeg")
  let libraries = env ({PATH: path_env}) {
    audit_lib.macos_linked_libraries(binary)?
  }?
  assert libraries == [
    "/System/Library/Frameworks/Media Support.framework/Media Support", "@rpath/libavcodec.63.dylib",
  ], libraries.join(separator: ", ")
}

test runtime_profile_is_exactly_the_union_of_tools_and_play_sdk { |ctx|
  let root = support.repo_root()?
  let runtime = source_lib.load_profile(root, "runtime")?.profile
  let tools = source_lib.load_profile(root, "tools")?.profile
  let sdk = source_lib.load_profile(root, "play-sdk")?.profile
  let targets_map = common.field_map(runtime, "targets")
  for entry in targets_map {
    let target = entry.key
    var union: Map[Any] = {}
    for profile in [tools, sdk] {
      let requested = source_lib.requested_components(profile, target)?
      for category in common.COMPONENT_CATEGORIES {
        let names = common.field_strings(requested, category)
        if names.len() > 0 {
          let existing = common.field_strings(union, category)
          union = union.set(category, common.dedupe(existing + names))
        }
      }
    }
    let runtime_requested = source_lib.requested_components(runtime, target)?
    for category in common.COMPONENT_CATEGORIES {
      let left = common.sorted_strings(common.field_strings(runtime_requested, category))
      let right = common.sorted_strings(common.field_strings(union, category))
      assert left == right, f"{target}/{category}"
    }
    let flags = common.field_strings(source_lib.target_config(runtime, target)?, "configure_flags")
    let tools_flags = common.field_strings(source_lib.target_config(tools, target)?, "configure_flags")
    let sdk_flags = common.field_strings(source_lib.target_config(sdk, target)?, "configure_flags")
    assert common.sorted_strings(common.dedupe(flags)) == common.sorted_strings(common.dedupe(tools_flags + sdk_flags)), f"{target} flags"
    let config = source_lib.target_config(runtime, target)?
    for key in ["frameworks", "system_libraries"] {
      let wanted = common.field_strings(source_lib.target_config(tools, target)?, key)
        + common.field_strings(source_lib.target_config(sdk, target)?, key)
      var wanted_unique = common.dedupe(wanted)
      if key == "system_libraries" and common.field_text(config, "platform") == "linux" {
        wanted_unique = [name for name in wanted_unique if name != "libva" and name != "libva-drm"]
      }
      assert common.sorted_strings(common.field_strings(config, key))
        == common.sorted_strings(wanted_unique), f"{target}/{key}"
    }
  }
}

test runtime_keeps_network_devices_and_ffplay_out { |ctx|
  let root = support.repo_root()?
  let runtime_profile = source_lib.load_profile(root, "runtime")?.profile
  let targets_map = common.field_map(runtime_profile, "targets")
  for entry in targets_map {
    let target = entry.key
    let requested = source_lib.requested_components(runtime_profile, target)?
    let protocols = common.field_strings(requested, "protocols")
    assert [name for name in protocols if name in common.NETWORK_PROTOCOLS].len() == 0, target
    assert !("devices" in requested), target
    let args = build_lib.configure_args_for(
      runtime_profile, target, Path(".work/build/b"), Path(".work/build/b/deps"), {sysroot: "/sdk"},
    )?
    for flag in ["--disable-network", "--enable-shared", "--disable-static", "--enable-gpl"] {
      assert flag in args, f"{target} missing {flag}"
    }
    assert "--enable-avdevice" in args and !("--disable-avdevice" in args), target
    let disable_everything = support.index_of(args, "--disable-everything")
    let lavfi = support.index_of(args, "--enable-indev=lavfi")
    assert disable_everything >= 0 and lavfi > disable_everything, target
    let device_args = [arg for arg in args if arg.starts_with("--enable-indev") or arg.starts_with("--enable-outdev")]
    assert device_args == ["--enable-indev=lavfi"], free_devices(target, device_args)
    assert !("--enable-static" in args), target
    assert !("--enable-ffplay" in args), target
    assert "--pkg-config-flags=--static" in args, target
    assert "--enable-ffmpeg" in args and "--enable-ffprobe" in args, target
  }
}

proc free_devices(label: Str, values: List[Str]) -> Str {
  let joined = values.join(separator: " ")
  f"{label}: {joined}"
}

test linux_runtime_search_paths_come_from_response_files { |ctx|
  let root = support.repo_root()?
  let runtime_profile = source_lib.load_profile(root, "runtime")?.profile
  let args = build_lib.configure_args_for(
    runtime_profile, "x86_64-unknown-linux-musl", Path(".work/build/b"), Path(".work/build/b/deps"), {},
  )?
  let exe = [arg for arg in args if arg.starts_with("--extra-ldexeflags=")][0]
  let so = [arg for arg in args if arg.starts_with("--extra-ldsoflags=")][0]
  assert "-Wl,@../ld-program.rsp" in exe, exe
  assert "-Wl,@../ld-library.rsp" in so, so
  for flags in [exe, so] {
    assert "-Wl,-z,stack-size=2097152" in flags, flags
    assert !("$" in flags), flags
    assert !("-static-pie" in flags), flags
  }
  let root_text = root.display()
  let absolute = [arg for arg in args if root_text in arg]
  assert absolute.len() == 0, "absolute root in args"
  let response = common.linker_response("$ORIGIN/../lib")
  assert response.fields() == ["--enable-new-dtags", "-rpath", "$ORIGIN/../lib"], response
}

test macos_runtime_uses_rpath_install_names { |ctx|
  let root = support.repo_root()?
  let runtime_profile = source_lib.load_profile(root, "runtime")?.profile
  let args = build_lib.configure_args_for(
    runtime_profile, "aarch64-apple-darwin", Path(".work/build/b"), Path(".work/build/b/deps"), {sysroot: "/sdk"},
  )?
  assert "--install-name-dir=@rpath" in args, "install-name-dir"
  assert "--extra-ldexeflags=-Wl,-rpath,@loader_path/../lib" in args, "exe rpath"
  assert "--extra-ldsoflags=-Wl,-rpath,@loader_path" in args, "so rpath"
}

test profile_licenses_and_notices { |ctx|
  let root = support.repo_root()?
  let expected = [["play-sdk", "lgpl"], ["tools", "gpl"], ["runtime", "gpl"], ["fixtures", "gpl"]]
  for pair in expected {
    let profile = source_lib.load_profile(root, pair[0])?.profile
    assert common.field_text(profile, "license") == pair[1], pair[0]
  }
  let gpl = common.FFMPEG_LICENSES.get("gpl") ?? common.LicenseSpec(configure_flags: [], ffmpeg_license: "", ffmpeg_files: [])
  let lgpl = common.FFMPEG_LICENSES.get("lgpl") ?? gpl
  assert gpl.ffmpeg_license == "GPL version 2 or later", "gpl license"
  assert lgpl.ffmpeg_license == "LGPL version 2.1 or later", "lgpl license"
  let tools = source_lib.load_profile(root, "tools")?.profile
  let sdk = source_lib.load_profile(root, "play-sdk")?.profile
  let tools_notices = package_lib.notice_paths(tools)
  let sdk_notices = package_lib.notice_paths(sdk)
  assert "share/licenses/ffmpeg/COPYING.GPLv2" in tools_notices, "tools GPL text"
  assert !("share/licenses/ffmpeg/COPYING.GPLv2" in sdk_notices), "sdk GPL text"
  assert "share/licenses/ffmpeg/COPYING.LGPLv2.1" in sdk_notices, "sdk LGPL text"
}

test play_sdk_stays_lgpl_without_devices { |ctx|
  let root = support.repo_root()?
  let sdk = source_lib.load_profile(root, "play-sdk")?.profile
  for entry in common.field_map(sdk, "targets") {
    let target = entry.key
    let args = build_lib.configure_args_for(
      sdk, target, Path(".work/build/b"), Path(".work/build/b/deps"), {sysroot: "/sdk"},
    )?
    assert "--disable-avdevice" in args, target
    assert !("--enable-gpl" in args), target
    let indevs = [arg for arg in args if arg.starts_with("--enable-indev")]
    assert indevs.len() == 0, target
  }
}

test tools_requests_lavfi_as_an_input_device { |ctx|
  let root = support.repo_root()?
  let tools = source_lib.load_profile(root, "tools")?.profile
  let requested = source_lib.requested_components(tools, "x86_64-unknown-linux-musl")?
  assert common.field_strings(requested, "indevs") == ["lavfi"], "indevs"
  assert !("lavfi" in common.field_strings(requested, "demuxers")), "lavfi demuxer"
}

test only_lavfi_input_device_may_be_requested { |ctx|
  var components: Map[Any] = {}
  components = components.set("indevs", ["lavfi", "v4l2"])
  var config: Map[Any] = {}
  config = config.set("platform", "linux")
  config = config.set("arch", "x86_64")
  var targets_map: Map[Any] = {}
  targets_map = targets_map.set("t", config)
  var profile: Map[Any] = {}
  profile = profile.set("profile", "x")
  profile = profile.set("components", components)
  profile = profile.set("targets", targets_map)
  match source_lib.requested_components(profile, "t") {
    Ok(_) => test.fail("unsupported input device was accepted")
    Err(_) => {}
  }
}

test device_problems_reports_each_incompatible_device { |ctx|
  var requested: Map[Any] = {}
  requested = requested.set("indevs", ["lavfi"])
  var resolved: Map[Any] = {}
  resolved = resolved.set("indevs", ["lavfi"])
  assert source_lib.device_problems(requested, resolved).len() == 0, "allowed"
  var bad: Map[Any] = {}
  bad = bad.set("indevs", ["lavfi", "v4l2"])
  assert source_lib.device_problems(requested, bad) == ["v4l2"], "v4l2"
  assert source_lib.device_problems({}, resolved) == ["lavfi"], "unrequested lavfi"
  let problems = source_lib.component_problems(requested, {indevs: ["lavfi"], outdevs: ["sdl2"]})
  assert problems == ["outdevs enabled: sdl2"], problems.join(separator: "; ")
}

test fixtures_profile_is_gpl_test_only_tools { |ctx|
  let root = support.repo_root()?
  let profile = source_lib.load_profile(root, "fixtures")?.profile
  assert common.field_text(profile, "license") == "gpl", "license"
  assert common.field_text(profile, "artifact") == "tools", "artifact"
  assert common.map_value(profile, "test_only", false) == true, "test_only"
  let sources = common.field_strings(profile, "sources")
  for source in ["zlib", "x264", "x265", "svtav1", "vpx", "lame", "opus"] {
    assert source in sources, source
  }
  assert common.field_map(profile, "targets").keys() == ["aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"], "targets"
  assert source_lib.profile_target_problems(profile).len() == 0, "problems"
  match build_lib.configure_args_for(profile, "aarch64-apple-darwin", Path(".work/build/b"), Path(".work/build/b/deps"), {}) {
    Ok(_) => test.fail("fixtures built for darwin")
    Err(_) => {}
  }
  let args = build_lib.configure_args_for(profile, "x86_64-unknown-linux-musl", Path(".work/build/b"), Path(".work/build/b/deps"), {})?
  for flag in [
    "--enable-libx264", "--enable-libx265", "--enable-libsvtav1", "--enable-libvpx", "--enable-libmp3lame",
    "--enable-libopus", "--enable-gpl", "--enable-indev=lavfi", "--disable-network",
  ] {
    assert flag in args, flag
  }
  assert !("--enable-libdav1d" in args), "libdav1d"
  assert !("--enable-shared" in args), "shared"
  assert "--disable-shared" in args, "static"
  let notices = package_lib.notice_paths(profile)
  for relative in [
    "share/licenses/ffmpeg/COPYING.GPLv2", "share/licenses/zlib/LICENSE", "share/licenses/x264/COPYING",
    "share/licenses/x265/COPYING", "share/licenses/svtav1/LICENSE.md", "share/licenses/vpx/LICENSE",
    "share/licenses/lame/COPYING", "share/licenses/opus/COPYING",
  ] {
    assert relative in notices, relative
  }
  assert release_assets.archive_name("ffmpeg-fixtures", "9.0.2", "x86_64-unknown-linux-musl")?
    == "ffmpeg-fixtures-9.0.2-x86_64-unknown-linux-musl.tar.xz", "archive name"
}

test test_only_profile_rules { |ctx|
  var macos: Map[Any] = {}
  macos = macos.set("test_only", true)
  macos = macos.set("artifact", "tools")
  var macos_targets: Map[Any] = {}
  var macos_config: Map[Any] = {}
  macos_config = macos_config.set("platform", "macos")
  macos_targets = macos_targets.set("aarch64-apple-darwin", macos_config)
  macos = macos.set("targets", macos_targets)
  assert source_lib.profile_target_problems(macos) == ["a test-only profile builds only Linux targets, not aarch64-apple-darwin"], "macos"
  var runtime_profile: Map[Any] = {}
  runtime_profile = runtime_profile.set("test_only", true)
  runtime_profile = runtime_profile.set("artifact", "runtime")
  var linux_targets: Map[Any] = {}
  var linux_config: Map[Any] = {}
  linux_config = linux_config.set("platform", "linux")
  linux_targets = linux_targets.set("x86_64-unknown-linux-musl", linux_config)
  runtime_profile = runtime_profile.set("targets", linux_targets)
  assert source_lib.profile_target_problems(runtime_profile) == ["a test-only profile must use the tools artifact"], "runtime"
  var normal: Map[Any] = {}
  normal = normal.set("test_only", false)
  normal = normal.set("artifact", "runtime")
  normal = normal.set("targets", macos_targets)
  assert source_lib.profile_target_problems(normal).len() == 0, "normal"
}
