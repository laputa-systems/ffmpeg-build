##! Configure arguments, toolchain inputs and dependency build commands.

use build_lib
use common
use hashing
use locks
use package_lib
use process_lib
use source_lib
use support
use targets

proc add_mapping(map: Map[Any], key: Str, value: Any) -> Map[Any] {
  map.set(key, value)
}
type FingerprintSource = {path: Path, content: Str}

proc tool_environment(bin: Path) -> Result[Map[Bytes], Error] {
  let current = process_lib.current_environment()?
  let path_value = env.get_or("PATH", "")?
  Ok(process_lib.environment_set(current, "PATH", f"{bin.display()}:{path_value}"))
}

test linux_tools_configure_handoff_uses_relative_dependency_paths { |ctx|
  var profile: Map[Any] = {}
  profile = profile.set("profile", "tools")
  profile = profile.set("artifact", "tools")
  profile = profile.set("license", "gpl")
  profile = profile.set("components", support.map_json(r"""{"decoders":["mov_text"],"protocols":["file"],"indevs":["lavfi"]}""")?)
  profile = profile.set("targets", support.map_json(r"""{"aarch64-unknown-linux-musl":{"platform":"linux","arch":"aarch64","cpu_baseline":"armv8-a+crypto","cc":"compiler-fixture","external_libraries":["x264","dav1d"],"configure_flags":["--disable-debug"]}}""")?)
  let work = Path("/fixture/job")
  let arguments = build_lib.configure_args_for(profile, "aarch64-unknown-linux-musl", work, work / "deps", {})?
  let expected = [
    "--prefix=/opt/ffmpeg-build", "--disable-shared", "--enable-static",
    "--disable-programs", "--enable-ffmpeg", "--enable-ffprobe", "--pkg-config-flags=--static",
    "--disable-doc", "--disable-network", "--enable-avdevice", "--enable-gpl",
    "--disable-autodetect", "--disable-everything", "--enable-libx264", "--enable-libdav1d",
    "--enable-zlib", "--enable-pic", "--cc=compiler-fixture", "--arch=aarch64",
    "--extra-cflags=-O2 -fPIC -march=armv8-a+crypto -I../deps/include", "--extra-ldflags=-L../deps/lib",
    "--extra-ldexeflags=-static-pie -Wl,-z,stack-size=2097152", "--disable-debug",
    "--enable-decoder=movtext", "--enable-protocol=file", "--enable-indev=lavfi",
  ]
  assert arguments == expected, arguments.join(separator: " ")
  let _ = ctx
}

test macos_sdk_and_runtime_use_selected_sysroot_and_deployment_target { |ctx|
  let triple = "aarch64-apple-darwin"
  let config = support.map_json(r"""{"platform":"macos","arch":"aarch64","deployment_target":"16.0"}""")?
  let work = Path("/fixture/job")
  let dependencies = Path("/fixture/prefix")
  let toolchain = support.map_json(r"""{"sysroot":"/sdk"}""")?
  for item in [
    {artifact: "sdk", linkage: ["--disable-shared", "--enable-static"], extra: []},
    {artifact: "runtime", linkage: ["--enable-shared", "--disable-static"], extra: ["--enable-ffmpeg", "--enable-ffprobe", "--pkg-config-flags=--static"]},
  ] {
    var profile: Map[Any] = {}
    profile = profile.set("profile", item.artifact)
    profile = profile.set("artifact", item.artifact)
    profile = profile.set("license", "lgpl")
    profile = profile.set("components", support.map_json(r"""{"protocols":["file"]}""")?)
    var targets_map: Map[Any] = {}
    targets_map = targets_map.set(triple, config)
    profile = profile.set("targets", targets_map)
    let loader = if item.artifact == "runtime" {
      ["--install-name-dir=@rpath", "--extra-ldexeflags=-Wl,-rpath,@loader_path/../lib", "--extra-ldsoflags=-Wl,-rpath,@loader_path"]
    } else {
      []
    }
    let arguments = build_lib.configure_args_for(profile, triple, work, dependencies, toolchain)?
    var expected: List[Str] = [
      "--prefix=/opt/ffmpeg-build", @item.linkage, "--disable-programs", @item.extra,
      "--disable-doc", "--disable-network", "--disable-avdevice", "--disable-autodetect",
      "--disable-everything", "--enable-zlib", "--enable-pic", "--cc=cc", "--sysroot=/sdk",
      "--extra-cflags=-O2 -fPIC -mmacosx-version-min=16.0 -I../../prefix/include",
      "--extra-ldflags=-mmacosx-version-min=16.0 -L../../prefix/lib", @loader, "--enable-protocol=file",
    ]
    let joined_args = arguments.join(separator: " ")
    assert arguments == expected, f"{item.artifact}: {joined_args}"
  }
  var changed_config = config
  changed_config = changed_config.set("deployment_target", null)
  var broken_profile: Map[Any] = {}
  broken_profile = broken_profile.set("profile", "runtime")
  broken_profile = broken_profile.set("artifact", "runtime")
  broken_profile = broken_profile.set("license", "lgpl")
  broken_profile = broken_profile.set("components", support.map_json(r"""{"protocols":["file"]}""")?)
  var broken_targets: Map[Any] = {}
  broken_targets = broken_targets.set(triple, changed_config)
  broken_profile = broken_profile.set("targets", broken_targets)
  match build_lib.configure_args_for(broken_profile, triple, work, dependencies, toolchain) {
    Ok(_) => test.fail("missing deployment target was accepted")
    Err(failure) => assert failure.message == f"macOS target {triple} lacks deployment_target", failure.message
  }
}

test configure_metadata_reads_first_configuration_value { |ctx|
  let work = support.scratch(ctx, "config-mak")?
  let path = work / "ffbuild" / "config.mak"
  path.parent().mkdir(parents: true)?
  path.mkdir()?
  match package_lib.parse_config_mak(work) {
    Ok(_) => test.fail("directory config.mak was accepted")
    Err(failure) => assert failure.message == f"missing {path}", failure.message
  }
  path.remove()?
  let config = "NOT_FFMPEG_CONFIGURATION=decoy\nFFMPEG_CONFIGURATION=--prefix=/fixture --enable-libdav1d\nFFMPEG_CONFIGURATION=second-value\n"
  path.write(config)?
  assert package_lib.parse_config_mak(work)? == config, "config.mak changed"
  assert package_lib.parse_configuration(config) == "--prefix=/fixture --enable-libdav1d", "effective configure"
  assert package_lib.parse_configuration("SOMETHING=else\n") == "", "absent configure"
}

test component_header_accepts_every_enabled_category { |ctx|
  let work = support.scratch(ctx, "components")?
  let path = work / "config_components.h"
  match package_lib.parse_components(work) {
    Ok(_) => test.fail("missing header was accepted")
    Err(failure) => assert failure.message == f"missing {path}", failure.message
  }
  path.write(
    "#define OTHER_OPTION 1\n#define CONFIG_Z_ALT_DECODER 1\n#define CONFIG_A_DECODER 1\n"
    + "#define CONFIG_Z_ALT_DECODER 1\n#define CONFIG_MATROSKA_DEMUXER 1\n#define CONFIG_AV1_PARSER 1\n"
    + "#define CONFIG_NULL_BSF 1\n#define CONFIG_SCALE_FILTER 1\n#define CONFIG_AV1_VAAPI_HWACCEL 1\n"
    + "#define CONFIG_FILE_PROTOCOL 1\n#define CONFIG_PNG_ENCODER 1\n#define CONFIG_MP4_MUXER 1\n"
    + "#define CONFIG_ALSA_DEVICE 1\n#define CONFIG_LAVFI_INDEV 1\n#define CONFIG_SDL_OUTDEV 1\n"
    + "#define CONFIG_LAME_ENCODER 0\n#define CONFIG_HLS_PROTOCOL 1 /* comment */\n#define OTHER_OPTION 1\n",
  )?
  let parsed = package_lib.parse_components(work)?
  let expected = support.map_json(
    r"""{"decoders":["a","z_alt"],"demuxers":["matroska"],"parsers":["av1"],"bsfs":["null"],"filters":["scale"],"hwaccels":["av1_vaapi"],"protocols":["file"],"encoders":["png"],"muxers":["mp4"],"devices":["alsa"],"indevs":["lavfi"],"outdevs":["sdl"]}""",
  )?
  assert common.json_same(parsed, expected), "component map changed"
}

test external_libraries_exclude_features_components_and_disabled_flags { |ctx|
  var config = "CONFIG_LIBX264=yes\nCONFIG_LIBOPUS=yes\nCONFIG_LIBX264=yes\nCONFIG_LIBLIBVPX=yes\n"
    + "CONFIG_LIBX264_HDR10=yes\nCONFIG_LIBAOM=no\nCONFIG_LIBPLACEHOLDER_=yes\n"
    + "CONFIG_LIBNOT_A_MATCH=yes # comment\nCONFIG_LIBlower=yes\nEXTRA_CONFIG_LIBOTHER=yes\n"
  for kind in ["DECODER", "ENCODER", "PARSER", "BSF", "FILTER", "DEMUXER", "MUXER", "HWACCEL", "PROTOCOL"] {
    config += f"CONFIG_LIBOPUS_{kind}=yes\n"
  }
  config += "CONFIG_LIBDAV1D=yes\n"
  assert package_lib.parse_external_libraries(config) == ["dav1d", "opus", "placeholder_", "vpx", "x264"], "external libraries"
  assert package_lib.parse_external_libraries("CONFIG_LIBX264=yes\nCONFIG_LIBX264_HDR10=yes\nCONFIG_LIBX264_ENCODER=yes\n") == ["x264"], "features"
}

test component_checks_report_each_incompatible_resolved_feature { |ctx|
  let requested = support.map_json(r"""{"decoders":["mov_text","av1"],"indevs":["lavfi"],"protocols":["file","http"]}""")?
  let resolved = support.map_json(
    r"""{"decoders":["movtext"],"indevs":["lavfi","alsa"],"protocols":["file","http","tcp"],"encoders":["png"],"muxers":["mp4"],"devices":["sndio"],"outdevs":["sdl"]}""",
  )?
  assert source_lib.component_problems(requested, resolved) == [
    "encoders enabled: png", "muxers enabled: mp4", "devices enabled: sndio",
    "outdevs enabled: sdl", "input device enabled: alsa", "protocols outside profile: tcp",
    "network protocols enabled: http, tcp", "missing decoders: av1",
  ], "problems"
  assert source_lib.component_problems(support.map_json(r"""{"decoders":["mov_text"]}""")?, {}) == [
    "missing decoders: movtext",
  ], "missing decoders"
}

test native_target_requires_the_selected_platform { |ctx|
  let root = support.repo_root()?
  let native = targets.native_target()?
  let tools_profile = source_lib.load_profile(root, "tools")?.profile
  let native_config = source_lib.target_config(tools_profile, native.triple)?
  assert build_lib.require_native_host(native_config, native.triple) is Ok(_), "native host rejected"
  let host = system.uname()?
  var other = ""
  for triple in targets.TRIPLES {
    if triple != native.triple {
      other = triple
    }
  }
  var other_config = native_config
  if native.triple == "aarch64-apple-darwin" {
    other_config = other_config.set("platform", "linux")
    other_config = other_config.set("arch", "x86_64")
  } else {
    other_config = other_config.set("platform", "macos")
    other_config = other_config.set("arch", "aarch64")
  }
  let suffix = if common.field_text(other_config, "platform") == "linux" { "; use scripts/linux-build.sh" } else { "" }
  match build_lib.require_native_host(other_config, other) {
    Ok(_) => test.fail("mismatched host was accepted")
    Err(failure) => {
      let platform_name = common.field_text(other_config, "platform")
      let arch = common.field_text(other_config, "arch")
      let expected = f"target {other} builds natively on {platform_name} {arch}; this host is {host.sysname} {host.machine}{suffix}"
      assert failure.message == expected, failure.message
    }
  }
}

test musl_version_reads_ldd_and_rejects_bad_output { |ctx|
  let scratch = support.scratch(ctx, "ldd")?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let script = [
    r"""#!/bin/sh""",
    r"""test "$#" -eq 1 && test "$1" = --version || exit 127""",
    r"""case "$LDD_FIXTURE" in""",
    r"""  musl) printf 'musl libc (x86_64)\nVersion 1.2.6\n' >&2; exit 1 ;;""",
    r"""  plain) printf 'musl libc (aarch64)\nVersion 1.2.60\n' ;;""",
    r"""  missing) printf 'musl libc (aarch64)\nVersion unknown\n' >&2 ;;""",
    r"""  *) printf 'GNU libc\nVersion 2.41\n' ;;""",
    r"""esac""",
  ].join(separator: "\n") + "\n"
  support.write_text(bin / "ldd", script)?
  (bin / "ldd").chmod(0o755)?
  let path_env = support.path_with(bin)?
  for item in [{mode: "musl", version: "1.2.6"}, {mode: "plain", version: "1.2.60"}] {
    let value = env ({PATH: path_env, LDD_FIXTURE: item.mode}) {
      build_lib.musl_version()?
    }?
    assert value == item.version, value
  }
  for item in [
    {mode: "missing", message: "cannot read the musl version from ldd"},
    {mode: "glibc", message: "Linux targets require a musl host; ldd does not report musl"},
  ] {
    env ({PATH: path_env, LDD_FIXTURE: item.mode}) {
      match build_lib.musl_version() {
        Ok(_) => test.fail(f"{item.mode}: accepted")
        Err(failure) => assert failure.message == item.message, failure.message
      }
    }?
  }
}

test records_macos_compiler_and_sdk_identity { |ctx|
  let scratch = support.scratch(ctx, "toolchain-mac")?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let clang = bin / "clang-fixture"
  support.write_text(clang, r"""#!/bin/sh
printf 'Apple Clang fixture\nTarget: arm64\n'
""")?
  clang.chmod(0o755)?
  let xcrun = bin / "xcrun"
  support.write_text(xcrun, [
    "#!/bin/sh",
    "if [ \"$3\" = --show-sdk-path ]; then printf '/fixture/Xcode/MacOSX.sdk\\n';",
    "elif [ \"$3\" = --show-sdk-version ]; then printf '27.1\\n';",
    "else exit 1; fi",
  ].join(separator: "\n") + "\n")?
  xcrun.chmod(0o755)?
  let config = support.map_json(r"""{"platform":"macos","cc":"clang-fixture","deployment_target":"16.0"}""")?
  let path_env = support.path_with(bin)?
  let result = env ({PATH: path_env}) {
    build_lib.platform_toolchain(config)?
  }?
  let uname = system.uname()?
  assert common.field_text(result, "cc") == "Apple Clang fixture", "cc"
  assert common.field_text(result, "sdk") == "/fixture/Xcode/MacOSX.sdk", "sdk"
  assert common.field_text(result, "sdk_version") == "27.1", "sdk version"
  assert common.field_text(result, "sysroot") == "/fixture/Xcode/MacOSX.sdk", "sysroot"
  assert common.field_text(result, "deployment_target") == "16.0", "deployment"
  assert common.field_text(result, "host") == f"{uname.sysname}-{uname.release}-{uname.machine}", "host"
  assert !("libc" in result), "macOS toolchain must not record libc"
}

test records_alpine_compiler_sysroot_release_and_musl { |ctx|
  let scratch = support.scratch(ctx, "toolchain-linux")?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let cc = bin / "cc"
  support.write_text(cc, r"""#!/bin/sh
if [ "$1" = --version ]; then printf 'GCC fixture\nTarget: x86-64\n'; exit 0; fi
if [ "$1" = -print-sysroot ]; then printf '%s' "$SYSROOT_FIXTURE"; exit 0; fi
exit 1
""")?
  cc.chmod(0o755)?
  let ldd = bin / "ldd"
  support.write_text(ldd, r"""#!/bin/sh
printf 'musl libc (x86_64)\nVersion 1.2.6\n'
""")?
  ldd.chmod(0o755)?
  let release_file = Path("/etc/alpine-release")
  let expected_release = if common.is_file(release_file) { release_file.read_text()?.trim() } else { "" }
  let config = support.map_json(r"""{"platform":"linux","cpu_baseline":"x86-64-v3 -madx -maes -mpclmul"}""")?
  let path_env = support.path_with(bin)?
  for item in [{sysroot: "", expected: "/"}, {sysroot: "/cross/musl", expected: "/cross/musl"}] {
    let result = env ({PATH: path_env, SYSROOT_FIXTURE: item.sysroot}) {
      build_lib.platform_toolchain(config)?
    }?
    assert common.field_text(result, "cc") == "GCC fixture", "cc"
    assert common.field_text(result, "sdk") == "alpine", "sdk"
    assert common.field_text(result, "sdk_version") == expected_release, "sdk version"
    assert common.field_text(result, "sysroot") == item.expected, "sysroot"
    assert common.field_text(result, "libc") == "musl 1.2.6", "libc"
    assert common.field_text(result, "cpu_baseline") == "x86-64-v3 -madx -maes -mpclmul", "cpu"
    assert common.field_text(result, "deployment_target") == "", "deployment"
  }
}

test fingerprint_binds_the_reproducibility_inputs { |ctx|
  let root = support.scratch(ctx, "fingerprint")?
  let scripts = root / "scripts"
  scripts.mkdir(parents: true)?
  let patches = root / "patches"
  patches.mkdir(parents: true)?
  let profile = root / "profile.json"
  let sources: List[FingerprintSource] = [
    {path: root / "build.xsh", content: "builder"},
    {path: scripts / "module.xsh", content: "module"},
    {path: root / "bootstrap/buildlib-tasks.lock", content: "runtime"},
    {path: root / "sources.lock.json", content: "locked files"},
    {path: patches / "ffmpeg-owned-help.patch", content: "patch"},
    {path: profile, content: "profile"},
  ]
  for item in sources {
    item.path.parent().mkdir(parents: true)?
    item.path.write(item.content)?
  }
  let paths = common.paths(root)
  let target = "x86_64-unknown-linux-musl"
  let arguments = ["--arch=x86_64", "--disable-network"]
  let toolchain = support.map_two("libc", "musl 1.2.6", "cc", "GCC fixture")
  let reversed = support.map_two("cc", "GCC fixture", "libc", "musl 1.2.6")
  let baseline = build_lib.build_fingerprint(paths, profile, target, "tools", arguments, toolchain)?
  assert build_lib.build_fingerprint(paths, profile, target, "tools", arguments, reversed)? == baseline, "toolchain insertion order changed the fingerprint"
  for item in sources {
    let original = item.path.read_text()?
    item.path.write(original + "-changed")?
    let changed = build_lib.build_fingerprint(paths, profile, target, "tools", arguments, toolchain)?
    assert changed != baseline, f"{item.path.name()} did not change the fingerprint"
    item.path.write(original)?
  }
}

test x265_pc_loses_only_the_shared_libgcc { |ctx|
  let scratch = support.scratch(ctx, "x265-pc")?
  let pc = scratch / "x265.pc"
  pc.write([
    r"""Libs: -L${libdir} -lx265""",
    r"""Libs.private: -lstdc++ -lm -lssp_nonshared -lgcc_s -lgcc -lgcc_s -lgcc -lrt -ldl""",
  ].join(separator: "\n") + "\n")?
  build_lib.drop_shared_libgcc(pc)?
  let expected = [
    r"""Libs: -L${libdir} -lx265""",
    r"""Libs.private: -lstdc++ -lm -lssp_nonshared -lgcc -lgcc -lrt -ldl""",
  ].join(separator: "\n") + "\n"
  assert pc.read_text()? == expected, pc.read_text()?
}

test x265_pc_links_the_cxx_runtime_statically { |ctx|
  let scratch = support.scratch(ctx, "x265-static")?
  let pc = scratch / "x265.pc"
  pc.write([
    r"""Libs: -L${libdir} -lx265""",
    r"""Libs.private: -lstdc++ -lm -lgcc""",
  ].join(separator: "\n") + "\n")?
  build_lib.static_libstdcxx(pc, "/toolchain/lib/libstdc++.a", "/toolchain/lib/libgcc.a")?
  let expected = [
    r"""Libs: -L${libdir} -lx265""",
    r"""Libs.private: -L/toolchain/lib -l:libstdc++.a -lm -L/toolchain/lib -l:libgcc.a""",
  ].join(separator: "\n") + "\n"
  assert pc.read_text()? == expected, pc.read_text()?
}

test vpx_pc_points_at_the_real_prefix { |ctx|
  let scratch = support.scratch(ctx, "vpx-pc")?
  let pc = scratch / "vpx.pc"
  pc.write([
    "prefix=/opt/ffmpeg-build",
    r"""exec_prefix=${prefix}""",
    r"""Libs: -L${libdir} -lvpx -lm""",
  ].join(separator: "\n") + "\n")?
  build_lib.set_pc_prefix(pc, Path("/deps"))?
  let expected = [
    "prefix=/deps",
    r"""exec_prefix=${prefix}""",
    r"""Libs: -L${libdir} -lvpx -lm""",
  ].join(separator: "\n") + "\n"
  assert pc.read_text()? == expected, pc.read_text()?
}

proc write_fake_tool(path: Path, log: Path) -> Result[Unit, Error] {
  let log_path = log.display()
  let lines = [
    "#!/bin/sh",
    f"printf '%s %s\\n' \"$0\" \"$*\" >> \"{log_path}\"",
    f"printf 'LDFLAGS=%s\\n' \"${{LDFLAGS-}}\" >> \"{log_path}\"",
    "exit 0",
  ]
  support.write_text(path, lines.join(separator: "\n") + "\n")?
  path.chmod(0o755)?
  Ok(())
}

test libdrm_and_libva_build_commands_and_linux_only { |ctx|
  let scratch = support.scratch(ctx, "va-build")?
  let bin = scratch / "bin"
  bin.mkdir(parents: true)?
  let log = scratch / "commands.log"
  let _ = write_fake_tool(bin / "meson", log)?
  let _ = write_fake_tool(bin / "ninja", log)?
  let environment = tool_environment(bin)?
  let source = Path("/src/libva")
  let build_dir = Path("/work/build/libva")
  let prefix = Path("/deps")
  let linux_config = support.map_one("platform", "linux")
  let macos_config = support.map_one("platform", "macos")
  let source_input = locks.Input(
    name: "libva", version: "2.23.0", sha256: support.repeated("a", 64),
    urls: ["https://example.invalid/libva"], size: null, role: "source", target: null,
    license: null, purpose: null, extra: {},
  )
  build_lib.run_dependency_builder("libdrm", source_input, source, build_dir, prefix, environment, linux_config)?
  let log_text = log.read_text()?
  assert "/work/build/libva /src/libva --prefix=/deps --libdir=lib --buildtype=release --default-library=static --auto-features=disabled -Db_staticpic=true -Dtests=false" in log_text, log_text
  assert "/work/build/libva install" in log_text, log_text
  log.write("")?
  build_lib.run_dependency_builder("libva", source_input, source, build_dir, prefix, environment, linux_config)?
  let libva_log = log.read_text()?
  assert "--prefix=/deps --libdir=lib --buildtype=release -Dprefer_static=true --sysconfdir=/etc -Ddriverdir=/usr/lib/dri -Dwith_x11=no -Dwith_glx=no -Dwith_wayland=no -Dwith_win32=no" in libva_log, libva_log
  assert "LDFLAGS=-Wl,-rpath,$ORIGIN -Wl,-z,stack-size=2097152" in libva_log, libva_log
  log.write("")?
  build_lib.run_dependency_builder("libdrm", source_input, source, build_dir, prefix, environment, macos_config)?
  build_lib.run_dependency_builder("libva", source_input, source, build_dir, prefix, environment, macos_config)?
  assert log.read_text()? == "", "macOS ran the VA builders"
}
