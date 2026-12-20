import hashlib
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import tomllib
import unittest
from contextlib import redirect_stdout
from dataclasses import replace
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

import build
from bootstrap import hashing, release


class ProfileTests(unittest.TestCase):
    def test_profiles_declare_target_scope(self):
        for name in ("play-sdk", "tools", "runtime"):
            profile, _ = build.load_profile(name)
            self.assertTrue(profile["targets"])

    def test_profiles_build_for_the_fleet_cpu_floor(self):
        # Linux values follow -march=; macOS records Apple clang's default arm64 CPU, which is the floor.
        floor = {
            ("linux", "x86_64"): "x86-64-v3 -madx -maes -mpclmul",
            ("linux", "aarch64"): "armv8-a+crypto",
            ("macos", "aarch64"): "apple-m1",
        }
        for name in ("play-sdk", "tools", "runtime", "fixtures"):
            profile, _ = build.load_profile(name)
            for target, config in profile["targets"].items():
                with self.subTest(profile=name, target=target):
                    self.assertEqual(config["cpu_baseline"], floor[config["platform"], config["arch"]])

    def test_x86_floor_flags_reach_configure_and_audit_as_one_baseline(self):
        scratch = ROOT / ".work/tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        config = {"platform": "linux", "arch": "x86_64", "cpu_baseline": "x86-64-v3 -madx -maes -mpclmul"}
        profile = {"profile": "play-sdk", "artifact": "sdk", "license": "lgpl", "components": {"protocols": ["file"]},
                   "targets": {"x86_64-unknown-linux-musl": config}}
        work = pathlib.Path("/fixture/job")
        arguments = build.configure_args_for(profile, "x86_64-unknown-linux-musl", work, work / "deps", {})
        self.assertIn("--extra-cflags=-O2 -fPIC -march=x86-64-v3 -madx -maes -mpclmul -I../deps/include", arguments)
        with tempfile.TemporaryDirectory(dir=scratch) as directory:
            work = pathlib.Path(directory)
            (work / "config.h").write_text("#define ARCH_X86_64 1\n", encoding="utf-8")
            for flags, reached in (("-O2 -fPIC -march=x86-64-v3 -madx -maes -mpclmul -I../deps/include", True),
                                   ("-O2 -fPIC -march=x86-64-v3 -I../deps/include", False)):
                with self.subTest(flags=flags):
                    case = mock.Mock()
                    build.audit_linux_config(case, config, work, f"CFLAGS={flags}\n")
                    case.assert_any_call("CPU baseline -march=x86-64-v3 -madx -maes -mpclmul", reached)

    def test_profile_admission_reports_nonobjects_and_unreadable_files(self):
        build.TMP_ROOT.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=build.TMP_ROOT) as directory:
            root = pathlib.Path(directory)
            path = root / "profiles" / "tools.json"
            path.parent.mkdir()
            valid = {
                "profile": "tools", "artifact": "tools", "license": "gpl",
                "description": "vidéo locale",
                "targets": {"x86_64-unknown-linux-musl": {"arch": "x86_64", "platform": "linux"}},
            }
            with mock.patch.object(build, "ROOT", root):
                with self.assertRaisesRegex(SystemExit, "cannot read"):
                    build.load_profile("tools")
                for raw, diagnostic in (
                    (b"[]", "must contain a profile object"),
                    (b"null", "must contain a profile object"),
                    (bytes([255]), "cannot read"),
                    (b"{", "cannot read"),
                    (json.dumps({**valid, "license": []}).encode(), "license must be one of"),
                    (json.dumps({**valid, "profile": "different"}).encode(), "does not declare profile tools"),
                    (json.dumps({**valid, "artifact": "unknown"}).encode(), "artifact must be one of"),
                    (json.dumps({**valid, "targets": []}).encode(), "has no target scope"),
                    (json.dumps({**valid, "targets": [valid["targets"]]}).encode(), "has no target scope"),
                    (json.dumps({**valid, "targets": {}}).encode(), "has no target scope"),
                    (json.dumps({**valid, "test_only": True, "artifact": "sdk", "targets": {
                        "aarch64-apple-darwin": {"arch": "aarch64", "platform": "macos"},
                    }}).encode(),
                     "a test-only profile must use the tools artifact; a test-only profile builds only Linux targets"),
                    (json.dumps({**valid, "targets": {"x86_64-unknown-linux-musl": None}}).encode(),
                     "target x86_64-unknown-linux-musl must contain an object"),
                ):
                    with self.subTest(raw=raw), self.assertRaisesRegex(SystemExit, diagnostic):
                        path.write_bytes(raw)
                        build.load_profile("tools")
                path.write_text(json.dumps(valid, ensure_ascii=False), encoding="utf-8")
                read_text = pathlib.Path.read_text

                def read_profile(source, encoding=None, **options):
                    if source == path and encoding is None:
                        encoding = "ascii"
                    return read_text(source, encoding=encoding, **options)

                with mock.patch.object(pathlib.Path, "read_text", new=read_profile):
                    parsed, origin = build.load_profile("tools")
                self.assertEqual((parsed, origin), (valid, path))
                target = "x86_64-unknown-linux-musl"
                self.assertEqual(build.target_config(parsed, target), {"arch": "x86_64", "platform": "linux"})
                with self.assertRaisesRegex(SystemExit, "^error: target unknown is not in profile tools$"):
                    build.target_config(parsed, "unknown")
                for field in ("arch", "platform"):
                    for value in (7, ""):
                        changed = {**valid, "targets": {target: {**valid["targets"][target], field: value}}}
                        with self.subTest(field=field, value=value), self.assertRaisesRegex(SystemExit, f"target {target} lacks"):
                            build.target_config(changed, target)

    def test_play_sdk_macos_components(self):
        profile, _ = build.load_profile("play-sdk")
        requested = build.requested_components(profile, "aarch64-apple-darwin")
        self.assertEqual(requested["protocols"], ["file"])
        self.assertIn("libdav1d", requested["decoders"])
        self.assertIn("h264_videotoolbox", requested["hwaccels"])
        self.assertIn("hevc_videotoolbox", requested["hwaccels"])
        self.assertNotIn("encoders", requested)
        self.assertNotIn("muxers", requested)

    def test_source_pins_have_sha256(self):
        lock = build.load_sources()
        for source in lock.values():
            self.assertRegex(source.sha256, r"^[0-9a-f]{64}$")

    def test_sources_lock_follows_the_build_contract(self):
        raw = json.loads((build.ROOT / "sources.lock.json").read_text())
        self.assertEqual(raw["schema_version"], 1)
        names = [source["name"] for source in raw["inputs"]]
        self.assertEqual(len(names), len(set(names)))
        self.assertEqual(list(build.load_sources()), names)
        for source in raw["inputs"]:
            self.assertTrue("url" in source or "urls" in source, source["name"])

    def test_source_lock_requires_package_fields_on_each_source(self):
        build.TMP_ROOT.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=build.TMP_ROOT) as directory:
            root = pathlib.Path(directory)
            lock = root / "sources.lock.json"
            original = json.loads((build.ROOT / "sources.lock.json").read_text())
            with mock.patch.object(build, "ROOT", root):
                lock.write_text("{")
                with self.assertRaisesRegex(SystemExit, "^error: .*sources.lock.json"):
                    build.load_sources()
                for field in ("filename", "archive_root"):
                    for omit in (True, False):
                        changed = json.loads(json.dumps(original))
                        entry = next(item for item in changed["inputs"] if item["name"] == "ffmpeg")
                        if omit:
                            del entry[field]
                        else:
                            entry[field] = ""
                        lock.write_text(json.dumps(changed))
                        with self.subTest(field=field, omit=omit), self.assertRaisesRegex(
                            SystemExit, f"^error: source ffmpeg lacks {field}$",
                        ):
                            build.load_sources()

    def test_buildlib_pin_matches_the_lock(self):
        pyproject = tomllib.loads((build.ROOT / "pyproject.toml").read_text())
        pinned = build.load_sources()["laputa-buildlib"]
        self.assertIn(f"laputa-buildlib=={pinned.version}", pyproject["project"]["dependencies"])
        self.assertTrue(pinned.extra["filename"].startswith(f"laputa_buildlib-{pinned.version}-"))

    def test_mov_text_configure_alias(self):
        self.assertEqual(build.configure_component("decoders", "mov_text"), "movtext")

    def test_component_problems(self):
        requested = {"decoders": ["h264"], "protocols": ["file"]}
        resolved = {
            "decoders": ["h263", "h264"],
            "protocols": ["file", "http"],
            "encoders": ["aac"],
        }
        problems = build.component_problems(requested, resolved)
        self.assertTrue(any("encoders" in problem for problem in problems))
        self.assertTrue(any("network protocols" in problem for problem in problems))

    def test_auto_selected(self):
        requested = {"decoders": ["h264"]}
        resolved = {"decoders": ["h263", "h264"]}
        self.assertEqual(build.auto_selected(requested, resolved), {"decoders": ["h263"]})

    def test_host_cpu_flags_only_in_compile_variables(self):
        config_mak = (
            "CFLAGS=-O2 -march=armv8-a+crypto\n"
            "NVCCFLAGS=--cuda-gpu-arch=sm_30 -m64\n"
        )
        self.assertEqual(build.host_cpu_flag_problems(config_mak, "aarch64"), [])
        self.assertTrue(build.host_cpu_flag_problems("CFLAGS=-O2 -mavx2\n", "aarch64"))
        self.assertTrue(build.host_cpu_flag_problems("CFLAGS=-march=native\n", "x86_64"))

    def test_pc_declares_system_library(self):
        texts = ["Libs.private: -lva-drm -lva -lm\n"]
        self.assertTrue(build.pc_declares(texts, "libva"))
        self.assertTrue(build.pc_declares(texts, "libva-drm"))
        self.assertFalse(build.pc_declares(["Libs.private: -lva-drm\n"], "libva"))

    def test_gnu_stack_size(self):
        headers = (
            "  Type           Offset   VirtAddr           PhysAddr           FileSiz  MemSiz   Flg Align\n"
            "  GNU_STACK      0x000000 0x0000000000000000 0x0000000000000000 0x000000 0x200000 RW  0x10\n"
        )
        self.assertEqual(build.gnu_stack_size(headers), 2 * 1024 * 1024)
        self.assertIsNone(build.gnu_stack_size("  LOAD 0x0 0x0 0x0 0x10 0x10 R 0x1000\n"))

    def test_parse_archive_name(self):
        parsed = build.parse_archive_name("ffmpeg-play-sdk-9.0.2-x86_64-unknown-linux-musl.tar.xz")
        self.assertEqual(
            parsed,
            {"profile": "play-sdk", "version": "9.0.2", "target": "x86_64-unknown-linux-musl"},
        )
        parsed = build.parse_archive_name("ffmpeg-tools-9.0.2-aarch64-apple-darwin.tar.xz")
        self.assertEqual(parsed["target"], "aarch64-apple-darwin")
        for name in (
            "ffmpeg-9.0.2+20261104-aarch64-apple-darwin-tools.tar.gz",
            "ffmpeg-tools-9.0.2-aarch64-apple-darwin.tar.gz",
            "ffmpeg-9.0.2-aarch64-apple-darwin.tar.xz",
        ):
            with self.assertRaises(SystemExit):
                build.parse_archive_name(name)

    def test_absolute_build_tree_marker(self):
        self.assertTrue(build.ABSOLUTE_BUILD_TREE.search(b"/home/runner/x/.work/build/a.c"))
        self.assertFalse(build.ABSOLUTE_BUILD_TREE.search(b"./.work/build/a.c"))


class StageAuditPolicyTests(unittest.TestCase):
    def test_merges_profile_and_target_components_with_stable_deduplication(self):
        target = "x86_64-unknown-linux-musl"
        config = {
            "arch": "x86_64", "platform": "linux",
            "components": {"subtitle_decoders": ["mov_text", "srt"], "decoders": ["av1", "aac"]},
        }
        profile = {
            "profile": "runtime",
            "components": {"decoders": ["av1", "mov_text"], "filters": [], "indevs": ["lavfi"]},
            "targets": {target: config},
        }
        self.assertEqual(build.requested_components(profile, target), {
            "decoders": ["av1", "mov_text", "aac", "srt"], "indevs": ["lavfi"],
        })
        self.assertEqual(build.requested_components({"profile": "sdk", "targets": {target: {
            "arch": "x86_64", "platform": "linux",
        }}}, target), {})
        for components, message in (
            ({"unknown": ["av1"]}, "unknown component category unknown"),
            ({"filters": "not a list"}, "component category filters must be a list"),
            ({"devices": ["alsa"]}, "producer profiles cannot request devices"),
            ({"indevs": ["alsa"]}, "producer profiles may request only the ('lavfi',) input devices, not ['alsa']"),
        ):
            profile["components"] = components
            with self.subTest(components=components), self.assertRaises(SystemExit) as error:
                build.requested_components(profile, target)
            self.assertEqual(str(error.exception), f"error: {message}")

    def test_license_policy_reports_each_incompatible_setting(self):
        config = "CONFIG_GPL=yes\nCONFIG_NONFREE=yes\nCONFIG_VERSION3=yes\n"
        self.assertEqual(build.license_problems("lgpl", config), [
            "CONFIG_NONFREE=yes", "CONFIG_VERSION3=yes", "CONFIG_GPL is yes for a lgpl profile",
        ])
        self.assertEqual(build.license_problems("gpl", "CONFIG_GPL=no\nCONFIG_NONFREE=no\n"), [
            "CONFIG_GPL is off for a gpl profile",
        ])
        self.assertEqual(build.license_problems("gpl", "CONFIG_GPL=yes\n"), [])
        self.assertEqual(build.license_problems("lgpl", "IGNORED_CONFIG_GPL=yes\nCONFIG_VERSION3=no\n"), [])

    def test_audits_linux_compiler_flags_and_architecture_independently(self):
        scratch = ROOT / ".work/tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as directory:
            work = pathlib.Path(directory)
            path = work / "config.h"
            config = {"arch": "aarch64", "cpu_baseline": "armv8-a+crypto"}
            path.write_text("#define ARCH_AARCH64 1\n", encoding="utf-8")
            case = mock.Mock()
            build.audit_linux_config(case, config, work, "CFLAGS=-march=armv8-a+crypto\nUNRELATED=-march=native\n")
            self.assertEqual(case.call_args_list, [
                mock.call("FFmpeg configured for aarch64", True),
                mock.call("no host-specific CPU flags", True, ""),
                mock.call("CPU baseline -march=armv8-a+crypto", True),
            ])
            path.write_text("#define ARCH_X86_64 1\n", encoding="utf-8")
            case.reset_mock()
            build.audit_linux_config(case, config, work, "CFLAGS=-mcpu=native -m64 -mavx2 -march=armv8-a\n")
            self.assertEqual(case.call_args_list, [
                mock.call("FFmpeg configured for aarch64", False),
                mock.call("no host-specific CPU flags", False,
                          "host-specific -march/-mcpu/-mtune=native; x86 code-generation flag on aarch64"),
                mock.call("CPU baseline -march=armv8-a+crypto", False),
            ])
        self.assertEqual(build.host_cpu_flag_problems("CFLAGS=-mcpu=native\nCXXFLAGS=-mavx2\n", "x86_64"),
                         ["host-specific -march/-mcpu/-mtune=native"])

    def test_pkg_config_recognizes_exact_library_names_and_linker_flags(self):
        for declaration in (
            "Requires: libva >= 2", "Requires.private:libva,libdrm", "Libs: -L/opt/sdk:a -lva", "Libs.private:\t-lva -lm",
        ):
            with self.subTest(declaration=declaration):
                self.assertTrue(build.pc_declares(["Name: ignored", declaration], "libva"))
        for declaration in (
            "Name: libva", "Requires: libva-drm", "Requires: alibva", "Requires: libva_extra",
            "Libs: -lva-drm", "Libs: X-lva", "Libs: -lva_extra",
        ):
            with self.subTest(declaration=declaration):
                self.assertFalse(build.pc_declares([declaration], "libva"))

    def test_native_object_kind_and_macos_loader_parsing(self):
        for config, valid, wrong in (
            ({"platform": "macos", "arch": "aarch64"}, "file: Mach-O 64-bit arm64 object", "file: ELF aarch64"),
            ({"platform": "linux", "arch": "aarch64"}, "file: ELF 64-bit object, ARM aarch64", "file: ELF x86-64"),
            ({"platform": "linux", "arch": "x86_64"}, "file: ELF 64-bit object, x86-64", "file: Mach-O 64-bit x86_64 object"),
        ):
            with self.subTest(config=config):
                self.assertIsNone(build.object_kind_problem(config, valid))
                self.assertEqual(build.object_kind_problem(config, wrong), wrong)
                self.assertEqual(build.object_kind_problem(config, "file: LLVM IR BITCODE"), "LTO bitcode")
        binary = pathlib.Path("/stage/bin/ffmpeg")
        output = (
            "/stage/bin/ffmpeg:\n"
            "\t/System/Library/Frameworks/Media Support.framework/Media Support (compatibility version 1.0.0)\n"
            "  \n\t@rpath/libavcodec.63.dylib (compatibility version 63.0.0)\n"
        )
        with mock.patch.object(build, "output", return_value=output) as invoke:
            self.assertEqual(build.macos_linked_libraries(binary), [
                "/System/Library/Frameworks/Media Support.framework/Media Support", "@rpath/libavcodec.63.dylib",
            ])
        invoke.assert_called_once_with(["otool", "-L", "/stage/bin/ffmpeg"])


class ToolchainInputTests(unittest.TestCase):
    def setUp(self):
        scratch = ROOT / ".work/tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        self.root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory(dir=scratch)))

    def test_native_target_requires_the_selected_platform(self):
        target = "x86_64-unknown-linux-musl"
        with mock.patch.object(build.targets, "native_target", return_value=build.targets.target_for_triple(target)) as native:
            self.assertIsNone(build.require_native_host({"platform": "linux", "arch": "x86_64"}, target))
            native.assert_called_once_with()
        with (
            mock.patch.object(build.targets, "native_target", side_effect=build.targets.UnsupportedTargetError),
            mock.patch.object(build.platform, "system", return_value="FreeBSD"),
            mock.patch.object(build.platform, "machine", return_value="amd64"),
        ):
            for config, triple, expected in (
                ({"platform": "linux", "arch": "x86_64"}, target, "; use scripts/linux-build.sh"),
                ({"platform": "macos", "arch": "aarch64"}, "aarch64-apple-darwin", ""),
            ):
                with self.subTest(target=triple), self.assertRaises(SystemExit) as error:
                    build.require_native_host(config, triple)
                self.assertEqual(
                    str(error.exception),
                    f"error: target {triple} builds natively on {config['platform']} {config['arch']}; "
                    f"this host is FreeBSD amd64{expected}",
                )

    def test_musl_version_reads_ldd_stderr_or_stdout_and_rejects_bad_output(self):
        ldd = self.root / "ldd"
        ldd.write_text(
            "#!/bin/sh\n"
            "test \"$#\" -eq 1 && test \"$1\" = --version || exit 127\n"
            "case \"$LDD_FIXTURE\" in\n"
            "  musl) printf 'musl libc (x86_64)\\nVersion 1.2.6\\n' >&2; exit 1 ;;\n"
            "  plain) printf 'musl libc (aarch64)\\nVersion 1.2.60\\n' ;;\n"
            "  missing) printf 'musl libc (aarch64)\\nVersion unknown\\n' >&2 ;;\n"
            "  *) printf 'GNU libc\\nVersion 2.41\\n' ;;\n"
            "esac\n",
            encoding="utf-8",
        )
        ldd.chmod(0o755)
        with mock.patch.dict(os.environ, {"PATH": str(self.root)}):
            for mode, version in (("musl", "1.2.6"), ("plain", "1.2.60")):
                with self.subTest(mode=mode), mock.patch.dict(os.environ, {"LDD_FIXTURE": mode}):
                    self.assertEqual(build.musl_version(), version)
            for mode, message in (
                ("missing", "cannot read the musl version from ldd"),
                ("glibc", "Linux targets require a musl host; ldd does not report musl"),
            ):
                with (
                    self.subTest(mode=mode),
                    mock.patch.dict(os.environ, {"LDD_FIXTURE": mode}),
                    self.assertRaises(SystemExit) as error,
                ):
                    build.musl_version()
                self.assertEqual(str(error.exception), f"error: {message}")

    def test_records_macos_compiler_and_sdk_identity(self):
        replies = {
            ("clang-fixture", "--version"): "Apple Clang fixture\nTarget: arm64",
            ("xcrun", "--sdk", "macosx", "--show-sdk-path"): "/fixture/Xcode/MacOSX.sdk",
            ("xcrun", "--sdk", "macosx", "--show-sdk-version"): "27.1",
        }
        with (
            mock.patch.object(build.platform, "platform", return_value="macOS-fixture"),
            mock.patch.object(build, "output", side_effect=lambda args: replies[tuple(args)]) as output,
        ):
            result = build.platform_toolchain({"platform": "macos", "cc": "clang-fixture", "deployment_target": "16.0"})
        self.assertEqual(result, {
            "host": "macOS-fixture", "cpu_baseline": "", "deployment_target": "16.0",
            "cc": "Apple Clang fixture", "sdk": "/fixture/Xcode/MacOSX.sdk",
            "sysroot": "/fixture/Xcode/MacOSX.sdk", "sdk_version": "27.1",
        })
        self.assertEqual(output.call_args_list, [mock.call(list(command)) for command in replies])

    def test_records_alpine_compiler_sysroot_release_and_musl(self):
        release_file = self.root / "alpine-release"
        for present in (False, True):
            with self.subTest(release_file=present):
                if present:
                    release_file.write_text(" 3.24.2\n", encoding="utf-8")
                expected_sysroot = "/cross/musl" if present else ""
                replies = {("cc", "--version"): "GCC fixture\nTarget: x86-64", ("cc", "-print-sysroot"): expected_sysroot}
                with (
                    mock.patch.object(build.platform, "platform", return_value="Linux-fixture"),
                    mock.patch.object(build, "pathlib") as path_module,
                    mock.patch.object(build, "output", side_effect=lambda args, replies=replies: replies[tuple(args)]) as output,
                    mock.patch.object(build, "musl_version", return_value="1.2.6") as musl,
                ):
                    path_module.Path.return_value = release_file
                    result = build.platform_toolchain({"platform": "linux", "cpu_baseline": "x86-64-v3 -madx -maes -mpclmul"})
                path_module.Path.assert_called_once_with("/etc/alpine-release")
                self.assertEqual(result, {
                    "host": "Linux-fixture", "cpu_baseline": "x86-64-v3 -madx -maes -mpclmul", "deployment_target": "",
                    "cc": "GCC fixture", "sdk": "alpine", "sysroot": expected_sysroot or "/",
                    "sdk_version": "3.24.2" if present else "", "libc": "musl 1.2.6",
                })
                musl.assert_called_once_with()
                self.assertEqual(output.call_args_list, [mock.call(list(command)) for command in replies])

    def test_fingerprint_binds_the_reproducibility_inputs(self):
        patches = self.root / "patches"
        patches.mkdir()
        profile = self.root / "profile.json"
        sources = {
            self.root / "build.py": b"builder",
            self.root / "sources.lock.json": b"locked files",
            patches / "ffmpeg-owned-help.patch": b"patch",
            profile: b"profile",
        }
        for path, contents in sources.items():
            path.write_bytes(contents)
        target = "x86_64-unknown-linux-musl"
        arguments = ["--arch=x86_64", "--disable-network"]
        toolchain = {"libc": "musl 1.2.6", "cc": "GCC fixture"}
        inputs = {
            "target": target, "profile": "tools", "configure_args": arguments, "toolchain": toolchain,
            "python": "fixture interpreter", "machine": "x86_64", "system": "Linux",
        }
        metadata = json.dumps(inputs, sort_keys=True).encode("utf-8")
        expected = hashlib.sha256(b"".join(sources.values()) + metadata).hexdigest()
        with (
            mock.patch.object(build, "ROOT", self.root),
            mock.patch.object(build.sys, "version", "fixture interpreter"),
            mock.patch.object(build.platform, "machine", return_value="x86_64"),
            mock.patch.object(build.platform, "system", return_value="Linux"),
        ):
            self.assertEqual(build.build_fingerprint(profile, target, "tools", arguments, toolchain), expected)
            self.assertEqual(
                build.build_fingerprint(profile, target, "tools", arguments, dict(reversed(list(toolchain.items())))), expected,
            )
            for path, contents in sources.items():
                with self.subTest(path=path):
                    path.write_bytes(contents + b"-changed")
                    self.assertNotEqual(build.build_fingerprint(profile, target, "tools", arguments, toolchain), expected)
                    path.write_bytes(contents)


class ConfigureContractTests(unittest.TestCase):
    def test_linux_tools_configure_handoff_uses_relative_dependency_paths(self):
        profile = {
            "profile": "tools", "artifact": "tools", "license": "gpl",
            "components": {"decoders": ["mov_text"], "protocols": ["file"], "indevs": ["lavfi"]},
            "targets": {"aarch64-unknown-linux-musl": {
                "platform": "linux", "arch": "aarch64", "cpu_baseline": "armv8-a+crypto",
                "cc": "compiler-fixture", "external_libraries": ["x264", "dav1d"],
                "configure_flags": ["--disable-debug"],
            }},
        }
        work = pathlib.Path("/fixture/job")
        arguments = build.configure_args_for(profile, "aarch64-unknown-linux-musl", work, work / "deps", {})
        self.assertEqual(arguments, [
            "--prefix=/opt/ffmpeg-build", "--disable-shared", "--enable-static",
            "--disable-programs", "--enable-ffmpeg", "--enable-ffprobe", "--pkg-config-flags=--static",
            "--disable-doc", "--disable-network", "--enable-avdevice", "--enable-gpl",
            "--disable-autodetect", "--disable-everything", "--enable-libx264", "--enable-libdav1d",
            "--enable-zlib", "--enable-pic", "--cc=compiler-fixture", "--arch=aarch64",
            "--extra-cflags=-O2 -fPIC -march=armv8-a+crypto -I../deps/include", "--extra-ldflags=-L../deps/lib",
            "--extra-ldexeflags=-static-pie -Wl,-z,stack-size=2097152", "--disable-debug",
            "--enable-decoder=movtext", "--enable-protocol=file", "--enable-indev=lavfi",
        ])

    def test_macos_sdk_and_runtime_use_the_selected_sysroot_and_deployment_target(self):
        triple = "aarch64-apple-darwin"
        config = {"platform": "macos", "arch": "aarch64", "deployment_target": "16.0"}
        work = pathlib.Path("/fixture/job")
        dependencies = pathlib.Path("/fixture/prefix")
        toolchain = {"sysroot": "/sdk"}
        for artifact, linkage, extra in (
            ("sdk", ["--disable-shared", "--enable-static"], []),
            ("runtime", ["--enable-shared", "--disable-static"], ["--enable-ffmpeg", "--enable-ffprobe", "--pkg-config-flags=--static"]),
        ):
            profile = {
                "profile": artifact, "artifact": artifact, "license": "lgpl",
                "components": {"protocols": ["file"]}, "targets": {triple: config},
            }
            if artifact == "runtime":
                loader = [
                    "--install-name-dir=@rpath", "--extra-ldexeflags=-Wl,-rpath,@loader_path/../lib",
                    "--extra-ldsoflags=-Wl,-rpath,@loader_path",
                ]
            else:
                loader = []
            with self.subTest(artifact=artifact):
                self.assertEqual(build.configure_args_for(profile, triple, work, dependencies, toolchain), [
                    "--prefix=/opt/ffmpeg-build", *linkage, "--disable-programs", *extra,
                    "--disable-doc", "--disable-network", "--disable-avdevice", "--disable-autodetect",
                    "--disable-everything", "--enable-zlib", "--enable-pic", "--cc=cc", "--sysroot=/sdk",
                    "--extra-cflags=-O2 -fPIC -mmacosx-version-min=16.0 -I../../prefix/include",
                    "--extra-ldflags=-mmacosx-version-min=16.0 -L../../prefix/lib", *loader, "--enable-protocol=file",
                ])
        del config["deployment_target"]
        with self.assertRaises(SystemExit) as error:
            build.configure_args_for(profile, triple, work, dependencies, toolchain)
        self.assertEqual(str(error.exception), f"error: macOS target {triple} lacks deployment_target")

    def test_configure_metadata_reads_first_complete_configuration_value(self):
        scratch = ROOT / ".work/tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as directory:
            work = pathlib.Path(directory)
            path = work / "ffbuild" / "config.mak"
            path.parent.mkdir()
            path.mkdir()
            with self.assertRaises(SystemExit) as error:
                build.parse_config_mak(work)
            self.assertEqual(str(error.exception), f"error: missing {path}")
            path.rmdir()
            config = (
                "NOT_FFMPEG_CONFIGURATION=decoy\n"
                "FFMPEG_CONFIGURATION=--prefix=/fixture --enable-libdav1d\n"
                "FFMPEG_CONFIGURATION=second-value\n"
            )
            path.write_text(config, encoding="utf-8")
            self.assertEqual(build.parse_config_mak(work), config)
            self.assertEqual(build.parse_configuration(config), "--prefix=/fixture --enable-libdav1d")
            self.assertEqual(build.parse_configuration("SOMETHING=else\n"), "")

    def test_component_header_accepts_every_enabled_component_category(self):
        scratch = ROOT / ".work/tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as directory:
            work = pathlib.Path(directory)
            path = work / "config_components.h"
            with self.assertRaises(SystemExit) as error:
                build.parse_components(work)
            self.assertEqual(str(error.exception), f"error: missing {path}")
            path.write_text(
                "#define OTHER_OPTION 1\n#define CONFIG_Z_ALT_DECODER 1\n#define CONFIG_A_DECODER 1\n"
                "#define CONFIG_Z_ALT_DECODER 1\n"
                "#define CONFIG_MATROSKA_DEMUXER 1\n#define CONFIG_AV1_PARSER 1\n#define CONFIG_NULL_BSF 1\n"
                "#define CONFIG_SCALE_FILTER 1\n#define CONFIG_AV1_VAAPI_HWACCEL 1\n#define CONFIG_FILE_PROTOCOL 1\n"
                "#define CONFIG_PNG_ENCODER 1\n#define CONFIG_MP4_MUXER 1\n#define CONFIG_ALSA_DEVICE 1\n"
                "#define CONFIG_LAVFI_INDEV 1\n#define CONFIG_SDL_OUTDEV 1\n#define CONFIG_LAME_ENCODER 0\n"
                "#define CONFIG_HLS_PROTOCOL 1 /* comment */\n#define OTHER_OPTION 1\n",
                encoding="utf-8",
            )
            self.assertEqual(build.parse_components(work), {
                "decoders": ["a", "z_alt"], "demuxers": ["matroska"], "parsers": ["av1"], "bsfs": ["null"],
                "filters": ["scale"], "hwaccels": ["av1_vaapi"], "protocols": ["file"], "encoders": ["png"],
                "muxers": ["mp4"], "devices": ["alsa"], "indevs": ["lavfi"], "outdevs": ["sdl"],
            })

    def test_external_libraries_exclude_features_components_and_disabled_flags(self):
        config = (
            "CONFIG_LIBX264=yes\nCONFIG_LIBOPUS=yes\nCONFIG_LIBX264=yes\nCONFIG_LIBLIBVPX=yes\n"
            "CONFIG_LIBX264_HDR10=yes\nCONFIG_LIBAOM=no\nCONFIG_LIBPLACEHOLDER_=yes\n"
            "CONFIG_LIBNOT_A_MATCH=yes # comment\nCONFIG_LIBlower=yes\nEXTRA_CONFIG_LIBOTHER=yes\n"
        )
        for kind in ("DECODER", "ENCODER", "PARSER", "BSF", "FILTER", "DEMUXER", "MUXER", "HWACCEL", "PROTOCOL"):
            config += f"CONFIG_LIBOPUS_{kind}=yes\n"
        config += "CONFIG_LIBDAV1D=yes\n"
        self.assertEqual(build.parse_external_libraries(config), ["dav1d", "opus", "placeholder_", "vpx", "x264"])

    def test_component_checks_report_each_incompatible_resolved_feature(self):
        requested = {"decoders": ["mov_text", "av1"], "indevs": ["lavfi"], "protocols": ["file", "http"]}
        resolved = {
            "decoders": ["movtext"], "indevs": ["lavfi", "alsa"], "protocols": ["file", "http", "tcp"],
            "encoders": ["png"], "muxers": ["mp4"], "devices": ["sndio"], "outdevs": ["sdl"],
        }
        self.assertEqual(build.component_problems(requested, resolved), [
            "encoders enabled: ['png']", "muxers enabled: ['mp4']", "devices enabled: ['sndio']",
            "outdevs enabled: ['sdl']", "input device enabled: alsa", "protocols outside profile: ['tcp']",
            "network protocols enabled: ['http', 'tcp']", "missing decoders: ['av1']",
        ])
        self.assertEqual(build.component_problems({"decoders": ["mov_text"]}, {}), ["missing decoders: ['movtext']"])


class SourceAcquisitionTests(unittest.TestCase):
    def test_fetches_locked_local_archives_in_order_and_extracts_declared_root(self):
        build.TMP_ROOT.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=build.TMP_ROOT) as directory:
            root = pathlib.Path(directory)
            cache = root / "cache"
            sources = {}
            local = {}
            for name in ("first", "second"):
                archive = root / f"{name}.tar"
                contents = f"source fixture {name}".encode()
                with build.tarfile.open(archive, "w") as output:
                    record = build.tarfile.TarInfo(f"unpacked-{name}/README")
                    record.size = len(contents)
                    output.addfile(record, io.BytesIO(contents))
                sources[name] = build.locks.Input(
                    name=name, version="v1", sha256=hashing.sha256_file(archive),
                    urls=(archive.as_uri(),), size=archive.stat().st_size, role="source",
                    extra={"filename": f"{name}-fixture.tar", "archive_root": f"unpacked-{name}"},
                )
                local[name] = archive

            with mock.patch.object(build, "CACHE", cache), redirect_stdout(io.StringIO()) as stdout:
                build.fetch_profile_sources({"profile": "fixture", "sources": ["second", "first"]}, sources)
                self.assertEqual(stdout.getvalue().splitlines(), [
                    f"fetch {name} v1 sha256 {sources[name].sha256}" for name in ("second", "first")
                ])
                for name in ("first", "second"):
                    cached = cache / f"{name}-fixture.tar"
                    self.assertEqual(cached.read_bytes(), local[name].read_bytes())
                    destination = root / "new" / "extract"
                    extracted = build.extract_source(sources[name], destination)
                    self.assertEqual(extracted, destination / f"unpacked-{name}")
                    self.assertEqual((extracted / "README").read_bytes(), f"source fixture {name}".encode())
                missing = replace(sources["first"], extra={**sources["first"].extra, "archive_root": "missing-root"})
                with self.assertRaisesRegex(SystemExit, "^error: archive first-fixture.tar did not contain missing-root$"):
                    build.extract_source(missing, root / "ordinary-extraction")

                for names, diagnostic in (
                    (None, "^error: profile fixture has no sources$"),
                    ("first", "^error: profile fixture has no sources$"),
                    ([], "^error: profile fixture has no sources$"),
                    (["missing"], "^error: profile fixture references unknown source missing$"),
                ):
                    with self.subTest(names=names), self.assertRaisesRegex(SystemExit, diagnostic):
                        build.fetch_profile_sources({"profile": "fixture", "sources": names}, sources)

                item = sources["first"]
                cached = cache / "first-fixture.tar"
                cached.write_bytes(b"prior invalid bytes")
                local["first"].unlink()
                with self.assertRaisesRegex(SystemExit, "^error: first: no URL served the pinned bytes"):
                    build.fetch_source("first", item)
                self.assertEqual(cached.read_bytes(), b"prior invalid bytes")


class StageSynthesisTests(unittest.TestCase):
    def setUp(self):
        scratch = ROOT / ".work/tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        self.root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory(dir=scratch)))

    def test_manifest_matches_generated_configuration_and_source_lock(self):
        work = self.root / "work"
        stage = self.root / "stage"
        (work / "ffbuild").mkdir(parents=True)
        (work / "ffbuild/config.mak").write_text(
            "FFMPEG_CONFIGURATION=--enable-libdav1d --prefix=/opt/ffmpeg-build\n"
            "CONFIG_LIBDAV1D=yes\n",
            encoding="utf-8",
        )
        (work / "config_components.h").write_text(
            "#define CONFIG_MOVTEXT_DECODER 1\n#define CONFIG_AV1_DECODER 1\n#define CONFIG_FILE_PROTOCOL 1\n",
            encoding="utf-8",
        )
        (work / "config.h").write_text('#define FFMPEG_LICENSE "LGPL version 2.1 or later"\n', encoding="utf-8")
        target = "aarch64-apple-darwin"
        profile = {
            "profile": "fixture", "artifact": "runtime", "sources": ["zlib", "ffmpeg", "dav1d"],
            "components": {"decoders": ["mov_text"], "protocols": ["file"]},
            "targets": {target: {
                "platform": "macos", "arch": "aarch64", "bundled_dependencies": ["zlib", "dav1d"],
                "frameworks": ["CoreMedia"], "system_libraries": ["fixture-system"],
            }},
        }
        args = ["--enable-libdav1d", "--prefix=/opt/ffmpeg-build"]
        toolchain = {"cc": "Apple Clang fixture"}
        upstream = build.load_sources()
        libraries = {"libavcodec": {"file": "lib/libavcodec.dylib"}}
        commit = "1234" * 10
        with (
            mock.patch.object(build, "output", return_value=commit) as output,
            mock.patch.object(build, "runtime_libraries_manifest", return_value=libraries) as inspect,
        ):
            manifest = build.manifest_for(profile, target, work, stage, args, toolchain)
        output.assert_called_once_with(["git", "-C", str(ROOT), "rev-parse", "HEAD"])
        inspect.assert_called_once_with(stage, "macos")
        self.assertEqual(manifest, {
            "contract": 1, "profile": "fixture", "target": target,
            "sources": {
                name: {"version": upstream[name].version, "url": upstream[name].url, "sha256": upstream[name].sha256}
                for name in ("zlib", "ffmpeg", "dav1d")
            },
            "producer": {"repository": "laputa-systems/ffmpeg-build", "commit": commit},
            "configure": "--enable-libdav1d --prefix=/opt/ffmpeg-build", "configure_args": args,
            "components": {"decoders": ["av1", "movtext"], "protocols": ["file"]},
            "requested_components": {"decoders": ["mov_text"], "protocols": ["file"]},
            "auto_selected": {"decoders": ["av1"]}, "external_libraries": ["dav1d"],
            "bundled_dependencies": ["zlib", "dav1d"], "frameworks": ["CoreMedia"],
            "system_libraries": ["fixture-system"], "toolchain": toolchain,
            "license": "LGPL version 2.1 or later", "libraries": libraries,
        })
        profile["artifact"] = "sdk"
        profile["targets"][target] = {"platform": "macos", "arch": "aarch64"}
        with (
            mock.patch.object(build, "output", return_value=commit),
            mock.patch.object(build, "runtime_libraries_manifest") as inspect,
        ):
            static = build.manifest_for(profile, target, work, stage, args, toolchain)
            inspect.assert_not_called()
        del manifest["libraries"]
        manifest.update(bundled_dependencies=[], frameworks=[], system_libraries=[])
        self.assertEqual(static, manifest)

    def test_producer_identity_and_configured_license_must_be_present(self):
        for invalid in ("", "A" * 40, "a" * 39, "a" * 40 + " more"):
            with (
                self.subTest(commit=invalid),
                mock.patch.object(build, "output", return_value=invalid),
                self.assertRaises(SystemExit) as error,
            ):
                build.git_commit()
            self.assertEqual(str(error.exception), f"error: git rev-parse HEAD returned {invalid!r}, not a commit hash")

        config = self.root / "config.h"
        config.write_text('#define FFMPEG_LICENSE ""\n#define OTHER_LICENSE "GPL"\n', encoding="utf-8")
        with self.assertRaises(SystemExit) as error:
            build.parse_license(self.root)
        self.assertEqual(str(error.exception), f"error: no FFMPEG_LICENSE in {config}")

    def test_writes_canonical_manifest_to_the_consumer_path(self):
        relative = "share/ffmpeg-build/manifest.json"
        manifest = {"z": [1], "a": "fixture"}
        for _ in range(2):
            with redirect_stdout(io.StringIO()) as stdout:
                build.write_manifest(self.root, manifest)
            self.assertEqual((self.root / relative).read_bytes(), b'{\n  "a": "fixture",\n  "z": [\n    1\n  ]\n}\n')
            self.assertEqual(stdout.getvalue(), f"wrote {self.root / relative}\n")

    def test_installs_source_notices_and_labels_the_artifact(self):
        source_root = self.root / "sources"
        sources = {}
        notices = {
            "ffmpeg": ("LICENSE.md", "COPYING.GPLv2", "COPYING.LGPLv2.1", "CREDITS"),
            "zlib": ("LICENSE",),
        }
        for name, filenames in notices.items():
            source = source_root / name
            sources[name] = source
            source.mkdir(parents=True)
            for filename in filenames:
                (source / filename).write_bytes(f"{name}:{filename} notice\n".encode())
        for artifact, test_only, details in (
            ("sdk", False, [
                "include/            FFmpeg, dav1d, and zlib headers",
                "lib/*.a             static FFmpeg libraries, libdav1d.a, libz.a",
                "lib/pkgconfig/      relocatable pkg-config files; use pkg-config --static",
            ]),
            ("runtime", False, [
                "bin/ffmpeg, bin/ffprobe   headless; no network protocols; lavfi is the only device; load lib/ relative to bin/",
                "lib/                shared libavcodec, libavdevice, libavformat, libavfilter, libavutil, libswresample, libswscale",
                "                    with dav1d and zlib linked in; keep the version symlinks",
                "include/            FFmpeg headers",
                "lib/pkgconfig/      relocatable pkg-config files for shared linking (prefix=${pcfiledir}/../..)",
            ]),
            ("tools", True, ["bin/ffmpeg, bin/ffprobe   static, test-only fixture generator; not a runtime; GPL"]),
            ("tools", False, ["bin/ffmpeg, bin/ffprobe   static, headless; no network protocols; lavfi is the only device"]),
        ):
            with self.subTest(artifact=artifact, test_only=test_only):
                license_name = "lgpl" if artifact == "sdk" else "gpl"
                profile = {"profile": artifact, "artifact": artifact, "license": license_name, "sources": ["ffmpeg", "zlib"]}
                if test_only:
                    profile["test_only"] = True
                stage = self.root / f"stage-{artifact}-{test_only}"
                if artifact == "tools" and not test_only:
                    (stage / "share/licenses/ffmpeg").mkdir(parents=True)
                build.install_notices(profile, "x86_64-unknown-linux-musl", sources, stage)
                paths = {"README"}
                for name, filenames in notices.items():
                    for filename in filenames:
                        if artifact == "sdk" and filename == "COPYING.GPLv2":
                            continue
                        relative = f"share/licenses/{name}/{filename}"
                        paths.add(relative)
                        self.assertEqual((stage / relative).read_bytes(), f"{name}:{filename} notice\n".encode())
                self.assertEqual({entry.relative_to(stage).as_posix() for entry in stage.rglob("*") if entry.is_file()}, paths)
                expected = "\n".join([
                    f"FFmpeg {artifact} for x86_64-unknown-linux-musl",
                    "Built by https://github.com/laputa-systems/ffmpeg-build from pinned upstream sources.",
                    "",
                    *details,
                    "share/ffmpeg-build/manifest.json   sources, configuration, components, toolchain",
                    "share/licenses/     upstream licenses and notices for ffmpeg, zlib",
                    "",
                ])
                self.assertEqual((stage / "README").read_text(encoding="utf-8"), expected)

    def test_prunes_only_the_unshipped_files_for_each_stage(self):
        paths = {
            "share/man/manual": "", "share/ffmpeg/preset": "", "share/doc/readme": "", "share/examples/example": "",
            "include/header": "header", "lib/library": "library", "bin/ffplay": "unsupported",
            "bin/ffmpeg": "tool", "bin/ffprobe": "tool", "share/licenses/notice": "license",
        }
        retained_files = {
            "sdk": {"include/header", "lib/library"},
            "runtime": {"include/header", "lib/library", "bin/ffmpeg", "bin/ffprobe"},
            "tools": {"bin/ffmpeg", "bin/ffprobe"},
        }
        for artifact, retained in retained_files.items():
            stage = self.root / artifact
            for relative, payload in paths.items():
                if artifact == "tools" and relative == "bin/ffplay":
                    continue
                path = stage / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(payload, encoding="utf-8")
            with self.subTest(artifact=artifact):
                build.prune_stage(stage, artifact)
                self.assertEqual(
                    {path.relative_to(stage).as_posix() for path in stage.rglob("*") if path.is_file()},
                    retained | {"share/licenses/notice"},
                )
                self.assertEqual((stage / "bin").is_dir(), artifact != "sdk")

    def test_finishes_programs_and_signs_only_real_macos_libraries(self):
        for platform_name in ("macos", "linux"):
            programs = []
            for name in ("ffmpeg", "ffprobe"):
                executable = str(self.root / "bin" / name)
                if platform_name == "macos":
                    programs.extend([mock.call(["strip", executable]), mock.call(["codesign", "--force", "--sign", "-", executable])])
                else:
                    programs.append(mock.call(["strip", "--strip-all", executable]))
            with self.subTest(platform=platform_name), mock.patch.object(build, "run") as run:
                build.finish_programs({"platform": platform_name}, self.root)
                self.assertEqual(run.call_args_list, programs)

        library_dir = self.root / "lib"
        library_dir.mkdir()
        library = library_dir / "libavcodec.60.1.dylib"
        library.write_bytes(b"library")
        (library_dir / "libavcodec.dylib").symlink_to(library.name)
        (library_dir / "libavcodec.a").write_bytes(b"static")
        with mock.patch.object(build, "run") as run:
            build.sign_libraries({"platform": "macos"}, self.root)
        run.assert_called_once_with(["codesign", "--force", "--sign", "-", str(library)])
        with mock.patch.object(build, "run") as run:
            build.sign_libraries({"platform": "linux"}, self.root)
        run.assert_not_called()

    def test_normalizes_pkg_config_keys_without_rewriting_other_files(self):
        with self.assertRaises(SystemExit) as error:
            build.normalize_pc(self.root)
        self.assertEqual(str(error.exception), f"error: no pkg-config directory in {self.root}")
        pc_dir = self.root / "lib/pkgconfig"
        pc_dir.mkdir(parents=True)
        path = pc_dir / "libavcodec.pc"
        unrelated = pc_dir / "README"
        unrelated.write_text("keep\n", encoding="utf-8")
        path.write_text(
            f"prefix={self.root}\nexec_prefix=/opt/ffmpeg-build\nlibdir=/lib\nincludedir=/include\n"
            f"sharedlibdir=/lib64\nCflags: -I{self.root}/include -I/opt/ffmpeg-build/include\n"
            "Libs: -lavcodec\nLibs.private: -lm -lz\n",
            encoding="utf-8",
        )
        build.normalize_pc(self.root)
        normalized = (
            "prefix=${pcfiledir}/../..\nexec_prefix=${prefix}\nlibdir=${prefix}/lib\n"
            "includedir=${prefix}/include\nsharedlibdir=${libdir}\n"
            "Cflags: -I${pcfiledir}/../../include -I${pcfiledir}/../../include\n"
            "Libs: -lavcodec\nLibs.private: -lm -lz\n"
        )
        self.assertEqual(path.read_text(encoding="utf-8"), normalized)
        build.drop_static_link_flags(self.root)
        self.assertEqual(path.read_text(encoding="utf-8"), normalized.replace("Libs.private: -lm -lz", "Libs.private:"))
        self.assertEqual(unrelated.read_bytes(), b"keep\n")


class StageTests(unittest.TestCase):
    def setUp(self):
        build.TMP_ROOT.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(dir=build.TMP_ROOT)
        self.stage = pathlib.Path(self.temp.name) / "stage"

    def tearDown(self):
        self.temp.cleanup()

    def test_normalize_pc_removes_build_prefix(self):
        pc_dir = self.stage / "lib" / "pkgconfig"
        pc_dir.mkdir(parents=True)
        pc = pc_dir / "libavcodec.pc"
        pc.write_text(
            "prefix=/build/prefix\n"
            "exec_prefix=${prefix}\n"
            "libdir=${exec_prefix}/lib\n"
            "includedir=${prefix}/include\n"
            "\n"
            "Name: libavcodec\n"
            "Version: 1\n"
            "Libs: -L${libdir} -lavcodec\n"
            "Cflags: -I${includedir}\n"
        )
        build.normalize_pc(self.stage)
        text = pc.read_text()
        self.assertIn("prefix=${pcfiledir}/../..", text)
        self.assertNotIn("/build/prefix", text)
        self.assertIn("libdir=${prefix}/lib", text)

    def test_prune_stage_keeps_manifest(self):
        (self.stage / "share" / "man").mkdir(parents=True)
        (self.stage / "share" / "ffmpeg" / "examples").mkdir(parents=True)
        manifest = self.stage / "share" / "ffmpeg-build" / "manifest.json"
        manifest.parent.mkdir(parents=True)
        manifest.write_text(json.dumps({"contract": 1}))
        build.prune_stage(self.stage, "sdk")
        self.assertFalse((self.stage / "share" / "man").exists())
        self.assertFalse((self.stage / "share" / "ffmpeg").exists())
        self.assertTrue(manifest.is_file())

    def test_prune_tools_stage_keeps_only_programs(self):
        for relative in ("bin/ffmpeg", "bin/ffprobe", "lib/libavcodec.a", "include/libavutil/avutil.h"):
            path = self.stage / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("")
        build.prune_stage(self.stage, "tools")
        self.assertTrue((self.stage / "bin" / "ffmpeg").is_file())
        self.assertTrue((self.stage / "bin" / "ffprobe").is_file())
        self.assertFalse((self.stage / "lib").exists())
        self.assertFalse((self.stage / "include").exists())

    def test_build_prefix_leaks(self):
        clean = self.stage / "lib" / "clean.a"
        dirty = self.stage / "lib" / "dirty.a"
        clean.parent.mkdir(parents=True)
        clean.write_bytes(b"./libavutil/log.c")
        dirty.write_bytes(str(build.ROOT).encode() + b"/.work/build/x.c")
        self.assertEqual(build.build_prefix_leaks(self.stage), ["lib/dirty.a"])

    def write_package_stage(self, target: str, commit: str, profile_name: str = "tools") -> pathlib.Path:
        profile, _ = build.load_profile(profile_name)
        lock = build.load_sources()
        stage = self.stage / target / profile_name
        manifest = {
            "profile": profile_name,
            "target": target,
            "sources": {
                name: {"version": lock[name].version, "url": lock[name].url, "sha256": lock[name].sha256}
                for name in profile["sources"]
            },
            "producer": {"commit": commit},
        }
        paths = [*build.notice_paths(profile), *(f"bin/{name}" for name in build.TOOLS_PROGRAMS)]
        if profile_name == "runtime":
            paths.append("include/libavutil/ffversion.h")
            for library in build.RUNTIME_LIBRARIES:
                paths.extend((f"lib/{library}.dylib", f"lib/pkgconfig/{library}.pc"))
        for relative in paths:
            path = stage / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"fixture")
        path = stage / "share" / "ffmpeg-build" / "manifest.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(manifest))
        return path

    def test_corrupt_build_stamp_defers_rebuild_until_sources_are_available(self):
        target = "aarch64-apple-darwin"
        manifest = self.write_package_stage(target, "e" * 40)
        build_root = pathlib.Path(self.temp.name) / "build"
        build_dir = build_root / target / "tools"
        build_dir.mkdir(parents=True)
        stamp = build_dir / "stamp.json"
        toolchain = {"compiler": "fixture"}
        arguments = ["--disable-network"]
        _, profile_path = build.load_profile("tools")
        fingerprint = build.build_fingerprint(profile_path, target, "tools", arguments, toolchain)
        original = manifest.read_bytes()

        with (
            mock.patch.object(build, "BUILD_ROOT", build_root),
            mock.patch.object(build, "STAGE_ROOT", self.stage),
            mock.patch.object(build, "require_native_host"),
            mock.patch.object(build, "platform_toolchain", return_value=toolchain),
            mock.patch.object(build, "configure_args_for", return_value=arguments),
            mock.patch.object(build, "fetch_profile_sources", side_effect=RuntimeError("source unavailable")) as fetch,
            redirect_stdout(io.StringIO()) as stdout,
        ):
            stamp.write_text(json.dumps({"fingerprint": fingerprint}))
            build.build(target, "tools")
            self.assertIn("up to date:", stdout.getvalue())
            fetch.assert_not_called()

            for content in (b"[]", b"{", bytes([255])):
                with self.subTest(content=content):
                    fetch.reset_mock()
                    stamp.write_bytes(content)
                    with self.assertRaisesRegex(RuntimeError, "^source unavailable$"):
                        build.build(target, "tools")
                    fetch.assert_called_once()
                    self.assertEqual(manifest.read_bytes(), original)
                    self.assertEqual(stamp.read_bytes(), content)

    def test_build_publishes_stamp_only_for_complete_stage(self):
        for profile_name, target in (
            ("tools", "x86_64-unknown-linux-musl"),
            ("runtime", "x86_64-unknown-linux-musl"),
            ("runtime", "aarch64-apple-darwin"),
            ("play-sdk", "aarch64-apple-darwin"),
        ):
            with self.subTest(profile=profile_name, target=target):
                self.check_build_stage(profile_name, target)

    def check_build_stage(self, profile_name, target):
        lock = build.load_sources()
        profile, profile_path = build.load_profile(profile_name)
        config = build.target_config(profile, target)
        artifact = profile["artifact"]
        build_root = pathlib.Path(self.temp.name) / "build"
        build_dir = build_root / target / profile_name
        stage = self.stage / target / profile_name
        deps = stage if artifact == "sdk" else build_dir / "deps"
        ffmpeg_build = build_dir / "ffmpeg"
        source_root = build_dir / "src"
        install_root = build_dir / "install"
        build_tmp = pathlib.Path(self.temp.name) / target / profile_name / "tmp"
        manifest = stage / "share/ffmpeg-build/manifest.json"
        stamp = build_dir / "stamp.json"
        arguments = ["--disable-network"]
        toolchain = {"compiler": "fixture"}
        compile_env = {"FIXTURE": "compiler"}
        complete = False

        def extract(source, destination):
            self.assertEqual(destination, source_root)
            path = destination / source.name
            path.mkdir(parents=True, exist_ok=True)
            return path

        def command(args, *, cwd, env=None):
            if args == ["make", "install", f"DESTDIR={install_root}"]:
                payload = install_root / build.INSTALL_PREFIX.lstrip("/")
                files = ["bin/ffmpeg", "include/temporary.h"]
                if artifact != "tools":
                    files.append("bin/ffplay")
                if complete:
                    files.extend(("bin/ffprobe", "include/libavutil/ffversion.h"))
                libraries = ()
                if artifact == "runtime":
                    libraries = build.RUNTIME_LIBRARIES
                    suffix = ".dylib" if config["platform"] == "macos" else ".so"
                    files.extend(f"lib/{name}{suffix}" for name in libraries if name != "libavcodec")
                    files.append(f"lib/libavcodec-fixture{suffix}")
                elif artifact == "sdk":
                    libraries = ("libavcodec", "libavformat", "libavfilter", "libavutil", "libswresample", "libswscale", "dav1d", "zlib")
                    files.extend(f"lib/{name}.a" for name in libraries[:6])
                    files.extend(("lib/libdav1d.a", "lib/libz.a", "include/dav1d/dav1d.h", "include/zlib.h"))
                for relative in files:
                    path = payload / relative
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(b"fixture")
                if artifact == "runtime":
                    (payload / "lib" / f"libavcodec{suffix}").symlink_to(f"libavcodec-fixture{suffix}")
                for library in libraries:
                    path = payload / "lib" / "pkgconfig" / f"{library}.pc"
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text("prefix=/opt/ffmpeg-build\nLibs.private: -ldav1d\n", encoding="utf-8")

        def notices(profile_arg, target_arg, sources, staging):
            self.assertEqual((profile_arg, target_arg, staging), (profile, target, stage))
            self.assertEqual(sources, {name: source_root / name for name in profile["sources"]})
            for relative in build.notice_paths(profile):
                path = staging / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("fixture notice", encoding="utf-8")

        ffmpeg_source = source_root / "ffmpeg"
        dep_builders = {name: mock.Mock() for name in profile["sources"] if name != "ffmpeg"}
        if artifact == "runtime" and config["platform"] == "linux":
            def install_va(*args):
                for name in build.RUNTIME_VA_LIBRARIES:
                    path = deps / "lib" / f"{name}.so.2"
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(b"fixture")
            dep_builders["libva"].side_effect = install_va
        calls = [
            mock.call(["patch", "-p1", "-i", build.ROOT / "patches/ffmpeg-owned-help.patch"], cwd=ffmpeg_source),
            mock.call([str(ffmpeg_source / "configure"), *arguments], cwd=ffmpeg_build, env=compile_env),
            mock.call(["make", "-j2"], cwd=ffmpeg_build, env=compile_env),
            mock.call(["make", "install", f"DESTDIR={install_root}"], cwd=ffmpeg_build, env=compile_env),
        ]
        with (
            mock.patch.multiple(
                build, BUILD_ROOT=build_root, STAGE_ROOT=self.stage, TMP_ROOT=build_tmp,
                DEPENDENCY_BUILDERS=dep_builders,
                require_native_host=mock.DEFAULT, platform_toolchain=mock.DEFAULT,
                configure_args_for=mock.DEFAULT, fetch_profile_sources=mock.DEFAULT, extract_source=mock.DEFAULT,
                dep_env=mock.DEFAULT, ffmpeg_env=mock.DEFAULT, run=mock.DEFAULT, jobs=mock.DEFAULT,
                install_notices=mock.DEFAULT, finish_programs=mock.DEFAULT, sign_libraries=mock.DEFAULT,
                manifest_for=mock.DEFAULT,
            ) as patched,
            redirect_stdout(io.StringIO()),
        ):
            for name, value in (
                ("platform_toolchain", toolchain), ("configure_args_for", arguments),
                ("dep_env", compile_env), ("ffmpeg_env", compile_env), ("jobs", 2),
                ("manifest_for", {"profile": profile_name, "target": target}),
            ):
                patched[name].return_value = value
            patched["extract_source"].side_effect = extract
            patched["run"].side_effect = command
            patched["install_notices"].side_effect = notices

            with self.assertRaisesRegex(SystemExit, "stage is incomplete after build"):
                build.build(target, profile_name)
            self.assertFalse(stamp.exists())
            self.assertTrue(build_tmp.is_dir())
            self.assertEqual(patched["run"].call_args_list, calls)
            fingerprint = build.build_fingerprint(profile_path, target, profile_name, arguments, toolchain)
            stamp.write_text(json.dumps({"fingerprint": fingerprint}))

            old = stage / "old"
            old.touch()
            complete = True
            patched["run"].reset_mock()
            patched["ffmpeg_env"].reset_mock()
            patched["finish_programs"].reset_mock()
            patched["sign_libraries"].reset_mock()
            build.build(target, profile_name)
            self.assertFalse(old.exists())
            self.assertFalse(install_root.exists())
            if artifact == "tools":
                self.assertFalse((stage / "include").exists())
                self.assertFalse((stage / "lib").exists())
            expected_programs = [] if artifact == "sdk" else ["ffmpeg", "ffprobe"]
            self.assertEqual(sorted(item.name for item in (stage / "bin").glob("*")), expected_programs)
            if artifact != "tools":
                static = " -ldav1d" if artifact == "sdk" else ""
                self.assertEqual(
                    (stage / "lib/pkgconfig/libavcodec.pc").read_text(),
                    "prefix=${pcfiledir}/../..\nLibs.private:" + static + "\n",
                )
            if artifact == "runtime":
                suffix = ".dylib" if config["platform"] == "macos" else ".so"
                library = stage / "lib" / f"libavcodec{suffix}"
                self.assertTrue(library.is_symlink())
                self.assertEqual(library.readlink(), pathlib.Path(f"libavcodec-fixture{suffix}"))
            for role, filename in build.LINKER_RESPONSE_FILES.items():
                response = build_dir / filename
                if artifact == "runtime" and config["platform"] == "linux":
                    self.assertEqual(response.read_text(), build.linker_response(build.RUNTIME_SEARCH_PATHS["linux"][role]))
                else:
                    self.assertFalse(response.exists())
            self.assertEqual(json.loads(manifest.read_text()), {"profile": profile_name, "target": target})
            self.assertEqual(patched["run"].call_args_list, calls)
            if artifact == "sdk":
                patched["finish_programs"].assert_not_called()
            else:
                patched["finish_programs"].assert_called_once_with(config, stage)
            if artifact == "runtime":
                patched["sign_libraries"].assert_called_once_with(config, stage)
            else:
                patched["sign_libraries"].assert_not_called()
            patched["platform_toolchain"].assert_called_with(config)
            patched["require_native_host"].assert_called_with(config, target)
            patched["configure_args_for"].assert_called_with(profile, target, build_dir, deps, toolchain)
            patched["dep_env"].assert_called_with(config, deps, toolchain)
            self.assertEqual(patched["ffmpeg_env"].call_args_list, [mock.call(config, deps)] * 3)
            patched["fetch_profile_sources"].assert_called_with(profile, lock)
            patched["manifest_for"].assert_called_with(profile, target, ffmpeg_build, stage, arguments, toolchain)
            self.assertEqual((ffmpeg_source / "VERSION").read_text(), lock["ffmpeg"].version + "\n")
            for name, builder in dep_builders.items():
                builder.assert_called_with(lock[name], source_root / name, build_dir / name, deps, compile_env, config)
            self.assertEqual(json.loads(stamp.read_text()), {
                "fingerprint": fingerprint,
                "target": target,
                "profile": profile_name,
                "sources": {name: {"version": lock[name].version, "sha256": lock[name].sha256}
                            for name in profile["sources"]},
                "profile_sha256": hashing.sha256_file(profile_path),
                "build_py_sha256": hashing.sha256_file(build.ROOT / "build.py"),
                "flags": arguments,
                "toolchain": toolchain,
            })
            patched["fetch_profile_sources"].reset_mock()
            build.build(target, profile_name)
            patched["fetch_profile_sources"].assert_not_called()

    def test_package_writes_archive_and_release_manifest(self):
        commit = "e" * 40
        target = "aarch64-apple-darwin"
        self.write_package_stage(target, commit)
        dist = pathlib.Path(self.temp.name) / "dist"
        stdout = io.StringIO()
        with (
            mock.patch.object(build, "DIST", dist),
            mock.patch.object(build, "STAGE_ROOT", self.stage),
            redirect_stdout(stdout),
        ):
            archive = build.package(target, "tools")
        version = build.load_sources()["ffmpeg"].version
        self.assertEqual(archive.name, f"ffmpeg-tools-{version}-{target}.tar.xz")
        self.assertEqual(stdout.getvalue().splitlines()[-1], f"{hashing.sha256_file(archive)}  {archive.name}")
        sidecar = json.loads((dist / f"ffmpeg-tools-{version}-{target}.manifest.json").read_text())
        self.assertEqual(
            sidecar,
            {
                "schema_version": 1,
                "product": "ffmpeg-tools",
                "version": version,
                "target": target,
                "source_revision": commit,
                "sources_lock_sha256": hashing.sha256_file(build.ROOT / "sources.lock.json"),
            },
        )
        with build.tarfile.open(archive, "r:xz") as opened:
            names = opened.getnames()
            self.assertTrue(all(member.mtime == 0 for member in opened.getmembers()))
            handle = opened.extractfile(f"ffmpeg-tools-{version}-{target}/share/ffmpeg-build/manifest.json")
            assert handle is not None
            inner = json.load(handle)
        self.assertIn(f"ffmpeg-tools-{version}-{target}/bin/ffmpeg", names)
        self.assertEqual(inner["release"], {"archive": archive.name})

    def test_missing_source_inventory_requires_all_profile_pins(self):
        profile, _ = build.load_profile("tools")
        self.assertEqual(build.mismatched_source_pins({}, profile, build.load_sources()), ["ffmpeg", "dav1d", "zlib", "x265", "webp"])

    def test_package_reports_incomplete_stage(self):
        target = "aarch64-apple-darwin"
        stage = self.stage / target / "tools"
        with (
            mock.patch.object(build, "STAGE_ROOT", self.stage),
            self.assertRaises(SystemExit) as error,
        ):
            build.package(target, "tools")
        self.assertEqual(str(error.exception), f"error: stage {stage} is incomplete; run build first")

    def test_package_rejects_invalid_stage_identity_without_writing(self):
        target = "aarch64-apple-darwin"
        path = self.write_package_stage(target, "e" * 40)
        valid = json.loads(path.read_text())
        stale = json.loads(path.read_text())
        stale["sources"]["dav1d"]["sha256"] = "0" * 64
        del stale["sources"]["zlib"]
        cases = (
            (valid | {"profile": "runtime"}, f"stage manifest is for runtime/{target}"),
            (valid | {"target": "x86_64-unknown-linux-musl"}, "stage manifest is for tools/x86_64-unknown-linux-musl"),
            ({key: value for key, value in valid.items() if key != "sources"},
             "stage manifest FFmpeg version disagrees with sources.lock.json"),
            (valid | {"sources": {}}, "stage manifest FFmpeg version disagrees with sources.lock.json"),
            ({key: value for key, value in valid.items() if key != "producer"},
             "stage manifest producer commit is not a commit hash"),
            (valid | {"producer": {}}, "stage manifest producer commit is not a commit hash"),
            (stale, "stage manifest sources disagree with sources.lock.json: dav1d, zlib"),
        )
        dist = pathlib.Path(self.temp.name) / "dist"
        with mock.patch.object(build, "DIST", dist), mock.patch.object(build, "STAGE_ROOT", self.stage):
            for manifest, message in cases:
                with self.subTest(message=message):
                    original = json.dumps(manifest)
                    path.write_text(original)
                    with self.assertRaises(SystemExit) as error:
                        build.package(target, "tools")
                    self.assertEqual(str(error.exception), f"error: {message}")
                    self.assertEqual(path.read_text(), original)
                    self.assertFalse(dist.exists())

    def test_manifest_reader_reports_present_and_missing_stage_files(self):
        target = "aarch64-apple-darwin"
        stage = self.stage / target / "tools"
        expected = stage / "share" / "ffmpeg-build" / "manifest.json"
        stdout = io.StringIO()
        with redirect_stdout(stdout):
            check = build.Audit()
            self.assertEqual(build.read_manifest(check, stage), {})
            self.assertEqual(check.finish(), 1)
        self.assertEqual(stdout.getvalue().splitlines(), [
            f"FAIL audit: manifest readable: missing {expected}", "TOTAL 0 passed, 1 failed",
        ])

        self.assertEqual(self.write_package_stage(target, "e" * 40), expected)
        stdout = io.StringIO()
        with redirect_stdout(stdout):
            check = build.Audit()
            self.assertEqual(build.read_manifest(check, stage), json.loads(expected.read_text()))
            self.assertEqual(check.finish(), 0)
        self.assertEqual(stdout.getvalue().splitlines(), ["PASS audit: manifest readable", "TOTAL 1 passed, 0 failed"])

    def test_stage_manifest_rejects_malformed_records_before_writing(self):
        target = "aarch64-apple-darwin"
        path = self.write_package_stage(target, "e" * 40)
        dist = pathlib.Path(self.temp.name) / "dist"
        valid = json.loads(path.read_text())
        cases = (
            ("{}", "manifest root must not be empty"),
            ("[]", "manifest root must be an object"),
            ("{", "Expecting property name"),
            (json.dumps(valid | {"sources": []}), "manifest sources must be an object"),
            (json.dumps(valid | {"sources": {"ffmpeg": None}}), "manifest source ffmpeg must be an object"),
            (json.dumps(valid | {"producer": []}), "manifest producer must be an object"),
            (json.dumps(valid | {"producer": {"commit": 12}}), "manifest producer.commit must be a string"),
            (json.dumps(valid | {"toolchain": []}), "manifest toolchain must be an object"),
            (json.dumps(valid | {"toolchain": {"libc": None}}), "manifest toolchain.libc must be a string"),
            (json.dumps(valid | {"toolchain": {"cc": 12}}), "manifest toolchain.cc must be a string"),
            (json.dumps(valid | {"toolchain": {"sysroot": []}}), "manifest toolchain.sysroot must be a string"),
            (json.dumps(valid | {"toolchain": {"cpu_baseline": True}}), "manifest toolchain.cpu_baseline must be a string"),
        )
        with mock.patch.object(build, "DIST", dist), mock.patch.object(build, "STAGE_ROOT", self.stage):
            for contents, message in cases:
                with self.subTest(contents=contents):
                    path.write_text(contents)
                    stdout = io.StringIO()
                    check = build.Audit()
                    with redirect_stdout(stdout):
                        self.assertEqual(build.read_manifest(check, path.parents[2]), {})
                        self.assertEqual(check.finish(), 1)
                    self.assertIn(f"FAIL audit: manifest readable: {message}", stdout.getvalue())
                    with self.assertRaisesRegex(SystemExit, f"stage manifest is unreadable: {message}"):
                        build.package(target, "tools")
                    self.assertEqual(path.read_text(), contents)
                    self.assertFalse(dist.exists())

    def test_stage_manifest_preserves_library_with_no_link_entries(self):
        target = "aarch64-apple-darwin"
        path = self.write_package_stage(target, "e" * 40, "runtime")
        manifest = json.loads(path.read_text())
        manifest["libraries"] = {"libavutil": {"file": "lib/libavutil.60.dylib"}}
        path.write_text(json.dumps(manifest))

        self.assertEqual(build.parse_stage_manifest(path), manifest)

    def test_audit_requires_native_host_build_tree_and_stage(self):
        target = "aarch64-apple-darwin"
        build_root = pathlib.Path(self.temp.name) / "build"
        with (
            mock.patch.object(build, "STAGE_ROOT", self.stage),
            mock.patch.object(build, "BUILD_ROOT", build_root),
            mock.patch.object(build.targets, "native_target") as native_target,
        ):
            native_target.return_value = build.targets.target_for_triple("aarch64-unknown-linux-musl")
            with self.assertRaisesRegex(SystemExit, f"target {target} builds natively"):
                build.audit(target, "tools")

            native_target.return_value = build.targets.target_for_triple(target)
            stage, build_dir, _ = build.build_paths("tools", target)
            with self.assertRaises(SystemExit) as error:
                build.audit(target, "tools")
            self.assertEqual(str(error.exception), f"error: missing build tree {build_dir}; run build first")

            build_dir.mkdir(parents=True)
            with self.assertRaises(SystemExit) as error:
                build.audit(target, "tools")
            self.assertEqual(str(error.exception), f"error: missing stage {stage}; run build first")

            stage.mkdir(parents=True)
            with self.assertRaises(SystemExit) as error:
                build.audit(target, "tools")
            self.assertEqual(str(error.exception), f"error: missing {build_dir / 'ffmpeg' / 'config_components.h'}")

    def test_audit_reports_inconsistent_build_tree_and_stage(self):
        target = "aarch64-unknown-linux-musl"
        profile, path = build.load_profile("tools")
        profile = profile | {"components": {
            "protocols": ["file"], "indevs": ["lavfi"], "encoders": ["aac"], "subtitle_decoders": ["mov_text"],
        }}
        config = build.target_config(profile, target)
        config["system_libraries"] = ["fixture-system"]
        toolchain = {"cc": "fixture clang", "sysroot": "/", "cpu_baseline": config["cpu_baseline"], "libc": "musl 1.2.6"}
        build_root = pathlib.Path(self.temp.name) / "build"
        ffmpeg = build_root / target / "tools" / "ffmpeg"
        config_mak = ffmpeg / "ffbuild" / "config.mak"
        config_mak.parent.mkdir(parents=True)
        components = ffmpeg / "config_components.h"
        good_components = (
            "#define CONFIG_FILE_PROTOCOL 1\n#define CONFIG_LAVFI_INDEV 1\n"
            "#define CONFIG_AAC_ENCODER 1\n#define CONFIG_MOVTEXT_DECODER 1\n"
        )
        (ffmpeg / "config.h").write_text("#define ARCH_AARCH64 1\n")
        effective_config = "--disable-network --enable-avdevice"
        good_config = (
            f"FFMPEG_CONFIGURATION={effective_config}\nCONFIG_ZLIB=yes\nCONFIG_GPL=yes\n"
            f"CFLAGS=-fPIC -march={config['cpu_baseline']}\n"
        )
        with (
            mock.patch.object(build, "load_profile", return_value=(profile, path)),
            mock.patch.object(build, "STAGE_ROOT", self.stage),
            mock.patch.object(build, "BUILD_ROOT", build_root),
            mock.patch.object(build, "require_native_host"),
            mock.patch.object(build, "platform_toolchain", return_value=toolchain) as resolve_toolchain,
            mock.patch.object(build, "audit_tools") as audit_programs,
        ):
            manifest_file = self.write_package_stage(target, "e" * 40)
            stage, build_dir, deps = build.build_paths("tools", target)
            valid = json.loads(manifest_file.read_text()) | {
                "contract": 1,
                "components": {"protocols": ["file"], "indevs": ["lavfi"], "encoders": ["aac"], "decoders": ["movtext"]},
                "auto_selected": {},
                "external_libraries": [],
                "bundled_dependencies": config.get("bundled_dependencies", []),
                "frameworks": config.get("frameworks", []),
                "system_libraries": config.get("system_libraries", []),
                "toolchain": toolchain,
                "configure_args": build.configure_args_for(profile, target, build_dir, deps, toolchain),
                "configure": effective_config,
                "license": "GPL version 2 or later",
            }
            wrong_commit = valid | {"producer": {"commit": "local"}}
            cases = (
                (valid, good_config, good_components, []),
                ({}, good_config, good_components, ["manifest readable"]),
                (wrong_commit, good_config, good_components, ["manifest producer commit"]),
                ({key: value for key, value in valid.items() if key != "producer"},
                 good_config, good_components, ["manifest producer commit"]),
                (valid | {"producer": {}}, good_config, good_components, ["manifest producer commit"]),
                (valid | {"toolchain": []}, good_config, good_components, ["manifest readable"]),
                (valid | {"toolchain": toolchain | {"libc": None}}, good_config, good_components, ["manifest readable"]),
                ({key: value for key, value in valid.items() if key != "toolchain"},
                 good_config, good_components, ["manifest toolchain", "manifest libc is musl"]),
                (valid | {"toolchain": {key: value for key, value in toolchain.items() if key != "libc"}},
                 good_config, good_components, ["manifest libc is musl"]),
                (valid | {"contract": 2}, good_config, good_components, ["manifest contract"]),
                (valid | {"profile": "runtime"}, good_config, good_components, ["manifest profile and target"]),
                (valid | {"target": "x86_64-unknown-linux-musl"}, good_config, good_components,
                 ["manifest profile and target"]),
                (valid | {"sources": valid["sources"] | {"ffmpeg": {"sha256": "0" * 64}}},
                 good_config, good_components, ["manifest sources"]),
                (valid, good_config.replace("--disable-network ", ""), good_components,
                 ["network disabled in configure", "manifest effective configure"]),
                (valid, good_config.replace(" -march=", " -flto -march="), good_components, ["no LTO flags"]),
                (valid, good_config.replace("-march=armv8-a+crypto", "-march=armv8-a"), good_components,
                 ["CPU baseline -march=armv8-a+crypto"]),
                (valid, good_config.replace("CONFIG_ZLIB=yes", "CONFIG_ZLIB=no"), good_components, ["zlib enabled"]),
                (valid, good_config.replace("CFLAGS=-fPIC ", "CFLAGS="), good_components, ["PIC enabled"]),
                (valid, good_config.replace("CONFIG_GPL=yes", "CONFIG_GPL=no"), good_components,
                 ["FFmpeg license flags match gpl"]),
                (valid | {"configure": "--disable-network"}, good_config.replace(" --enable-avdevice", ""),
                 good_components, ["libavdevice only for requested input devices"]),
                (valid | {"external_libraries": ["vorbis"]}, good_config + "CONFIG_LIBVORBIS=yes\n", good_components,
                 ["external libraries allowed"]),
                (valid | {"external_libraries": ["dav1d"]}, good_config + "CONFIG_LIBDAV1D=yes\n", good_components, []),
                (valid | {"components": valid["components"] | {"outdevs": ["null"]},
                          "auto_selected": {"outdevs": ["null"]}},
                 good_config, good_components + "#define CONFIG_NULL_OUTDEV 1\n", ["no devices or output devices"]),
                (valid | {"components": valid["components"] | {"indevs": ["lavfi", "v4l2"]},
                          "auto_selected": {"indevs": ["v4l2"]}},
                 good_config, good_components + "#define CONFIG_V4L2_INDEV 1\n", ["input devices limited to ['lavfi']"]),
                (valid | {"components": valid["components"] | {"hwaccels": ["h264_vaapi"]},
                          "auto_selected": {"hwaccels": ["h264_vaapi"]}},
                 good_config, good_components + "#define CONFIG_H264_VAAPI_HWACCEL 1\n", ["no hardware decode"]),
                (valid | {"components": valid["components"] | {"devices": ["null"]},
                          "auto_selected": {"devices": ["null"]}},
                 good_config, good_components + "#define CONFIG_NULL_DEVICE 1\n", ["no devices or output devices"]),
                (valid | {"components": valid["components"] | {"muxers": ["mp4"]},
                          "auto_selected": {"muxers": ["mp4"]}},
                 good_config, good_components + "#define CONFIG_MP4_MUXER 1\n", ["no unrequested muxers"]),
                (valid | {"components": valid["components"] | {"protocols": ["file", "pipe"]},
                          "auto_selected": {"protocols": ["pipe"]}},
                 good_config, good_components + "#define CONFIG_PIPE_PROTOCOL 1\n", ["protocols allowed"]),
                (valid | {"components": {key: value for key, value in valid["components"].items() if key != "protocols"}},
                 good_config, good_components.replace("#define CONFIG_FILE_PROTOCOL 1\n", ""),
                 ["requested protocols present"]),
                (valid, good_config, good_components.replace("CONFIG_AAC_ENCODER", "CONFIG_MP3_ENCODER"),
                 ["no unrequested encoders", "requested encoders present", "manifest components match build tree",
                  "manifest auto-selected match build tree"]),
            )
            manifest_mismatches = (
                ("components", {}, "manifest components match build tree"),
                ("auto_selected", {"encoders": ["aac"]}, "manifest auto-selected match build tree"),
                ("external_libraries", ["dav1d"], "manifest external libraries"),
                ("bundled_dependencies", [], "manifest bundled dependencies"),
                ("frameworks", ["CoreMedia"], "manifest frameworks"),
                ("system_libraries", ["libva"], "manifest system libraries"),
                ("configure_args", [], "manifest configure arguments"),
                ("configure", "--disable-network", "manifest effective configure"),
                ("license", "LGPL version 2.1 or later", "manifest license is GPL version 2 or later"),
                ("toolchain", toolchain | {"cc": ""}, "manifest toolchain"),
                ("toolchain", toolchain | {"sysroot": ""}, "manifest toolchain"),
                ("toolchain", toolchain | {"cpu_baseline": ""}, "manifest toolchain"),
                ("toolchain", toolchain | {"libc": "glibc"}, "manifest libc is musl"),
            )
            cases += tuple(
                (valid | {field: value}, good_config, good_components, [failure])
                for field, value, failure in manifest_mismatches
            )
            for manifest, config_text, component_text, failures in cases:
                with self.subTest(failures=failures), redirect_stdout(io.StringIO()) as stdout:
                    manifest_file.write_text(json.dumps(manifest))
                    config_mak.write_text(config_text)
                    components.write_text(component_text)
                    self.assertEqual(build.audit(target, "tools"), int(bool(failures)), stdout.getvalue())
                    result = [line.partition(": ")[2].split(": ", 1)[0] for line in stdout.getvalue().splitlines()
                              if line.startswith("FAIL audit: ")]
                    self.assertEqual(result, failures)
                    self.assertTrue(callable(audit_programs.call_args.args[0]))
                    self.assertEqual(audit_programs.call_args.args[1:],
                                     (config, stage, build.load_sources()["ffmpeg"].version))
            manifest_file.write_text(json.dumps(valid))
            config_mak.write_text(good_config)
            components.write_text(good_components)
            paths = build.notice_paths(profile)
            for relative in (paths[0], paths[-1]):
                with self.subTest(missing=relative), redirect_stdout(io.StringIO()) as stdout:
                    notice = stage / relative
                    content = notice.read_bytes()
                    notice.unlink()
                    self.assertEqual(build.audit(target, "tools"), 1, stdout.getvalue())
                    self.assertEqual(
                        [line for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")],
                        [f"FAIL audit: README and licenses present: missing: {[relative]}"],
                    )
                    notice.write_bytes(content)
            self.assertEqual(resolve_toolchain.call_args.args, (config,))

            with (
                mock.patch.object(build, "NETWORK_PROTOCOLS", {"file"}),
                redirect_stdout(io.StringIO()) as stdout,
            ):
                self.assertEqual(build.audit(target, "tools"), 1, stdout.getvalue())
            self.assertEqual(
                [line for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")],
                ["FAIL audit: no network protocols: network: ['file']"],
            )

            with redirect_stdout(io.StringIO()) as stdout:
                (ffmpeg / "config.h").write_text("#define ARCH_X86_64 1\n")
                (stage / "bin" / "ffmpeg").write_text(f"{build.ROOT}/fixture/object.o\n")
                self.assertEqual(build.audit(target, "tools"), 1, stdout.getvalue())
            self.assertEqual(
                [line for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")],
                ["FAIL audit: FFmpeg configured for aarch64",
                 "FAIL audit: no absolute build prefix in artifact: files: ['bin/ffmpeg']"],
            )
            (ffmpeg / "config.h").write_text("#define ARCH_AARCH64 1\n")
            (stage / "bin" / "ffmpeg").write_bytes(b"fixture")
            optional = ("bundled_dependencies", "frameworks", "system_libraries", "external_libraries")
            reduced_config = {key: value for key, value in config.items() if key not in optional}
            reduced_profile = profile | {
                "targets": profile["targets"] | {target: reduced_config},
                "components": {key: value for key, value in profile["components"].items() if key != "protocols"},
            }
            with mock.patch.object(build, "load_profile", return_value=(reduced_profile, path)):
                reduced_manifest = valid | {key: [] for key in optional} | {
                    "components": {key: value for key, value in valid["components"].items() if key != "protocols"},
                    "configure_args": build.configure_args_for(reduced_profile, target, build_dir, deps, toolchain),
                }
                manifest_file.write_text(json.dumps(reduced_manifest))
                components.write_text(good_components.replace("#define CONFIG_FILE_PROTOCOL 1\n", ""))
                with redirect_stdout(io.StringIO()) as stdout:
                    self.assertEqual(build.audit(target, "tools"), 0, stdout.getvalue())

    def test_tools_audit_requires_both_programs_and_the_native_binary_contract(self):
        binaries = self.stage / "bin"
        binaries.mkdir(parents=True)
        for name in ("ffmpeg", "ffprobe"):
            binary = binaries / name
            binary.write_text(
                "#!/bin/sh\n"
                'case "$1:$2" in\n'
                f'  -hide_banner:-version) printf "%s\\n" "{name} version 9.0.2 fixture" ;;\n'
                '  -hide_banner:-buildconf) printf "%s\\n" "--disable-network" ;;\n'
                "  *) exit 1 ;;\n"
                "esac\n",
                encoding="utf-8",
            )
            binary.chmod(0o755)

        def run_audit(config, inspection, expected_failures):
            with mock.patch.object(build, "output", side_effect=inspection), redirect_stdout(io.StringIO()) as stdout:
                audit = build.Audit()
                build.audit_tools(audit.case, config, self.stage, "9.0.2")
                self.assertEqual(audit.finish(), int(bool(expected_failures)), stdout.getvalue())
            self.assertEqual(
                [line.split(": ", 2)[1] for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")],
                expected_failures,
            )

        def linux_inspection(arguments):
            match arguments:
                case ["file", "-b", _]:
                    return "ELF 64-bit LSB pie executable, ARM aarch64, static-pie linked"
                case ["readelf", "-lW", _]:
                    return "GNU_STACK 0x000000 0x000000 0x000000 0x000000 0x200000 RW 0x10"
                case ["readelf", "-dW", _] | [_, "-hide_banner", "-encoders"]:
                    return ""
                case _:
                    self.fail(f"unexpected inspection: {arguments}")

        def macos_inspection(arguments):
            match arguments:
                case ["file", "-b", _]:
                    return "Mach-O 64-bit executable arm64"
                case ["otool", "-L", binary]:
                    return f"{binary}:\n /usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n"
                case _:
                    self.fail(f"unexpected inspection: {arguments}")

        linux = {"platform": "linux", "arch": "aarch64"}
        macos = {"platform": "macos", "arch": "aarch64"}
        run_audit(linux, linux_inspection, [])
        run_audit(macos, macos_inspection, [])

        def classic_static_inspection(arguments):
            if arguments[:2] == ["file", "-b"]:
                return "ELF 64-bit LSB executable, ARM aarch64, statically linked"
            return linux_inspection(arguments)

        run_audit(linux, classic_static_inspection, [])
        def incorrect_linux_inspection(arguments):
            match arguments:
                case ["file", "-b", binary] if pathlib.Path(binary).name == "ffmpeg":
                    return "ELF 64-bit LSB pie executable, x86-64, dynamically linked"
                case ["readelf", "-lW", binary] if pathlib.Path(binary).name == "ffmpeg":
                    return "INTERP\nGNU_STACK 0x0 0x0 0x0 0x0 0x100000 RW 0x10"
                case ["readelf", "-dW", binary] if pathlib.Path(binary).name == "ffmpeg":
                    return "0x0000000000000001 (NEEDED) Shared library: [libc.so.6]"
                case [binary, "-hide_banner", "-encoders"] if pathlib.Path(binary).name == "ffmpeg":
                    return "V..... h264_videotoolbox"
                case _:
                    return linux_inspection(arguments)

        def incorrect_macos_inspection(arguments):
            match arguments:
                case ["file", "-b", binary] if pathlib.Path(binary).name == "ffmpeg":
                    return "Mach-O 64-bit executable x86_64"
                case ["otool", "-L", binary] if pathlib.Path(binary).name == "ffmpeg":
                    return f"{binary}:\n /opt/local/lib/libz.1.dylib (compatibility version 1.0.0)\n"
                case _:
                    return macos_inspection(arguments)

        ffmpeg = binaries / "ffmpeg"
        original = ffmpeg.read_text(encoding="utf-8")
        ffmpeg.write_text(
            original.replace("9.0.2", "9.0.1").replace("--disable-network", "--enable-network")
            + "# GLIBC_2.17\n",
            encoding="utf-8",
        )
        run_audit(linux, incorrect_linux_inspection, [
            "ffmpeg reports 9.0.2", "ffmpeg -buildconf has --disable-network",
            "ffmpeg is ARM aarch64 ELF", "ffmpeg is statically linked", "ffmpeg has no INTERP",
            "ffmpeg thread stack is 2097152 B", "ffmpeg has no NEEDED",
            "ffmpeg has no glibc symbol versions", "ffmpeg has no Apple encoders",
        ])
        run_audit(macos, incorrect_macos_inspection, [
            "ffmpeg reports 9.0.2", "ffmpeg -buildconf has --disable-network",
            "ffmpeg is Mach-O arm64", "ffmpeg links only system libraries", "ffmpeg links no dynamic zlib",
        ])
        ffmpeg.write_text(original.replace(";;", "; exit 7 ;;"), encoding="utf-8")
        run_audit(linux, linux_inspection, ["ffmpeg reports 9.0.2", "ffmpeg -buildconf has --disable-network"])
        ffmpeg.write_text(original.replace('printf "%s\\n" "ffmpeg version 9.0.2 fixture"', "exit 0"), encoding="utf-8")
        run_audit(linux, linux_inspection, ["ffmpeg reports 9.0.2"])
        ffmpeg.write_text(original, encoding="utf-8")
        for forbidden in ("aac_at", "audiotoolbox"):
            with self.subTest(encoder=forbidden):
                def encoder_inspection(arguments, encoder=forbidden):
                    if arguments == [str(ffmpeg), "-hide_banner", "-encoders"]:
                        return encoder
                    return linux_inspection(arguments)

                run_audit(linux, encoder_inspection, ["ffmpeg has no Apple encoders"])
        (self.stage / "include").mkdir()
        (self.stage / "lib").mkdir()
        ffmpeg.unlink()
        ffprobe = binaries / "ffprobe"
        ffprobe_script = ffprobe.read_text(encoding="utf-8")
        ffprobe.write_text(ffprobe_script.replace("9.0.2", "9.0.1"), encoding="utf-8")
        run_audit(linux, linux_inspection, [
            "programs are ffmpeg and ffprobe", "no include/ in tools stage",
            "no lib/ in tools stage", "ffmpeg present", "ffprobe reports 9.0.2",
        ])
        (binaries / "ffprobe").unlink()
        binaries.rmdir()
        run_audit(linux, linux_inspection, [
            "programs are ffmpeg and ffprobe", "no include/ in tools stage",
            "no lib/ in tools stage", "ffmpeg present", "ffprobe present",
        ])

    def test_runtime_audit_binds_stage_libraries_and_command_results(self):
        for platform, hwaccel in (("linux", "vaapi"), ("macos", "videotoolbox")):
            with self.subTest(platform=platform):
                self.check_runtime_audit(platform, hwaccel)

    def check_runtime_audit(self, platform, hwaccel):
        libraries = ("libavcodec", "libavdevice", "libavfilter", "libavformat", "libavutil", "libswresample", "libswscale")
        stage = self.stage / platform
        binaries = stage / "bin"
        binaries.mkdir(parents=True)
        for program in ("ffmpeg", "ffprobe"):
            (binaries / program).write_bytes(b"runtime program fixture")
        pkgconfig = stage / "lib" / "pkgconfig"
        pkgconfig.mkdir(parents=True)
        entries = {}
        identities = {}
        objects = {binaries / "ffmpeg": "program", binaries / "ffprobe": "program"}
        for library in libraries:
            header = stage / "include" / library / f"{library[3:]}.h"
            header.parent.mkdir(parents=True)
            header.write_bytes(b"runtime header fixture")
            if platform == "linux":
                base, major, shared = f"{library}.so.1.2.3", f"{library}.so.1", f"{library}.so"
                identity, key = major, "soname"
            else:
                base, major, shared = f"{library}.1.2.3.dylib", f"{library}.1.dylib", f"{library}.dylib"
                identity, key = f"@rpath/{major}", "install_name"
            path = stage / "lib" / base
            path.write_bytes(library.encode())
            (path.parent / major).symlink_to(base)
            (path.parent / shared).symlink_to(major)
            (pkgconfig / f"{library}.pc").write_text("prefix=${pcfiledir}/../..\n", encoding="utf-8")
            identities[path] = identity
            objects[path] = "library"
            entries[library] = {
                "file": f"lib/{base}",
                "links": sorted((f"lib/{major}", f"lib/{shared}")),
                key: identity,
                "sha256": hashing.sha256_file(path),
            }

        if platform == "linux":
            for library in build.RUNTIME_VA_LIBRARIES:
                path = stage / "lib" / f"{library}.so.2"
                path.write_bytes(library.encode())
                identities[path] = path.name
                objects[path] = "library"
                entries[library] = {"file": f"lib/{path.name}", "links": [], "soname": path.name,
                                    "sha256": hashing.sha256_file(path)}

        command_outputs = {
            "-buildconf": "--disable-network",
            "-protocols": "Input:\n  file\nOutput:\n  file\n",
            "-encoders": "------\n V..... aac\n",
            "-hwaccels": f"Hardware acceleration methods:\n{hwaccel}\n",
        }

        def output(arguments):
            match arguments:
                case ["readelf", "-dW", binary]:
                    self.assertEqual(platform, "linux")
                    return f"0x000000000000000e (SONAME) Library soname: [{identities[pathlib.Path(binary)]}]"
                case ["otool", "-l", binary]:
                    self.assertEqual(platform, "macos")
                    return f"Load command 0\n cmd LC_ID_DYLIB\n name {identities[pathlib.Path(binary)]} (offset 24)\n"
                case [binary, "-hide_banner", flag]:
                    self.assertEqual(pathlib.Path(binary), binaries / "ffmpeg")
                    return command_outputs[flag]
                case _:
                    self.fail(f"unexpected inspection: {arguments}")

        version_exits = {}
        empty_output = set()

        def version(arguments, **kwargs):
            binary, *flags = arguments
            path = pathlib.Path(binary)
            self.assertEqual(path.parent, binaries)
            self.assertEqual(flags, ["-hide_banner", "-version"])
            self.assertEqual(kwargs, {"capture_output": True, "text": True, "check": False})
            status = version_exits.get(path.name, 0)
            return subprocess.CompletedProcess(
                arguments, status,
                stdout="" if path.name in empty_output else f"{path.name} version 9.0.2 fixture\n",
                stderr="fixture command failure" if status else "",
            )

        config = {"platform": platform, "arch": "aarch64"}
        with (
            mock.patch.object(build, "output", side_effect=output),
            mock.patch.object(build.subprocess, "run", side_effect=version),
            mock.patch.object(build, "audit_runtime_elf") as elf,
            mock.patch.object(build, "audit_runtime_macho") as macho,
        ):
            audit = build.Audit()
            with redirect_stdout(io.StringIO()) as stdout:
                build.audit_runtime(audit.case, config, stage, "9.0.2", {"encoders": ["aac"]}, {"protocols": ["file"]}, {"libraries": entries})
                self.assertEqual(audit.finish(), 0, stdout.getvalue())
            checker, other = (elf, macho) if platform == "linux" else (macho, elf)
            other.assert_not_called()
            self.assertCountEqual(checker.call_args_list, [
                mock.call(audit.case, config, path, role, set(identities.values()))
                for path, role in objects.items()
            ])

            version_exits["ffprobe"] = 7
            audit = build.Audit()
            with redirect_stdout(io.StringIO()) as stdout:
                build.audit_runtime(audit.case, config, stage, "9.0.2", {"encoders": ["aac"]}, {"protocols": ["file"]}, {"libraries": entries})
                self.assertEqual(audit.finish(), 1, stdout.getvalue())
            failures = [line for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")]
            self.assertEqual(failures, [
                ("FAIL audit: ffprobe runs from the stage and reports 9.0.2: exit 7; "
                 "found 'ffprobe version 9.0.2 fixture' fixture command failure"),
            ])
            version_exits.clear()

            missing = binaries / "ffmpeg"
            original_program = missing.read_bytes()
            missing.unlink()
            empty_output.add("ffprobe")
            audit = build.Audit()
            with redirect_stdout(io.StringIO()) as stdout:
                build.audit_runtime(audit.case, config, stage, "9.0.2", {"encoders": ["aac"]}, {"protocols": ["file"]}, {"libraries": entries})
                self.assertEqual(audit.finish(), 1, stdout.getvalue())
            self.assertEqual(
                [line.split(": ", 2)[1] for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")],
                ["programs are ffmpeg and ffprobe", "ffmpeg present", "ffprobe runs from the stage and reports 9.0.2"],
            )
            empty_output.clear()
            missing.write_bytes(original_program)

            (stage / "include" / "zlib.h").write_bytes(b"bundled header")
            (stage / "include" / "device.h").symlink_to("libavdevice/avdevice.h")
            (stage / "include" / "libavcodec" / "avcodec.h").unlink()
            (stage / "lib" / "unlisted.txt").write_bytes(b"unexpected library payload")
            codec_link = "libavcodec.so" if platform == "linux" else "libavcodec.dylib"
            (stage / "lib" / codec_link).unlink()
            (pkgconfig / "libavfilter.pc").unlink()
            (pkgconfig / "libavutil.pc").write_text("prefix=/fixture/nonrelocatable\n", encoding="utf-8")
            (binaries / "ffprobe").unlink()
            util = stage / entries["libavutil"]["file"]
            identity = identities[util]
            identities[util] = "libunexpected"
            util.write_bytes(b"changed runtime payload")
            command_outputs.update({
                "-buildconf": "--enable-network",
                "-protocols": "Input:\n  file\n  http\n",
                "-encoders": "",
                "-hwaccels": "Hardware acceleration methods:\nunsupported\n",
            })
            audit = build.Audit()
            with redirect_stdout(io.StringIO()) as stdout:
                build.audit_runtime(
                    audit.case, config, stage, "9.0.2",
                    {"encoders": ["aac"]}, {"protocols": ["file", "http"]}, {"libraries": entries},
                )
                self.assertEqual(audit.finish(), 1, stdout.getvalue())
            self.assertIn(
                f"FAIL audit: lib/ holds exactly the runtime libraries and their links: "
                f"libavcodec: missing symlink lib/{codec_link}; unexpected files in lib/: ['lib/unlisted.txt']",
                stdout.getvalue(),
            )
            self.assertEqual(
                [line.split(": ", 2)[1] for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")],
                [
                    "programs are ffmpeg and ffprobe",
                    "FFmpeg headers present",
                    "no dav1d, zlib or libwebp headers",
                    "symlinks are relative, inside lib/, and resolve",
                    "lib/ holds exactly the runtime libraries and their links",
                    "pkg-config files are the seven libraries",
                    "libavutil.pc relocatable and shared-only",
                    f"libavutil {key} is {identity}",
                    "manifest libraries match the stage",
                    "ffprobe present",
                    "ffmpeg -buildconf has --disable-network",
                    "ffmpeg -protocols lists exactly the profile protocols",
                    "ffmpeg -encoders lists exactly the profile encoders",
                    f"ffmpeg -hwaccels is ['{hwaccel}']",
                ],
            )

    def test_runtime_audit_reports_missing_stage_files_without_invoking_tools(self):
        config = {"platform": "linux", "arch": "aarch64"}
        with (
            mock.patch.object(build, "output") as inspect,
            mock.patch.object(build.subprocess, "run") as program,
            redirect_stdout(io.StringIO()) as stdout,
        ):
            audit = build.Audit()
            build.audit_runtime(audit.case, config, self.stage, "9.0.2", {}, {}, {"libraries": {}})
            self.assertEqual(audit.finish(), 1, stdout.getvalue())
        inspect.assert_not_called()
        program.assert_not_called()
        self.assertEqual(
            [line.split(": ", 2)[1] for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")],
            [
                "programs are ffmpeg and ffprobe",
                "FFmpeg headers present",
                "lib/ holds exactly the runtime libraries and their links",
                "pkg-config files are the seven libraries",
                "ffmpeg present",
                "ffprobe present",
            ],
        )

    def test_runtime_reports_bundled_headers_and_empty_capability_lists(self):
        config = {"platform": "linux", "arch": "aarch64"}
        program = self.stage / "bin" / "ffmpeg"
        program.parent.mkdir(parents=True)
        program.write_bytes(b"runtime fixture")
        include = self.stage / "include"
        for name in ("dav1d", "webp", "sharpyuv"):
            (include / name).mkdir(parents=True)
        (include / "zconf.h").write_bytes(b"unexpected header")
        responses = {
            "-buildconf": "--disable-network",
            "-protocols": "Input:\nOutput:\n",
            "-encoders": "------\n",
            "-hwaccels": "Hardware acceleration methods:\nvaapi\n",
        }
        with (
            mock.patch.object(build, "output", side_effect=lambda argv: responses[argv[-1]]),
            mock.patch.object(build.subprocess, "run", return_value=subprocess.CompletedProcess(
                [str(program), "-hide_banner", "-version"], 0, "ffmpeg version 9.0.2 fixture\n", "",
            )),
            mock.patch.object(build, "audit_runtime_elf"),
            redirect_stdout(io.StringIO()) as stdout,
        ):
            audit = build.Audit()
            build.audit_runtime(audit.case, config, self.stage, "9.0.2", {}, {}, {"libraries": {}})
            self.assertEqual(audit.finish(), 1, stdout.getvalue())
        self.assertIn(
            "FAIL audit: no dav1d, zlib or libwebp headers: found: "
            "['include/dav1d', 'include/zconf.h', 'include/webp', 'include/sharpyuv']",
            stdout.getvalue(),
        )
        self.assertIn("PASS audit: ffmpeg -protocols lists exactly the profile protocols", stdout.getvalue())
        self.assertIn("PASS audit: ffmpeg -encoders lists exactly the profile encoders", stdout.getvalue())

    def test_audit_runtime_checks_shared_configuration_and_dispatches_to_runtime(self):
        target = "aarch64-unknown-linux-musl"
        profile, profile_path = build.load_profile("runtime")
        profile = profile | {"components": {"protocols": ["file"]}}
        config = build.target_config(profile, target)
        toolchain = {"cc": "fixture clang", "sysroot": "/", "cpu_baseline": config["cpu_baseline"], "libc": "musl 1.2.6"}
        build_root = pathlib.Path(self.temp.name) / "build"
        with (
            mock.patch.object(build, "load_profile", return_value=(profile, profile_path)),
            mock.patch.object(build, "STAGE_ROOT", self.stage),
            mock.patch.object(build, "BUILD_ROOT", build_root),
            mock.patch.object(build, "require_native_host"),
            mock.patch.object(build, "platform_toolchain", return_value=toolchain),
            mock.patch.object(build, "audit_runtime") as audit_runtime,
        ):
            stage, build_dir, deps = build.build_paths("runtime", target)
            ffmpeg = build_dir / "ffmpeg"
            config_mak = ffmpeg / "ffbuild" / "config.mak"
            config_mak.parent.mkdir(parents=True)
            (ffmpeg / "config.h").write_text("#define ARCH_AARCH64 1\n")
            (ffmpeg / "config_components.h").write_text(
                "#define CONFIG_FILE_PROTOCOL 1\n"
                "#define CONFIG_AV1_DECODER 1\n"
                "#define CONFIG_AV1_VAAPI_HWACCEL 1\n"
                "#define CONFIG_H264_VAAPI_HWACCEL 1\n"
                "#define CONFIG_HEVC_VAAPI_HWACCEL 1\n"
                "#define CONFIG_VP9_VAAPI_HWACCEL 1\n"
            )
            components = {
                "protocols": ["file"],
                "decoders": ["av1"],
                "hwaccels": ["av1_vaapi", "h264_vaapi", "hevc_vaapi", "vp9_vaapi"],
            }
            requested = components | {"hwaccels": ["h264_vaapi", "hevc_vaapi", "vp9_vaapi", "av1_vaapi"]}
            configuration = "--disable-network"
            config_text = (
                f"FFMPEG_CONFIGURATION={configuration}\nCONFIG_ZLIB=yes\nCONFIG_GPL=yes\n"
                f"CFLAGS=-fPIC -march={config['cpu_baseline']}\n"
            )
            manifest_file = self.write_package_stage(target, "e" * 40, "runtime")
            manifest = json.loads(manifest_file.read_text()) | {
                "contract": 1,
                "components": components,
                "auto_selected": {},
                "external_libraries": [],
                "bundled_dependencies": config.get("bundled_dependencies", []),
                "frameworks": config.get("frameworks", []),
                "system_libraries": config.get("system_libraries", []),
                "toolchain": toolchain,
                "configure_args": build.configure_args_for(profile, target, build_dir, deps, toolchain),
                "configure": configuration,
                "license": "GPL version 2 or later",
            }
            manifest_file.write_text(json.dumps(manifest))
            for flags, expected in (("CONFIG_SHARED=yes\n", 0), ("", 1), ("CONFIG_SHARED=yes\nCONFIG_STATIC=yes\n", 1)):
                with self.subTest(flags=flags), redirect_stdout(io.StringIO()) as stdout:
                    audit_runtime.reset_mock()
                    config_mak.write_text(config_text + flags)
                    self.assertEqual(build.audit(target, "runtime"), expected, stdout.getvalue())
                    self.assertEqual(
                        [line for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")],
                        ["FAIL audit: shared libraries only"] if expected else [],
                    )
                    audit_runtime.assert_called_once()
                    self.assertTrue(callable(audit_runtime.call_args.args[0]))
                    self.assertEqual(
                        audit_runtime.call_args.args[1:],
                        (config, stage, build.load_sources()["ffmpeg"].version, requested, components, manifest),
                    )
            config_mak.write_text(config_text + "CONFIG_SHARED=yes\n")
            header = ffmpeg / "config_components.h"
            header.write_text(header.read_text() + "#define CONFIG_MPEG2_VAAPI_HWACCEL 1\n")
            expanded = components | {"hwaccels": sorted([*components["hwaccels"], "mpeg2_vaapi"])}
            actual_manifest = manifest | {"components": expanded, "auto_selected": {"hwaccels": ["mpeg2_vaapi"]}}
            manifest_file.write_text(json.dumps(actual_manifest))
            audit_runtime.reset_mock()
            with redirect_stdout(io.StringIO()) as stdout:
                self.assertEqual(build.audit(target, "runtime"), 1, stdout.getvalue())
            self.assertEqual(
                [line for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")],
                ["FAIL audit: no unrequested hwaccels: hwaccels: ['mpeg2_vaapi']"],
            )
            audit_runtime.assert_called_once()
            self.assertEqual(
                audit_runtime.call_args.args[1:],
                (config, stage, build.load_sources()["ffmpeg"].version, requested, expanded, actual_manifest),
            )

    def test_audit_sdk_rejects_effective_encoders_and_muxers(self):
        target = "aarch64-apple-darwin"
        profile, profile_path = build.load_profile("play-sdk")
        profile = profile | {"components": {"protocols": ["file"]}}
        config = build.target_config(profile, target)
        toolchain = {"cc": "fixture clang", "sysroot": "/", "cpu_baseline": config["cpu_baseline"]}
        build_root = pathlib.Path(self.temp.name) / "build"
        with (
            mock.patch.object(build, "load_profile", return_value=(profile, profile_path)),
            mock.patch.object(build, "STAGE_ROOT", self.stage),
            mock.patch.object(build, "BUILD_ROOT", build_root),
            mock.patch.object(build, "require_native_host"),
            mock.patch.object(build, "platform_toolchain", return_value=toolchain),
            mock.patch.object(build, "audit_sdk") as audit_sdk,
        ):
            stage, build_dir, deps = build.build_paths("play-sdk", target)
            ffmpeg = build_dir / "ffmpeg"
            config_mak = ffmpeg / "ffbuild" / "config.mak"
            config_mak.parent.mkdir(parents=True)
            configuration = "--disable-network"
            config_mak.write_text(f"FFMPEG_CONFIGURATION={configuration}\nCONFIG_ZLIB=yes\nCFLAGS=-fPIC\n")
            header = (
                "#define CONFIG_FILE_PROTOCOL 1\n"
                "#define CONFIG_H264_VIDEOTOOLBOX_HWACCEL 1\n"
                "#define CONFIG_HEVC_VIDEOTOOLBOX_HWACCEL 1\n"
            )
            components = {"protocols": ["file"], "hwaccels": ["h264_videotoolbox", "hevc_videotoolbox"]}
            manifest_file = self.write_package_stage(target, "e" * 40, "play-sdk")
            manifest = json.loads(manifest_file.read_text()) | {
                "contract": 1,
                "external_libraries": [],
                "bundled_dependencies": config.get("bundled_dependencies", []),
                "frameworks": config.get("frameworks", []),
                "system_libraries": config.get("system_libraries", []),
                "toolchain": toolchain,
                "configure_args": build.configure_args_for(profile, target, build_dir, deps, toolchain),
                "configure": configuration,
                "license": "LGPL version 2.1 or later",
            }
            cases = (
                ("", {}, []),
                ("#define CONFIG_AAC_ENCODER 1\n", {"encoders": ["aac"]}, ["no encoders"]),
                ("#define CONFIG_MP4_MUXER 1\n", {"muxers": ["mp4"]}, ["no muxers"]),
            )
            for extra_header, extra_components, failures in cases:
                with self.subTest(extra_components=extra_components), redirect_stdout(io.StringIO()) as stdout:
                    audit_sdk.reset_mock()
                    (ffmpeg / "config_components.h").write_text(header + extra_header)
                    manifest_file.write_text(json.dumps(manifest | {
                        "components": components | extra_components,
                        "auto_selected": extra_components,
                    }))
                    self.assertEqual(build.audit(target, "play-sdk"), int(bool(failures)), stdout.getvalue())
                    self.assertEqual(
                        [line.partition(": ")[2].split(": ", 1)[0] for line in stdout.getvalue().splitlines()
                         if line.startswith("FAIL audit: ")],
                        failures,
                    )
                    audit_sdk.assert_called_once()
                    self.assertTrue(callable(audit_sdk.call_args.args[0]))
                    self.assertEqual(
                        audit_sdk.call_args.args[1:],
                        (target, "play-sdk", config, stage, build.load_sources()["ffmpeg"].version),
                    )

    def test_audit_sdk_checks_files_abi_and_object_scratch(self):
        target = "aarch64-unknown-linux-musl"
        profile_name = "play-sdk"
        profile, _ = build.load_profile(profile_name)
        config = build.target_config(profile, target)
        stage = self.stage
        version = "9.0.2"
        headers = [
            "libavcodec/avcodec.h", "libavformat/avformat.h", "libavfilter/avfilter.h",
            "libavutil/avutil.h", "libswresample/swresample.h", "libswscale/swscale.h", "dav1d/dav1d.h", "zlib.h",
        ]
        for header in headers:
            path = stage / "include" / header
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"fixture header")
        version_file = stage / "include" / "libavutil" / "ffversion.h"
        version_file.write_text(f'#define FFMPEG_VERSION "{version}"\n')
        pc = stage / "lib" / "pkgconfig" / "libavutil.pc"
        pc.parent.mkdir(parents=True)
        pc.write_text("prefix=${pcfiledir}/../..\nLibs.private: -lva -lva-drm\n")
        archives = [stage / "lib" / name for name in ("libavutil.a", "libdav1d.a", "libz.a")]
        for archive in archives:
            archive.write_bytes(b"fixture archive")

        scratch = pathlib.Path(self.temp.name) / "objects"
        previous = scratch / f"audit-{target}-{profile_name}-libavutil.a"
        previous.mkdir(parents=True)
        stale = previous / "obsolete.o"
        stale.write_bytes(b"discarded")
        object_kind = "ELF 64-bit LSB relocatable, ARM aarch64"
        builder_root = pathlib.Path(self.temp.name) / "separate-builder-root"

        def run_fixture(arguments, **options):
            if arguments[0] == "ar":
                destination = options["cwd"]
                self.assertEqual(destination.parent, scratch)
                self.assertTrue(options["quiet"])
                self.assertIn(pathlib.Path(arguments[2]), archives)
                self.assertEqual(arguments[1], "x")
                self.assertFalse(stale.exists())
                nested = destination / "objects"
                nested.mkdir()
                for name in ("first.o", "second.obj", "note.txt"):
                    (nested / name).write_bytes(b"fixture member")
                return subprocess.CompletedProcess(arguments, 0, stdout="")
            self.assertEqual(arguments[:2], ["file", "-b"])
            self.assertEqual([pathlib.Path(path).name for path in arguments[2:]], ["first.o", "second.obj"])
            self.assertTrue(options["capture"])
            self.assertTrue(options["quiet"])
            return subprocess.CompletedProcess(arguments, 0, stdout=f"{object_kind}\n{object_kind}\n")

        with (
            mock.patch.object(build, "TMP_ROOT", scratch),
            mock.patch.object(build, "ROOT", builder_root),
            mock.patch.object(build, "run", side_effect=run_fixture),
        ):
            with redirect_stdout(io.StringIO()) as stdout:
                check = build.Audit()
                build.audit_sdk(check.case, target, profile_name, config, stage, version)
                self.assertEqual(check.finish(), 0, stdout.getvalue())
            self.assertEqual(list(scratch.iterdir()), [])

            for leaked in (stage, builder_root):
                with self.subTest(leaked=leaked), redirect_stdout(io.StringIO()) as stdout:
                    pc.write_text(
                        f"prefix=${{pcfiledir}}/../..\nLibs.private: -lva -lva-drm\nCflags: -I{leaked}\n",
                        encoding="utf-8",
                    )
                    check = build.Audit()
                    build.audit_sdk(check.case, target, profile_name, config, stage, version)
                    self.assertEqual(check.finish(), 1, stdout.getvalue())
                    self.assertEqual(
                        [line for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")],
                        ["FAIL audit: libavutil.pc relocatable: prefix='prefix=${pcfiledir}/../..' leaked=True"],
                    )

            pc.write_text("Libs.private: -lva -lva-drm\n", encoding="utf-8")
            with redirect_stdout(io.StringIO()) as stdout:
                check = build.Audit()
                build.audit_sdk(check.case, target, profile_name, config, stage, version)
                self.assertEqual(check.finish(), 1, stdout.getvalue())
            self.assertEqual(
                [line for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")],
                ["FAIL audit: libavutil.pc relocatable: prefix='' leaked=False"],
            )

            version_file.write_text("#define OTHER_VERSION 1\n")
            (stage / "bin").mkdir()
            (stage / "bin" / "ffprobe").write_bytes(b"unexpected program")
            (stage / "include" / "zlib.h").unlink()
            archives[0].write_bytes(b"fixture GLIBC_ symbol version")
            archives[2].unlink()
            pc.write_text(f"prefix={stage}\nLibs.private: -lva\n")
            (pc.parent / "unrelated.pc").write_text(
                "prefix=${pcfiledir}/../..\nLibs.private: -lva-drm\n",
                encoding="utf-8",
            )
            object_kind = "LLVM bitcode"
            with redirect_stdout(io.StringIO()) as stdout:
                check = build.Audit()
                build.audit_sdk(check.case, target, profile_name, config, stage, version)
                self.assertEqual(check.finish(), 1, stdout.getvalue())
            problems = [line.split(": ", 2)[1] for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")]
            self.assertEqual(problems, [
                f"ffversion is {version}", "no programs installed", "headers present",
                "bundled zlib archive", "libavutil.pc relocatable",
                "archives contain object code, not bitcode", "no glibc symbol versions", "pkg-config declares libva-drm",
            ])
            self.assertEqual(list(scratch.iterdir()), [])

    def test_audit_sdk_reports_an_empty_stage_without_running_tools(self):
        target = "aarch64-apple-darwin"
        config = {"platform": "macos", "arch": "aarch64"}
        with (
            mock.patch.object(build, "run") as tool,
            redirect_stdout(io.StringIO()) as stdout,
        ):
            check = build.Audit()
            build.audit_sdk(check.case, target, "play-sdk", config, self.stage, "9.0.2")
            self.assertEqual(check.finish(), 1, stdout.getvalue())
        tool.assert_not_called()
        self.assertEqual([
            line.split(": ", 2)[1] for line in stdout.getvalue().splitlines() if line.startswith("FAIL audit: ")
        ], ["ffversion is 9.0.2", "headers present", "pkg-config files present", "static archives present"])

    def test_audit_sdk_rejects_an_archive_without_objects(self):
        scratch = pathlib.Path(self.temp.name) / "fresh" / "objects"
        target = "aarch64-unknown-linux-musl"
        config = {"platform": "linux", "arch": "aarch64", "bundled_dependencies": ["unlisted", "zlib"]}
        profile = "play-sdk"
        archive = self.stage / "lib" / "libempty.a"
        archive.parent.mkdir(parents=True)
        archive.write_bytes(b"fixture archive")

        def extract(arguments, *, cwd, quiet):
            self.assertEqual(arguments, ["ar", "x", str(archive)])
            self.assertTrue(quiet)
            self.assertEqual(cwd, scratch / f"audit-{target}-{profile}-{archive.name}")
            (cwd / "note.txt").write_bytes(b"no object members")
            return subprocess.CompletedProcess(arguments, 0)

        with (
            mock.patch.object(build, "TMP_ROOT", scratch),
            mock.patch.object(build, "run", side_effect=extract) as tool,
            redirect_stdout(io.StringIO()) as stdout,
        ):
            check = build.Audit()
            build.audit_sdk(check.case, target, profile, config, self.stage, "9.0.2")
            self.assertEqual(check.finish(), 1, stdout.getvalue())
        tool.assert_called_once()
        self.assertIn("FAIL audit: bundled dependency unlisted: unknown bundled dependency", stdout.getvalue())
        self.assertIn("FAIL audit: bundled zlib archive", stdout.getvalue())
        self.assertIn("FAIL audit: archives contain object code, not bitcode: libempty.a: no objects", stdout.getvalue())
        self.assertEqual(list(scratch.iterdir()), [])

    def test_package_reports_archive_error_for_a_symlinked_stage(self):
        target = "aarch64-apple-darwin"
        stage = self.write_package_stage(target, "e" * 40).parents[2]
        actual_stage = stage.with_name("previous-stage")
        stage.rename(actual_stage)
        stage.symlink_to(actual_stage, target_is_directory=True)
        dist = pathlib.Path(self.temp.name) / "dist"
        with (
            mock.patch.object(build, "DIST", dist),
            mock.patch.object(build, "STAGE_ROOT", self.stage),
            self.assertRaises(SystemExit) as error,
        ):
            build.package(target, "tools")
        self.assertEqual(str(error.exception), f"error: archive source is not a directory: {stage}")
        self.assertFalse(dist.exists())

    def test_only_runtime_packages_preserve_internal_symlinks(self):
        target = "aarch64-apple-darwin"
        commit = "e" * 40
        dist = pathlib.Path(self.temp.name) / "dist"
        self.write_package_stage(target, commit)
        tools_lib = self.stage / target / "tools" / "lib"
        tools_lib.mkdir()
        (tools_lib / "payload").write_bytes(b"fixture")
        (tools_lib / "alias").symlink_to("payload")
        with mock.patch.object(build, "DIST", dist), mock.patch.object(build, "STAGE_ROOT", self.stage):
            with self.assertRaises(SystemExit) as error:
                build.package(target, "tools")
            self.assertEqual(str(error.exception), "error: tools stages carry no symlinks; found ['lib/alias']")
            self.assertFalse(dist.exists())

            self.write_package_stage(target, commit, "runtime")
            library = self.stage / target / "runtime" / "lib" / "libavutil.dylib"
            library.rename(library.with_name("libavutil.1.dylib"))
            library.symlink_to("libavutil.1.dylib")
            archive = build.package(target, "runtime")
        with build.tarfile.open(archive, "r:xz") as opened:
            member = opened.getmember(f"{archive.name.removesuffix('.tar.xz')}/lib/libavutil.dylib")
            self.assertTrue(member.issym())
            self.assertEqual(member.linkname, "libavutil.1.dylib")

    def qualification_fixture(self, target, profile_name):
        manifest_path = self.write_package_stage(target, "e" * 40, profile_name)
        version = build.load_sources()["ffmpeg"].version
        name = f"ffmpeg-{profile_name}-{version}-{target}"
        archive = pathlib.Path(self.temp.name) / f"{name}.tar.xz"
        manifest = json.loads(manifest_path.read_text())
        manifest.update({
            "contract": 1, "configure_args": [], "components": {}, "auto_selected": {},
            "external_libraries": [], "bundled_dependencies": [], "frameworks": [],
            "system_libraries": [], "toolchain": {}, "license": "gpl",
        })
        manifest["release"] = {"archive": archive.name}
        return archive, manifest_path, manifest

    def test_qualify_checks_artifact_manifest_and_propagates_script_status(self):
        target = "aarch64-apple-darwin"
        archive, manifest_path, manifest = self.qualification_fixture(target, "tools")
        stage = manifest_path.parents[2]
        name = archive.name.removesuffix(".tar.xz")
        manifest_path.write_text(json.dumps(manifest))
        work = pathlib.Path(self.temp.name) / "qualification"

        with (
            mock.patch.object(build, "TMP_ROOT", work),
            mock.patch.object(build, "require_native_host") as native_host,
            mock.patch.object(build.tarfile.TarFile, "extraction_filter", staticmethod(lambda *_: None)),
            mock.patch.object(build.subprocess, "run", return_value=mock.Mock(returncode=0)) as runner,
        ):
            build.release.create_archive(stage, archive, mtime=0, prefix=name)
            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(build.qualify(archive), 0)
            self.assertIn("PASS audit: qualify-tools.sh passes", stdout.getvalue())
            profile, _ = build.load_profile("tools")
            native_host.assert_called_once_with(build.target_config(profile, target), target)
            runner.assert_called_once_with(
                ["bash", str(build.ROOT / "tests" / "qualify-tools.sh"),
                 str(work / "qualify" / name / "path with spaces" / name), target],
                check=False,
            )
            runner.return_value.returncode = 1
            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(build.qualify(archive), 1)
            self.assertIn("FAIL audit: qualify-tools.sh passes", stdout.getvalue())

            runner.return_value.returncode = 0
            manifest["sources"]["dav1d"]["sha256"] = "0" * 64
            manifest_path.write_text(json.dumps(manifest))
            build.release.create_archive(stage, archive, mtime=0, prefix=name)
            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(build.qualify(archive), 1)
            self.assertIn("FAIL audit: manifest sources match the lock", stdout.getvalue())

            manifest_path.write_text("{")
            build.release.create_archive(stage, archive, mtime=0, prefix=name)
            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(build.qualify(archive), 1)
            self.assertIn("FAIL audit: manifest readable", stdout.getvalue())

            runner.reset_mock()
            build.release.create_archive(stage, archive, mtime=1, prefix=name)
            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(build.qualify(archive), 1)
            report = stdout.getvalue().splitlines()[0]
            self.assertTrue(report.startswith("FAIL audit: archive members are normalized and under the root: "))
            with build.tarfile.open(archive, "r:xz") as opened:
                examples = opened.getnames()[:5]
            self.assertEqual(report.split(": ", 2)[2].split("; "), [
                f"non-normalized owner or mtime: {member}" for member in examples
            ])
            runner.assert_not_called()
            self.assertFalse((work / "qualify" / name / "path with spaces" / name).exists())

    def test_qualify_reports_missing_notices_and_bounded_prefix_leaks(self):
        target = "aarch64-apple-darwin"
        archive, manifest_path, manifest = self.qualification_fixture(target, "tools")
        stage = manifest_path.parents[2]
        name = archive.name.removesuffix(".tar.xz")
        work = pathlib.Path(self.temp.name) / "qualification"
        manifest_path.write_text(json.dumps(manifest))
        (stage / "README").unlink()
        leaks = [f"leaked-{index:02}.txt" for index in range(11)]
        for relative in leaks:
            (stage / relative).write_text("fixture from /example/.work/build/ffmpeg")
        build.release.create_archive(stage, archive, mtime=0, prefix=name)
        stdout = io.StringIO()
        with (
            mock.patch.object(build, "TMP_ROOT", work),
            mock.patch.object(build, "require_native_host"),
            mock.patch.object(build.subprocess, "run", return_value=mock.Mock(returncode=0)),
            redirect_stdout(stdout),
        ):
            self.assertEqual(build.qualify(archive), 1)
        lines = stdout.getvalue().splitlines()
        self.assertIn(f"PASS audit: archive root is {name}", lines)
        self.assertIn("FAIL audit: README and licenses present: missing: ['README']", lines)
        self.assertIn(f"FAIL audit: no absolute build-tree path in any file: files: {leaks[:10]}", lines)

    def test_qualify_requires_xz_content(self):
        target = "aarch64-apple-darwin"
        archive, manifest_path, manifest = self.qualification_fixture(target, "tools")
        manifest_path.write_text(json.dumps(manifest))
        name = archive.name.removesuffix(".tar.xz")
        with build.tarfile.open(archive, "w") as uncompressed:
            uncompressed.add(manifest_path.parents[2], arcname=name)
        work = pathlib.Path(self.temp.name) / "qualification"
        with (
            mock.patch.object(build, "TMP_ROOT", work),
            mock.patch.object(build, "require_native_host"),
            self.assertRaises(build.tarfile.ReadError),
        ):
            build.qualify(archive)

    def test_qualify_rejects_conflicting_manifest_identity(self):
        target = "aarch64-apple-darwin"
        archive, manifest_path, valid = self.qualification_fixture(target, "tools")
        stage = manifest_path.parents[2]
        name = archive.name.removesuffix(".tar.xz")
        work = pathlib.Path(self.temp.name) / "qualification"
        cases = (
            ("profile", "runtime", "manifest profile matches name"),
            ("target", "x86_64-unknown-linux-musl", "manifest target matches name"),
            ("sources", valid["sources"] | {"ffmpeg": valid["sources"]["ffmpeg"] | {"version": "0.0.0"}},
             "manifest FFmpeg version matches name"),
            ("producer", {"commit": "missing"}, "manifest producer commit is a commit hash"),
            ("release", {"archive": "old.tar.xz"}, "manifest release matches name"),
        )
        with (
            mock.patch.object(build, "TMP_ROOT", work),
            mock.patch.object(build, "require_native_host"),
            mock.patch.object(build.subprocess, "run", return_value=mock.Mock(returncode=0)),
        ):
            for key, value, diagnostic in cases:
                with self.subTest(field=key):
                    manifest_path.write_text(json.dumps(valid | {key: value}))
                    build.release.create_archive(stage, archive, mtime=0, prefix=name)
                    stdout = io.StringIO()
                    with redirect_stdout(stdout):
                        self.assertEqual(build.qualify(archive), 1)
                    self.assertIn(f"FAIL audit: {diagnostic}", stdout.getvalue())

            manifest_path.write_text(json.dumps({key: value for key, value in valid.items() if key != "toolchain"}))
            build.release.create_archive(stage, archive, mtime=0, prefix=name)
            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(build.qualify(archive), 1)
            self.assertIn("FAIL audit: manifest has the contract keys: missing: ['toolchain']", stdout.getvalue())

    def test_qualify_runtime_checks_extracted_library_bytes_and_links(self):
        for target, suffix, identity in (
            ("aarch64-apple-darwin", "dylib", "install_name"),
            ("x86_64-unknown-linux-musl", "so", "soname"),
        ):
            with self.subTest(target=target):
                self.check_runtime_qualification(target, suffix, identity)

    def check_runtime_qualification(self, target, suffix, identity):
        archive, manifest_path, manifest = self.qualification_fixture(target, "runtime")
        stage = manifest_path.parents[2]
        libraries = {}
        for library in build.RUNTIME_LIBRARIES:
            file = f"lib/{library}.1.{suffix}"
            link = f"lib/{library}.{suffix}"
            (stage / f"lib/{library}.dylib").rename(stage / file)
            (stage / link).symlink_to(pathlib.Path(file).name)
            libraries[library] = {
                "file": file, "links": [link], identity: pathlib.Path(file).name,
                "sha256": hashing.sha256_file(stage / file),
            }
        if suffix == "so":
            for library in build.RUNTIME_VA_LIBRARIES:
                path = stage / "lib" / f"{library}.so.2"
                path.write_bytes(b"va fixture")
                libraries[library] = {"file": f"lib/{path.name}", "links": [], identity: path.name,
                                      "sha256": hashing.sha256_file(path)}
        manifest["libraries"] = libraries
        manifest_path.write_text(json.dumps(manifest))
        name = archive.name.removesuffix(".tar.xz")
        work = pathlib.Path(self.temp.name) / "qualification"
        with (
            mock.patch.object(build, "TMP_ROOT", work),
            mock.patch.object(build, "require_native_host"),
            mock.patch.object(build.subprocess, "run", return_value=mock.Mock(returncode=0)) as runner,
        ):
            build.release.create_archive(stage, archive, mtime=0, prefix=name)
            with redirect_stdout(io.StringIO()):
                self.assertEqual(build.qualify(archive), 0)
            command = runner.call_args.args[0]
            self.assertEqual(pathlib.Path(command[1]).name, "qualify-runtime.sh")

            avutil_entry = libraries["libavutil"]
            malformed = (
                ([], "manifest libraries must be an object"),
                (libraries | {"libavutil": None}, "manifest libraries.libavutil must be an object"),
                (libraries | {"libavutil": avutil_entry | {"file": []}},
                 "manifest libraries.libavutil.file must be a string"),
                (libraries | {"libavutil": avutil_entry | {"links": "lib/alias"}},
                 "manifest libraries.libavutil.links must be a list of strings"),
                (libraries | {"libavutil": avutil_entry | {"links": [1]}},
                 "manifest libraries.libavutil.links must be a list of strings"),
            )
            for bad_libraries, diagnostic in malformed:
                with self.subTest(diagnostic=diagnostic):
                    manifest_path.write_text(json.dumps(manifest | {"libraries": bad_libraries}))
                    build.release.create_archive(stage, archive, mtime=0, prefix=name)
                    stdout = io.StringIO()
                    with redirect_stdout(stdout):
                        self.assertEqual(build.qualify(archive), 1)
                    self.assertIn(f"FAIL audit: manifest readable: {diagnostic}", stdout.getvalue().splitlines())

            manifest_path.write_text(json.dumps(manifest))
            avutil = stage / f"lib/libavutil.1.{suffix}"
            avutil.write_bytes(b"changed binary")
            build.release.create_archive(stage, archive, mtime=0, prefix=name)
            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(build.qualify(archive), 1)
            self.assertIn("libavutil: sha256 mismatch", stdout.getvalue())

            avutil.write_bytes(b"fixture")
            link = stage / f"lib/libavutil.{suffix}"
            link.unlink()
            link.symlink_to(f"libavcodec.1.{suffix}")
            build.release.create_archive(stage, archive, mtime=0, prefix=name)
            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(build.qualify(archive), 1)
            self.assertIn(
                f"FAIL audit: manifest libraries match the extracted files and links: "
                f"libavutil: lib/libavutil.{suffix} does not resolve to lib/libavutil.1.{suffix}",
                stdout.getvalue().splitlines(),
            )

            manifest_path.write_text(json.dumps({key: value for key, value in manifest.items() if key != "libraries"}))
            build.release.create_archive(stage, archive, mtime=0, prefix=name)
            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(build.qualify(archive), 1)
            self.assertIn("FAIL audit: manifest has the contract keys: missing: ['libraries']", stdout.getvalue())

            manifest_path.write_text(json.dumps(manifest))
            for library in build.RUNTIME_LIBRARIES:
                (stage / f"lib/{library}.1.{suffix}").write_bytes(b"changed binary")
            build.release.create_archive(stage, archive, mtime=0, prefix=name)
            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(build.qualify(archive), 1)
            first_five = "; ".join(f"{library}: sha256 mismatch" for library in sorted(build.RUNTIME_LIBRARIES)[:5])
            self.assertIn(
                f"FAIL audit: manifest libraries match the extracted files and links: {first_five}",
                stdout.getvalue().splitlines(),
            )

    def test_qualify_test_only_profile_selects_fixture_script(self):
        target = "x86_64-unknown-linux-musl"
        archive, manifest_path, manifest = self.qualification_fixture(target, "fixtures")
        manifest_path.write_text(json.dumps(manifest))
        name = archive.name.removesuffix(".tar.xz")
        build.release.create_archive(manifest_path.parents[2], archive, mtime=0, prefix=name)
        work = pathlib.Path(self.temp.name) / "qualification"
        with (
            mock.patch.object(build, "TMP_ROOT", work),
            mock.patch.object(build, "require_native_host"),
            mock.patch.object(build.subprocess, "run", return_value=mock.Mock(returncode=0)) as runner,
            redirect_stdout(io.StringIO()),
        ):
            self.assertEqual(build.qualify(archive), 0)
        runner.assert_called_once_with(
            ["bash", str(build.ROOT / "tests" / "qualify-fixtures.sh"),
             str(work / "qualify" / name / "path with spaces" / name), target],
            check=False,
        )

    def test_archive_member_problems(self):
        escape = build.tarfile.TarInfo("root/../evil")
        link = build.tarfile.TarInfo("root/link")
        link.type = build.tarfile.SYMTYPE
        outside = build.tarfile.TarInfo("other/file")
        problems = build.archive_member_problems([escape, link, outside], "root")
        self.assertEqual(problems, [
            "unsafe path root/../evil",
            "outside root other/file",
            "link: symlinks are allowed only directly in lib/",
        ])

    def test_archive_member_problems_reports_each_metadata_error(self):
        wrong_owner = build.tarfile.TarInfo("root/owner")
        wrong_owner.uid = 1
        wrong_group = build.tarfile.TarInfo("root/group")
        wrong_group.gid = 1
        unsupported = build.tarfile.TarInfo("root/fifo")
        unsupported.type = build.tarfile.FIFOTYPE
        outside = build.tarfile.TarInfo("other/lib/alias")
        outside.type = build.tarfile.SYMTYPE
        outside.linkname = "missing"
        self.assertEqual(build.archive_member_problems([wrong_owner, wrong_group, unsupported, outside], "root"), [
            "non-normalized owner or mtime: root/owner",
            "non-normalized owner or mtime: root/group",
            "not a file, directory, or symlink: root/fifo",
            "outside root other/lib/alias",
        ])

    def test_archive_requires_a_directory_at_the_named_root(self):
        unnamed = build.tarfile.TarInfo(".")
        unnamed.type = build.tarfile.DIRTYPE
        wrong_type = build.tarfile.TarInfo("root")
        self.assertEqual(build.archive_member_problems([unnamed, wrong_type], "root"), [
            "outside root .",
            "archive root is not a directory: root",
        ])

    def test_extracted_library_problems_preserves_each_missing_field_diagnostic(self):
        payload = self.stage / "lib" / "payload.dylib"
        payload.parent.mkdir(parents=True)
        payload.write_bytes(b"fixture library")
        alias = payload.with_name("alias.dylib")
        alias.symlink_to(payload.name)
        unrelated = self.stage / "XXXX"
        unrelated.write_bytes(b"unrelated archive file")
        libraries = {
            "libavcodec": {"file": "lib/missing.dylib"},
            "libavdevice": {"sha256": hashing.sha256_file(unrelated), "install_name": "@rpath/libavdevice.dylib"},
            "libavutil": {"file": "lib/payload.dylib", "sha256": hashing.sha256_file(payload)},
            "libswscale": {"file": "lib/alias.dylib"},
        }
        self.assertEqual(build.extracted_library_problems(self.stage, libraries, "macos"), [
            "libraries ['libavcodec', 'libavdevice', 'libavutil', 'libswscale']",
            "libavcodec: lib/missing.dylib is not a regular file",
            "libavdevice: None is not a regular file",
            "libavutil: no install_name",
            "libswscale: lib/alias.dylib is not a regular file",
        ])


SONAME_CHAIN = {
    "lib/libavcodec.so": "libavcodec.so.63.4.100",
    "lib/libavcodec.so.63": "libavcodec.so.63.4.100",
}


def linux_runtime_tree():
    regular = {f"lib/{library}.so.2" for library in build.RUNTIME_VA_LIBRARIES}
    links = {}
    for index, library in enumerate(build.RUNTIME_LIBRARIES):
        real = f"{library}.so.{60 + index}.1.100"
        regular.add(f"lib/{real}")
        links[f"lib/{library}.so.{60 + index}"] = real
        links[f"lib/{library}.so"] = f"{library}.so.{60 + index}"
    return regular, links


class RuntimeProfileTests(unittest.TestCase):
    def test_runtime_is_exactly_the_union_of_tools_and_play_sdk(self):
        runtime, _ = build.load_profile("runtime")
        tools, _ = build.load_profile("tools")
        sdk, _ = build.load_profile("play-sdk")
        for target in runtime["targets"]:
            union = {}
            for profile in (tools, sdk):
                for category, names in build.requested_components(profile, target).items():
                    union.setdefault(category, set()).update(names)
            requested = {category: set(names) for category, names in build.requested_components(runtime, target).items()}
            self.assertEqual(requested, union, target)
            flags = set(build.target_config(runtime, target)["configure_flags"])
            expected = set(build.target_config(tools, target)["configure_flags"]) | set(
                build.target_config(sdk, target)["configure_flags"]
            )
            self.assertEqual(flags, expected, target)
            config = build.target_config(runtime, target)
            for key in ("frameworks", "system_libraries"):
                wanted = set(build.target_config(tools, target)[key]) | set(build.target_config(sdk, target)[key])
                if key == "system_libraries" and config["platform"] == "linux":
                    wanted -= {"libva", "libva-drm"}
                self.assertEqual(set(config[key]), wanted, (target, key))

    def test_runtime_keeps_network_devices_and_ffplay_out(self):
        runtime, _ = build.load_profile("runtime")
        for target in runtime["targets"]:
            requested = build.requested_components(runtime, target)
            self.assertFalse(set(requested["protocols"]) & build.NETWORK_PROTOCOLS)
            self.assertNotIn("devices", requested)
            args = build.configure_args_for(
                runtime, target, build.BUILD_ROOT / "b", build.BUILD_ROOT / "b" / "deps", {"sysroot": "/sdk"}
            )
            for flag in ("--disable-network", "--enable-shared", "--disable-static", "--enable-gpl"):
                self.assertIn(flag, args)
            self.assertIn("--enable-avdevice", args)
            self.assertNotIn("--disable-avdevice", args)
            self.assertLess(args.index("--disable-everything"), args.index("--enable-indev=lavfi"))
            self.assertEqual([arg for arg in args if arg.startswith(("--enable-indev", "--enable-outdev"))], ["--enable-indev=lavfi"])
            self.assertNotIn("--enable-static", args)
            self.assertNotIn("--enable-ffplay", args)
            self.assertIn("--pkg-config-flags=--static", args)
            self.assertIn("--enable-ffmpeg", args)
            self.assertIn("--enable-ffprobe", args)

    def test_linux_runtime_search_paths_come_from_response_files(self):
        runtime, _ = build.load_profile("runtime")
        args = build.configure_args_for(
            runtime, "x86_64-unknown-linux-musl", build.BUILD_ROOT / "b", build.BUILD_ROOT / "b" / "deps", {}
        )
        exe = next(arg for arg in args if arg.startswith("--extra-ldexeflags="))
        so = next(arg for arg in args if arg.startswith("--extra-ldsoflags="))
        self.assertIn("-Wl,@../ld-program.rsp", exe)
        self.assertIn("-Wl,@../ld-library.rsp", so)
        for flags in (exe, so):
            self.assertIn("-Wl,-z,stack-size=2097152", flags)
            self.assertNotIn("$", flags)
            self.assertNotIn("-static-pie", flags)
        self.assertFalse(any(str(build.ROOT) in arg for arg in args))
        self.assertEqual(build.linker_response("$ORIGIN/../lib").split(), ["--enable-new-dtags", "-rpath", "$ORIGIN/../lib"])

    def test_macos_runtime_uses_rpath_install_names(self):
        runtime, _ = build.load_profile("runtime")
        args = build.configure_args_for(
            runtime, "aarch64-apple-darwin", build.BUILD_ROOT / "b", build.BUILD_ROOT / "b" / "deps", {"sysroot": "/sdk"}
        )
        self.assertIn("--install-name-dir=@rpath", args)
        self.assertIn("--extra-ldexeflags=-Wl,-rpath,@loader_path/../lib", args)
        self.assertIn("--extra-ldsoflags=-Wl,-rpath,@loader_path", args)

    def test_runtime_archive_name(self):
        parsed = build.parse_archive_name("ffmpeg-runtime-9.0.2-aarch64-unknown-linux-musl.tar.xz")
        self.assertEqual(parsed["profile"], "runtime")
        self.assertEqual(parsed["target"], "aarch64-unknown-linux-musl")


class LicenseAndDeviceTests(unittest.TestCase):
    def test_profile_licenses(self):
        expected = {"play-sdk": "lgpl", "tools": "gpl", "runtime": "gpl", "fixtures": "gpl"}
        for name, license_name in expected.items():
            profile, _ = build.load_profile(name)
            self.assertEqual(profile["license"], license_name)
        self.assertEqual(build.FFMPEG_LICENSES["gpl"]["ffmpeg_license"], "GPL version 2 or later")
        self.assertEqual(build.FFMPEG_LICENSES["lgpl"]["ffmpeg_license"], "LGPL version 2.1 or later")

    def test_gpl_profiles_ship_the_gpl_text(self):
        tools, _ = build.load_profile("tools")
        sdk, _ = build.load_profile("play-sdk")
        self.assertIn("share/licenses/ffmpeg/COPYING.GPLv2", build.notice_paths(tools))
        self.assertNotIn("share/licenses/ffmpeg/COPYING.GPLv2", build.notice_paths(sdk))
        self.assertIn("share/licenses/ffmpeg/COPYING.LGPLv2.1", build.notice_paths(sdk))

    def test_play_sdk_stays_lgpl_without_devices(self):
        sdk, _ = build.load_profile("play-sdk")
        for target in sdk["targets"]:
            args = build.configure_args_for(sdk, target, build.BUILD_ROOT / "b", build.BUILD_ROOT / "b" / "deps", {"sysroot": "/sdk"})
            self.assertIn("--disable-avdevice", args)
            self.assertNotIn("--enable-gpl", args)
            self.assertFalse(any(arg.startswith("--enable-indev") for arg in args))

    def test_tools_requests_lavfi_as_an_input_device(self):
        tools, _ = build.load_profile("tools")
        requested = build.requested_components(tools, "x86_64-unknown-linux-musl")
        self.assertEqual(requested["indevs"], ["lavfi"])
        self.assertNotIn("lavfi", requested["demuxers"])

    def test_only_lavfi_input_device_may_be_requested(self):
        profile = {"profile": "x", "components": {"indevs": ["lavfi", "v4l2"]}, "targets": {"t": {"platform": "linux", "arch": "x86_64"}}}
        with self.assertRaises(SystemExit):
            build.requested_components(profile, "t")

    def test_license_problems(self):
        self.assertEqual(build.license_problems("gpl", "CONFIG_GPL=yes\n!CONFIG_NONFREE=yes\n"), [])
        self.assertEqual(build.license_problems("lgpl", "!CONFIG_GPL=yes\n"), [])
        self.assertEqual(len(build.license_problems("lgpl", "CONFIG_GPL=yes\n")), 1)
        self.assertEqual(len(build.license_problems("gpl", "!CONFIG_GPL=yes\n")), 1)
        self.assertEqual(build.license_problems("gpl", "CONFIG_GPL=yes\nCONFIG_NONFREE=yes\nCONFIG_VERSION3=yes\n"), ["CONFIG_NONFREE=yes", "CONFIG_VERSION3=yes"])

    def test_device_problems(self):
        requested = {"indevs": ["lavfi"]}
        self.assertEqual(build.device_problems(requested, {"indevs": ["lavfi"]}), [])
        self.assertEqual(build.device_problems(requested, {"indevs": ["lavfi", "v4l2"]}), ["v4l2"])
        self.assertEqual(build.device_problems({}, {"indevs": ["lavfi"]}), ["lavfi"])
        problems = build.component_problems(requested, {"indevs": ["lavfi"], "outdevs": ["sdl2"]})
        self.assertEqual(problems, ["outdevs enabled: ['sdl2']"])


class FixturesProfileTests(unittest.TestCase):
    def test_profile_is_gpl_test_only_tools(self):
        profile, _ = build.load_profile("fixtures")
        self.assertEqual(profile["license"], "gpl")
        self.assertEqual(profile["artifact"], "tools")
        self.assertTrue(profile["test_only"])
        for source in ("zlib", "x264", "x265", "svtav1", "vpx", "lame", "opus"):
            self.assertIn(source, profile["sources"])

    def test_profile_is_linux_only(self):
        profile, _ = build.load_profile("fixtures")
        self.assertEqual(
            list(profile["targets"]),
            ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"],
        )
        self.assertEqual(build.profile_target_problems(profile), [])
        with self.assertRaises(SystemExit):
            build.configure_args_for(
                profile, "aarch64-apple-darwin", build.BUILD_ROOT / "b", build.BUILD_ROOT / "b" / "deps", {}
            )

    def test_test_only_profile_rules(self):
        macos = {
            "test_only": True,
            "artifact": "tools",
            "targets": {"aarch64-apple-darwin": {"platform": "macos"}},
        }
        self.assertEqual(
            build.profile_target_problems(macos),
            ["a test-only profile builds only Linux targets, not ['aarch64-apple-darwin']"],
        )
        runtime = {
            "test_only": True,
            "artifact": "runtime",
            "targets": {"x86_64-unknown-linux-musl": {"platform": "linux"}},
        }
        self.assertEqual(
            build.profile_target_problems(runtime),
            ["a test-only profile must use the tools artifact"],
        )
        self.assertEqual(
            build.profile_target_problems(
                {
                    "test_only": False,
                    "artifact": "runtime",
                    "targets": {"aarch64-apple-darwin": {"platform": "macos"}},
                }
            ),
            [],
        )

    def test_configure_enables_the_fixture_encoders(self):
        profile, _ = build.load_profile("fixtures")
        args = build.configure_args_for(
            profile,
            "x86_64-unknown-linux-musl",
            build.BUILD_ROOT / "b",
            build.BUILD_ROOT / "b" / "deps",
            {},
        )
        for flag in (
            "--enable-libx264",
            "--enable-libx265",
            "--enable-libsvtav1",
            "--enable-libvpx",
            "--enable-libmp3lame",
            "--enable-libopus",
            "--enable-gpl",
            "--enable-indev=lavfi",
            "--disable-network",
        ):
            self.assertIn(flag, args)
        self.assertNotIn("--enable-libdav1d", args)
        self.assertNotIn("--enable-shared", args)
        self.assertIn("--disable-shared", args)

    def test_notices_cover_every_dependency(self):
        profile, _ = build.load_profile("fixtures")
        notices = build.notice_paths(profile)
        for relative in (
            "share/licenses/ffmpeg/COPYING.GPLv2",
            "share/licenses/zlib/LICENSE",
            "share/licenses/x264/COPYING",
            "share/licenses/x265/COPYING",
            "share/licenses/svtav1/LICENSE.md",
            "share/licenses/vpx/LICENSE",
            "share/licenses/lame/COPYING",
            "share/licenses/opus/COPYING",
        ):
            self.assertIn(relative, notices)

    def test_fixtures_archive_is_named_for_its_profile(self):
        self.assertEqual(
            release.archive_name("ffmpeg-fixtures", "9.0.2", "x86_64-unknown-linux-musl"),
            "ffmpeg-fixtures-9.0.2-x86_64-unknown-linux-musl.tar.xz",
        )


class SymlinkTests(unittest.TestCase):
    def test_accepts_soname_links(self):
        self.assertEqual(build.symlink_problems(SONAME_CHAIN, {"lib/libavcodec.so.63.4.100"}), [])

    def test_accepts_chain_inside_lib(self):
        links = {"lib/libavcodec.so": "libavcodec.so.63", "lib/libavcodec.so.63": "libavcodec.so.63.4.100"}
        self.assertEqual(build.symlink_problems(links, {"lib/libavcodec.so.63.4.100"}), [])
        self.assertEqual(build.resolve_link("lib/libavcodec.so", links), "lib/libavcodec.so.63.4.100")

    def assertRejected(self, links, regular, reason):
        problems = build.symlink_problems(links, regular)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn(reason, problems[0])

    def test_rejects_absolute_target(self):
        self.assertRejected({"lib/libz.so": "/usr/lib/libz.so.1"}, set(), "absolute")

    def test_rejects_escaping_targets(self):
        for target in ("../share/x", "..", ".", "pkgconfig/libavcodec.pc", "pkgconfig\\libavcodec.pc", "./libavcodec.so.63"):
            self.assertRejected({"lib/libavcodec.so": target}, {"share/x", "lib/pkgconfig/libavcodec.pc"}, "not a sibling in lib/")

    def test_rejects_dangling(self):
        self.assertRejected({"lib/libavcodec.so": "libavcodec.so.63.4.100"}, set(), "dangling")

    def test_rejects_links_outside_lib(self):
        for link in ("bin/ffmpeg", "lib/pkgconfig/libavcodec.pc", "libavcodec.so"):
            self.assertRejected({link: "libavcodec.so.63.4.100"}, {"lib/libavcodec.so.63.4.100"}, "only directly in lib/")

    def test_rejects_cycle(self):
        problems = build.symlink_problems({"lib/a.so": "b.so", "lib/b.so": "a.so"}, set())
        self.assertEqual(len(problems), 2)
        self.assertTrue(all("cycle" in problem for problem in problems))

    def test_reports_other_links_after_an_absolute_or_misplaced_link(self):
        links = {"bin/item": "libcodec.so", "lib/absolute": "/usr/lib/libcodec.so", "lib/other": "missing"}
        self.assertEqual(build.symlink_problems(links, set()), [
            "bin/item: symlinks are allowed only directly in lib/",
            "lib/absolute -> /usr/lib/libcodec.so: absolute target",
            "lib/other -> missing: dangling",
        ])

    def test_rejects_a_chain_joining_a_cycle(self):
        class Links(dict):
            reads = 0

            def __getitem__(self, key):
                self.reads += 1
                if self.reads > 20:
                    raise AssertionError("symlink cycle did not terminate")
                return super().__getitem__(key)

        links = Links({"lib/a": "b", "lib/b": "c", "lib/c": "b"})
        self.assertEqual(build.symlink_problems(links, set()), [
            "lib/a -> b: symlink cycle", "lib/b -> c: symlink cycle", "lib/c -> b: symlink cycle",
        ])

    def test_rejects_chain_that_leaves_lib(self):
        links = {"lib/libavcodec.so": "libavcodec.so.63", "lib/libavcodec.so.63": "../escape"}
        problems = build.symlink_problems(links, {"escape"})
        self.assertEqual(len(problems), 2)
        self.assertTrue(all("not a sibling in lib/" in problem for problem in problems))


class StageFilesystemTests(unittest.TestCase):
    def setUp(self):
        scratch = ROOT / ".work/tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        self.stage = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory(dir=scratch)))
        (self.stage / "lib").mkdir()

    def test_stage_tree_preserves_links_without_walking_through_them(self):
        library_dir = self.stage / "lib"
        nested = library_dir / "objects"
        nested.mkdir()
        binary = nested / "object"
        binary.write_bytes(b"object bytes")
        (library_dir / "objects-link").symlink_to("objects", target_is_directory=True)
        (library_dir / "object-link").symlink_to("objects/object")
        files, links = build.stage_tree(self.stage)
        self.assertEqual(files, {"lib/objects/object": binary})
        self.assertEqual(links, {"lib/objects-link": "objects", "lib/object-link": "objects/object"})

    def test_stage_tree_rejects_special_files(self):
        os.mkfifo(self.stage / "pipe")
        with self.assertRaisesRegex(SystemExit, r"^error: stage contains a special file: .*/pipe$"):
            build.stage_tree(self.stage)

    def test_stage_links_rejects_all_bad_links_in_sorted_order(self):
        (self.stage / "lib/z").symlink_to("missing")
        (self.stage / "lib/a").symlink_to("missing")
        with self.assertRaises(SystemExit) as error:
            build.stage_links(self.stage)
        self.assertEqual(
            str(error.exception),
            "error: unsafe symlinks in stage: lib/a -> missing: dangling; lib/z -> missing: dangling",
        )

    def test_runtime_manifest_reads_each_library_identity_and_hash(self):
        for platform_name in ("linux", "macos"):
            with self.subTest(platform=platform_name):
                library_dir = self.stage / "lib"
                expected = {}
                responses = {}
                for index, library in enumerate(build.RUNTIME_LIBRARIES, start=60):
                    if platform_name == "linux":
                        file_name = f"{library}.so.{index}.1.100"
                        major_link = f"{library}.so.{index}"
                        developer_link = f"{library}.so"
                        identity = major_link
                        field = "soname"
                        command = ("readelf", "-dW")
                        binary_output = f" 0x1 (SONAME) Library soname: [{identity}]\n"
                    else:
                        file_name = f"{library}.{index}.1.100.dylib"
                        major_link = f"{library}.{index}.dylib"
                        developer_link = f"{library}.dylib"
                        identity = f"@rpath/{major_link}"
                        field = "install_name"
                        command = ("otool", "-l")
                        binary_output = f"Load command 0\n cmd LC_ID_DYLIB\n name {identity} (offset 24)\n"
                    binary = library_dir / file_name
                    payload = file_name.encode("ascii")
                    binary.write_bytes(payload)
                    (library_dir / major_link).symlink_to(file_name)
                    (library_dir / developer_link).symlink_to(major_link)
                    responses[(*command, str(binary))] = binary_output
                    expected[library] = {
                        "file": f"lib/{file_name}",
                        "links": sorted([f"lib/{major_link}", f"lib/{developer_link}"]),
                        field: identity,
                        "sha256": hashlib.sha256(payload).hexdigest(),
                    }

                if platform_name == "linux":
                    for library in build.RUNTIME_VA_LIBRARIES:
                        binary = library_dir / f"{library}.so.2"
                        payload = binary.name.encode("ascii")
                        binary.write_bytes(payload)
                        responses[("readelf", "-dW", str(binary))] = f" 0x1 (SONAME) Library soname: [{binary.name}]\n"
                        expected[library] = {"file": f"lib/{binary.name}", "links": [], "soname": binary.name,
                                             "sha256": hashlib.sha256(payload).hexdigest()}

                with mock.patch.object(build, "output", side_effect=lambda argv, responses=responses: responses[tuple(argv)]) as output:
                    self.assertEqual(build.runtime_libraries_manifest(self.stage, platform_name), expected)
                    output.assert_has_calls([mock.call(list(argv)) for argv in responses], any_order=True)
                    self.assertEqual(output.call_count, len(responses))
                for entry in library_dir.iterdir():
                    entry.unlink()

    def test_runtime_manifest_reports_invalid_links_and_incomplete_layout(self):
        first = self.stage / "lib/a"
        second = self.stage / "lib/z"
        second.symlink_to("missing")
        first.symlink_to("missing")
        with self.assertRaises(SystemExit) as error:
            build.runtime_libraries_manifest(self.stage, "linux")
        self.assertEqual(
            str(error.exception),
            "error: unsafe symlinks in stage: lib/a -> missing: dangling; lib/z -> missing: dangling",
        )
        first.unlink()
        second.unlink()
        with self.assertRaises(SystemExit) as error:
            build.runtime_libraries_manifest(self.stage, "linux")
        self.assertEqual(
            str(error.exception),
            "error: runtime library layout: " + "; ".join(
                f"{library}: expected one versioned library file, found []" for library in build.RUNTIME_LIBRARIES
            ) + "; libva: missing lib/libva.so.2; libva-drm: missing lib/libva-drm.so.2",
        )


class LibraryLayoutTests(unittest.TestCase):
    def test_linux_requires_bundled_va_libraries(self):
        regular, links = linux_runtime_tree()
        for name in ("libva.so.2", "libva-drm.so.2"):
            regular.add(f"lib/{name}")
        layout, problems = build.library_layout(regular, links, "linux")
        self.assertEqual(problems, [])
        self.assertEqual(layout["libva"]["file"], "lib/libva.so.2")
        regular.remove("lib/libva-drm.so.2")
        _, problems = build.library_layout(regular, links, "linux")
        self.assertTrue(any("libva-drm" in problem for problem in problems))

    def test_linux_layout(self):
        regular, links = linux_runtime_tree()
        layout, problems = build.library_layout(regular | {"bin/ffmpeg"}, links, "linux")
        self.assertEqual(problems, [])
        self.assertEqual(
            layout["libavcodec"],
            {"file": "lib/libavcodec.so.60.1.100", "links": ["lib/libavcodec.so", "lib/libavcodec.so.60"], "major": 60},
        )
        self.assertEqual(build.library_identity_name("libavcodec", 60, "linux"), "libavcodec.so.60")

    def test_macos_layout(self):
        regular = set()
        links = {}
        for library in build.RUNTIME_LIBRARIES:
            regular.add(f"lib/{library}.61.2.100.dylib")
            links[f"lib/{library}.61.dylib"] = f"{library}.61.2.100.dylib"
            links[f"lib/{library}.dylib"] = f"{library}.61.2.100.dylib"
        layout, problems = build.library_layout(regular, links, "macos")
        self.assertEqual(problems, [])
        self.assertEqual(layout["libswscale"]["links"], ["lib/libswscale.61.dylib", "lib/libswscale.dylib"])
        self.assertEqual(build.library_identity_name("libswscale", 61, "macos"), "@rpath/libswscale.61.dylib")

    def test_layout_rejects_missing_links_and_extra_libraries(self):
        regular, links = linux_runtime_tree()
        del links["lib/libavutil.so"]
        regular.add("lib/libdav1d.so.7.0.0")
        regular.add("lib/libavcodec.a")
        _, problems = build.library_layout(regular, links, "linux")
        self.assertEqual(len(problems), 2, problems)
        self.assertIn("missing symlink lib/libavutil.so", problems[0])
        self.assertIn("lib/libdav1d.so.7.0.0", problems[1])
        self.assertIn("lib/libavcodec.a", problems[1])

    def test_layout_rejects_link_to_wrong_library(self):
        regular, links = linux_runtime_tree()
        links["lib/libavcodec.so"] = "libavutil.so.63.1.100"
        _, problems = build.library_layout(regular, links, "linux")
        self.assertEqual(problems, ["libavcodec: lib/libavcodec.so does not resolve to lib/libavcodec.so.60.1.100"])

    def test_layout_reports_duplicate_libraries_and_unclaimed_links(self):
        regular, links = linux_runtime_tree()
        regular.add("lib/libavcodec.so.60.2.100")
        links["lib/libdav1d.so"] = "libdav1d.so.7.0.0"
        layout, problems = build.library_layout(regular, links, "linux")
        self.assertEqual(set(layout), (set(build.RUNTIME_LIBRARIES) - {"libavcodec"}) | set(build.RUNTIME_VA_LIBRARIES))
        self.assertEqual(problems, [
            (
                "libavcodec: expected one versioned library file, found "
                "['lib/libavcodec.so.60.1.100', 'lib/libavcodec.so.60.2.100']"
            ),
            "unexpected files in lib/: ['lib/libavcodec.so.60.1.100', 'lib/libavcodec.so.60.2.100']",
            "unexpected symlinks: ['lib/libavcodec.so', 'lib/libavcodec.so.60', 'lib/libdav1d.so']",
        ])


READELF_DYNAMIC = """
Dynamic section at offset 0x1c3d8 contains 30 entries:
  Tag        Type                         Name/Value
 0x0000000000000001 (NEEDED)             Shared library: [libavutil.so.61]
 0x0000000000000001 (NEEDED)             Shared library: [libva.so.2]
 0x0000000000000001 (NEEDED)             Shared library: [libc.musl-x86_64.so.1]
 0x000000000000000e (SONAME)             Library soname: [libavcodec.so.63]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
 0x000000000000001e (FLAGS)              BIND_NOW
"""

OTOOL_LOAD_COMMANDS = """bin/ffmpeg:
Load command 0
      cmd LC_SEGMENT_64
  cmdsize 72
  segname __PAGEZERO
Load command 4
          cmd LC_ID_DYLIB
      cmdsize 56
         name @rpath/libavcodec.63.dylib (offset 24)
   time stamp 1 Thu Jan  1 00:00:01 1970
Load command 12
          cmd LC_LOAD_DYLIB
      cmdsize 56
         name @rpath/libavutil.61.dylib (offset 24)
Load command 13
          cmd LC_LOAD_DYLIB
      cmdsize 96
         name /System/Library/Frameworks/VideoToolbox.framework/Versions/A/VideoToolbox (offset 24)
Load command 14
          cmd LC_RPATH
      cmdsize 32
         path @loader_path (offset 12)
"""


class BinaryInspectionTests(unittest.TestCase):
    def test_elf_records_legacy_rpath_and_standalone_textrel(self):
        dynamic = build.elf_dynamic(
            " 0x000A (RPATH) Library rpath: [$ORIGIN:$ORIGIN/lib]\n"
            " 0x000B (TEXTREL) 0x0\n"
            " 0x000C (AUXILIARY) Auxiliary library: [fixture.so]\n"
        )
        self.assertEqual(dynamic, {
            "needed": [], "soname": None, "runpath": [],
            "rpath": ["$ORIGIN", "$ORIGIN/lib"], "textrel": True,
        })

    def test_macho_executable_has_no_install_name(self):
        commands = build.macho_load_commands(
            "Load command 0\n"
            "          cmd LC_LOAD_DYLIB\n"
            "         name /usr/lib/libSystem.B.dylib (offset 24)\n"
        )
        self.assertEqual(commands, {"id": None, "rpaths": [], "loads": ["/usr/lib/libSystem.B.dylib"]})

    def test_elf_dynamic(self):
        dynamic = build.elf_dynamic(READELF_DYNAMIC)
        self.assertEqual(dynamic["needed"], ["libavutil.so.61", "libva.so.2", "libc.musl-x86_64.so.1"])
        self.assertEqual(dynamic["soname"], "libavcodec.so.63")
        self.assertEqual(dynamic["runpath"], ["$ORIGIN"])
        self.assertEqual(dynamic["rpath"], [])
        self.assertFalse(dynamic["textrel"])
        self.assertTrue(build.elf_dynamic(" 0x000000000000001e (FLAGS)              TEXTREL BIND_NOW\n")["textrel"])

    def test_macho_load_commands(self):
        commands = build.macho_load_commands(OTOOL_LOAD_COMMANDS)
        self.assertEqual(commands["id"], "@rpath/libavcodec.63.dylib")
        self.assertEqual(commands["rpaths"], ["@loader_path"])
        self.assertEqual(
            commands["loads"],
            ["@rpath/libavutil.61.dylib", "/System/Library/Frameworks/VideoToolbox.framework/Versions/A/VideoToolbox"],
        )

    def test_foreign_elf_needed(self):
        profile, _ = build.load_profile("runtime")
        config = build.target_config(profile, "x86_64-unknown-linux-musl")
        siblings = {"libavutil.so.61", "libavcodec.so.63", "libva.so.2", "libva-drm.so.2"}
        allowed = ["libavutil.so.61", "libc.musl-x86_64.so.1", "libva.so.2", "libva-drm.so.2"]
        self.assertEqual(build.foreign_elf_needed(allowed, siblings, config), [])
        self.assertEqual(
            build.foreign_elf_needed(allowed, siblings - {"libva.so.2", "libva-drm.so.2"}, {"arch": "x86_64"}), ["libva-drm.so.2", "libva.so.2"],
        )
        forbidden = ["libgcc_s.so.1", "libstdc++.so.6", "libz.so.1", "libdav1d.so.7", "libc.musl-aarch64.so.1", "libdrm.so.2"]
        self.assertEqual(build.foreign_elf_needed(allowed + forbidden, siblings, config), sorted(forbidden))

    def test_foreign_macho_loads(self):
        profile, _ = build.load_profile("runtime")
        config = build.target_config(profile, "aarch64-apple-darwin")
        siblings = {"@rpath/libavutil.61.dylib"}
        loads = [
            "@rpath/libavutil.61.dylib",
            "/usr/lib/libSystem.B.dylib",
            "/System/Library/Frameworks/AudioToolbox.framework/Versions/A/AudioToolbox",
        ]
        self.assertEqual(build.foreign_macho_loads(loads, siblings, config), [])
        self.assertEqual(
            build.foreign_macho_loads(loads, siblings, {}),
            ["/System/Library/Frameworks/AudioToolbox.framework/Versions/A/AudioToolbox"],
        )
        foreign = [
            "/usr/lib/libz.1.dylib",
            "/opt/homebrew/lib/libdav1d.7.dylib",
            "@rpath/libdav1d.7.dylib",
            "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
        ]
        self.assertEqual(build.foreign_macho_loads(loads + foreign, siblings, config), sorted(foreign))

    def test_bundled_symbol_exports(self):
        nm = "0000000000001000 T avcodec_open2\n0000000000000000 A LIBAVCODEC_63\n0000000000002000 T dav1d_open\n0000000000003000 T inflateInit2_\n"
        self.assertEqual(build.bundled_symbol_exports(build.exported_symbols(nm)), ["dav1d_open", "inflateInit2_"])
        self.assertEqual(build.bundled_symbol_exports(["_av_malloc", "_swr_alloc", "_dav1d_version"]), ["_dav1d_version"])
        self.assertEqual(
            build.bundled_symbol_exports(["avcodec_open2", "WebPEncode", "_WebPMalloc", "SharpYuvConvert", "VP8LDecodeImage", "ff_vp8_decoder"]),
            ["SharpYuvConvert", "VP8LDecodeImage", "WebPEncode", "_WebPMalloc"],
        )

    def test_ffmpeg_listings(self):
        protocols = "Supported file protocols:\nInput:\n  fd\n  file\n  pipe\nOutput:\n  fd\n  file\n  pipe\n"
        self.assertEqual(build.ffmpeg_protocols(protocols), {"fd", "file", "pipe"})
        self.assertEqual(build.ffmpeg_protocols("Supported file protocols:\n  unknown\nInput:\n  file\n"), {"file"})
        self.assertEqual(build.ffmpeg_protocols("Output:\n  pipe\n"), {"pipe"})
        encoders = (
            "Encoders:\n V..... = Video\n A..... = Audio\n ------\n"
            " V....D png                  PNG (Portable Network Graphics) image\n"
            " S..... mov_text             3GPP Timed Text subtitle\n"
        )
        self.assertEqual(build.ffmpeg_codec_names(encoders), {"png", "mov_text"})
        self.assertEqual(build.ffmpeg_hwaccel_types("Hardware acceleration methods:\nvaapi\n\n"), {"vaapi"})
        self.assertEqual(build.ffmpeg_hwaccel_types("vaapi\n"), {"vaapi"})
        self.assertEqual(build.ffmpeg_hwaccel_types("\n"), set())


RUNTIME_PC = """prefix=${pcfiledir}/../..
exec_prefix=${prefix}
libdir=${prefix}/lib
includedir=${prefix}/include

Name: libavcodec
Description: FFmpeg codec library
Version: 63.4.100
Requires:
Requires.private: libswresample >= 6.4.100, libavutil >= 61.3.100
Conflicts:
Libs: -L${libdir}  -lavcodec
Libs.private:
Cflags: -I${includedir}
"""


class RuntimeLinkAuditTests(unittest.TestCase):
    def setUp(self):
        scratch = ROOT / ".work/tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        directory = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory(dir=scratch)))
        self.binary = directory / "fixture"
        self.profile, _ = build.load_profile("runtime")

    def test_elf_checks_program_and_library_loader_contracts(self):
        config = build.target_config(self.profile, "x86_64-unknown-linux-musl")
        for role in ("program", "library"):
            for valid in (True, False):
                with self.subTest(role=role, valid=valid):
                    kind = "pie executable" if role == "program" else "shared object"
                    search = "$ORIGIN/../lib" if role == "program" else "$ORIGIN"
                    loader = "/lib/ld-musl-x86_64.so.1"
                    file_kind = f"ELF 64-bit {kind}, x86-64" if valid else f"data {kind}, x86-64"
                    leaked = [f"dav1d_fixture{index:02d}" for index in range(11)]
                    self.binary.write_bytes(b"fixture" if valid else b"GLIBC_fixture")
                    responses = {
                        ("file", "-b"): file_kind,
                        ("readelf", "-dW"): (
                            f" 0x1 (NEEDED) Shared library: [libc.musl-x86_64.so.1]\n"
                            f" 0x1 (RUNPATH) Library runpath: [{search}]\n"
                        ) if valid else (
                            " 0x1 (NEEDED) Shared library: [libforeign.so]\n"
                            " 0x1 (RPATH) Library rpath: [/legacy]\n"
                            " 0x1 (TEXTREL) 0x0\n"
                        ),
                        ("readelf", "-lW"): (
                            "Program Headers:\n"
                            " GNU_STACK 0x0 0x0 0x0 0x0 0x200000 RW 0x4\n"
                            f" [Requesting program interpreter: {loader}]\n" if valid else
                            " GNU_STACK 0x0 0x0 0x0 0x0 0x100000 RW 0x4\n"
                        ),
                        ("nm", "-D", "--defined-only"): (
                            "0000000000001000 T avcodec_open2\n" if valid else
                            "".join(f"0000000000001000 T {symbol}\n" for symbol in leaked)
                        ),
                    }
                    case = mock.Mock()
                    with mock.patch.object(
                        build, "output", side_effect=lambda args, reports=responses: reports[tuple(args[:-1])],
                    ) as inspect:
                        build.audit_runtime_elf(case, config, self.binary, role, set())
                    self.assertEqual(
                        [(call.args[0], bool(call.args[1])) for call in case.call_args_list],
                        [
                            (f"fixture is an x86-64 ELF {kind}", valid),
                            ("fixture NEEDED only libav*, musl, and system libraries", valid),
                            (f"fixture RUNPATH is {search}", valid),
                            ("fixture has no RPATH", valid),
                            ("fixture has no text relocations", valid),
                            ("fixture thread stack is 2097152 B", valid),
                            (f"fixture interpreter is {loader}" if role == "program" else
                             "fixture exports no dav1d, zlib or libwebp symbols", valid),
                            ("fixture has no glibc symbol versions", valid),
                        ],
                    )
                    if not valid:
                        details = {call.args[0]: call.args[2:] for call in case.call_args_list}
                        self.assertEqual(details[f"fixture is an x86-64 ELF {kind}"], (file_kind,))
                        self.assertEqual(details["fixture NEEDED only libav*, musl, and system libraries"], ("foreign: ['libforeign.so']",))
                        self.assertEqual(details[f"fixture RUNPATH is {search}"], ("RUNPATH []",))
                        self.assertEqual(details["fixture has no RPATH"], ("RPATH ['/legacy']",))
                        self.assertEqual(details["fixture thread stack is 2097152 B"], ("PT_GNU_STACK size 1048576",))
                        if role == "program":
                            self.assertEqual(details[f"fixture interpreter is {loader}"], ("found None",))
                        else:
                            self.assertEqual(details["fixture exports no dav1d, zlib or libwebp symbols"], (f"exports: {leaked[:10]}",))
                    self.assertTrue(all(call.args[0][-1] == str(self.binary) for call in inspect.call_args_list))

    def test_macho_checks_program_and_library_load_and_signature_contracts(self):
        config = build.target_config(self.profile, "aarch64-apple-darwin")
        for role in ("program", "library"):
            for valid in (True, False):
                with self.subTest(role=role, valid=valid):
                    kind = "executable" if role == "program" else "dynamically linked shared library"
                    search = "@loader_path/../lib" if role == "program" else "@loader_path"
                    file_kind = f"Mach-O 64-bit {kind} {'arm64' if valid else 'x86_64'}"
                    leaked = [f"_dav1d_fixture{index:02d}" for index in range(11)]
                    responses = {
                        ("file", "-b"): file_kind,
                        ("otool", "-l"): (
                            "Load command 0\n cmd LC_RPATH\n"
                            f" path {search if valid else '/wrong'} (offset 12)\n"
                            "Load command 1\n cmd LC_LOAD_DYLIB\n"
                            f" name {'/usr/lib/libSystem.B.dylib' if valid else '/usr/lib/libz.1.dylib'} (offset 24)\n"
                            "Load command 2\n cmd LC_LOAD_DYLIB\n"
                            " name /System/Library/Frameworks/AudioToolbox.framework/AudioToolbox (offset 24)\n"
                        ),
                        ("nm", "-gU"): (
                            "0000000000001000 T _avcodec_open2\n" if valid else
                            "".join(f"0000000000001000 T {symbol}\n" for symbol in leaked)
                        ),
                    }
                    status = 0 if valid else 1
                    signature = subprocess.CompletedProcess([], status, "", "signature invalid" if status else "")
                    case = mock.Mock()
                    with (
                        mock.patch.object(
                            build, "output", side_effect=lambda args, reports=responses: reports[tuple(args[:-1])],
                        ) as inspect,
                        mock.patch.object(build.subprocess, "run", return_value=signature) as sign,
                    ):
                        build.audit_runtime_macho(case, config, self.binary, role, set())
                    labels = [
                        f"fixture is a Mach-O arm64 {kind}",
                        "fixture loads only libav*, libSystem, and profile frameworks",
                        f"fixture LC_RPATH is {search}",
                        "fixture links no dynamic zlib",
                        "fixture code signature verifies",
                    ]
                    if role == "library":
                        labels.append("fixture exports no dav1d, zlib or libwebp symbols")
                    self.assertEqual(
                        [(call.args[0], bool(call.args[1])) for call in case.call_args_list],
                        [(label, valid) for label in labels],
                    )
                    if not valid:
                        details = {call.args[0]: call.args[2:] for call in case.call_args_list}
                        self.assertEqual(details[labels[0]], (file_kind,))
                        self.assertEqual(details[labels[1]], ("foreign: ['/usr/lib/libz.1.dylib']",))
                        self.assertEqual(details[labels[2]], ("LC_RPATH ['/wrong']",))
                        self.assertEqual(details["fixture code signature verifies"], ("signature invalid",))
                        if role == "library":
                            self.assertEqual(details["fixture exports no dav1d, zlib or libwebp symbols"], (f"exports: {leaked[:10]}",))
                    self.assertTrue(all(call.args[0][-1] == str(self.binary) for call in inspect.call_args_list))
                    sign.assert_called_once_with(
                        ["codesign", "--verify", "--strict", str(self.binary)], capture_output=True, text=True, check=False,
                    )


class RuntimeStageTests(unittest.TestCase):
    def setUp(self):
        build.TMP_ROOT.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(dir=build.TMP_ROOT)
        self.root = pathlib.Path(self.temp.name)
        self.stage = self.root / "stage"

    def tearDown(self):
        self.temp.cleanup()

    def write(self, relative, data=b"x"):
        path = self.stage / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def link(self, relative, target):
        path = self.stage / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.symlink_to(target)

    def test_runtime_pc_is_shared_only_and_relocatable(self):
        pc = self.write(
            "lib/pkgconfig/libavcodec.pc",
            RUNTIME_PC.replace("${pcfiledir}/../..", "/opt/ffmpeg-build")
            .replace("Libs.private:", f"Libs.private: -L{self.root}/deps/lib -ldav1d -lz -lm -lva")
            .encode(),
        )
        self.assertTrue(build.pc_problems(pc.read_text()))
        build.normalize_pc(self.stage)
        build.drop_static_link_flags(self.stage)
        self.assertEqual(build.pc_problems(pc.read_text()), [])
        self.assertIn("Libs.private:\n", pc.read_text())
        self.assertIn("Requires.private: libswresample", pc.read_text())

    def test_pc_problems(self):
        self.assertEqual(build.pc_problems(RUNTIME_PC), [])
        self.assertEqual(build.pc_problems("prefix=/sdk=a\nCflags: -I/usr/include:unused\n"), [
            "prefix='/sdk=a'", "absolute path in 'prefix=/sdk=a'", "absolute path in 'Cflags: -I/usr/include:unused'",
        ])
        self.assertEqual(build.pc_problems(RUNTIME_PC + "resource=some=label /opt/sdk\n"), [
            "absolute path in 'resource=some=label /opt/sdk'",
        ])
        self.assertEqual(build.pc_problems(RUNTIME_PC + "Libs.private: -lz\nLibs: -ldav1d\n"), [
            "static link flags '-lz'", "bundled library flag in 'Libs: -ldav1d'",
        ])
        self.assertEqual(build.pc_problems(RUNTIME_PC + "Libs: -lwebp -lsharpyuv\n"), [
            "bundled library flag in 'Libs: -lwebp -lsharpyuv'",
        ])

    def test_prune_runtime_stage_keeps_libraries_and_headers(self):
        for relative in ("bin/ffmpeg", "bin/ffprobe", "lib/libavcodec.so.63.4.100", "include/libavutil/avutil.h", "share/man/man1/ffmpeg.1"):
            self.write(relative)
        self.link("lib/libavcodec.so", "libavcodec.so.63.4.100")
        build.prune_stage(self.stage, "runtime")
        self.assertTrue((self.stage / "bin" / "ffmpeg").is_file())
        self.assertTrue((self.stage / "lib" / "libavcodec.so").is_symlink())
        self.assertTrue((self.stage / "include" / "libavutil" / "avutil.h").is_file())
        self.assertFalse((self.stage / "share" / "man").exists())

    def test_stage_links_keep_soname_links(self):
        self.write("lib/libavcodec.so.63.4.100", b"elf")
        for link, target in SONAME_CHAIN.items():
            self.link(link, target)
        self.assertEqual(build.stage_links(self.stage), SONAME_CHAIN)

    def test_stage_links_reject_unsafe_links(self):
        outside = self.write("../outside.so")
        cases = {
            "lib/libz.so": str(outside),
            "lib/libescape.so": "../../outside.so",
            "lib/libdangling.so": "libmissing.so.1",
            "bin/ffmpeg": "../lib/libavcodec.so.63.4.100",
        }
        self.write("lib/libavcodec.so.63.4.100")
        for link, target in cases.items():
            with self.subTest(link=link):
                self.link(link, target)
                with self.assertRaises(SystemExit):
                    build.stage_links(self.stage)
                (self.stage / link).unlink()

    def test_stage_links_reject_symlinked_directory(self):
        self.write("lib/real/libavcodec.so.63.4.100")
        self.link("lib/linked", "real")
        with self.assertRaises(SystemExit):
            build.stage_links(self.stage)

    def test_archive_round_trips_soname_links(self):
        self.write("lib/libavcodec.so.63.4.100", b"elf")
        self.write("bin/ffmpeg", b"exe")
        for link, target in SONAME_CHAIN.items():
            self.link(link, target)
        archive_path = release.create_archive(self.stage, self.root / "first.tar.xz", mtime=0, prefix="root")
        destination = self.root / "out"
        with build.tarfile.open(archive_path) as archive:
            members = archive.getmembers()
            self.assertEqual(build.archive_member_problems(members, "root"), [])
            archive.extractall(destination, filter="data")
        links = {member.name: member.linkname for member in members if member.issym()}
        self.assertEqual(links, {f"root/{link}": target for link, target in SONAME_CHAIN.items()})
        extracted = destination / "root" / "lib" / "libavcodec.so"
        self.assertTrue(extracted.is_symlink())
        self.assertEqual(extracted.read_bytes(), b"elf")

    def test_archive_member_problems_reject_unsafe_links(self):
        def member(name, linkname=None):
            info = build.tarfile.TarInfo(name)
            if linkname is not None:
                info.type = build.tarfile.SYMTYPE
                info.linkname = linkname
            return info

        real = member("root/lib/libavcodec.so.63.4.100")
        for name, linkname in (
            ("root/lib/libavcodec.so", "/usr/lib/libavcodec.so.63"),
            ("root/lib/libavcodec.so", "../../../etc/passwd"),
            ("root/lib/libavcodec.so", "libavcodec.so.62.0.0"),
            ("root/bin/ffmpeg", "../lib/libavcodec.so.63.4.100"),
        ):
            with self.subTest(name=name, linkname=linkname):
                problems = build.archive_member_problems([real, member(name, linkname)], "root")
                self.assertEqual(len(problems), 1, problems)
        hardlink = member("root/lib/libavcodec.so")
        hardlink.type = build.tarfile.LNKTYPE
        hardlink.linkname = "root/lib/libavcodec.so.63.4.100"
        self.assertEqual(len(build.archive_member_problems([real, hardlink], "root")), 1)

    def test_runtime_stage_complete_needs_development_links(self):
        runtime, _ = build.load_profile("runtime")
        for relative in build.notice_paths(runtime):
            self.write(relative)
        for relative in ("bin/ffmpeg", "bin/ffprobe", "include/libavutil/ffversion.h", "share/ffmpeg-build/manifest.json"):
            self.write(relative)
        for library in build.RUNTIME_LIBRARIES:
            self.write(f"lib/pkgconfig/{library}.pc")
            self.write(f"lib/{library}.so.1.0.0")
        runtime, _ = build.load_profile("runtime")
        self.assertFalse(build.stage_complete(self.stage, runtime, "linux"))
        for library in build.RUNTIME_LIBRARIES:
            self.link(f"lib/{library}.so", f"{library}.so.1.0.0")
        for library in build.RUNTIME_VA_LIBRARIES:
            self.write(f"lib/{library}.so.2")
        self.assertTrue(build.stage_complete(self.stage, runtime, "linux"))
        for library in build.RUNTIME_VA_LIBRARIES:
            path = self.stage / "lib" / f"{library}.so.2"
            path.unlink()
            self.assertFalse(build.stage_complete(self.stage, runtime, "linux"), library)
            path.write_bytes(b"fixture")
        self.assertFalse(build.stage_complete(self.stage, runtime, "macos"))
        (self.stage / "share/licenses/ffmpeg/COPYING.GPLv2").unlink()
        self.assertFalse(build.stage_complete(self.stage, runtime, "linux"))

    def test_extracted_library_problems(self):
        real = self.write("lib/libavcodec.so.63.4.100", b"elf")
        for link, target in SONAME_CHAIN.items():
            self.link(link, target)
        entry = {
            "file": "lib/libavcodec.so.63.4.100",
            "links": sorted(SONAME_CHAIN),
            "soname": "libavcodec.so.63",
            "sha256": hashing.sha256_file(real),
        }
        libraries = {library: dict(entry) for library in build.RUNTIME_LIBRARIES}
        for library in build.RUNTIME_VA_LIBRARIES:
            path = self.write(f"lib/{library}.so.2", b"elf va")
            libraries[library] = {"file": f"lib/{path.name}", "links": [], "soname": path.name,
                                  "sha256": hashing.sha256_file(path)}
        self.assertEqual(build.extracted_library_problems(self.stage, libraries, "linux"), [])
        libraries["libavcodec"]["sha256"] = "0" * 64
        libraries["libavutil"]["links"] = ["lib/libavutil.so"]
        problems = build.extracted_library_problems(self.stage, libraries, "linux")
        self.assertEqual(len(problems), 2, problems)


class StaticPkgConfigTests(unittest.TestCase):
    def test_x265_pc_loses_only_the_shared_libgcc(self):
        with tempfile.TemporaryDirectory() as tmp:
            pc = pathlib.Path(tmp) / "x265.pc"
            pc.write_text(
                "Libs: -L${libdir} -lx265\n"
                "Libs.private: -lstdc++ -lm -lssp_nonshared -lgcc_s -lgcc -lgcc_s -lgcc -lrt -ldl\n"
            )
            build.drop_shared_libgcc(pc)
            self.assertEqual(
                pc.read_text(),
                "Libs: -L${libdir} -lx265\n"
                "Libs.private: -lstdc++ -lm -lssp_nonshared -lgcc -lgcc -lrt -ldl\n",
            )


    def test_x265_pc_links_the_cxx_runtime_statically(self):
        with tempfile.TemporaryDirectory() as tmp:
            pc = pathlib.Path(tmp) / "x265.pc"
            pc.write_text("Libs: -L${libdir} -lx265\nLibs.private: -lstdc++ -lm -lgcc\n")
            build.static_libstdcxx(pc, "/toolchain/lib/libstdc++.a", "/toolchain/lib/libgcc.a")
            self.assertEqual(
                pc.read_text(),
                "Libs: -L${libdir} -lx265\n"
                "Libs.private: -L/toolchain/lib -l:libstdc++.a -lm -L/toolchain/lib -l:libgcc.a\n",
            )

    def test_vpx_pc_points_at_the_real_prefix(self):
        with tempfile.TemporaryDirectory() as tmp:
            pc = pathlib.Path(tmp) / "vpx.pc"
            pc.write_text("prefix=/opt/ffmpeg-build\nexec_prefix=${prefix}\nLibs: -L${libdir} -lvpx -lm\n")
            build.set_pc_prefix(pc, pathlib.Path("/deps"))
            self.assertEqual(pc.read_text(), "prefix=/deps\nexec_prefix=${prefix}\nLibs: -L${libdir} -lvpx -lm\n")

    def test_feature_flags_are_not_external_libraries(self):
        config_mak = "CONFIG_LIBX264=yes\nCONFIG_LIBX264_HDR10=yes\nCONFIG_LIBX264_ENCODER=yes\n"
        self.assertEqual(build.parse_external_libraries(config_mak), ["x264"])


class VaLibraryBuildTests(unittest.TestCase):
    def setUp(self):
        self.source = pathlib.Path("/src/libva")
        self.build_dir = pathlib.Path("/work/build/libva")
        self.prefix = pathlib.Path("/deps")

    def build_commands(self, builder, platform, env):
        with mock.patch.object(build, "run") as run:
            builder("source", self.source, self.build_dir, self.prefix, env, {"platform": platform})
        return run.call_args_list

    def test_libdrm_builds_a_static_position_independent_library_on_linux(self):
        env = {"PATH": "/toolchain/bin"}
        self.assertEqual(
            self.build_commands(build.build_libdrm, "linux", env),
            [
                mock.call(
                    [
                        "meson", "setup", "/work/build/libva", "/src/libva", "--prefix=/deps",
                        "--libdir=lib", "--buildtype=release", "--default-library=static",
                        "--auto-features=disabled", "-Db_staticpic=true", "-Dtests=false",
                    ],
                    env=env,
                ),
                mock.call(["ninja", "-C", "/work/build/libva", "install"], env=env),
            ],
        )

    def test_libva_builds_a_shared_library_that_finds_its_siblings_on_linux(self):
        env = {"PATH": "/toolchain/bin", "LDFLAGS": "-L/toolchain/lib"}
        stack = build.MUSL_THREAD_STACK_BYTES
        commands = self.build_commands(build.build_libva, "linux", env)
        build_env = {"PATH": "/toolchain/bin", "LDFLAGS": f"-Wl,-rpath,$ORIGIN -Wl,-z,stack-size={stack}"}
        self.assertEqual(
            commands,
            [
                mock.call(
                    [
                        "meson", "setup", "/work/build/libva", "/src/libva", "--prefix=/deps",
                        "--libdir=lib", "--buildtype=release", "-Dprefer_static=true",
                        "--sysconfdir=/etc", "-Ddriverdir=/usr/lib/dri", "-Dwith_x11=no", "-Dwith_glx=no",
                        "-Dwith_wayland=no", "-Dwith_win32=no",
                    ],
                    env=build_env,
                ),
                mock.call(["ninja", "-C", "/work/build/libva", "install"], env=build_env),
            ],
        )
        self.assertEqual(env["LDFLAGS"], "-L/toolchain/lib")
        self.assertEqual(stack, 2 * 1024 * 1024)

    def test_va_libraries_are_built_only_on_linux(self):
        for builder in (build.build_libdrm, build.build_libva):
            with self.subTest(builder=builder.__name__):
                self.assertEqual(self.build_commands(builder, "macos", {}), [])

    def test_va_libraries_are_registered_as_dependency_builders(self):
        self.assertIs(build.DEPENDENCY_BUILDERS["libdrm"], build.build_libdrm)
        self.assertIs(build.DEPENDENCY_BUILDERS["libva"], build.build_libva)


if __name__ == "__main__":
    unittest.main()
