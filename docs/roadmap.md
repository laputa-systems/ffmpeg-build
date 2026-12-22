# Roadmap

This is the single plan for this repository: all current and future work, and the handoff for resuming it. Campaigns are sections below, and their items interleave in **Sequence**. "Resume the roadmap" means continue from **Status**.

## Status

**Owner decision, 2026-12-16: demand-driven maintenance.** Maintain the qualified FFmpeg distribution, security updates and reproducibility for Play, usr and named Toolbox workloads. No standalone throughput, size or profile research campaign without a demonstrated consumer need. The fleet OpenSSL replacement objective remains an explicit exception to this investment boundary.

- **State:** idle; no campaign or slice is in progress.
- **Last accepted:** extraction S0–S12; producer release `20261104`, Player `v0.42.1`, and the `usr` FFmpeg pair were recorded as accepted. The plan did not identify a last accepted integration revision or green status.
- **Parked branches:** none recorded.
- **Next slice:** none planned; see Later for open work.
- **Resume:** say “resume the roadmap” or “resume the campaign”.

## Sequence

No slices are ready.

## Later

- FFB-10: Pin libzimg and add `zscale`/`tonemap` for toolbox's HDR encode path; FFB-6 (closed) delivered the null muxer, audio analysis filters and `libx265`; see [the tickets](../TODO.md).
- FFB-2: Evaluate a Chromium-compatible shared FFmpeg profile; see [the ticket](../TODO.md).
- FFB-3: Establish representative shipped media throughput baselines; see [the ticket](../TODO.md).
- FFB-4: Establish repeatable native profile build-cost baselines; see [the ticket](../TODO.md) and [baseline evidence](baseline.md).
- FFB-5: Measure shipped artifact sizes and startup; see [the ticket](../TODO.md).
- Qualify Apple VideoToolbox with `encode archive-720p-cq52 <disposable fixture>` and confirm HEVC `hvc1` and AAC output; encoder availability alone does not prove hardware execution. No ticket recorded.
- Qualify provisioning on a disposable Alpine edge host with `doas env INSTALL_MODE=server sh usr/host/alpine/install.sh` and `doas sh usr/host/alpine/verify.sh`; container tests do not prove host provisioning. No ticket recorded.
- Qualify real GPU VA-API decode with `tests/run.sh linux-vaapi` in `play`, a `/dev/dri/renderD*` node, and a VA driver; SDK linkage audit alone does not prove hardware decode. No ticket recorded.
- Run Player's GUI, audio, and visual checks on the owner's machine with `scripts/manual-checklist.sh` in `play` (`--fixture-dir .work/fixtures --release`). No ticket recorded.
- Verify whether the previously recorded local `usr` FFmpeg-pair commits still need to be pushed; the extraction status recorded that as an owner action. No ticket recorded.
- The buildlib bootstrap follows the pinned XSH entry and lock in `bootstrap/`; the former Python bootstrap and mutation-selector follow-up were removed with the XSH port. No ticket recorded.
