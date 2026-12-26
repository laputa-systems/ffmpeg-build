#!/bin/bash
set -euo pipefail

. "$(dirname "$0")/linux-container.sh"

if [ $# -ne 1 ] && { [ $# -ne 3 ] || [ "$2" != --sdk-fixtures ]; }; then
    printf 'usage: %s <linux-musl-archive> [--sdk-fixtures <verified-directory>]\n' "$0" >&2
    exit 2
fi
archive=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
case $archive in
    "$ROOT"/*) relative=${archive#"$ROOT"/} ;;
    *) printf 'error: %s must be inside %s\n' "$archive" "$ROOT" >&2; exit 2 ;;
esac
name=$(basename "$archive")
case $name in
    *-x86_64-unknown-linux-musl.tar.xz) target=x86_64-unknown-linux-musl ;;
    *-aarch64-unknown-linux-musl.tar.xz) target=aarch64-unknown-linux-musl ;;
    *) printf 'error: %s is not a Linux musl archive\n' "$name" >&2; exit 2 ;;
esac
case $name in
    ffmpeg-play-sdk-*|ffmpeg-runtime-*) image=build ;;
    ffmpeg-tools-*|ffmpeg-fixtures-*) image=runtime ;;
    *) printf 'error: unknown profile in %s\n' "$name" >&2; exit 2 ;;
esac
platform=$(docker_platform_for "$target")

if [ $# -eq 3 ]; then
    case $name in
        ffmpeg-play-sdk-*-x86_64-unknown-linux-musl.tar.xz) ;;
        *) printf 'error: SDK fixtures are only accepted for the play-sdk profile\n' >&2; exit 2 ;;
    esac
    fixture_dir=$(cd "$3" && pwd -P)
    if [ "$fixture_dir" != "$ROOT/.work/sdk-ci-fixtures" ]; then
        printf 'error: SDK fixtures must be in the verified CI directory\n' >&2
        exit 2
    fi
    in_container "$platform" "$image" env FFMPEG_CI_SDK_FIXTURES=/work/.work/sdk-ci-fixtures \
        sh bootstrap/buildlib-tasks build.xsh qualify --archive "$relative"
else
    ensure_fixtures "$platform"
    in_container "$platform" "$image" sh bootstrap/buildlib-tasks build.xsh qualify --archive "$relative"
fi
