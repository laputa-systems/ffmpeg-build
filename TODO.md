Prefix: FFB
Next: 15

### FFB-2 · P3 · Releases cannot serve as Chromium's system FFmpeg, so the Hydrogen browser compiles its own

- **Area:** Profiles / Consumers
- **Where:** profiles/runtime.json; profiles/play-sdk.json; sources.lock.json (FFmpeg 9.0.2); laputa-systems/chromium-build config/inputs.lock (Chromium 156.0.8078.79, DEPS ffmpeg_revision 9db86ce5b5b454dfc96c435f9f0723012980c37f, chromium/third_party/ffmpeg reporting FFMPEG_VERSION git-2026-08-25-e5441fe421); chromium-build scripts/prepare-source.py (desktop line forces the bundled FFmpeg)
- **Problem:** chromium-build's Hydrogen desktop browser (ungoogled Chromium 156, musl, arm64 and amd64) compiles Chromium's bundled third_party/ffmpeg into the browser because no available system FFmpeg is new enough. Chromium tracks FFmpeg's development branch: 156's media/filters/ffmpeg_demuxer.cc needs AV_CODEC_ID_ITUT_T35, AV_STREAM_GROUP_PARAMS_TREF and AVDynamicHDRSmpte2094App5. The 9.0.2 runtime release has the last two but not AV_CODEC_ID_ITUT_T35, and Alpine's FFmpeg has none. So the browser carries a second FFmpeg with its own codec configuration and security-update cadence, separate from the one play and usr use.
- **Recommendation:** Add a Chromium-facing profile (or extend runtime) that tracks the FFmpeg revision a pinned Chromium release names in DEPS (chromium/third_party/ffmpeg), built shared for aarch64- and x86_64-unknown-linux-musl with the headers and pkg-config files Chromium's use_system_ffmpeg build reads, and limited to the decoders, demuxers and parsers Chromium's Chrome branding enables (media/ffmpeg/ffmpeg_common.cc and third_party/ffmpeg/chromium/config/Chrome/linux). Prove it by building chromium-build's chromium-wayland-release profile with system FFmpeg against the release, and record the codec list difference from Chromium's bundled config. chromium-build would then switch its desktop line to system FFmpeg and ship the libav*/libsw* closure in its runtime.
- **Fix with:** none
- **Effort:** L

### FFB-3 · P3 · Measure shipped media throughput

- **Area:** Runtime performance
- **Where:** tests/tools-workflows.sh:187; tests/encode-command.sh:45; tests/qualify-runtime.sh:78
- **Problem:** Unproven: qualification checks output but has no representative timed decode or encode workload, so a user-visible playback or transcoding slowdown could ship unseen. There is no paired baseline, resource attribution, or host-validity record.
- **Recommendation:** Establish target-specific shipped-profile decode and encode workloads with pinned media, completed-work and correctness checks, paired baselines, and separate CPU and memory attribution.
- **Fix with:** bench-pyramid
- **Effort:** L

### FFB-4 · P3 · Measure profile build cost

- **Area:** Build performance
- **Where:** docs/baseline.md; Makefile:30
- **Problem:** Historical profile build timings were taken on a busy host and include emulation for Linux; they do not establish repeatable native build time, CPU, memory or I/O baselines per target.
- **Recommendation:** Define repeatable clean and warm profile builds with input and host identity, completed artifacts, paired comparisons and separate process-tree resource attribution.
- **Fix with:** bench-pyramid
- **Effort:** M

### FFB-5 · P3 · Track shipped artifact size and startup

- **Area:** Artifact performance
- **Where:** docs/baseline.md:37; Makefile:36; tests/tools-workflows.sh:108
- **Problem:** The historical size figures describe Player, not current producer archives; qualification checks program version but does not measure shipped binary startup. Changes to size or startup have no producer baseline or regression check.
- **Recommendation:** Measure profile archive and installed sizes and target-specific ffmpeg and ffprobe startup against comparable artifacts; record the inputs and distinguish cold and warm startup.
- **Fix with:** bench-pyramid
- **Effort:** M

### FFB-10 · P3 · tools lacks zscale and tonemap for toolbox's HDR encode path

- **Area:** Profiles / Consumers
- **Where:** profiles/tools.json; profiles/runtime.json; docker/Dockerfile
- **Problem:** joshuarli/toolbox `movies encode --hdr-policy tonemap` (src/tool/movies/encode.py:346-350) runs a zscale+tonemap filter graph. The installed tools ffmpeg 9.0.2 has neither filter: `ffmpeg -h filter=zscale` and `-h filter=tonemap` are absent, so that toolbox workflow fails on this host. FFB-6 delivered the null muxer, the analysis filters and libx265, but zscale is FFmpeg's libzimg wrapper and there is no pinned zimg source in sources.lock.json. The upstream GitHub source archive for zimg release-3.0.6 contains autogen.sh and configure.ac but no generated configure, and neither the pinned Alpine build image nor the host installs autoconf, automake or libtool; this macOS host has none of them either. Adding the source therefore needs a build-image and host-setup change as well as a new lock pin.
- **Recommendation:** Pin a zimg source by URL and SHA-256 in sources.lock.json, add a static autotools builder and license notice, and add autoconf/automake/libtool to docker/Dockerfile and the host setup. Then add zscale and tonemap to tools and runtime, exercise the exact toolbox HDR graph in tests/tools-workflows.sh, and record the components in docs/tools-profile.md. Accept: `ffmpeg -h filter=zscale` and `-h filter=tonemap` succeed on the installed tools pair and the HDR encode workflow passes with only that ffmpeg on PATH.
- **Fix with:** reference-parity
- **Effort:** M

### FFB-11 · P3 · Terminal version output omits the owned maintainer footer

- **Area:** Owned-tool CLI
- **Where:** `patches/ffmpeg-owned-help.patch`; `tests/owned-help.sh`; `8a1c188ac09b`; https://github.com/joshuarli/usr/blob/d90ae42ca55055ff4a665b861168ac77ee87feb9/dotfiles/base/.agents/standards/design-cli.md#owned-tools
- **Problem:** The provenance-verified macOS installation returned success for `ffmpeg -version`, `ffprobe -version` with stdout on a pseudoterminal. Its version response lacked the exact owned maintainer line. The redirected response also had no footer. Terminal version output is a support discovery path.
- **Recommendation:** Implement both `--version` and the `version` subcommand. Show the same maintainer footer once in both terminal responses. Preserve the existing redirected and structured version formats. Keep `-v` as an alias only where it already means version, and preserve verbose or other meanings elsewhere. Test both required forms on a PTY and under capture.
- **Fix with:** none
- **Effort:** S

### FFB-12 · P3 · tools cannot encode GIF

- **Area:** Profiles / Consumers
- **Where:** profiles/tools.json; profiles/runtime.json; docs/tools-profile.md (component table); tests/tools-workflows.sh
- **Problem:** The usr-installed tools ffmpeg (release-8a1c188ac09b1bdd662386321f25a9f6120229a9, FFmpeg 9.0.2, `which.py ffmpeg --json` status owned) has no GIF support: `ffmpeg -hide_banner -h encoder=gif` prints "no encoders for it are available", `-h muxer=gif` prints "Unknown format 'gif'", and `-h filter=palettegen` / `-h filter=paletteuse` print "Unknown filter". A palette-based GIF encode fails with "Unrecognized option 'gifflags'" only because the encoder is absent. A wrapper that downloads a video with yt-dlp and encodes a lean GIF (palettegen/paletteuse, hqdn3d denoise) therefore falls back to Homebrew's full ffmpeg. FFB-6, which first recorded this on 2026-12-03 (ffmpeg-build PR #95), closed with the toolbox components only.
- **Recommendation:** Add the gif encoder and muxer and the palettegen and paletteuse filters (all internal, LGPL) to tools, exercise a two-pass palette encode in tests/tools-workflows.sh, and record the components in docs/tools-profile.md. Accept: `ffmpeg -h encoder=gif`, `-h muxer=gif`, `-h filter=palettegen` and `-h filter=paletteuse` succeed on the installed tools pair, and it encodes an animated GIF from an mp4 with the two-pass palette filter graph.
- **Fix with:** reference-parity
- **Effort:** S

### FFB-13 · P3 · No pull request check builds x86_64 Linux

- **Area:** CI
- **Where:** .github/workflows/; branch `fix/dav1d-nasm-linux` (`linux-build.yml`, written for the retired `build.py`)
- **Problem:** Only a release builds x86_64 Linux. dav1d's NASM generator, libdrm's options and the SDK's library paths each broke there with an earlier gluon while the pull request checks stayed green. The build image now pins a gluon release with all three fixes, and every x86_64 profile builds and passes `make verify` locally.
- **Recommendation:** Add the parked workflow with `make build verify TARGET=x86_64-unknown-linux-musl PROFILES=play-sdk` and the current input paths.
- **Acceptance:** The workflow passes on a pull request that changes `docker/Dockerfile`.
- **Fix with:** none
- **Effort:** S

### FFB-14 · P3 · The runtime cannot encode raw RGB frames as H.264 with fades

- **Area:** Profiles / Consumers
- **Where:** profiles/tools.json, profiles/runtime.json, sources.lock.json, Linux owned-tools image
- **Problem:** A fleet film export pipes raw RGB24 frames through fade filters and encodes H.264 with libx264 plus AAC into MP4. The runtime at 2abd44b lacks the rawvideo demuxer and decoder, the fade filter and libx264. Its H.264 decoder and libx265 encoder cannot provide this output. The fixtures binary is restricted to test data.
- **Recommendation:** Qualify the missing components in tools and its runtime union, reusing the pinned x264 source under the GPL profile. Keep play-sdk unchanged. Refresh the owned-tools image under separate publication authority.
- **Acceptance:** On both Linux architectures, pipe synthetic RGB24 frames through fade-in and fade-out with a WAV track. Verify H.264 video, AAC audio and readable MP4 output with the packaged tools and then the pinned runtime image. Check the profile, license and linkage gates before retiring the consumer exception.
- **Fix with:** reference-parity
- **Effort:** M
