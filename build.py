#!/usr/bin/env python3
"""Build, audit, and inspect the pinned FFmpeg profiles."""

import argparse
import hashlib
import json
import os
import pathlib
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
from typing import Any, NoReturn

from bootstrap import CACHE, hashing, locks, release, targets

ROOT = pathlib.Path(__file__).resolve().parent
WORK = ROOT / ".work"
BUILD_ROOT = WORK / "build"
STAGE_ROOT = WORK / "stage"
TMP_ROOT = WORK / "tmp"
INSTALL_PREFIX = "/opt/ffmpeg-build"
MUSL_THREAD_STACK_BYTES = 2 * 1024 * 1024
DIST = ROOT / "dist"
FFMPEG_LICENSES = {
    "lgpl": {
        "configure_flags": (),
        "ffmpeg_license": "LGPL version 2.1 or later",
        "ffmpeg_files": ("LICENSE.md", "COPYING.LGPLv2.1", "CREDITS"),
    },
    "gpl": {
        "configure_flags": ("--enable-gpl",),
        "ffmpeg_license": "GPL version 2 or later",
        "ffmpeg_files": ("LICENSE.md", "COPYING.GPLv2", "COPYING.LGPLv2.1", "CREDITS"),
    },
}
DEPENDENCY_LICENSE_FILES = {
    "dav1d": ("COPYING",),
    "libva": ("COPYING",),
    "libdrm": ("xf86drm.c", "xf86drmHash.c", "xf86drmRandom.c", "xf86drmSL.c", "xf86drmMode.c"),
    "zlib": ("LICENSE",),
    "x264": ("COPYING",),
    "x265": ("COPYING",),
    "svtav1": ("LICENSE.md",),
    "vpx": ("LICENSE",),
    "lame": ("COPYING",),
    "opus": ("COPYING",),
    "aom": ("LICENSE", "PATENTS"),
    "webp": ("COPYING", "PATENTS"),
    "ogg": ("COPYING",),
    "vorbis": ("COPYING",),
    "theora": ("LICENSE", "COPYING"),
}
ALLOWED_INDEVS = ("lavfi",)
FFMPEG_LIBRARY_FEATURES = frozenset({"x264_hdr10"})
ARCHIVE_SUFFIX = ".tar.xz"
ARCHIVE_NAME = re.compile(
    r"ffmpeg-(?P<profile>play-sdk|tools|runtime|fixtures)-(?P<version>[0-9]+(?:\.[0-9]+)*)"
    r"-(?P<target>[a-z0-9_]+-[a-z0-9_]+-[a-z0-9_]+(?:-[a-z0-9_]+)?)\.tar\.xz\Z"
)
MANIFEST_KEYS = (
    "contract",
    "profile",
    "target",
    "sources",
    "producer",
    "configure_args",
    "components",
    "auto_selected",
    "external_libraries",
    "bundled_dependencies",
    "frameworks",
    "system_libraries",
    "toolchain",
    "license",
)
RUNTIME_MANIFEST_KEYS = ("libraries",)
ABSOLUTE_BUILD_TREE = re.compile(rb"[^.]/\.work/(?:build|stage)/")

COMPONENT_CATEGORIES = (
    "demuxers",
    "decoders",
    "subtitle_decoders",
    "encoders",
    "muxers",
    "parsers",
    "bsfs",
    "filters",
    "hwaccels",
    "protocols",
    "indevs",
    "devices",
)

CONFIGURE_OPTION = {
    "demuxers": "--enable-demuxer",
    "decoders": "--enable-decoder",
    "subtitle_decoders": "--enable-decoder",
    "encoders": "--enable-encoder",
    "muxers": "--enable-muxer",
    "parsers": "--enable-parser",
    "bsfs": "--enable-bsf",
    "filters": "--enable-filter",
    "hwaccels": "--enable-hwaccel",
    "protocols": "--enable-protocol",
    "indevs": "--enable-indev",
}

COMPONENT_ALIASES = {
    ("decoders", "mov_text"): "movtext",
    ("subtitle_decoders", "mov_text"): "movtext",
    ("encoders", "mov_text"): "movtext",
}

BUNDLED_LIBRARIES = {
    "dav1d": "libdav1d.a",
    "zlib": "libz.a",
    "x265": "libx265.a",
}

NETWORK_PROTOCOLS = {
    "http",
    "https",
    "ftp",
    "sftp",
    "ssh",
    "rtsp",
    "rtsps",
    "rtmp",
    "rtmps",
    "rtmpt",
    "rtmpte",
    "rtmpts",
    "hls",
    "dash",
    "smb",
    "gopher",
    "gophers",
    "dav",
    "davs",
    "webdav",
    "webdavs",
    "mms",
    "mmsh",
    "mmst",
    "rtp",
    "srtp",
    "srt",
    "udp",
    "udplite",
    "tcp",
    "tls",
    "ipfs",
    "ipns",
    "sctp",
    "rist",
}


def fail(message) -> NoReturn:
    raise SystemExit(f"error: {message}")


def read_json(path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"cannot read {path}: {exc}")


def run(command, cwd=None, env=None, capture=False, quiet=False):
    if not quiet:
        print("+ " + " ".join(shlex.quote(str(part)) for part in command))
    result = subprocess.run(
        [str(part) for part in command],
        cwd=str(cwd) if cwd else None,
        env=env,
        text=True,
        capture_output=capture,
        check=False,
    )
    if result.returncode != 0:
        detail = ""
        if capture and result.stderr:
            detail = f"\n{result.stderr.strip()}"
        fail(f"command failed ({result.returncode}): {' '.join(map(str, command))}{detail}")
    return result


def output(command):
    return run(command, capture=True, quiet=True).stdout.strip()


def jobs():
    return max(1, os.cpu_count() or 1)


def load_sources():
    try:
        lock = locks.load_sources(ROOT / "sources.lock.json")
    except locks.LockError as exc:
        fail(exc)
    for item in lock.inputs:
        if item.role == "source":
            for key in ("filename", "archive_root"):
                if not item.extra.get(key):
                    fail(f"source {item.name} lacks {key}")
    return {item.name: item for item in lock.inputs}


ARTIFACTS = ("sdk", "tools", "runtime")
TOOLS_PROGRAMS = ("ffmpeg", "ffprobe")
RUNTIME_LIBRARIES = ("libavcodec", "libavdevice", "libavfilter", "libavformat", "libavutil", "libswresample", "libswscale")
RUNTIME_VA_LIBRARIES = ("libva", "libva-drm")
MUSL_LOADER = {target.machine: target.musl_loader for target in targets.TARGETS.values() if target.is_linux}
RUNTIME_SEARCH_PATHS = {
    "linux": {"program": "$ORIGIN/../lib", "library": "$ORIGIN"},
    "macos": {"program": "@loader_path/../lib", "library": "@loader_path"},
}
LINKER_RESPONSE_FILES = {"program": "ld-program.rsp", "library": "ld-library.rsp"}


def load_profile(name):
    path = ROOT / "profiles" / f"{name}.json"
    profile = read_json(path)
    if not isinstance(profile, dict):
        fail(f"{path} must contain a profile object")
    if profile.get("profile") != name:
        fail(f"{path} does not declare profile {name}")
    if profile.get("artifact") not in ARTIFACTS:
        fail(f"{path} artifact must be one of {ARTIFACTS}")
    license_name = profile.get("license")
    if not isinstance(license_name, str) or license_name not in FFMPEG_LICENSES:
        fail(f"{path} license must be one of {sorted(FFMPEG_LICENSES)}")
    scope = profile.get("targets")
    if not isinstance(scope, dict) or not scope:
        fail(f"{path} has no target scope")
    for target, config in scope.items():
        if not isinstance(config, dict):
            fail(f"{path} target {target} must contain an object")
    problems = profile_target_problems(profile)
    if problems:
        fail(f"{path}: " + "; ".join(problems))
    return profile, path


def profile_target_problems(profile):
    if not profile.get("test_only"):
        return []
    problems = []
    if profile.get("artifact") != "tools":
        problems.append("a test-only profile must use the tools artifact")
    non_linux = sorted(
        name for name, config in profile.get("targets", {}).items() if config.get("platform") != "linux"
    )
    if non_linux:
        problems.append(f"a test-only profile builds only Linux targets, not {non_linux}")
    return problems


def target_config(profile, target):
    if target not in profile["targets"]:
        fail(f"target {target} is not in profile {profile['profile']}")
    config = profile["targets"][target]
    platform_name = config.get("platform")
    if not isinstance(platform_name, str) or not platform_name:
        fail(f"target {target} lacks a platform")
    architecture = config.get("arch")
    if not isinstance(architecture, str) or not architecture:
        fail(f"target {target} lacks an architecture")
    return config


def dedupe(values):
    seen = set()
    result = []
    for value in values:
        if value not in seen:
            seen.add(value)
            result.append(value)
    return result


def merged_components(profile, target):
    target_values = target_config(profile, target)
    merged = {}
    for layer in (profile.get("components", {}), target_values.get("components", {})):
        for category, names in layer.items():
            if category not in COMPONENT_CATEGORIES:
                fail(f"unknown component category {category}")
            if not isinstance(names, list):
                fail(f"component category {category} must be a list")
            merged.setdefault(category, [])
            merged[category].extend(names)
    return {category: dedupe(names) for category, names in merged.items() if names}


def requested_components(profile, target):
    merged = merged_components(profile, target)
    if merged.get("devices"):
        fail("producer profiles cannot request devices")
    disallowed = sorted(set(merged.get("indevs", [])) - set(ALLOWED_INDEVS))
    if disallowed:
        fail(f"producer profiles may request only the {ALLOWED_INDEVS} input devices, not {disallowed}")
    requested = {}
    for category in COMPONENT_CATEGORIES:
        if category == "subtitle_decoders":
            if merged.get(category):
                requested.setdefault("decoders", []).extend(merged[category])
        elif merged.get(category):
            requested[category] = list(merged[category])
    if requested.get("decoders"):
        requested["decoders"] = dedupe(requested["decoders"])
    return requested


def configure_component(category, name):
    return COMPONENT_ALIASES.get((category, name), name)


def require_native_host(config, target):
    try:
        host = targets.native_target().triple
    except targets.UnsupportedTargetError:
        host = None
    if host != target:
        fail(
            f"target {target} builds natively on {config['platform']} {config['arch']}; "
            f"this host is {platform.system()} {platform.machine()}"
            + ("; use scripts/linux-build.sh" if config["platform"] == "linux" else "")
        )


def musl_version():
    result = subprocess.run(["ldd", "--version"], capture_output=True, text=True, check=False)
    text = result.stdout + result.stderr
    if "musl" not in text:
        fail("Linux targets require a musl host; ldd does not report musl")
    match = re.search(r"Version ([0-9][0-9.]*)", text)
    if not match:
        fail("cannot read the musl version from ldd")
    return match.group(1)


def platform_toolchain(config):
    info = {
        "host": platform.platform(),
        "cpu_baseline": " ".join(config.get("cpu_flags", [])),
        "deployment_target": config.get("deployment_target", ""),
    }
    cc = config.get("cc", "cc")
    info["cc"] = output([cc, "--version"]).splitlines()[0]
    if config["platform"] == "macos":
        info["sdk"] = output(["xcrun", "--sdk", "macosx", "--show-sdk-path"])
        info["sdk_version"] = output(["xcrun", "--sdk", "macosx", "--show-sdk-version"])
        info["sysroot"] = info["sdk"]
    else:
        os_release = pathlib.Path("/etc/alpine-release")
        info["sdk"] = "alpine"
        info["sdk_version"] = os_release.read_text().strip() if os_release.is_file() else ""
        info["sysroot"] = output([cc, "-print-sysroot"]) or "/"
        info["libc"] = f"musl {musl_version()}"
    return info


def build_paths(profile_name, target):
    profile, _ = load_profile(profile_name)
    stage = STAGE_ROOT / target / profile_name
    build_dir = BUILD_ROOT / target / profile_name
    deps = stage if profile["artifact"] == "sdk" else build_dir / "deps"
    return stage, build_dir, deps


def configure_args_for(profile, target, build_dir, deps, toolchain):
    config = target_config(profile, target)
    requested = requested_components(profile, target)
    cc = config.get("cc", "cc")
    artifact = profile["artifact"]
    programs = ["--disable-programs"]
    if artifact in ("tools", "runtime"):
        programs += [f"--enable-{name}" for name in TOOLS_PROGRAMS]
        programs.append("--pkg-config-flags=--static")
    linkage = ["--enable-shared", "--disable-static"] if artifact == "runtime" else ["--disable-shared", "--enable-static"]
    args = [
        f"--prefix={INSTALL_PREFIX}",
        *linkage,
        *programs,
        "--disable-doc",
        "--disable-network",
        *avdevice_args(requested),
        *FFMPEG_LICENSES[profile["license"]]["configure_flags"],
        "--disable-autodetect",
        "--disable-everything",
        *(f"--enable-lib{library}" for library in config.get("external_libraries", [])),
        "--enable-zlib",
        "--enable-pic",
        f"--cc={cc}",
    ]
    extra_cflags = ["-O2", "-fPIC"]
    extra_ldflags = []
    if config["platform"] == "macos":
        args.append(f"--sysroot={toolchain['sysroot']}")
        target_version = config.get("deployment_target")
        if not target_version:
            fail(f"macOS target {target} lacks deployment_target")
        extra_cflags.append(f"-mmacosx-version-min={target_version}")
        extra_ldflags.append(f"-mmacosx-version-min={target_version}")
    else:
        args.append(f"--arch={config['arch']}")
    extra_cflags.extend(cpu_flags(config, target))
    relative_deps = os.path.relpath(deps, build_dir / "ffmpeg")
    extra_cflags.append(f"-I{relative_deps}/include")
    extra_ldflags.append(f"-L{relative_deps}/lib")
    args.append("--extra-cflags=" + " ".join(extra_cflags))
    args.append("--extra-ldflags=" + " ".join(extra_ldflags))
    if artifact == "tools" and config["platform"] == "linux":
        args.append(f"--extra-ldexeflags=-static-pie -Wl,-z,stack-size={MUSL_THREAD_STACK_BYTES}")
    if artifact == "runtime":
        args.extend(runtime_link_args(config["platform"]))
    args.extend(config.get("configure_flags", []))
    for category, names in requested.items():
        option = CONFIGURE_OPTION[category]
        for name in names:
            args.append(f"{option}={configure_component(category, name)}")
    return args


def cpu_flags(config, target):
    # The fleet CPU floor; FFmpeg's assembly still selects newer instruction sets at run time.
    flags = config.get("cpu_flags")
    if not flags:
        fail(f"target {target} lacks cpu_flags")
    return flags


def avdevice_args(requested):
    return ["--enable-avdevice"] if requested.get("indevs") else ["--disable-avdevice"]


def runtime_link_args(platform_name):
    # FFmpeg's makefiles expand LDEXEFLAGS once and LDSOFLAGS twice before the shell sees them,
    # so a literal $ORIGIN cannot pass through configure flags; GNU ld reads it from a response file.
    search = RUNTIME_SEARCH_PATHS[platform_name]
    if platform_name == "macos":
        return [
            "--install-name-dir=@rpath",
            f"--extra-ldexeflags=-Wl,-rpath,{search['program']}",
            f"--extra-ldsoflags=-Wl,-rpath,{search['library']}",
        ]
    stack = f"-Wl,-z,stack-size={MUSL_THREAD_STACK_BYTES}"
    return [
        f"--extra-ldexeflags=-Wl,@../{LINKER_RESPONSE_FILES['program']} {stack} -static-libgcc",
        f"--extra-ldsoflags=-Wl,@../{LINKER_RESPONSE_FILES['library']} {stack} -static-libgcc",
    ]


def linker_response(search_path):
    return f"--enable-new-dtags\n-rpath\n{search_path}\n"


def write_linker_responses(build_dir):
    for role, filename in LINKER_RESPONSE_FILES.items():
        (build_dir / filename).write_text(linker_response(RUNTIME_SEARCH_PATHS["linux"][role]))


def dep_env(config, deps, toolchain):
    env = os.environ.copy()
    env["TMPDIR"] = str(TMP_ROOT)
    env["CC"] = config.get("cc", "cc")
    env["PKG_CONFIG_PATH"] = str(deps / "lib" / "pkgconfig")
    env["PKG_CONFIG_LIBDIR"] = str(deps / "lib" / "pkgconfig")
    cflags = ["-O2", "-fPIC", prefix_map_flag()]
    ldflags = []
    if config["platform"] == "macos":
        cflags.extend(["-isysroot", toolchain["sdk"]])
        cflags.append(f"-mmacosx-version-min={config['deployment_target']}")
        ldflags.extend(["-isysroot", toolchain["sdk"]])
        ldflags.append(f"-mmacosx-version-min={config['deployment_target']}")
        env["MACOSX_DEPLOYMENT_TARGET"] = config["deployment_target"]
    cflags.extend(config["cpu_flags"])
    env["CFLAGS"] = " ".join(cflags)
    env["CXXFLAGS"] = env["CFLAGS"]
    env["LDFLAGS"] = " ".join(ldflags)
    return env


SYSTEM_PKG_CONFIG_DIRS = ("/usr/lib/pkgconfig", "/usr/share/pkgconfig")


def prefix_map_flag():
    return f"-ffile-prefix-map={ROOT}=."


def ffmpeg_env(config, deps):
    env = os.environ.copy()
    env["TMPDIR"] = str(TMP_ROOT)
    for variable in ("CFLAGS", "ASFLAGS", "OBJCFLAGS"):
        env[variable] = prefix_map_flag()
    search = [str(deps / "lib" / "pkgconfig")]
    if config.get("system_libraries"):
        search.extend(SYSTEM_PKG_CONFIG_DIRS)
    env["PKG_CONFIG_PATH"] = search[0]
    env["PKG_CONFIG_LIBDIR"] = os.pathsep.join(search)
    return env


def fetch_source(name, source):
    print(f"fetch {name} {source.version} sha256 {source.sha256}")
    try:
        locks.fetch_input(source, CACHE / source.extra["filename"])
    except locks.FetchError as exc:
        fail(exc)


def fetch_profile_sources(profile, lock):
    names = profile.get("sources")
    if not isinstance(names, list) or not names:
        fail(f"profile {profile['profile']} has no sources")
    for name in names:
        if name not in lock:
            fail(f"profile {profile['profile']} references unknown source {name}")
        fetch_source(name, lock[name])


def extract_source(source, destination):
    destination.mkdir(parents=True, exist_ok=True)
    filename, archive_root = source.extra["filename"], source.extra["archive_root"]
    run(["tar", "-xf", str(CACHE / filename), "-C", str(destination)])
    root = destination / archive_root
    if not root.is_dir():
        fail(f"archive {filename} did not contain {archive_root}")
    return root


def build_zlib(source, source_dir, build_dir, prefix, env, config):
    run(["./configure", f"--prefix={prefix}", "--static"], cwd=source_dir, env=env)
    run(["make", f"-j{jobs()}"], cwd=source_dir, env=env)
    run(["make", "install"], cwd=source_dir, env=env)


def build_dav1d(source, source_dir, build_dir, prefix, env, config):
    if build_dir.exists():
        shutil.rmtree(build_dir)
    run(
        [
            "meson",
            "setup",
            str(build_dir),
            str(source_dir),
            f"--prefix={prefix}",
            "--libdir=lib",
            "--buildtype=release",
            "--default-library=static",
            "-Denable_tools=false",
            "-Denable_tests=false",
        ],
        env=env,
    )
    run(["ninja", "-C", str(build_dir), "install"], env=env)


def build_libdrm(source, source_dir, build_dir, prefix, env, config):
    if config["platform"] != "linux":
        return
    run(["meson", "setup", str(build_dir), str(source_dir), f"--prefix={prefix}",
         "--libdir=lib", "--buildtype=release", "--default-library=static",
         "--auto-features=disabled", "-Db_staticpic=true", "-Dtests=false"], env=env)
    run(["ninja", "-C", str(build_dir), "install"], env=env)


def build_libva(source, source_dir, build_dir, prefix, env, config):
    if config["platform"] != "linux":
        return
    env = env.copy()
    env["LDFLAGS"] = f"-Wl,-rpath,$ORIGIN -Wl,-z,stack-size={MUSL_THREAD_STACK_BYTES}"
    run(["meson", "setup", str(build_dir), str(source_dir), f"--prefix={prefix}",
         "--libdir=lib", "--buildtype=release", "-Dprefer_static=true",
         "--sysconfdir=/etc", "-Ddriverdir=/usr/lib/dri", "-Dwith_x11=no", "-Dwith_glx=no",
         "-Dwith_wayland=no", "-Dwith_win32=no"], env=env)
    run(["ninja", "-C", str(build_dir), "install"], env=env)


def cmake_build(build_dir, source_dir, prefix, env, options):
    if build_dir.exists():
        shutil.rmtree(build_dir)
    run(
        [
            "cmake",
            "-S",
            str(source_dir),
            "-B",
            str(build_dir),
            f"-DCMAKE_INSTALL_PREFIX={prefix}",
            "-DCMAKE_BUILD_TYPE=Release",
            "-DCMAKE_POSITION_INDEPENDENT_CODE=ON",
            *options,
        ],
        env=env,
    )
    run(["cmake", "--build", str(build_dir), "-j", str(jobs())], env=env)
    run(["cmake", "--install", str(build_dir)], env=env)


def build_x264(source, source_dir, build_dir, prefix, env, config):
    run(
        ["./configure", f"--prefix={prefix}", "--disable-cli", "--enable-static", "--disable-shared", "--enable-pic"],
        cwd=source_dir,
        env=env,
    )
    run(["make", f"-j{jobs()}"], cwd=source_dir, env=env)
    run(["make", "install"], cwd=source_dir, env=env)


def build_x265(source, source_dir, build_dir, prefix, env, config):
    cmake_build(
        build_dir,
        source_dir / "source",
        prefix,
        env,
        ["-DENABLE_SHARED=OFF", "-DENABLE_CLI=OFF", "-DENABLE_ASSEMBLY=ON", "-DCMAKE_POLICY_VERSION_MINIMUM=3.5"],
    )
    pc = prefix / "lib" / "pkgconfig" / "x265.pc"
    drop_shared_libgcc(pc)
    if config["platform"] == "linux":
        cxx = config.get("cxx", "c++")
        archive = output([cxx, "-print-file-name=libstdc++.a"])
        libgcc = output([cxx, "-print-file-name=libgcc.a"])
        for library in (archive, libgcc):
            if not pathlib.Path(library).is_file():
                fail(f"static C++ runtime archive not found: {library}")
        static_libstdcxx(pc, archive, libgcc)


def drop_shared_libgcc(pc_path):
    # x265's CMake copies the C++ compiler's implicit link libraries, including the
    # shared-only -lgcc_s, into Libs.private; a static link resolves them from -lgcc.
    lines = []
    for line in pc_path.read_text().splitlines():
        if line.startswith("Libs.private:"):
            line = " ".join(flag for flag in line.split(" ") if flag != "-lgcc_s")
        lines.append(line)
    pc_path.write_text("\n".join(lines) + "\n")


def static_libstdcxx(pc_path, archive, libgcc):
    cxx_library = pathlib.Path(archive)
    gcc_library = pathlib.Path(libgcc)
    lines = []
    for line in pc_path.read_text().splitlines():
        if line.startswith("Libs.private:"):
            line = line.replace(
                "-lstdc++", f"-L{cxx_library.parent} -l:{cxx_library.name}"
            ).replace(
                "-lgcc", f"-L{gcc_library.parent} -l:{gcc_library.name}"
            )
        lines.append(line)
    temporary = pc_path.with_name(pc_path.name + ".tmp")
    try:
        temporary.write_text("\n".join(lines) + "\n")
        os.replace(temporary, pc_path)
    finally:
        temporary.unlink(missing_ok=True)


def build_svtav1(source, source_dir, build_dir, prefix, env, config):
    cmake_build(
        build_dir,
        source_dir,
        prefix,
        env,
        [
            "-DBUILD_SHARED_LIBS=OFF",
            "-DBUILD_APPS=OFF",
            "-DBUILD_TESTING=OFF",
            "-DSVT_AV1_LTO=OFF",
            "-DNATIVE=OFF",
        ],
    )


VPX_TARGETS = {"x86_64": "x86_64-linux-gcc", "aarch64": "arm64-linux-gcc"}


def build_vpx(source, source_dir, build_dir, prefix, env, config):
    run(
        [
            "./configure",
            f"--target={VPX_TARGETS[config['arch']]}",
            f"--prefix={INSTALL_PREFIX}",
            "--disable-shared",
            "--enable-static",
            "--disable-examples",
            "--disable-tools",
            "--disable-docs",
            "--disable-unit-tests",
            "--enable-pic",
        ],
        cwd=source_dir,
        env=env,
    )
    run(["make", f"-j{jobs()}"], cwd=source_dir, env=env)
    run(["make", "install", f"DIST_DIR={prefix}"], cwd=source_dir, env=env)
    set_pc_prefix(prefix / "lib" / "pkgconfig" / "vpx.pc", prefix)


def set_pc_prefix(pc_path, prefix):
    # libvpx embeds its configure arguments in vpx_codec_build_config(), so it is
    # configured with the neutral install prefix and its .pc is pointed at the real one.
    lines = [
        f"prefix={prefix}" if line.startswith("prefix=") else line
        for line in pc_path.read_text().splitlines()
    ]
    pc_path.write_text("\n".join(lines) + "\n")


def build_lame(source, source_dir, build_dir, prefix, env, config):
    run(
        [
            "./configure",
            f"--prefix={prefix}",
            "--disable-shared",
            "--enable-static",
            "--disable-frontend",
            "--disable-decoder",
            "--enable-nasm",
        ],
        cwd=source_dir,
        env=env,
    )
    run(["make", f"-j{jobs()}"], cwd=source_dir, env=env)
    run(["make", "install"], cwd=source_dir, env=env)


def build_opus(source, source_dir, build_dir, prefix, env, config):
    run(
        [
            "./configure",
            f"--prefix={prefix}",
            "--disable-shared",
            "--enable-static",
            "--disable-doc",
            "--disable-extra-programs",
        ],
        cwd=source_dir,
        env=env,
    )
    run(["make", f"-j{jobs()}"], cwd=source_dir, env=env)
    run(["make", "install"], cwd=source_dir, env=env)


def build_aom(source, source_dir, build_dir, prefix, env, config):
    cmake_build(
        build_dir,
        source_dir,
        prefix,
        env,
        [
            "-DBUILD_SHARED_LIBS=OFF",
            "-DENABLE_APPS=OFF",
            "-DENABLE_EXAMPLES=OFF",
            "-DENABLE_DOCS=OFF",
            "-DENABLE_TESTS=OFF",
            "-DENABLE_TESTDATA=OFF",
            "-DENABLE_TOOLS=OFF",
        ],
    )


def build_webp(source, source_dir, build_dir, prefix, env, config):
    run(
        [
            "./configure",
            f"--prefix={prefix}",
            "--disable-shared",
            "--enable-static",
            "--disable-gl",
            "--disable-sdl",
            "--disable-png",
            "--disable-jpeg",
            "--disable-tiff",
            "--disable-gif",
        ],
        cwd=source_dir,
        env=env,
    )
    run(["make", f"-j{jobs()}"], cwd=source_dir, env=env)
    run(["make", "install"], cwd=source_dir, env=env)


def build_ogg(source, source_dir, build_dir, prefix, env, config):
    run(
        ["./configure", f"--prefix={prefix}", "--disable-shared", "--enable-static"],
        cwd=source_dir,
        env=env,
    )
    run(["make", f"-j{jobs()}"], cwd=source_dir, env=env)
    run(["make", "install"], cwd=source_dir, env=env)


def build_vorbis(source, source_dir, build_dir, prefix, env, config):
    run(
        ["./configure", f"--prefix={prefix}", "--disable-shared", "--enable-static"],
        cwd=source_dir,
        env=env,
    )
    run(["make", f"-j{jobs()}"], cwd=source_dir, env=env)
    run(["make", "install"], cwd=source_dir, env=env)


def build_theora(source, source_dir, build_dir, prefix, env, config):
    run(
        [
            "./configure",
            f"--prefix={prefix}",
            "--disable-shared",
            "--enable-static",
            "--disable-asm",
            "--disable-doc",
            "--disable-examples",
        ],
        cwd=source_dir,
        env=env,
    )
    run(["make", f"-j{jobs()}"], cwd=source_dir, env=env)
    run(["make", "install"], cwd=source_dir, env=env)


DEPENDENCY_BUILDERS = {
    "libdrm": build_libdrm,
    "libva": build_libva,
    "zlib": build_zlib,
    "dav1d": build_dav1d,
    "x264": build_x264,
    "x265": build_x265,
    "svtav1": build_svtav1,
    "vpx": build_vpx,
    "lame": build_lame,
    "opus": build_opus,
    "aom": build_aom,
    "webp": build_webp,
    "ogg": build_ogg,
    "vorbis": build_vorbis,
    "theora": build_theora,
}


def normalize_pc(stage):
    pc_dir = stage / "lib" / "pkgconfig"
    if not pc_dir.is_dir():
        fail(f"no pkg-config directory in {stage}")
    stage_prefix = "${pcfiledir}/../.."
    for pc in sorted(pc_dir.glob("*.pc")):
        text = pc.read_text()
        text = text.replace(str(stage), stage_prefix).replace(INSTALL_PREFIX, stage_prefix)
        lines = []
        for line in text.splitlines():
            if line.startswith("prefix="):
                lines.append(f"prefix={stage_prefix}")
            elif line.startswith("exec_prefix="):
                lines.append("exec_prefix=${prefix}")
            elif line.startswith("libdir="):
                lines.append("libdir=${prefix}/lib")
            elif line.startswith("includedir="):
                lines.append("includedir=${prefix}/include")
            elif line.startswith("sharedlibdir="):
                lines.append("sharedlibdir=${libdir}")
            else:
                lines.append(line)
        pc.write_text("\n".join(lines) + "\n")


def drop_static_link_flags(stage):
    for pc in sorted((stage / "lib" / "pkgconfig").glob("*.pc")):
        lines = ["Libs.private:" if line.startswith("Libs.private:") else line for line in pc.read_text().splitlines()]
        pc.write_text("\n".join(lines) + "\n")


def prune_stage(stage, artifact):
    trees = ["share/man", "share/ffmpeg", "share/doc", "share/examples"]
    files = []
    if artifact == "sdk":
        files += [f"bin/{name}" for name in (*TOOLS_PROGRAMS, "ffplay")]
    elif artifact == "runtime":
        files.append("bin/ffplay")
    else:
        trees += ["include", "lib"]
    for relative in trees:
        path = stage / relative
        if path.exists():
            shutil.rmtree(path)
    for relative in files:
        path = stage / relative
        if path.exists():
            path.unlink()
    bin_dir = stage / "bin"
    if bin_dir.is_dir() and not any(bin_dir.iterdir()):
        bin_dir.rmdir()


def parse_components(build_dir):
    path = build_dir / "config_components.h"
    if not path.is_file():
        fail(f"missing {path}")
    kind_map = {
        "DECODER": "decoders",
        "DEMUXER": "demuxers",
        "PARSER": "parsers",
        "BSF": "bsfs",
        "FILTER": "filters",
        "HWACCEL": "hwaccels",
        "PROTOCOL": "protocols",
        "ENCODER": "encoders",
        "MUXER": "muxers",
        "DEVICE": "devices",
        "INDEV": "indevs",
        "OUTDEV": "outdevs",
    }
    pattern = re.compile(
        r"^#define CONFIG_(\w+)_(DECODER|DEMUXER|PARSER|BSF|FILTER|HWACCEL|"
        r"PROTOCOL|ENCODER|MUXER|DEVICE|INDEV|OUTDEV) 1$"
    )
    components = {}
    for line in path.read_text().splitlines():
        match = pattern.match(line)
        if not match:
            continue
        name, kind = match.groups()
        components.setdefault(kind_map[kind], set()).add(name.lower())
    return {category: sorted(names) for category, names in components.items()}


def parse_config_mak(build_dir):
    path = build_dir / "ffbuild" / "config.mak"
    if not path.is_file():
        fail(f"missing {path}")
    return path.read_text()


def parse_external_libraries(config_mak):
    libraries = set()
    for line in config_mak.splitlines():
        match = re.match(r"^CONFIG_LIB([A-Z0-9_]+)=yes$", line)
        if not match:
            continue
        name = match.group(1).lower()
        if name.endswith(
            ("_decoder", "_encoder", "_parser", "_bsf", "_filter", "_demuxer",
             "_muxer", "_hwaccel", "_protocol")
        ):
            continue
        if name in FFMPEG_LIBRARY_FEATURES:
            continue
        libraries.add(name.removeprefix("lib"))
    return sorted(libraries)


def parse_configuration(config_mak):
    for line in config_mak.splitlines():
        if line.startswith("FFMPEG_CONFIGURATION="):
            return line.split("=", 1)[1]
    return ""


def auto_selected(requested, resolved):
    selected = {}
    for category, names in resolved.items():
        wanted = {configure_component(category, name) for name in requested.get(category, [])}
        extra = sorted(set(names) - wanted)
        if extra:
            selected[category] = extra
    return selected


def device_problems(requested, resolved):
    allowed = set(requested.get("indevs", [])) & set(ALLOWED_INDEVS)
    return sorted(set(resolved.get("indevs", [])) - allowed)


def component_problems(requested, resolved):
    problems = []
    for category in ("encoders", "muxers", "devices", "outdevs"):
        names = set(resolved.get(category, []))
        if names:
            problems.append(f"{category} enabled: {sorted(names)}")
    problems.extend(f"input device enabled: {name}" for name in device_problems(requested, resolved))
    protocols = set(resolved.get("protocols", []))
    allowed = set(requested.get("protocols", []))
    extra = protocols - allowed
    if extra:
        problems.append(f"protocols outside profile: {sorted(extra)}")
    network = protocols & NETWORK_PROTOCOLS
    if network:
        problems.append(f"network protocols enabled: {sorted(network)}")
    for category, names in requested.items():
        wanted = {configure_component(category, name) for name in names}
        missing = wanted - set(resolved.get(category, []))
        if missing:
            problems.append(f"missing {category}: {sorted(missing)}")
    return problems


def build_fingerprint(profile_path, target, profile_name, args, toolchain):
    digest = hashlib.sha256()
    for path in (ROOT / "build.py", ROOT / "sources.lock.json", ROOT / "patches/ffmpeg-owned-help.patch", profile_path):
        digest.update(path.read_bytes())
    digest.update(
        json.dumps(
            {
                "target": target,
                "profile": profile_name,
                "configure_args": args,
                "toolchain": toolchain,
                "python": sys.version,
                "machine": platform.machine(),
                "system": platform.system(),
            },
            sort_keys=True,
        ).encode()
    )
    return digest.hexdigest()


def finish_programs(config, stage):
    for name in TOOLS_PROGRAMS:
        binary = stage / "bin" / name
        if config["platform"] == "macos":
            run(["strip", str(binary)])
            run(["codesign", "--force", "--sign", "-", str(binary)])
        else:
            run(["strip", "--strip-all", str(binary)])


def sign_libraries(config, stage):
    if config["platform"] != "macos":
        return
    for path in sorted((stage / "lib").glob("*.dylib")):
        if not path.is_symlink():
            run(["codesign", "--force", "--sign", "-", str(path)])


def license_files(profile):
    return {
        "ffmpeg": FFMPEG_LICENSES[profile["license"]]["ffmpeg_files"],
        **{name: DEPENDENCY_LICENSE_FILES[name] for name in profile["sources"] if name != "ffmpeg"},
    }


def notice_paths(profile):
    paths = ["README"]
    for name, files in license_files(profile).items():
        paths.extend(f"share/licenses/{name}/{filename}" for filename in files)
    return paths


def development_link(library, platform_name):
    return f"lib/{library}.dylib" if platform_name == "macos" else f"lib/{library}.so"


def stage_complete(stage, profile, platform_name):
    artifact = profile["artifact"]
    if not all((stage / path).is_file() for path in notice_paths(profile)):
        return False
    if artifact == "tools":
        required = (*(f"bin/{name}" for name in TOOLS_PROGRAMS), "share/ffmpeg-build/manifest.json")
        return all((stage / path).is_file() for path in required)
    if artifact == "runtime":
        required = (
            *(f"bin/{name}" for name in TOOLS_PROGRAMS),
            "include/libavutil/ffversion.h",
            *(development_link(library, platform_name) for library in RUNTIME_LIBRARIES),
            *(f"lib/pkgconfig/{library}.pc" for library in RUNTIME_LIBRARIES),
            *(f"lib/{library}.so.2" for library in RUNTIME_VA_LIBRARIES if platform_name == "linux"),
            "share/ffmpeg-build/manifest.json",
        )
        return all((stage / path).is_file() for path in required)
    required = (
        "include/libavutil/ffversion.h",
        "lib/libavcodec.a",
        "lib/libavformat.a",
        "lib/libavfilter.a",
        "lib/libavutil.a",
        "lib/libswresample.a",
        "lib/libswscale.a",
        "lib/libdav1d.a",
        "lib/libz.a",
        "lib/pkgconfig/libavcodec.pc",
        "lib/pkgconfig/libavfilter.pc",
        "lib/pkgconfig/libavformat.pc",
        "lib/pkgconfig/libavutil.pc",
        "lib/pkgconfig/libswresample.pc",
        "lib/pkgconfig/libswscale.pc",
        "lib/pkgconfig/dav1d.pc",
        "lib/pkgconfig/zlib.pc",
        "include/dav1d/dav1d.h",
        "include/zlib.h",
        "share/ffmpeg-build/manifest.json",
    )
    return all((stage / path).is_file() for path in required)


COMMIT = re.compile(r"[0-9a-f]{40}\Z")


def git_commit():
    commit = output(["git", "-C", str(ROOT), "rev-parse", "HEAD"])
    if not COMMIT.match(commit):
        fail(f"git rev-parse HEAD returned {commit!r}, not a commit hash")
    return commit


def manifest_for(profile, target, build_dir, stage, args, toolchain):
    config = target_config(profile, target)
    requested = requested_components(profile, target)
    resolved = parse_components(build_dir)
    config_mak = parse_config_mak(build_dir)
    sources = {}
    lock = load_sources()
    for name in profile["sources"]:
        source = lock[name]
        sources[name] = {
            "version": source.version,
            "sha256": source.sha256,
            "url": source.url,
        }
    manifest = {
        "contract": 1,
        "profile": profile["profile"],
        "target": target,
        "sources": sources,
        "producer": {
            "repository": "laputa-systems/ffmpeg-build",
            "commit": git_commit(),
        },
        "configure_args": args,
        "configure": parse_configuration(config_mak),
        "components": resolved,
        "requested_components": requested,
        "auto_selected": auto_selected(requested, resolved),
        "external_libraries": parse_external_libraries(config_mak),
        "bundled_dependencies": config.get("bundled_dependencies", []),
        "frameworks": config.get("frameworks", []),
        "system_libraries": config.get("system_libraries", []),
        "toolchain": toolchain,
        "license": parse_license(build_dir),
    }
    if profile["artifact"] == "runtime":
        manifest["libraries"] = runtime_libraries_manifest(stage, config["platform"])
    return manifest


def parse_license(ffmpeg_build):
    match = re.search(r'#define FFMPEG_LICENSE "([^"]+)"', (ffmpeg_build / "config.h").read_text())
    if not match:
        fail(f"no FFMPEG_LICENSE in {ffmpeg_build / 'config.h'}")
    return match.group(1)


def install_notices(profile, target, sources, stage):
    for name, files in license_files(profile).items():
        destination = stage / "share" / "licenses" / name
        destination.mkdir(parents=True, exist_ok=True)
        for filename in files:
            shutil.copyfile(sources[name] / filename, destination / filename)
    if profile["artifact"] == "sdk":
        contents = (
            "include/            FFmpeg, dav1d, and zlib headers\n"
            "lib/*.a             static FFmpeg libraries, libdav1d.a, libz.a\n"
            "lib/pkgconfig/      relocatable pkg-config files; use pkg-config --static\n"
        )
    elif profile["artifact"] == "runtime":
        contents = (
            "bin/ffmpeg, bin/ffprobe   headless; no network protocols; lavfi is the only device; load lib/ relative to bin/\n"
            "lib/                shared libavcodec, libavdevice, libavformat, libavfilter, libavutil, libswresample, libswscale\n"
            "                    with dav1d and zlib linked in; keep the version symlinks\n"
            "include/            FFmpeg headers\n"
            "lib/pkgconfig/      relocatable pkg-config files for shared linking (prefix=${pcfiledir}/../..)\n"
        )
    elif profile.get("test_only"):
        contents = "bin/ffmpeg, bin/ffprobe   static, test-only fixture generator; not a runtime; GPL\n"
    else:
        contents = "bin/ffmpeg, bin/ffprobe   static, headless; no network protocols; lavfi is the only device\n"
    (stage / "README").write_text(
        f"FFmpeg {profile['profile']} for {target}\n"
        "Built by https://github.com/laputa-systems/ffmpeg-build from pinned upstream sources.\n\n"
        + contents
        + "share/ffmpeg-build/manifest.json   sources, configuration, components, toolchain\n"
        + f"share/licenses/     upstream licenses and notices for {', '.join(license_files(profile))}\n"
    )


def write_manifest(stage, manifest):
    path = stage / "share" / "ffmpeg-build" / "manifest.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    print(f"wrote {path}")


def build(target, profile_name):
    lock = load_sources()
    profile, profile_path = load_profile(profile_name)
    config = target_config(profile, target)
    require_native_host(config, target)
    artifact = profile["artifact"]
    stage, build_dir, deps = build_paths(profile_name, target)
    toolchain = platform_toolchain(config)
    args = configure_args_for(profile, target, build_dir, deps, toolchain)
    fingerprint = build_fingerprint(profile_path, target, profile_name, args, toolchain)
    stamp_path = build_dir / "stamp.json"
    if stamp_path.is_file() and stage_complete(stage, profile, config["platform"]):
        try:
            stamp: object = json.loads(stamp_path.read_text(encoding="utf-8"))
        except (FileNotFoundError, UnicodeDecodeError, json.JSONDecodeError):
            stamp = None
        except OSError as exc:
            fail(f"cannot read {stamp_path}: {exc}")
        if isinstance(stamp, dict) and stamp.get("fingerprint") == fingerprint:
            print(f"up to date: {stage}")
            return

    fetch_profile_sources(profile, lock)
    TMP_ROOT.mkdir(parents=True, exist_ok=True)
    if build_dir.exists():
        shutil.rmtree(build_dir)
    if stage.exists():
        shutil.rmtree(stage)
    build_dir.mkdir(parents=True)
    stage.mkdir(parents=True)
    if artifact == "runtime" and config["platform"] == "linux":
        write_linker_responses(build_dir)

    source_root = build_dir / "src"
    sources = {name: extract_source(lock[name], source_root) for name in profile["sources"]}
    ffmpeg_source = sources["ffmpeg"]
    run(["patch", "-p1", "-i", ROOT / "patches/ffmpeg-owned-help.patch"], cwd=ffmpeg_source)
    (ffmpeg_source / "VERSION").write_text(lock["ffmpeg"].version + "\n")

    env = dep_env(config, deps, toolchain)
    for name in profile["sources"]:
        if name == "ffmpeg":
            continue
        builder = DEPENDENCY_BUILDERS.get(name)
        if not builder:
            fail(f"no builder for source {name}")
        print(f"build {name} {lock[name].version}")
        builder(lock[name], sources[name], build_dir / name, deps, env, config)

    ffmpeg_build = build_dir / "ffmpeg"
    ffmpeg_build.mkdir()
    print(f"configure FFmpeg {lock['ffmpeg'].version}")
    run([str(ffmpeg_source / "configure"), *args], cwd=ffmpeg_build, env=ffmpeg_env(config, deps))
    print(f"build FFmpeg {lock['ffmpeg'].version}")
    run(["make", f"-j{jobs()}"], cwd=ffmpeg_build, env=ffmpeg_env(config, deps))
    install_root = build_dir / "install"
    run(["make", "install", f"DESTDIR={install_root}"], cwd=ffmpeg_build, env=ffmpeg_env(config, deps))
    shutil.copytree(install_root / INSTALL_PREFIX.lstrip("/"), stage, symlinks=True, dirs_exist_ok=True)
    shutil.rmtree(install_root)

    if artifact == "runtime" and config["platform"] == "linux":
        for name in RUNTIME_VA_LIBRARIES:
            shutil.copyfile(deps / "lib" / f"{name}.so.2", stage / "lib" / f"{name}.so.2")

    prune_stage(stage, artifact)
    install_notices(profile, target, sources, stage)
    if artifact in ("tools", "runtime"):
        finish_programs(config, stage)
    if artifact == "runtime":
        sign_libraries(config, stage)
    if artifact in ("sdk", "runtime"):
        normalize_pc(stage)
    if artifact == "runtime":
        drop_static_link_flags(stage)
    manifest = manifest_for(profile, target, ffmpeg_build, stage, args, toolchain)
    write_manifest(stage, manifest)
    if not stage_complete(stage, profile, config["platform"]):
        fail(f"stage is incomplete after build: {stage}")
    stamp = {
        "fingerprint": fingerprint,
        "target": target,
        "profile": profile_name,
        "sources": {
            name: {
                "version": lock[name].version,
                "sha256": lock[name].sha256,
            }
            for name in profile["sources"]
        },
        "profile_sha256": hashing.sha256_file(profile_path),
        "build_py_sha256": hashing.sha256_file(ROOT / "build.py"),
        "flags": args,
        "toolchain": toolchain,
    }
    stamp_path.write_text(json.dumps(stamp, indent=2, sort_keys=True) + "\n")
    print(f"staged {stage}")


ELF_MACHINE = {
    "x86_64": "x86-64",
    "aarch64": "ARM aarch64",
}

FFMPEG_ARCH_DEFINE = {
    "x86_64": "ARCH_X86_64",
    "aarch64": "ARCH_AARCH64",
}

HOST_CPU_FLAGS = re.compile(r"-m(?:arch|cpu|tune)=native\b")


COMPILE_FLAG_VARIABLES = re.compile(r"^(?:CPPFLAGS|CFLAGS|CXXFLAGS|ASFLAGS|LDFLAGS|LDEXEFLAGS)=(.*)$", re.MULTILINE)


def host_cpu_flag_problems(config_mak, arch):
    flags = " ".join(COMPILE_FLAG_VARIABLES.findall(config_mak))
    problems = []
    if HOST_CPU_FLAGS.search(flags):
        problems.append("host-specific -march/-mcpu/-mtune=native")
    if arch == "aarch64" and re.search(r"-m(?:sse|avx|mmx|64\b)", flags):
        problems.append("x86 code-generation flag on aarch64")
    return problems


def pc_declares(pc_texts, library):
    flag = "-l" + library.removeprefix("lib")
    for text in pc_texts:
        for line in text.splitlines():
            key = line.split(":", 1)[0]
            if key in ("Requires", "Requires.private") and re.search(
                rf"(?:^|[\s,:]){re.escape(library)}(?:[\s,]|$)", line
            ):
                return True
            if key in ("Libs", "Libs.private") and re.search(
                rf"(?:^|\s){re.escape(flag)}(?:\s|$)", line
            ):
                return True
    return False


class Audit:
    def __init__(self):
        self.results = []

    def case(self, name, ok, detail=""):
        status = "PASS" if ok else "FAIL"
        line = f"{status} audit: {name}"
        if detail and not ok:
            line += f": {detail}"
        print(line)
        self.results.append(bool(ok))

    def finish(self):
        passed = sum(1 for result in self.results if result)
        failed = len(self.results) - passed
        print(f"TOTAL {passed} passed, {failed} failed")
        return 0 if failed == 0 else 1


def parse_stage_manifest(path: pathlib.Path) -> dict:
    manifest: object = json.loads(path.read_text())
    if not isinstance(manifest, dict):
        raise TypeError("manifest root must be an object")
    if not manifest:
        raise TypeError("manifest root must not be empty")
    sources = manifest.get("sources", {})
    if not isinstance(sources, dict):
        raise TypeError("manifest sources must be an object")
    for name, source in sources.items():
        if not isinstance(source, dict):
            raise TypeError(f"manifest source {name} must be an object")
    producer = manifest.get("producer", {})
    if not isinstance(producer, dict):
        raise TypeError("manifest producer must be an object")
    if not isinstance(producer.get("commit", ""), str):
        raise TypeError("manifest producer.commit must be a string")
    toolchain = manifest.get("toolchain", {})
    if not isinstance(toolchain, dict):
        raise TypeError("manifest toolchain must be an object")
    for field in ("cc", "sysroot", "cpu_baseline", "libc"):
        if not isinstance(toolchain.get(field, ""), str):
            raise TypeError(f"manifest toolchain.{field} must be a string")
    libraries = manifest.get("libraries", {})
    if not isinstance(libraries, dict):
        raise TypeError("manifest libraries must be an object")
    for name, library in libraries.items():
        if not isinstance(library, dict):
            raise TypeError(f"manifest libraries.{name} must be an object")
        if not isinstance(library.get("file", ""), str):
            raise TypeError(f"manifest libraries.{name}.file must be a string")
        links = library.get("links", [])
        if not isinstance(links, list) or not all(isinstance(link, str) for link in links):
            raise TypeError(f"manifest libraries.{name}.links must be a list of strings")
    return manifest


def read_manifest(check, stage):
    path = stage / "share" / "ffmpeg-build" / "manifest.json"
    if not path.is_file():
        check.case("manifest readable", False, f"missing {path}")
        return {}
    try:
        manifest = parse_stage_manifest(path)
    except (TypeError, ValueError) as exc:
        check.case("manifest readable", False, str(exc))
        return {}
    check.case("manifest readable", True)
    return manifest


def mismatched_source_pins(manifest, profile, lock):
    sources = manifest.get("sources", {})
    return [
        name for name in profile["sources"]
        if sources.get(name, {}).get("sha256") != lock[name].sha256
    ]


def audit(target, profile_name):
    lock = load_sources()
    profile, _ = load_profile(profile_name)
    config = target_config(profile, target)
    require_native_host(config, target)
    artifact = profile["artifact"]
    stage, build_dir, deps = build_paths(profile_name, target)
    check = Audit()
    case = check.case

    if not build_dir.is_dir():
        fail(f"missing build tree {build_dir}; run build first")
    if not stage.is_dir():
        fail(f"missing stage {stage}; run build first")

    ffmpeg_build = build_dir / "ffmpeg"
    resolved = parse_components(ffmpeg_build)
    config_mak = parse_config_mak(ffmpeg_build)
    requested = requested_components(profile, target)
    args = configure_args_for(profile, target, build_dir, deps, platform_toolchain(config))
    configuration = parse_configuration(config_mak)
    external_libraries = parse_external_libraries(config_mak)
    selected = auto_selected(requested, resolved)

    devices = sorted(set(resolved.get("devices", [])) | set(resolved.get("outdevs", [])))
    case("no devices or output devices", not devices, f"devices: {devices}")
    extra_indevs = device_problems(requested, resolved)
    case(f"input devices limited to {list(ALLOWED_INDEVS)}", not extra_indevs, f"indevs: {extra_indevs}")
    case(
        "libavdevice only for requested input devices",
        ("--enable-avdevice" in configuration) == bool(requested.get("indevs")),
        f"indevs requested: {requested.get('indevs')}",
    )
    if artifact == "sdk":
        for category in ("encoders", "muxers"):
            names = resolved.get(category, [])
            case(f"no {category}", not names, f"{category}: {names}")
    else:
        for category in ("encoders", "muxers"):
            extra = selected.get(category, [])
            case(f"no unrequested {category}", not extra, f"{category}: {extra}")
    if artifact == "tools":
        case("no hardware decode", not resolved.get("hwaccels"), f"hwaccels: {resolved.get('hwaccels')}")
    if artifact == "runtime":
        case("no unrequested hwaccels", not selected.get("hwaccels"), f"hwaccels: {selected.get('hwaccels')}")
        case(
            "shared libraries only",
            re.search(r"^CONFIG_SHARED=yes$", config_mak, re.MULTILINE) is not None
            and re.search(r"^CONFIG_STATIC=yes$", config_mak, re.MULTILINE) is None,
        )

    protocols = set(resolved.get("protocols", []))
    allowed_protocols = set(requested.get("protocols", []))
    case(
        "protocols allowed",
        protocols <= allowed_protocols,
        f"extra: {sorted(protocols - allowed_protocols)}",
    )
    case(
        "no network protocols",
        not (protocols & NETWORK_PROTOCOLS),
        f"network: {sorted(protocols & NETWORK_PROTOCOLS)}",
    )
    case(
        "network disabled in configure",
        "--disable-network" in configuration,
        "configuration lacks --disable-network",
    )

    for category, names in requested.items():
        wanted = {configure_component(category, name) for name in names}
        missing = sorted(wanted - set(resolved.get(category, [])))
        case(f"requested {category} present", not missing, f"missing: {missing}")
    print(f"auto-selected: {json.dumps(selected, sort_keys=True)}")

    manifest = read_manifest(check, stage)
    if manifest:
        case("manifest contract", manifest.get("contract") == 1)
        case("manifest producer commit", bool(COMMIT.match(manifest.get("producer", {}).get("commit", ""))))
        case(
            "manifest profile and target",
            manifest.get("profile") == profile_name and manifest.get("target") == target,
        )
        case("manifest sources", not mismatched_source_pins(manifest, profile, lock))
        case("manifest components match build tree", manifest.get("components") == resolved)
        case("manifest auto-selected match build tree", manifest.get("auto_selected") == selected)
        case("manifest external libraries", manifest.get("external_libraries") == external_libraries)
        case(
            "manifest bundled dependencies",
            manifest.get("bundled_dependencies") == config.get("bundled_dependencies", []),
        )
        case("manifest frameworks", manifest.get("frameworks") == config.get("frameworks", []))
        case(
            "manifest system libraries",
            manifest.get("system_libraries") == config.get("system_libraries", []),
        )
        toolchain = manifest.get("toolchain", {})
        case(
            "manifest toolchain",
            bool(toolchain.get("cc"))
            and bool(toolchain.get("sysroot"))
            and bool(toolchain.get("cpu_baseline")),
            f"toolchain: {toolchain}",
        )
        if config["platform"] == "linux":
            case(
                "manifest libc is musl",
                toolchain.get("libc", "").startswith("musl "),
                f"libc: {toolchain.get('libc')!r}",
            )
        case("manifest configure arguments", manifest.get("configure_args") == args)
        case("manifest effective configure", manifest.get("configure") == configuration)
        expected_license = FFMPEG_LICENSES[profile["license"]]["ffmpeg_license"]
        case(f"manifest license is {expected_license}", manifest.get("license") == expected_license, f"license: {manifest.get('license')!r}")

    case(
        "external libraries allowed",
        set(external_libraries) <= set(config.get("external_libraries", [])),
        f"extra: {sorted(set(external_libraries) - set(config.get('external_libraries', [])))}",
    )
    case("zlib enabled", "CONFIG_ZLIB=yes" in config_mak)
    case(
        "PIC enabled",
        "--enable-pic" in args and re.search(r"-fPIC\b|-fpic\b", config_mak) is not None,
    )
    case("no LTO flags", "-flto" not in config_mak)
    audit_cpu_flags(case, config, config_mak)
    if config["platform"] == "linux":
        audit_linux_config(case, config, ffmpeg_build, config_mak)

    missing_notices = [path for path in notice_paths(profile) if not (stage / path).is_file()]
    case("README and licenses present", not missing_notices, f"missing: {missing_notices}")
    problems = license_problems(profile["license"], config_mak)
    case(f"FFmpeg license flags match {profile['license']}", not problems, "; ".join(problems))

    leaked = build_prefix_leaks(stage)
    case("no absolute build prefix in artifact", not leaked, f"files: {leaked[:10]}")

    version = lock["ffmpeg"].version
    if artifact == "sdk":
        audit_sdk(case, target, profile_name, config, stage, version)
    elif artifact == "runtime":
        audit_runtime(case, config, stage, version, requested, resolved, manifest)
    else:
        audit_tools(case, config, stage, version)
    return check.finish()


def license_problems(license_name, config_mak):
    enabled = set(re.findall(r"^CONFIG_(GPL|NONFREE|VERSION3)=yes$", config_mak, re.MULTILINE))
    problems = [f"CONFIG_{name}=yes" for name in sorted(enabled & {"NONFREE", "VERSION3"})]
    if ("GPL" in enabled) != (license_name == "gpl"):
        problems.append(f"CONFIG_GPL is {'yes' if 'GPL' in enabled else 'off'} for a {license_name} profile")
    return problems


def build_prefix_leaks(stage):
    needle = (str(ROOT) + "/").encode()
    return sorted(
        str(path.relative_to(stage))
        for path in stage.rglob("*")
        if path.is_file() and not path.is_symlink() and needle in path.read_bytes()
    )


def audit_linux_config(case, config, ffmpeg_build, config_mak):
    arch = config["arch"]
    config_h = (ffmpeg_build / "config.h").read_text()
    case(
        f"FFmpeg configured for {arch}",
        f"#define {FFMPEG_ARCH_DEFINE[arch]} 1" in config_h,
    )
    problems = host_cpu_flag_problems(config_mak, arch)
    case("no host-specific CPU flags", not problems, "; ".join(problems))


def audit_cpu_flags(case, config, config_mak):
    flags = " ".join(COMPILE_FLAG_VARIABLES.findall(config_mak)).split()
    missing = [flag for flag in config["cpu_flags"] if flag not in flags]
    case(f"CPU floor {' '.join(config['cpu_flags'])}", not missing, f"missing: {missing}")


def audit_sdk(case, target, profile_name, config, stage, version):
    ffversion_path = stage / "include" / "libavutil" / "ffversion.h"
    ffversion = ""
    if ffversion_path.is_file():
        match = re.search(r'#define FFMPEG_VERSION "([^"]+)"', ffversion_path.read_text())
        if match:
            ffversion = match.group(1)
    case(f"ffversion is {version}", ffversion == version, f"found {ffversion!r}")

    programs = []
    if (stage / "bin").is_dir():
        programs = sorted(path.name for path in (stage / "bin").iterdir())
    case("no programs installed", not programs, f"programs: {programs}")

    headers = (
        "include/libavcodec/avcodec.h",
        "include/libavformat/avformat.h",
        "include/libavfilter/avfilter.h",
        "include/libavutil/avutil.h",
        "include/libswresample/swresample.h",
        "include/libswscale/swscale.h",
        "include/dav1d/dav1d.h",
        "include/zlib.h",
    )
    missing_headers = [path for path in headers if not (stage / path).is_file()]
    case("headers present", not missing_headers, f"missing: {missing_headers}")

    for dependency in config.get("bundled_dependencies", []):
        library = BUNDLED_LIBRARIES.get(dependency)
        if not library:
            case(f"bundled dependency {dependency}", False, "unknown bundled dependency")
            continue
        case(f"bundled {dependency} archive", (stage / "lib" / library).is_file())

    pc_files = sorted((stage / "lib" / "pkgconfig").glob("*.pc"))
    case("pkg-config files present", bool(pc_files), f"found {len(pc_files)}")
    for pc in pc_files:
        text = pc.read_text()
        prefix = next((line for line in text.splitlines() if line.startswith("prefix=")), "")
        leaked = str(stage) in text or str(ROOT) in text
        case(
            f"{pc.name} relocatable",
            "${pcfiledir}" in prefix and not leaked,
            f"prefix={prefix!r} leaked={leaked}",
        )

    archive_problems = []
    archives = sorted((stage / "lib").glob("*.a"))
    case("static archives present", bool(archives), f"found {len(archives)}")
    for archive in archives:
        work = TMP_ROOT / f"audit-{target}-{profile_name}-{archive.name}"
        if work.exists():
            shutil.rmtree(work)
        work.mkdir(parents=True)
        try:
            run(["ar", "x", str(archive)], cwd=work, quiet=True)
            objects = sorted(
                path
                for path in work.rglob("*")
                if path.is_file() and path.suffix in {".o", ".obj"}
            )
            if not objects:
                archive_problems.append(f"{archive.name}: no objects")
                continue
            kinds = run(["file", "-b", *map(str, objects)], capture=True, quiet=True).stdout
            for line in kinds.splitlines():
                problem = object_kind_problem(config, line)
                if problem:
                    archive_problems.append(f"{archive.name}: {problem}")
                    break
        finally:
            if work.exists():
                shutil.rmtree(work)
    case(
        "archives contain object code, not bitcode",
        not archive_problems,
        "; ".join(archive_problems[:5]),
    )

    if config["platform"] == "linux":
        glibc = [archive.name for archive in archives if b"GLIBC_" in archive.read_bytes()]
        case("no glibc symbol versions", not glibc, f"archives: {glibc}")
        pc_texts = [pc.read_text() for pc in sorted((stage / "lib" / "pkgconfig").glob("libav*.pc"))]
        for library in config.get("system_libraries", []):
            case(f"pkg-config declares {library}", pc_declares(pc_texts, library))
        print(
            "abi: static archives for musl; no symbol versioning; "
            f"system libraries linked by the consumer: {config.get('system_libraries', [])}"
        )


def object_kind_problem(config, line):
    if "bitcode" in line.lower():
        return "LTO bitcode"
    if config["platform"] == "macos" and "Mach-O" not in line:
        return line
    if config["platform"] == "linux" and ("ELF" not in line or ELF_MACHINE[config["arch"]] not in line):
        return line
    return None


MACOS_SYSTEM_LIBRARY = re.compile(r"^(?:/usr/lib/|/System/Library/Frameworks/)")


def macos_linked_libraries(binary):
    lines = output(["otool", "-L", str(binary)]).splitlines()[1:]
    return [line.strip().split(" (", 1)[0] for line in lines if line.strip()]


def gnu_stack_size(program_headers):
    for line in program_headers.splitlines():
        fields = line.split()
        if fields and fields[0] == "GNU_STACK":
            return int(fields[5], 16)
    return None


def audit_tools(case, config, stage, version):
    bin_dir = stage / "bin"
    programs = sorted(path.name for path in bin_dir.iterdir()) if bin_dir.is_dir() else []
    case("programs are ffmpeg and ffprobe", programs == sorted(TOOLS_PROGRAMS), f"programs: {programs}")
    for relative in ("include", "lib"):
        case(f"no {relative}/ in tools stage", not (stage / relative).exists())

    for name in TOOLS_PROGRAMS:
        binary = bin_dir / name
        if not binary.is_file():
            case(f"{name} present", False)
            continue
        result = subprocess.run([str(binary), "-hide_banner", "-version"], capture_output=True, text=True, check=False)
        first = result.stdout.splitlines()[0] if result.stdout else ""
        case(
            f"{name} reports {version}",
            result.returncode == 0 and first.startswith(f"{name} version {version} "),
            f"exit {result.returncode}; found {first!r}",
        )
        buildconf = subprocess.run([str(binary), "-hide_banner", "-buildconf"], capture_output=True, text=True, check=False)
        case(
            f"{name} -buildconf has --disable-network",
            buildconf.returncode == 0 and "--disable-network" in buildconf.stdout,
            f"exit {buildconf.returncode}",
        )
        data = binary.read_bytes()
        kind = output(["file", "-b", str(binary)])
        if config["platform"] == "macos":
            case(f"{name} is Mach-O arm64", "Mach-O 64-bit executable arm64" in kind, kind)
            libraries = macos_linked_libraries(binary)
            foreign = [library for library in libraries if not MACOS_SYSTEM_LIBRARY.match(library)]
            case(f"{name} links only system libraries", not foreign, f"foreign: {foreign}")
            case(f"{name} links no dynamic zlib", not any("libz." in library for library in libraries))
        else:
            case(f"{name} is {ELF_MACHINE[config['arch']]} ELF", "ELF" in kind and ELF_MACHINE[config["arch"]] in kind, kind)
            case(f"{name} is statically linked", "static-pie linked" in kind or "statically linked" in kind, kind)
            headers = output(["readelf", "-lW", str(binary)])
            case(f"{name} has no INTERP", "INTERP" not in headers)
            stack = gnu_stack_size(headers)
            case(
                f"{name} thread stack is {MUSL_THREAD_STACK_BYTES} B",
                stack == MUSL_THREAD_STACK_BYTES,
                f"PT_GNU_STACK size {stack}",
            )
            dynamic = output(["readelf", "-dW", str(binary)])
            case(f"{name} has no NEEDED", "(NEEDED)" not in dynamic, dynamic)
            case(f"{name} has no glibc symbol versions", b"GLIBC_" not in data)
            encoders = output([str(binary), "-hide_banner", "-encoders"])
            apple = [word for word in ("videotoolbox", "aac_at", "audiotoolbox") if word in encoders]
            case(f"{name} has no Apple encoders", not apple, f"found: {apple}")

LINK_DIRECTORY = "lib"


def sibling_name(target):
    return bool(target) and "/" not in target and "\\" not in target and target not in (".", "..")


def symlink_problems(links, regular_files):
    problems = []
    for link in sorted(links):
        target = links[link]
        if pathlib.PurePosixPath(link).parent != pathlib.PurePosixPath(LINK_DIRECTORY):
            problems.append(f"{link}: symlinks are allowed only directly in {LINK_DIRECTORY}/")
            continue
        if target.startswith("/"):
            problems.append(f"{link} -> {target}: absolute target")
            continue
        current, seen = link, {link}
        while current in links:
            step = links[current]
            if not sibling_name(step):
                problems.append(f"{link} -> {target}: {current} -> {step} is not a sibling in {LINK_DIRECTORY}/")
                break
            current = f"{LINK_DIRECTORY}/{step}"
            if current in seen:
                problems.append(f"{link} -> {target}: symlink cycle")
                break
            seen.add(current)
        else:
            if current not in regular_files:
                problems.append(f"{link} -> {target}: dangling")
    return problems


def resolve_link(relative, links):
    while relative in links:
        relative = f"{LINK_DIRECTORY}/{links[relative]}"
    return relative


def stage_tree(stage):
    regular = {}
    links = {}
    for directory, dirnames, filenames in os.walk(stage):
        for name in (*dirnames, *filenames):
            path = pathlib.Path(directory) / name
            relative = path.relative_to(stage).as_posix()
            if path.is_symlink():
                links[relative] = os.readlink(path)
            elif path.is_dir():
                continue
            elif path.is_file():
                regular[relative] = path
            else:
                fail(f"stage contains a special file: {path}")
    return regular, links


def stage_links(stage):
    regular, links = stage_tree(stage)
    problems = symlink_problems(links, set(regular))
    if problems:
        fail("unsafe symlinks in stage: " + "; ".join(problems))
    return links


def versioned_library_pattern(library, platform_name):
    name = re.escape(library)
    if platform_name == "macos":
        return re.compile(rf"{name}\.([0-9]+)\.[0-9]+\.[0-9]+\.dylib\Z")
    return re.compile(rf"{name}\.so\.([0-9]+)\.[0-9]+\.[0-9]+\Z")


def library_link_names(library, major, platform_name):
    if platform_name == "macos":
        return [f"{library}.{major}.dylib", f"{library}.dylib"]
    return [f"{library}.so.{major}", f"{library}.so"]


def library_identity_name(library, major, platform_name):
    if platform_name == "macos":
        return f"@rpath/{library}.{major}.dylib"
    return f"{library}.so.{major}"


def library_layout(regular_files, links, platform_name):
    lib_files = {path for path in regular_files if pathlib.PurePosixPath(path).parent == pathlib.PurePosixPath(LINK_DIRECTORY)}
    layout = {}
    problems = []
    claimed_files = set()
    claimed_links = set()
    for library in RUNTIME_LIBRARIES:
        pattern = versioned_library_pattern(library, platform_name)
        matches = sorted(path for path in lib_files if pattern.match(pathlib.PurePosixPath(path).name))
        if len(matches) != 1:
            problems.append(f"{library}: expected one versioned library file, found {matches}")
            continue
        real = matches[0]
        major = int(pattern.match(pathlib.PurePosixPath(real).name).group(1))
        names = [f"{LINK_DIRECTORY}/{name}" for name in library_link_names(library, major, platform_name)]
        for name in names:
            if name not in links:
                problems.append(f"{library}: missing symlink {name}")
            elif resolve_link(name, links) != real:
                problems.append(f"{library}: {name} does not resolve to {real}")
        claimed_files.add(real)
        claimed_links.update(names)
        layout[library] = {"file": real, "links": sorted(names), "major": major}
    if platform_name == "linux":
        for library in RUNTIME_VA_LIBRARIES:
            path = f"lib/{library}.so.2"
            if path not in lib_files:
                problems.append(f"{library}: missing {path}")
                continue
            claimed_files.add(path)
            layout[library] = {"file": path, "links": [], "major": 2}
    extra_files = sorted(lib_files - claimed_files)
    if extra_files:
        problems.append(f"unexpected files in {LINK_DIRECTORY}/: {extra_files}")
    extra_links = sorted(set(links) - claimed_links)
    if extra_links:
        problems.append(f"unexpected symlinks: {extra_links}")
    return layout, problems


def elf_dynamic(text):
    dynamic: dict[str, Any] = {"needed": [], "soname": None, "runpath": [], "rpath": [], "textrel": False}
    for line in text.splitlines():
        match = re.match(r"\s*0x[0-9a-fA-F]+\s+\((\w+)\)\s+(.*)$", line)
        if not match:
            continue
        tag, value = match.groups()
        bracket = re.search(r"\[(.*)\]", value)
        if tag == "NEEDED" and bracket:
            dynamic["needed"].append(bracket.group(1))
        elif tag == "SONAME" and bracket:
            dynamic["soname"] = bracket.group(1)
        elif tag in ("RUNPATH", "RPATH") and bracket:
            dynamic[tag.lower()].extend(bracket.group(1).split(":"))
        elif tag == "TEXTREL" or (tag == "FLAGS" and "TEXTREL" in value):
            dynamic["textrel"] = True
    return dynamic


MACHO_LOAD_COMMANDS = ("LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB", "LC_LAZY_LOAD_DYLIB")


def macho_load_commands(text):
    commands = []
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("Load command"):
            commands.append({})
            continue
        if not commands:
            continue
        key, _, value = stripped.partition(" ")
        if key == "cmd":
            commands[-1]["cmd"] = value.strip()
        elif key in ("name", "path"):
            commands[-1]["value"] = re.sub(r"\s+\(offset [0-9]+\)\Z", "", value.strip())
    result = {"id": None, "rpaths": [], "loads": []}
    for command in commands:
        kind, value = command.get("cmd"), command.get("value")
        if kind == "LC_ID_DYLIB":
            result["id"] = value
        elif kind == "LC_RPATH":
            result["rpaths"].append(value)
        elif kind in MACHO_LOAD_COMMANDS:
            result["loads"].append(value)
    return result


def library_identity(path, platform_name):
    if platform_name == "macos":
        return macho_load_commands(output(["otool", "-l", str(path)]))["id"]
    return elf_dynamic(output(["readelf", "-dW", str(path)]))["soname"]


def identity_key(platform_name):
    return "install_name" if platform_name == "macos" else "soname"


def runtime_libraries_manifest(stage, platform_name):
    files, links = stage_tree(stage)
    problems = symlink_problems(links, set(files))
    if problems:
        fail("unsafe symlinks in stage: " + "; ".join(problems))
    layout, problems = library_layout(set(files), links, platform_name)
    if problems:
        fail("runtime library layout: " + "; ".join(problems))
    return {
        library: {
            "file": entry["file"],
            "links": entry["links"],
            identity_key(platform_name): library_identity(stage / entry["file"], platform_name),
            "sha256": hashing.sha256_file(stage / entry["file"]),
        }
        for library, entry in layout.items()
    }


def ffmpeg_protocols(text):
    names = set()
    section = None
    for line in text.splitlines():
        if line.strip() in ("Input:", "Output:"):
            section = line.strip()
        elif section and line.startswith(" ") and line.strip():
            names.add(line.strip())
    return names


def ffmpeg_codec_names(text):
    names = set()
    listing = False
    for line in text.splitlines():
        fields = line.split()
        if fields and set(fields[0]) == {"-"}:
            listing = True
        elif listing and len(fields) >= 2:
            names.add(fields[1])
    return names


def ffmpeg_hwaccel_types(text):
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    return set(lines[1:]) if lines and lines[0].endswith(":") else set(lines)


RUNTIME_HWACCEL_TYPES = {"linux": {"vaapi"}, "macos": {"videotoolbox"}}

BUNDLED_SYMBOL = re.compile(
    r"_?(?:dav1d_\w*|inflate\w*|deflate\w*|zlibVersion|zError|crc32\w*|adler32\w*|"
    r"compress\w*|uncompress\w*|gz[a-z]\w*|get_crc_table)\Z"
)


def exported_symbols(nm_output):
    return [line.split()[-1] for line in nm_output.splitlines() if line.strip()]


def bundled_symbol_exports(symbols):
    return sorted(symbol for symbol in symbols if BUNDLED_SYMBOL.match(symbol))


def foreign_elf_needed(needed, siblings, config):
    allowed = set(siblings) | {f"libc.musl-{config['arch']}.so.1"}
    return sorted(set(needed) - allowed)


MACOS_FRAMEWORK = re.compile(r"/System/Library/Frameworks/([A-Za-z0-9]+)\.framework/")


def foreign_macho_loads(loads, siblings, config):
    foreign = []
    for load in loads:
        framework = MACOS_FRAMEWORK.match(load)
        if load in siblings:
            continue
        if framework and framework.group(1) in config.get("frameworks", []):
            continue
        if load.startswith("/usr/lib/") and "libz." not in load:
            continue
        foreign.append(load)
    return sorted(foreign)


def pc_problems(text):
    problems = []
    fields = dict(line.split("=", 1) for line in text.splitlines() if re.match(r"^\w+=", line))
    if fields.get("prefix") != "${pcfiledir}/../..":
        problems.append(f"prefix={fields.get('prefix')!r}")
    for line in text.splitlines():
        value = line.split("=", 1)[1] if re.match(r"^\w+=", line) else line.partition(":")[2]
        absolute = [token for token in value.split() if re.match(r"(?:-[IL])?/", token)]
        if absolute:
            problems.append(f"absolute path in {line!r}")
        if line.startswith("Libs.private:") and value.strip():
            problems.append(f"static link flags {value.strip()!r}")
        if line.startswith("Libs:") and re.search(r"(?:^|\s)-l(?:dav1d|z)(?:\s|$)", value):
            problems.append(f"bundled library flag in {line!r}")
    return problems


def audit_runtime(case, config, stage, version, requested, resolved, manifest):
    platform_name = config["platform"]
    bin_dir = stage / "bin"
    programs = sorted(path.name for path in bin_dir.iterdir()) if bin_dir.is_dir() else []
    case("programs are ffmpeg and ffprobe", programs == sorted(TOOLS_PROGRAMS), f"programs: {programs}")

    headers = (
        "include/libavcodec/avcodec.h",
        "include/libavdevice/avdevice.h",
        "include/libavformat/avformat.h",
        "include/libavfilter/avfilter.h",
        "include/libavutil/avutil.h",
        "include/libswresample/swresample.h",
        "include/libswscale/swscale.h",
    )
    missing_headers = [path for path in headers if not (stage / path).is_file()]
    case("FFmpeg headers present", not missing_headers, f"missing: {missing_headers}")
    bundled_headers = [path for path in ("include/dav1d", "include/zlib.h", "include/zconf.h") if (stage / path).exists()]
    case("no dav1d or zlib headers", not bundled_headers, f"found: {bundled_headers}")

    files, links = stage_tree(stage)
    symlinks = symlink_problems(links, set(files))
    case("symlinks are relative, inside lib/, and resolve", not symlinks, "; ".join(symlinks[:5]))
    layout, layout_problems = library_layout(set(files), links, platform_name)
    case("lib/ holds exactly the runtime libraries and their links", not layout_problems, "; ".join(layout_problems))

    pc_dir = stage / "lib" / "pkgconfig"
    pc_names = sorted(path.name for path in pc_dir.glob("*.pc")) if pc_dir.is_dir() else []
    case(
        "pkg-config files are the seven libraries",
        pc_names == sorted(f"{library}.pc" for library in RUNTIME_LIBRARIES),
        f"found: {pc_names}",
    )
    for name in pc_names:
        problems = pc_problems((pc_dir / name).read_text())
        case(f"{name} relocatable and shared-only", not problems, "; ".join(problems))

    key = identity_key(platform_name)
    expected_identity = {
        library: library_identity_name(library, entry["major"], platform_name) for library, entry in layout.items()
    }
    for library, entry in layout.items():
        found = library_identity(stage / entry["file"], platform_name)
        case(f"{library} {key} is {expected_identity[library]}", found == expected_identity[library], f"found {found!r}")
    expected_manifest = {
        library: {
            "file": entry["file"],
            "links": entry["links"],
            key: expected_identity[library],
            "sha256": hashing.sha256_file(stage / entry["file"]),
        }
        for library, entry in layout.items()
    }
    case("manifest libraries match the stage", manifest.get("libraries") == expected_manifest)

    objects = [bin_dir / name for name in TOOLS_PROGRAMS] + [stage / entry["file"] for entry in layout.values()]
    siblings = set(expected_identity.values())
    for path in objects:
        if not path.is_file():
            case(f"{path.name} present", False)
            continue
        role = "program" if path.parent == bin_dir else "library"
        if platform_name == "macos":
            audit_runtime_macho(case, config, path, role, siblings)
        else:
            audit_runtime_elf(case, config, path, role, siblings)

    for name in TOOLS_PROGRAMS:
        binary = bin_dir / name
        if not binary.is_file():
            continue
        result = subprocess.run([str(binary), "-hide_banner", "-version"], capture_output=True, text=True, check=False)
        first = result.stdout.splitlines()[0] if result.stdout else ""
        case(
            f"{name} runs from the stage and reports {version}",
            result.returncode == 0 and first.startswith(f"{name} version {version} "),
            f"exit {result.returncode}; found {first!r} {result.stderr.strip()[:200]}",
        )
    ffmpeg = bin_dir / "ffmpeg"
    if ffmpeg.is_file():
        buildconf = output([str(ffmpeg), "-hide_banner", "-buildconf"])
        case("ffmpeg -buildconf has --disable-network", "--disable-network" in buildconf)
        protocols = ffmpeg_protocols(output([str(ffmpeg), "-hide_banner", "-protocols"]))
        case(
            "ffmpeg -protocols lists exactly the profile protocols",
            protocols == set(resolved.get("protocols", [])) and not protocols & NETWORK_PROTOCOLS,
            f"found: {sorted(protocols)}",
        )
        encoders = ffmpeg_codec_names(output([str(ffmpeg), "-hide_banner", "-encoders"]))
        case(
            "ffmpeg -encoders lists exactly the profile encoders",
            encoders == set(requested.get("encoders", [])),
            f"found: {sorted(encoders)}",
        )
        hwaccels = ffmpeg_hwaccel_types(output([str(ffmpeg), "-hide_banner", "-hwaccels"]))
        case(
            f"ffmpeg -hwaccels is {sorted(RUNTIME_HWACCEL_TYPES[platform_name])}",
            hwaccels == RUNTIME_HWACCEL_TYPES[platform_name],
            f"found: {sorted(hwaccels)}",
        )
    if platform_name == "linux":
        print(f"abi: shared libraries for musl; system libraries: {config.get('system_libraries', [])}")


def audit_runtime_elf(case, config, path, role, siblings):
    name = path.name
    kind = output(["file", "-b", str(path)])
    wanted_kind = "pie executable" if role == "program" else "shared object"
    case(
        f"{name} is an {ELF_MACHINE[config['arch']]} ELF {wanted_kind}",
        "ELF" in kind and ELF_MACHINE[config["arch"]] in kind and wanted_kind in kind,
        kind,
    )
    dynamic = elf_dynamic(output(["readelf", "-dW", str(path)]))
    foreign = foreign_elf_needed(dynamic["needed"], siblings, config)
    case(f"{name} NEEDED only libav*, musl, and system libraries", not foreign, f"foreign: {foreign}")
    search = RUNTIME_SEARCH_PATHS["linux"][role]
    case(f"{name} RUNPATH is {search}", dynamic["runpath"] == [search], f"RUNPATH {dynamic['runpath']}")
    case(f"{name} has no RPATH", not dynamic["rpath"], f"RPATH {dynamic['rpath']}")
    case(f"{name} has no text relocations", not dynamic["textrel"])
    headers = output(["readelf", "-lW", str(path)])
    stack = gnu_stack_size(headers)
    case(f"{name} thread stack is {MUSL_THREAD_STACK_BYTES} B", stack == MUSL_THREAD_STACK_BYTES, f"PT_GNU_STACK size {stack}")
    if role == "program":
        interpreter = re.search(r"Requesting program interpreter: ([^\]]+)\]", headers)
        found = interpreter.group(1) if interpreter else None
        case(f"{name} interpreter is {MUSL_LOADER[config['arch']]}", found == MUSL_LOADER[config["arch"]], f"found {found!r}")
    else:
        leaks = bundled_symbol_exports(exported_symbols(output(["nm", "-D", "--defined-only", str(path)])))
        case(f"{name} exports no dav1d or zlib symbols", not leaks, f"exports: {leaks[:10]}")
    case(f"{name} has no glibc symbol versions", b"GLIBC_" not in path.read_bytes())


def audit_runtime_macho(case, config, path, role, siblings):
    name = path.name
    kind = output(["file", "-b", str(path)])
    wanted_kind = "executable" if role == "program" else "dynamically linked shared library"
    case(f"{name} is a Mach-O arm64 {wanted_kind}", "Mach-O 64-bit" in kind and wanted_kind in kind and "arm64" in kind, kind)
    commands = macho_load_commands(output(["otool", "-l", str(path)]))
    foreign = foreign_macho_loads(commands["loads"], siblings, config)
    case(f"{name} loads only libav*, libSystem, and profile frameworks", not foreign, f"foreign: {foreign}")
    search = RUNTIME_SEARCH_PATHS["macos"][role]
    case(f"{name} LC_RPATH is {search}", commands["rpaths"] == [search], f"LC_RPATH {commands['rpaths']}")
    case(f"{name} links no dynamic zlib", not any("libz." in load for load in commands["loads"]))
    signature = subprocess.run(["codesign", "--verify", "--strict", str(path)], capture_output=True, text=True, check=False)
    case(f"{name} code signature verifies", signature.returncode == 0, signature.stderr.strip())
    if role == "library":
        leaks = bundled_symbol_exports(exported_symbols(output(["nm", "-gU", str(path)])))
        case(f"{name} exports no dav1d or zlib symbols", not leaks, f"exports: {leaks[:10]}")


def package(target, profile_name):
    lock = load_sources()
    profile, _ = load_profile(profile_name)
    config = target_config(profile, target)
    stage, _, _ = build_paths(profile_name, target)
    if not stage_complete(stage, profile, config["platform"]):
        fail(f"stage {stage} is incomplete; run build first")
    try:
        manifest = parse_stage_manifest(stage / "share" / "ffmpeg-build" / "manifest.json")
    except (TypeError, ValueError) as exc:
        fail(f"stage manifest is unreadable: {exc}")
    version = lock["ffmpeg"].version
    if manifest.get("profile") != profile_name or manifest.get("target") != target:
        fail(f"stage manifest is for {manifest.get('profile')}/{manifest.get('target')}")
    if manifest.get("sources", {}).get("ffmpeg", {}).get("version") != version:
        fail("stage manifest FFmpeg version disagrees with sources.lock.json")
    if not COMMIT.match(manifest.get("producer", {}).get("commit", "")):
        fail("stage manifest producer commit is not a commit hash")
    mismatched = mismatched_source_pins(manifest, profile, lock)
    if mismatched:
        fail(f"stage manifest sources disagree with sources.lock.json: {', '.join(mismatched)}")
    product = f"ffmpeg-{profile_name}"
    try:
        archive_file = release.archive_name(product, version, target)
        name = archive_file.removesuffix(ARCHIVE_SUFFIX)
        manifest["release"] = {"archive": archive_file}
        links = stage_links(stage)
        if links and profile["artifact"] != "runtime":
            fail(f"{profile['artifact']} stages carry no symlinks; found {sorted(links)}")
        write_manifest(stage, manifest)
        destination = release.create_archive(stage, DIST / archive_file, mtime=0, prefix=name)
        release.write_manifest(
            DIST,
            release.build_manifest(
                product=product,
                version=version,
                target=target,
                source_revision=manifest["producer"]["commit"],
                sources_lock_sha256=hashing.sha256_file(ROOT / "sources.lock.json"),
            ),
        )
    except (release.ReleaseError, targets.UnsupportedTargetError) as exc:
        fail(exc)
    print(f"{hashing.sha256_file(destination)}  {destination.name}")
    return destination


def parse_archive_name(filename):
    match = ARCHIVE_NAME.match(filename)
    if not match:
        fail(f"{filename} is not ffmpeg-<profile>-<version>-<target>.tar.xz")
    return match.groupdict()


def archive_member_problems(members, root_name):
    problems = []
    links = {}
    regular = set()
    for member in members:
        path = pathlib.PurePosixPath(member.name)
        parts = path.parts
        relative = None
        if path.is_absolute() or ".." in parts:
            problems.append(f"unsafe path {member.name}")
        elif not parts or parts[0] != root_name:
            problems.append(f"outside root {member.name}")
        elif len(parts) > 1:
            relative = pathlib.PurePosixPath(*parts[1:]).as_posix()
        elif not member.isdir():
            problems.append(f"archive root is not a directory: {member.name}")
        if member.issym():
            if relative is not None:
                links[relative] = member.linkname
        elif member.isfile():
            if relative is not None:
                regular.add(relative)
        elif not member.isdir():
            problems.append(f"not a file, directory, or symlink: {member.name}")
        if member.uid or member.gid or member.mtime:
            problems.append(f"non-normalized owner or mtime: {member.name}")
    problems.extend(symlink_problems(links, regular))
    return problems


QUALIFY_SCRIPTS = {"sdk": "qualify-sdk.sh", "tools": "qualify-tools.sh", "runtime": "qualify-runtime.sh"}


def extracted_library_problems(prefix, libraries, platform_name):
    problems = []
    expected = RUNTIME_LIBRARIES + (RUNTIME_VA_LIBRARIES if platform_name == "linux" else ())
    if sorted(libraries) != sorted(expected):
        problems.append(f"libraries {sorted(libraries)}")
    key = identity_key(platform_name)
    for library, entry in sorted(libraries.items()):
        path = prefix / entry.get("file", "")
        if not path.is_file() or path.is_symlink():
            problems.append(f"{library}: {entry.get('file')} is not a regular file")
            continue
        if hashing.sha256_file(path) != entry.get("sha256"):
            problems.append(f"{library}: sha256 mismatch")
        if not entry.get(key):
            problems.append(f"{library}: no {key}")
        for link in entry.get("links", []):
            link_path = prefix / link
            if not link_path.is_symlink() or link_path.resolve() != path.resolve():
                problems.append(f"{library}: {link} does not resolve to {entry['file']}")
    return problems


def qualify(archive_path):
    archive_path = archive_path.resolve()
    parsed = parse_archive_name(archive_path.name)
    lock = load_sources()
    profile_name, target = parsed["profile"], parsed["target"]
    profile, _ = load_profile(profile_name)
    config = target_config(profile, target)
    require_native_host(config, target)
    root_name = archive_path.name.removesuffix(ARCHIVE_SUFFIX)
    check = Audit()
    case = check.case

    work = TMP_ROOT / "qualify" / root_name / "path with spaces"
    if work.parent.exists():
        shutil.rmtree(work.parent)
    work.mkdir(parents=True)
    with tarfile.open(archive_path, "r:xz") as archive:
        members = archive.getmembers()
        problems = archive_member_problems(members, root_name)
        case("archive members are normalized and under the root", not problems, "; ".join(problems[:5]))
        if problems:
            return check.finish()
        archive.extractall(work, filter="data")
    prefix = work / root_name
    case(f"archive root is {root_name}", prefix.is_dir())

    manifest = read_manifest(check, prefix)
    required_keys = MANIFEST_KEYS + (RUNTIME_MANIFEST_KEYS if profile["artifact"] == "runtime" else ())
    missing = [key for key in required_keys if key not in manifest]
    case("manifest has the contract keys", not missing, f"missing: {missing}")
    case("manifest profile matches name", manifest.get("profile") == profile_name)
    case("manifest target matches name", manifest.get("target") == target)
    case(
        "manifest FFmpeg version matches name",
        manifest.get("sources", {}).get("ffmpeg", {}).get("version") == parsed["version"]
        == lock["ffmpeg"].version,
    )
    case("manifest sources match the lock", not mismatched_source_pins(manifest, profile, lock))
    case(
        "manifest producer commit is a commit hash",
        bool(COMMIT.match(manifest.get("producer", {}).get("commit", ""))),
    )
    case(
        "manifest release matches name",
        manifest.get("release") == {"archive": archive_path.name},
    )
    missing_notices = [path for path in notice_paths(profile) if not (prefix / path).is_file()]
    case("README and licenses present", not missing_notices, f"missing: {missing_notices}")
    leaked = sorted(
        str(path.relative_to(prefix))
        for path in prefix.rglob("*")
        if path.is_file() and ABSOLUTE_BUILD_TREE.search(path.read_bytes())
    )
    case("no absolute build-tree path in any file", not leaked, f"files: {leaked[:10]}")

    if profile["artifact"] == "runtime":
        problems = extracted_library_problems(prefix, manifest.get("libraries", {}), config["platform"])
        case("manifest libraries match the extracted files and links", not problems, "; ".join(problems[:5]))
    script = ROOT / "tests" / ("qualify-fixtures.sh" if profile.get("test_only") else QUALIFY_SCRIPTS[profile["artifact"]])
    result = subprocess.run(["bash", str(script), str(prefix), target], check=False)
    case(f"{script.name} passes", result.returncode == 0)
    return check.finish()


def main():
    if sys.version_info < (3, 12):  # noqa: UP036
        fail(f"build.py needs Python 3.12 or newer for safe tar extraction; this is {platform.python_version()}")
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    for name in ("fetch", "build", "audit", "package"):
        command = subparsers.add_parser(name)
        command.add_argument("--target", required=True)
        command.add_argument("--profile", required=True)
    subparsers.add_parser("version")
    qualify_command = subparsers.add_parser("qualify")
    qualify_command.add_argument("--archive", required=True, type=pathlib.Path)
    args = parser.parse_args()

    if args.command == "qualify":
        return qualify(args.archive)
    if args.command == "version":
        print(load_sources()["ffmpeg"].version)
        return 0
    profile, _ = load_profile(args.profile)
    target_config(profile, args.target)
    if args.command == "fetch":
        fetch_profile_sources(profile, load_sources())
        return 0
    if args.command == "build":
        build(args.target, args.profile)
        return 0
    if args.command == "audit":
        return audit(args.target, args.profile)
    if args.command == "package":
        package(args.target, args.profile)
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
