##! Configure and build FFmpeg and its pinned dependencies.

use common
use hashing
use locks
use package_lib
use process_lib
use source_lib
use targets

## Run the native-host check for a target configuration.
export proc require_native_host(config: Map[Any], target: Str) -> Result[Unit, Error] {
  let host_triple = match targets.native_target() {
    Ok(host) => host.triple
    Err(_) => ""
  }
  if host_triple == target {
    return Ok(())
  }
  let platform_name = common.field_text(config, "platform")
  let architecture = common.field_text(config, "arch")
  let uname = system.uname()?
  let suffix = if platform_name == "linux" { "; use scripts/linux-build.sh" } else { "" }
  fail f"target {target} builds natively on {platform_name} {architecture}; this host is {uname.sysname} {uname.machine}{suffix}"
}

## Read the host's musl version from `ldd --version`.
export proc musl_version() -> Result[Str, Error] {
  let result = process_lib.capture_status(["ldd", "--version"])?
  let text = result.stdout + result.stderr
  if !("musl" in text) {
    fail "Linux targets require a musl host; ldd does not report musl"
  }
  let capture = rx"Version ([0-9][0-9.]*)".captures(text)
  if capture.len() < 2 {
    fail "cannot read the musl version from ldd"
  }
  Ok(capture[1])
}

## Read the compiler, SDK, sysroot and host identity recorded in the manifest.
export proc platform_toolchain(config: Map[Any]) -> Result[Map[Any], Error] {
  let uname = system.uname()?
  let host = f"{uname.sysname}-{uname.release}-{uname.machine}"
  let cpu_baseline = common.field_text(config, "cpu_baseline")
  let deployment_target = common.field_text(config, "deployment_target")
  let cc = common.field_text(config, "cc", "cc")
  let cc_output = process_lib.output([cc, "--version"])?
  let cc_lines = cc_output.lines()
  let cc_version = if cc_lines.len() > 0 { cc_lines[0] } else { "" }
  var info: Map[Any] = {}
  info = info.set("host", host)
  info = info.set("cpu_baseline", cpu_baseline)
  info = info.set("deployment_target", deployment_target)
  info = info.set("cc", cc_version)
  if common.field_text(config, "platform") == "macos" {
    let sdk = process_lib.output(["xcrun", "--sdk", "macosx", "--show-sdk-path"])?
    let sdk_version = process_lib.output(["xcrun", "--sdk", "macosx", "--show-sdk-version"])?
    info = info.set("sdk", sdk)
    info = info.set("sdk_version", sdk_version)
    info = info.set("sysroot", sdk)
  } else {
    let os_release = Path("/etc/alpine-release")
    let sdk_version = if common.is_file(os_release) { os_release.read_text()?.trim() } else { "" }
    let printed_sysroot = process_lib.output([cc, "-print-sysroot"])?
    let sysroot = if printed_sysroot == "" { "/" } else { printed_sysroot }
    info = info.set("sdk", "alpine")
    info = info.set("sdk_version", sdk_version)
    info = info.set("sysroot", sysroot)
    info = info.set("libc", f"musl {musl_version()?}")
  }
  Ok(info)
}

proc avdevice_args(requested: Map[Any]) -> List[Str] {
  if common.field_strings(requested, "indevs").len() > 0 {
    ["--enable-avdevice"]
  } else {
    ["--disable-avdevice"]
  }
}

proc runtime_link_args(platform_name: Str) -> List[Str] {
  if platform_name == "macos" {
    [
      "--install-name-dir=@rpath",
      "--extra-ldexeflags=-Wl,-rpath,@loader_path/../lib",
      "--extra-ldsoflags=-Wl,-rpath,@loader_path",
    ]
  } else {
    let stack = f"-Wl,-z,stack-size={common.MUSL_THREAD_STACK_BYTES}"
    let program = common.LINKER_RESPONSE_FILES.get("program") ?? "ld-program.rsp"
    let library = common.LINKER_RESPONSE_FILES.get("library") ?? "ld-library.rsp"
    [
      f"--extra-ldexeflags=-Wl,@../{program} {stack} -static-libgcc",
      f"--extra-ldsoflags=-Wl,@../{library} {stack} -static-libgcc",
    ]
  }
}

## Build the FFmpeg configure argument list for a profile target.
export proc configure_args_for(
  profile: Map[Any],
  target: Str,
  build_dir: Path,
  deps: Path,
  toolchain: Map[Any],
) -> Result[List[Str], Error] {
  let config = source_lib.target_config(profile, target)?
  let requested = source_lib.requested_components(profile, target)?
  let cc = common.field_text(config, "cc", "cc")
  let artifact = common.field_text(profile, "artifact")
  let platform_name = common.field_text(config, "platform")
  var programs = ["--disable-programs"]
  if artifact == "tools" or artifact == "runtime" {
    for name in common.TOOLS_PROGRAMS {
      programs += [f"--enable-{name}"]
    }
    programs += ["--pkg-config-flags=--static"]
  }
  let linkage = if artifact == "runtime" {
    ["--enable-shared", "--disable-static"]
  } else {
    ["--disable-shared", "--enable-static"]
  }
  var args: List[Str] = [f"--prefix={common.INSTALL_PREFIX}"]
  args += linkage
  args += programs
  args += ["--disable-doc", "--disable-network"]
  args += avdevice_args(requested)
  let license_name = common.field_text(profile, "license")
  let license_spec = match common.FFMPEG_LICENSES.get(license_name) {
    Ok(spec) => spec
    Err(_) => { fail f"unknown license {license_name}" }
  }
  args += license_spec.configure_flags
  args += ["--disable-autodetect", "--disable-everything"]
  for library in common.field_strings(config, "external_libraries") {
    args += [f"--enable-lib{library}"]
  }
  args += ["--enable-zlib", "--enable-pic", f"--cc={cc}"]
  var extra_cflags = ["-O2", "-fPIC"]
  var extra_ldflags: List[Str] = []
  if platform_name == "macos" {
    let sysroot = common.field_text(toolchain, "sysroot")
    args += [f"--sysroot={sysroot}"]
    let target_version = common.field_text(config, "deployment_target")
    if target_version == "" {
      fail f"macOS target {target} lacks deployment_target"
    }
    extra_cflags += [f"-mmacosx-version-min={target_version}"]
    extra_ldflags += [f"-mmacosx-version-min={target_version}"]
  } else {
    let arch = common.field_text(config, "arch")
    let cpu_baseline = common.field_text(config, "cpu_baseline")
    args += [f"--arch={arch}"]
    extra_cflags += [f"-march={cpu_baseline}"]
  }
  let relative_deps = common.relative_path(deps, build_dir / "ffmpeg")?
  extra_cflags += [f"-I{relative_deps}/include"]
  extra_ldflags += [f"-L{relative_deps}/lib"]
  let cflags_text = extra_cflags.join(separator: " ")
  let ldflags_text = extra_ldflags.join(separator: " ")
  args += [f"--extra-cflags={cflags_text}"]
  args += [f"--extra-ldflags={ldflags_text}"]
  if artifact == "tools" and platform_name == "linux" {
    args += [f"--extra-ldexeflags=-static-pie -Wl,-z,stack-size={common.MUSL_THREAD_STACK_BYTES}"]
  }
  if artifact == "runtime" {
    args += runtime_link_args(platform_name)
  }
  args += common.field_strings(config, "configure_flags")
  for category in common.COMPONENT_CATEGORIES {
    let names = common.field_strings(requested, category)
    if names.len() == 0 {
      continue
    }
    let option = common.CONFIGURE_OPTION.get(category) ?? ""
    for name in names {
      let component = source_lib.configure_component(category, name)
      args += [f"{option}={component}"]
    }
  }
  Ok(args)
}

## Write the Linux runtime linker response files into the build directory.
export proc write_linker_responses(build_dir: Path) -> Result[Unit, Error] {
  for entry in common.LINKER_RESPONSE_FILES {
    let search = common.runtime_search_path("linux", entry.key)
    let path = build_dir / entry.value
    path.write(common.linker_response(search))?
  }
  Ok(())
}

proc prefix_map_flag(root: Path) -> Str {
  let root_text = root.display()
  f"-ffile-prefix-map={root_text}=."
}

## Build the dependency build environment.
export proc dep_env(
  config: Map[Any],
  deps: Path,
  toolchain: Map[Any],
  root: Path,
  tmp_root: Path,
) -> Result[Map[Bytes], Error] {
  var environment = process_lib.current_environment()?
  environment = process_lib.environment_set(environment, "TMPDIR", tmp_root.display())
  let cc = common.field_text(config, "cc", "cc")
  environment = process_lib.environment_set(environment, "CC", cc)
  let pkgconfig = (deps / "lib" / "pkgconfig").display()
  environment = process_lib.environment_set(environment, "PKG_CONFIG_PATH", pkgconfig)
  environment = process_lib.environment_set(environment, "PKG_CONFIG_LIBDIR", pkgconfig)
  var cflags = ["-O2", "-fPIC", prefix_map_flag(root)]
  var ldflags: List[Str] = []
  if common.field_text(config, "platform") == "macos" {
    let sdk = common.field_text(toolchain, "sdk")
    let deployment = common.field_text(config, "deployment_target")
    cflags += ["-isysroot", sdk, f"-mmacosx-version-min={deployment}"]
    ldflags += ["-isysroot", sdk, f"-mmacosx-version-min={deployment}"]
    environment = process_lib.environment_set(environment, "MACOSX_DEPLOYMENT_TARGET", deployment)
  } else {
    let cpu_baseline = common.field_text(config, "cpu_baseline")
    cflags += [f"-march={cpu_baseline}"]
  }
  let cflags_text = cflags.join(separator: " ")
  environment = process_lib.environment_set(environment, "CFLAGS", cflags_text)
  environment = process_lib.environment_set(environment, "CXXFLAGS", cflags_text)
  environment = process_lib.environment_set(environment, "LDFLAGS", ldflags.join(separator: " "))
  Ok(environment)
}

## Build the FFmpeg configure/make environment.
export proc ffmpeg_env(
  config: Map[Any],
  deps: Path,
  root: Path,
  tmp_root: Path,
) -> Result[Map[Bytes], Error] {
  var environment = process_lib.current_environment()?
  environment = process_lib.environment_set(environment, "TMPDIR", tmp_root.display())
  let flag = prefix_map_flag(root)
  for variable in ["CFLAGS", "ASFLAGS", "OBJCFLAGS"] {
    environment = process_lib.environment_set(environment, variable, flag)
  }
  var search = [(deps / "lib" / "pkgconfig").display()]
  if common.field_strings(config, "system_libraries").len() > 0 {
    search += common.SYSTEM_PKG_CONFIG_DIRS
  }
  environment = process_lib.environment_set(environment, "PKG_CONFIG_PATH", search[0])
  environment = process_lib.environment_set(environment, "PKG_CONFIG_LIBDIR", search.join(separator: ":"))
  Ok(environment)
}

proc jobs() -> Int {
  let count = cpu.count()
  if count < 1 { 1 } else { count }
}

proc remove_build_tree(path: Path) -> Result[Unit, Error] {
  if common.exists(path) {
    path.remove(missing_ok: true)?
  }
  Ok(())
}

proc cmake_build(
  build_dir: Path,
  source_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  options: List[Str],
) -> Result[Unit, Error] {
  remove_build_tree(build_dir)?
  var command: List[Any] = [
    "cmake", "-S", source_dir, "-B", build_dir,
    f"-DCMAKE_INSTALL_PREFIX={prefix.display()}",
    "-DCMAKE_BUILD_TYPE=Release",
    "-DCMAKE_POSITION_INDEPENDENT_CODE=ON",
  ]
  for option in options {
    command += [option]
  }
  process_lib.run_command(command, env: environment)?
  process_lib.run_command(["cmake", "--build", build_dir, "-j", f"{jobs()}"], env: environment)?
  process_lib.run_command(["cmake", "--install", build_dir], env: environment)?
  Ok(())
}

proc build_zlib(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let configure = source_dir / "configure"
  process_lib.run_command([configure, f"--prefix={prefix.display()}", "--static"], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", f"-j{jobs()}"], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", "install"], cwd: source_dir, env: environment)?
  Ok(())
}

proc build_dav1d(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  remove_build_tree(build_dir)?
  process_lib.run_command([
    "meson", "setup", build_dir, source_dir, f"--prefix={prefix.display()}",
    "--libdir=lib", "--buildtype=release", "--default-library=static",
    "-Denable_tools=false", "-Denable_tests=false",
  ], env: environment)?
  process_lib.run_command(["ninja", "-C", build_dir, "install"], env: environment)?
  Ok(())
}

proc build_libdrm(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  if common.field_text(config, "platform") != "linux" {
    return Ok(())
  }
  process_lib.run_command([
    "meson", "setup", build_dir, source_dir, f"--prefix={prefix.display()}",
    "--libdir=lib", "--buildtype=release", "--default-library=static",
    "--auto-features=disabled", "-Db_staticpic=true", "-Dtests=false",
  ], env: environment)?
  process_lib.run_command(["ninja", "-C", build_dir, "install"], env: environment)?
  Ok(())
}

proc build_libva(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  if common.field_text(config, "platform") != "linux" {
    return Ok(())
  }
  let origin = r"""$ORIGIN"""
  let stack = common.MUSL_THREAD_STACK_BYTES
  let ldflags = f"-Wl,-rpath,{origin} -Wl,-z,stack-size={stack}"
  let libva_env = process_lib.environment_set(environment, "LDFLAGS", ldflags)
  process_lib.run_command([
    "meson", "setup", build_dir, source_dir, f"--prefix={prefix.display()}",
    "--libdir=lib", "--buildtype=release", "-Dprefer_static=true",
    "--sysconfdir=/etc", "-Ddriverdir=/usr/lib/dri", "-Dwith_x11=no", "-Dwith_glx=no",
    "-Dwith_wayland=no", "-Dwith_win32=no",
  ], env: libva_env)?
  process_lib.run_command(["ninja", "-C", build_dir, "install"], env: libva_env)?
  Ok(())
}

proc build_x264(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  let _ = build_dir
  let _ = config
  let configure = source_dir / "configure"
  process_lib.run_command([
    configure, f"--prefix={prefix.display()}", "--disable-cli", "--enable-static",
    "--disable-shared", "--enable-pic",
  ], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", f"-j{jobs()}"], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", "install"], cwd: source_dir, env: environment)?
  Ok(())
}

## Drop shared-only libgcc from x265's pkg-config private flags.
export proc drop_shared_libgcc(pc_path: Path) -> Result[Unit, Error] {
  var lines: List[Str] = []
  for line in pc_path.read_text()?.lines() {
    if line.starts_with("Libs.private:") {
      let kept = [flag for flag in line.split(separator: " ") if flag != "-lgcc_s"]
      lines += [kept.join(separator: " ")]
    } else {
      lines += [line]
    }
  }
  pc_path.write(lines.join(separator: "\n") + "\n")?
  Ok(())
}

## Point x265's pkg-config at static libstdc++ and libgcc archives.
export proc static_libstdcxx(pc_path: Path, archive: Str, libgcc: Str) -> Result[Unit, Error] {
  let cxx_library = Path(archive)
  let gcc_library = Path(libgcc)
  let cxx_parent = cxx_library.parent().display()
  let gcc_parent = gcc_library.parent().display()
  var lines: List[Str] = []
  for line in pc_path.read_text()?.lines() {
    if line.starts_with("Libs.private:") {
      var replaced = line.replace(
        "-lstdc++",
        with: f"-L{cxx_parent} -l:{cxx_library.name()}",
      )
      replaced = replaced.replace(
        "-lgcc",
        with: f"-L{gcc_parent} -l:{gcc_library.name()}",
      )
      lines += [replaced]
    } else {
      lines += [line]
    }
  }
  let temporary = pc_path.parent() / f"{pc_path.name()}.tmp"
  defer temporary.remove(missing_ok: true)
  temporary.write(lines.join(separator: "\n") + "\n")?
  temporary.rename(to: pc_path, overwrite: true)?
  Ok(())
}

proc build_x265(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  let options = ["-DENABLE_SHARED=OFF", "-DENABLE_CLI=OFF", "-DENABLE_ASSEMBLY=ON", "-DCMAKE_POLICY_VERSION_MINIMUM=3.5"]
  cmake_build(build_dir, source_dir / "source", prefix, environment, options)?
  let pc = prefix / "lib" / "pkgconfig" / "x265.pc"
  drop_shared_libgcc(pc)?
  if common.field_text(config, "platform") == "linux" {
    let cxx = common.field_text(config, "cxx", "c++")
    let archive = process_lib.output([cxx, "-print-file-name=libstdc++.a"])?
    let libgcc = process_lib.output([cxx, "-print-file-name=libgcc.a"])?
    for library in [archive, libgcc] {
      if !common.is_file(Path(library)) {
        fail f"static C++ runtime archive not found: {library}"
      }
    }
    static_libstdcxx(pc, archive, libgcc)?
  }
  Ok(())
}

proc build_svtav1(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  let options = ["-DBUILD_SHARED_LIBS=OFF", "-DBUILD_APPS=OFF", "-DBUILD_TESTING=OFF", "-DSVT_AV1_LTO=OFF", "-DNATIVE=OFF"]
  cmake_build(build_dir, source_dir, prefix, environment, options)
}

## Rewrite a pkg-config file's prefix line.
export proc set_pc_prefix(pc_path: Path, prefix: Path) -> Result[Unit, Error] {
  var lines: List[Str] = []
  let replacement = f"prefix={prefix.display()}"
  for line in pc_path.read_text()?.lines() {
    if line.starts_with("prefix=") {
      lines += [replacement]
    } else {
      lines += [line]
    }
  }
  pc_path.write(lines.join(separator: "\n") + "\n")?
  Ok(())
}

proc build_vpx(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  let arch = common.field_text(config, "arch")
  let target = match common.VPX_TARGETS.get(arch) {
    Ok(value) => value
    Err(_) => { fail f"unknown vpx architecture {arch}" }
  }
  let configure = source_dir / "configure"
  process_lib.run_command([
    configure, f"--target={target}", f"--prefix={common.INSTALL_PREFIX}",
    "--disable-shared", "--enable-static", "--disable-examples", "--disable-tools",
    "--disable-docs", "--disable-unit-tests", "--enable-pic",
  ], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", f"-j{jobs()}"], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", "install", f"DIST_DIR={prefix.display()}"], cwd: source_dir, env: environment)?
  set_pc_prefix(prefix / "lib" / "pkgconfig" / "vpx.pc", prefix)?
  Ok(())
}

proc build_lame(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  let _ = build_dir
  let _ = config
  let configure = source_dir / "configure"
  process_lib.run_command([
    configure, f"--prefix={prefix.display()}", "--disable-shared", "--enable-static",
    "--disable-frontend", "--disable-decoder", "--enable-nasm",
  ], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", f"-j{jobs()}"], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", "install"], cwd: source_dir, env: environment)?
  Ok(())
}

proc build_opus(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  let _ = build_dir
  let _ = config
  let configure = source_dir / "configure"
  process_lib.run_command([
    configure, f"--prefix={prefix.display()}", "--disable-shared", "--enable-static",
    "--disable-doc", "--disable-extra-programs",
  ], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", f"-j{jobs()}"], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", "install"], cwd: source_dir, env: environment)?
  Ok(())
}

proc build_aom(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  let options = [
    "-DBUILD_SHARED_LIBS=OFF", "-DENABLE_APPS=OFF", "-DENABLE_EXAMPLES=OFF", "-DENABLE_DOCS=OFF",
    "-DENABLE_TESTS=OFF", "-DENABLE_TESTDATA=OFF", "-DENABLE_TOOLS=OFF",
  ]
  cmake_build(build_dir, source_dir, prefix, environment, options)
}

proc build_webp(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  let _ = build_dir
  let _ = config
  let configure = source_dir / "configure"
  process_lib.run_command([
    configure, f"--prefix={prefix.display()}", "--disable-shared", "--enable-static",
    "--disable-gl", "--disable-sdl", "--disable-png", "--disable-jpeg", "--disable-tiff", "--disable-gif",
  ], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", f"-j{jobs()}"], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", "install"], cwd: source_dir, env: environment)?
  Ok(())
}

proc build_ogg(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  let _ = build_dir
  let _ = config
  let configure = source_dir / "configure"
  process_lib.run_command([
    configure, f"--prefix={prefix.display()}", "--disable-shared", "--enable-static",
  ], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", f"-j{jobs()}"], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", "install"], cwd: source_dir, env: environment)?
  Ok(())
}

proc build_vorbis(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  let _ = build_dir
  let _ = config
  let configure = source_dir / "configure"
  process_lib.run_command([
    configure, f"--prefix={prefix.display()}", "--disable-shared", "--enable-static",
  ], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", f"-j{jobs()}"], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", "install"], cwd: source_dir, env: environment)?
  Ok(())
}

proc build_theora(
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  prefix: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  let _ = input
  let _ = build_dir
  let _ = config
  let configure = source_dir / "configure"
  process_lib.run_command([
    configure, f"--prefix={prefix.display()}", "--disable-shared", "--enable-static",
    "--disable-asm", "--disable-doc", "--disable-examples",
  ], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", f"-j{jobs()}"], cwd: source_dir, env: environment)?
  process_lib.run_command(["make", "install"], cwd: source_dir, env: environment)?
  Ok(())
}

## Hash every controller input that affects the build.
export proc build_fingerprint(
  paths: common.Paths,
  profile_path: Path,
  target: Str,
  profile_name: Str,
  args: List[Str],
  toolchain: Map[Any],
) -> Result[Str, Error] {
  var chunks: List[Bytes] = []
  let entry = paths.root / "build.xsh"
  chunks += [entry.read_bytes()?]
  let modules = (paths.root / "scripts").glob("*.xsh")? |> sort-by { |path| path.display() } |> collect()
  for module in modules {
    chunks += [module.read_bytes()?]
  }
  chunks += [(paths.root / "bootstrap/buildlib-tasks.lock").read_bytes()?]
  chunks += [(paths.root / "sources.lock.json").read_bytes()?]
  chunks += [(paths.root / "patches/ffmpeg-owned-help.patch").read_bytes()?]
  chunks += [profile_path.read_bytes()?]
  let uname = system.uname()?
  var metadata: Map[Any] = {}
  metadata = metadata.set("target", target)
  metadata = metadata.set("profile", profile_name)
  metadata = metadata.set("configure_args", args)
  metadata = metadata.set("toolchain", toolchain)
  metadata = metadata.set("machine", uname.machine)
  metadata = metadata.set("system", uname.sysname)
  chunks += [bytes.from_text(json.encode(metadata)?)]
  Ok(hash.sha256(bytes.concat(chunks)).hex())
}

## Strip the programs and sign them when required by the platform.
export proc finish_programs(config: Map[Any], stage: Path) -> Result[Unit, Error] {
  let platform_name = common.field_text(config, "platform")
  for name in common.TOOLS_PROGRAMS {
    let binary = stage / "bin" / name
    if platform_name == "macos" {
      process_lib.run_command(["strip", binary])?
      process_lib.run_command(["codesign", "--force", "--sign", "-", binary])?
    } else {
      process_lib.run_command(["strip", "--strip-all", binary])?
    }
  }
  Ok(())
}

## Ad-hoc sign the real macOS runtime libraries.
export proc sign_libraries(config: Map[Any], stage: Path) -> Result[Unit, Error] {
  if common.field_text(config, "platform") != "macos" {
    return Ok(())
  }
  let library_dir = stage / "lib"
  let libraries = library_dir.glob("*.dylib")? |> sort-by { |path| path.display() } |> collect()
  for path in libraries {
    if path.is_symlink() ?? false {
      continue
    }
    process_lib.run_command(["codesign", "--force", "--sign", "-", path])?
  }
  Ok(())
}

## Run the named dependency builder.
export proc run_dependency_builder(
  name: Str,
  input: locks.Input,
  source_dir: Path,
  build_dir: Path,
  deps: Path,
  environment: Map[Bytes],
  config: Map[Any],
) -> Result[Unit, Error] {
  match name {
    "libdrm" => build_libdrm(input, source_dir, build_dir, deps, environment, config)
    "libva" => build_libva(input, source_dir, build_dir, deps, environment, config)
    "zlib" => build_zlib(input, source_dir, build_dir, deps, environment, config)
    "dav1d" => build_dav1d(input, source_dir, build_dir, deps, environment, config)
    "x264" => build_x264(input, source_dir, build_dir, deps, environment, config)
    "x265" => build_x265(input, source_dir, build_dir, deps, environment, config)
    "svtav1" => build_svtav1(input, source_dir, build_dir, deps, environment, config)
    "vpx" => build_vpx(input, source_dir, build_dir, deps, environment, config)
    "lame" => build_lame(input, source_dir, build_dir, deps, environment, config)
    "opus" => build_opus(input, source_dir, build_dir, deps, environment, config)
    "aom" => build_aom(input, source_dir, build_dir, deps, environment, config)
    "webp" => build_webp(input, source_dir, build_dir, deps, environment, config)
    "ogg" => build_ogg(input, source_dir, build_dir, deps, environment, config)
    "vorbis" => build_vorbis(input, source_dir, build_dir, deps, environment, config)
    "theora" => build_theora(input, source_dir, build_dir, deps, environment, config)
    else => { fail f"no builder for source {name}" }
  }
}

## Build one profile target into its stage, cleaning any partial previous output.
export proc build(paths: common.Paths, target: Str, profile_name: Str) -> Result[Unit, Error] {
  let sources = source_lib.load_sources(paths.root)?
  let loaded = source_lib.load_profile(paths.root, profile_name)?
  let profile = loaded.profile
  let config = source_lib.target_config(profile, target)?
  require_native_host(config, target)?
  let artifact = common.field_text(profile, "artifact")
  let platform_name = common.field_text(config, "platform")
  let resolved_paths = package_lib.build_paths(paths, profile, target)?
  let stage = resolved_paths.stage
  let build_dir = resolved_paths.build_dir
  let deps = resolved_paths.deps
  let toolchain = platform_toolchain(config)?
  let args = configure_args_for(profile, target, build_dir, deps, toolchain)?
  let fingerprint = build_fingerprint(paths, loaded.path, target, profile_name, args, toolchain)?
  let stamp_path = build_dir / "stamp.json"
  if common.is_file(stamp_path) and package_lib.stage_complete(stage, profile, platform_name) {
    var current = false
    if let Ok(text) = stamp_path.read_text() {
      if let Ok(raw) = json.decode(text) {
        match raw {
          stamp is Map[Any] => {
            match stamp.get("fingerprint") ?? null {
              value is Str => { current = value == fingerprint }
              else => {}
            }
          }
          else => {}
        }
      }
    }
    if current {
      print f"up to date: {stage}"
      return Ok(())
    }
  }
  source_lib.fetch_profile_sources(profile, sources, paths.cache)?
  paths.tmp_root.mkdir(parents: true)?
  remove_build_tree(build_dir)?
  remove_build_tree(stage)?
  build_dir.mkdir(parents: true)?
  stage.mkdir(parents: true)?
  if artifact == "runtime" and platform_name == "linux" {
    write_linker_responses(build_dir)?
  }
  let source_root = build_dir / "src"
  var extracted: Map[Path] = {}
  for name in common.field_strings(profile, "sources") {
    let input = source_lib.find_source(sources, name)?
    let root = source_lib.extract_source(input, paths.cache, source_root)?
    extracted = extracted.set(name, root)
  }
  let ffmpeg_source = match extracted.get("ffmpeg") {
    Ok(found) => found
    Err(_) => { fail "profile has no ffmpeg source" }
  }
  process_lib.run_command(
    ["patch", "-p1", "-i", paths.root / "patches/ffmpeg-owned-help.patch"],
    cwd: ffmpeg_source,
  )?
  let ffmpeg_input = source_lib.find_source(sources, "ffmpeg")?
  (ffmpeg_source / "VERSION").write(ffmpeg_input.version + "\n")?
  let environment = dep_env(config, deps, toolchain, paths.root, paths.tmp_root)?
  for name in common.field_strings(profile, "sources") {
    if name == "ffmpeg" {
      continue
    }
    let input = source_lib.find_source(sources, name)?
    let source_dir = match extracted.get(name) {
      Ok(found) => found
      Err(_) => { fail f"missing extracted source {name}" }
    }
    print f"build {name} {input.version}"
    run_dependency_builder(name, input, source_dir, build_dir / name, deps, environment, config)?
  }
  let ffmpeg_build = build_dir / "ffmpeg"
  ffmpeg_build.mkdir()?
  print f"configure FFmpeg {ffmpeg_input.version}"
  var configure_command: List[Any] = [ffmpeg_source / "configure"]
  for arg in args {
    configure_command += [arg]
  }
  process_lib.run_command(configure_command, cwd: ffmpeg_build, env: ffmpeg_env(config, deps, paths.root, paths.tmp_root)?)?
  print f"build FFmpeg {ffmpeg_input.version}"
  process_lib.run_command(["make", f"-j{jobs()}"], cwd: ffmpeg_build, env: ffmpeg_env(config, deps, paths.root, paths.tmp_root)?)?
  let install_root = build_dir / "install"
  process_lib.run_command(
    ["make", "install", f"DESTDIR={install_root.display()}"],
    cwd: ffmpeg_build,
    env: ffmpeg_env(config, deps, paths.root, paths.tmp_root)?,
  )?
  let prefix_relative = common.INSTALL_PREFIX.byte_slice(1)
  let installed = install_root / prefix_relative
  let _ = fs.copy_tree(installed, stage, parents: true, overwrite: true, follow_symlinks: false)?
  install_root.remove(missing_ok: true)?
  if artifact == "runtime" and platform_name == "linux" {
    for name in common.RUNTIME_VA_LIBRARIES {
      let source = deps / "lib" / f"{name}.so.2"
      let destination = stage / "lib" / f"{name}.so.2"
      let _ = fs.copy_file(source, destination, overwrite: true, mode: 0o644)?
    }
  }
  package_lib.prune_stage(stage, artifact)?
  package_lib.install_notices(profile, target, extracted, stage)?
  if artifact == "tools" or artifact == "runtime" {
    finish_programs(config, stage)?
  }
  if artifact == "runtime" {
    sign_libraries(config, stage)?
  }
  if artifact == "sdk" or artifact == "runtime" {
    package_lib.normalize_pc(stage)?
  }
  if artifact == "runtime" {
    package_lib.drop_static_link_flags(stage)?
  }
  let manifest = package_lib.manifest_for(paths, profile, target, ffmpeg_build, stage, args, toolchain)?
  package_lib.write_manifest(stage, manifest)?
  if !package_lib.stage_complete(stage, profile, platform_name) {
    fail f"stage is incomplete after build: {stage}"
  }
  var recorded_sources: Map[Any] = {}
  for name in common.field_strings(profile, "sources") {
    let input = source_lib.find_source(sources, name)?
    var item: Map[Any] = {}
    item = item.set("version", input.version)
    item = item.set("sha256", input.sha256)
    recorded_sources = recorded_sources.set(name, item)
  }
  var stamp: Map[Any] = {}
  stamp = stamp.set("fingerprint", fingerprint)
  stamp = stamp.set("target", target)
  stamp = stamp.set("profile", profile_name)
  stamp = stamp.set("sources", recorded_sources)
  stamp = stamp.set("profile_sha256", hashing.sha256_file(loaded.path)?)
  stamp = stamp.set("build_xsh_sha256", hashing.sha256_file(paths.root / "build.xsh")?)
  stamp = stamp.set("flags", args)
  stamp = stamp.set("toolchain", toolchain)
  common.write_json_sorted(stamp_path, stamp)?
  print f"staged {stage}"
  Ok(())
}
