#!/bin/bash
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/../../scripts/linux-container.sh"

cd "$ROOT"
[[ "$(uname -m)" == x86_64 ]]
export LC_ALL=C
case "${1:-}" in
    seed|restore|probe) ;;
    *) echo 'usage: sdk-fixture-cache.sh {seed|restore|probe}' >&2; exit 2 ;;
esac
[[ $# == 1 ]]

probe_media() {
    local file codec
    local probe=.work/stage/x86_64-unknown-linux-musl/fixtures/bin/ffprobe
    for file in video-h264.mp4 video-av1.mp4; do
        codec=${file#video-}
        codec=${codec%.mp4}
        "$probe" -v error -select_streams v:0 -show_entries stream=codec_name,width,height -of json ".work/fixtures/$file" |
            jq -e --arg codec "$codec" '.streams == [{codec_name:$codec,width:640,height:360}]' >/dev/null
    done
    echo 'Verified fixture streams: H.264 and AV1, 640x360.'
}

if [[ $1 == probe ]]; then
    probe_media
    exit 0
fi

# The Dockerfile pins the external images and Gluon archives, but apk resolution
# is mutable. Bind the recipe to both actually resolved package inventories and
# to the manually extracted libva development files (not in the apk database).
image_lock() {
    docker run --rm --network none --platform linux/amd64 "$1" sh -ec '
        set -o pipefail
        sha256sum /lib/apk/db/installed
        if [ "$1" = build ]; then
            headers=$(find /usr/include/va -type f)
            test -n "$headers"
            printf '%s\n' "$headers" | LC_ALL=C sort | xargs sha256sum
            sha256sum /usr/lib/pkgconfig/libva*.pc
        fi
    ' sh "$2"
}

resolve_recipe() {
    local build_lock generator_lock
    build=$(container_image linux/amd64 build)
    generator=$(container_image linux/amd64 fixtures)
    build_lock=$(image_lock "$build" build)
    generator_lock=$(image_lock "$generator" generator)
    key=$(printf '%s\n' x86_64-unknown-linux-musl "$recipe" "$build_lock" "$generator_lock" | sha256sum)
    key=${key%% *}
}

recipe=$(git ls-tree -r -z HEAD -- build.xsh bootstrap/buildlib-tasks bootstrap/buildlib-tasks.lock \
    docker patches scripts sources.lock.json profiles/fixtures.json tests/fixtures/gen.sh \
    .github/scripts/sdk_fixtures.xsh .github/scripts/sdk_fixtures_lib.xsh \
    .github/scripts/sdk-fixture-cache.sh .github/workflows/linux-build.yml | sha256sum)
recipe=${recipe%% *}
# Index by tracked inputs first to avoid pulling a generator image on lookup
# miss. The checked receipt additionally binds both resolved environments.
name="ffmpeg-sdk-fixtures-v1-$recipe"
mkdir -p .work/tmp
scratch=$(mktemp -d .work/tmp/sdk-fixtures.XXXXXXXX)
trap 'rm -rf -- "$scratch"' EXIT

if [[ $1 == seed ]]; then
    if [ "${GITHUB_REF:-}" != refs/heads/main ]; then
        echo 'refusing to seed SDK fixtures outside main' >&2
        exit 1
    fi
    [[ $(git rev-parse HEAD) == "$GITHUB_SHA" && ! -e .work/fixtures && ! -e .work/sdk-fixture-seed ]]
    resolve_recipe
    scripts/linux-fixtures.sh
    mkdir "$scratch/media"
    probe_media
    cp .work/fixtures/video-h264.mp4 .work/fixtures/video-av1.mp4 "$scratch/media/"
    sh bootstrap/buildlib-tasks .github/scripts/sdk_fixtures.xsh seal "$scratch/media" "$key" "$GITHUB_SHA" \
        "$(docker image inspect --format '{{.Id}}' "$build")" \
        "$(docker image inspect --format '{{.Id}}' "$generator")"
    mv -T "$scratch/media" .work/sdk-fixture-seed
    printf 'artifact=%s\n' "$name" >>"$GITHUB_OUTPUT"
    exit 0
fi

# Only a completed, successful push or dispatch of this very workflow on main
# can supply data. Never use artifacts from a PR run or another workflow.
api="repos/$GITHUB_REPOSITORY/actions"
gh api --method GET "$api/artifacts?name=$name&per_page=100" >"$scratch/artifacts.json"
jq -r --arg name "$name" '
    select(.total_count == (.artifacts | length)) |
    [.artifacts[] | select(.name == $name and .expired == false and .size_in_bytes > 0
        and .size_in_bytes <= 4194304
        and (.digest | type == "string" and test("^sha256:[0-9a-f]{64}$"))
        and .workflow_run.repository_id == .workflow_run.head_repository_id)]
    | sort_by(.id) | reverse | .[0:4][]
    | [.id, .workflow_run.id, .workflow_run.head_sha, .digest[7:]] | @tsv
' "$scratch/artifacts.json" >"$scratch/candidates"
while IFS=$'\t' read -r id run commit digest; do
    [[ $id =~ ^[0-9]+$ && $run =~ ^[0-9]+$ && $commit =~ ^[a-f0-9]{40}$ && $digest =~ ^[a-f0-9]{64}$ ]] || exit 1
    if ! gh api --method GET "$api/runs/$run" | jq -e --arg repo "$GITHUB_REPOSITORY" --arg sha "$commit" '
        .repository.full_name == $repo and .head_repository.full_name == $repo
        and .head_sha == $sha and .head_branch == "main" and .path == ".github/workflows/linux-build.yml"
        and (.event == "push" or .event == "workflow_dispatch")
        and .status == "completed" and .conclusion == "success"
    ' >/dev/null; then
        continue
    fi
    resolve_recipe
    (ulimit -f 4096; gh api --method GET "$api/artifacts/$id/zip" >"$scratch/media.zip")
    printf '%s  %s\n' "$digest" "$scratch/media.zip" | sha256sum --check --strict
    sh bootstrap/buildlib-tasks .github/scripts/sdk_fixtures.xsh restore "$scratch/media.zip" "$scratch/media" "$key" "$commit"
    [[ ! -e .work/sdk-ci-fixtures && ! -L .work/sdk-ci-fixtures ]]
    mv -T "$scratch/media" .work/sdk-ci-fixtures
    printf 'Using native SDK media from trusted main run %s at %s.\n' "$run" "$commit"
    exit 0
done <"$scratch/candidates"
echo 'No verified same-recipe SDK fixtures from main; full fixture generation required.' >&2
exit 1
