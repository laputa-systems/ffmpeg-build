#!/bin/bash

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

docker_platform_for() {
    case "$1" in
        x86_64-unknown-linux-musl) printf 'linux/amd64\n' ;;
        aarch64-unknown-linux-musl) printf 'linux/arm64\n' ;;
        *) printf 'error: unsupported Linux target %s\n' "$1" >&2; return 2 ;;
    esac
}

container_image() {
    local platform=$1 stage=$2 tag
    tag="ffmpeg-build-$stage-${platform#linux/}"
    docker build --platform "$platform" --target "$stage" -q -t "$tag" \
        -f "$ROOT/docker/Dockerfile" "$ROOT/docker" >/dev/null || return
    printf '%s\n' "$tag"
}

run_image() {
    local platform=$1 image=$2
    shift 2
    mkdir -p "$ROOT/.work/home" "$ROOT/.work/tmp"
    local common git_mounts=() pull=()
    [[ $image != sha256:* ]] || pull=(--pull=never)
    common=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir) || return
    case "$common" in
        "$ROOT"/*) ;;
        *) git_mounts=(-v "$common:$common:ro") ;;
    esac
    docker run --rm --init --platform "$platform" ${pull[@]+"${pull[@]}"} \
        --user "$(id -u):$(id -g)" \
        -e HOME=/work/.work/home \
        -e TMPDIR=/work/.work/tmp \
        -e GIT_CONFIG_COUNT=1 \
        -e GIT_CONFIG_KEY_0=safe.directory \
        -e GIT_CONFIG_VALUE_0=/work \
        -v "$ROOT:/work" ${git_mounts[@]+"${git_mounts[@]}"} -w /work \
        "$image" "$@"
}

in_container() {
    local platform=$1 stage=$2 image
    shift 2
    image=$(container_image "$platform" "$stage") || return
    run_image "$platform" "$image" "$@"
}

build_linux_profile() {
    local platform=$1 target=$2 profile=$3 image=${4:-}
    if [[ -z $image ]]; then
        image=$(container_image "$platform" build) || return
    fi
    run_image "$platform" "$image" sh -c \
        'sh bootstrap/buildlib-tasks build.xsh build --target "$1" --profile "$2" && sh bootstrap/buildlib-tasks build.xsh audit --target "$1" --profile "$2"' \
        sh "$target" "$profile"
}

ensure_fixtures() {
    local platform=$1 target bindir build_image=${2:-} generator_image=${3:-}
    if (( $# != 1 )); then
        # Only the native SDK producer binds both exact images. Never fall
        # through to mutable tags or an already-generated fixture directory.
        [[ $# == 3 && $platform == linux/amd64 && ! -e $ROOT/.work/fixtures &&
            $build_image =~ ^sha256:[a-f0-9]{64}$ && $generator_image =~ ^sha256:[a-f0-9]{64}$ ]] || return 2
    fi
    [ -s "$ROOT/.work/fixtures/movie-movtext.mp4" ] && return 0
    case "$platform" in
        linux/amd64) target=x86_64-unknown-linux-musl ;;
        linux/arm64) target=aarch64-unknown-linux-musl ;;
        *) printf 'error: unsupported platform %s\n' "$platform" >&2; return 2 ;;
    esac
    build_linux_profile "$platform" "$target" fixtures "$build_image" || return
    if [[ -z $generator_image ]]; then
        generator_image=$(container_image "$platform" fixtures) || return
    fi
    bindir="/work/.work/stage/$target/fixtures/bin"
    run_image "$platform" "$generator_image" sh -c \
        'FIXTURE_FFMPEG="$1/ffmpeg" PATH="$1:$PATH" exec tests/fixtures/gen.sh .work/fixtures' \
        sh "$bindir"
}
