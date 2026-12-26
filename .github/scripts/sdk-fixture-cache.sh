#!/bin/bash
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/../../scripts/linux-container.sh"

cd "$ROOT"
[[ "$(uname -m)" == x86_64 ]]
export LC_ALL=C
case "${1:-}" in
    seed|restore|probe|prove) ;;
    *) echo 'usage: sdk-fixture-cache.sh {seed|restore|probe|prove}' >&2; exit 2 ;;
esac
[[ $# == 1 ]]

probe_media() {
    local file codec directory=$1
    local probe=.work/stage/x86_64-unknown-linux-musl/fixtures/bin/ffprobe
    for file in video-h264.mp4 video-av1.mp4; do
        codec=${file#video-}
        codec=${codec%.mp4}
        "$probe" -v error -select_streams v:0 -show_entries stream=codec_name,width,height -of json "$directory/$file" |
            jq -e --arg codec "$codec" '.streams == [{codec_name:$codec,width:640,height:360}]' >/dev/null || return
    done
    echo 'Verified fixture streams: H.264 and AV1, 640x360.'
}

# The Dockerfile pins the external images and Gluon archives, but apk resolution
# is mutable. Bind the recipe to both actually resolved package inventories and
# to the manually extracted libva development files (not in the apk database).
image_lock() {
    docker run --rm --network none --pull=never --platform linux/amd64 "$1" sh -ec '
        set -o pipefail
        sha256sum /lib/apk/db/installed
        if [ "$1" = build ]; then
            headers=$(find /usr/include/va -type f)
            test -n "$headers"
            printf "%s\n" "$headers" | LC_ALL=C sort | xargs sha256sum
            sha256sum /usr/lib/pkgconfig/libva*.pc
        fi
    ' sh "$2"
}

capture_environment() {
    local build_lock generator_lock
    build_id=$(docker image inspect --format '{{.Id}}' "$build") || return
    generator_id=$(docker image inspect --format '{{.Id}}' "$generator") || return
    [[ $build_id =~ ^sha256:[a-f0-9]{64}$ && $generator_id =~ ^sha256:[a-f0-9]{64}$ ]] || return
    build_lock=$(image_lock "$build_id" build) || return
    generator_lock=$(image_lock "$generator_id" generator) || return
    key=$(printf '%s\n' x86_64-unknown-linux-musl "$recipe" "$build_lock" "$generator_lock" | sha256sum) || return
    key=${key%% *}
    printf 'SDK fixture environment: %s (build %s, generator %s).\n' "$key" "$build_id" "$generator_id"
}

resolve_recipe() {
    build=$(container_image linux/amd64 build) || return
    generator=$(container_image linux/amd64 fixtures) || return
    capture_environment
}

produce_media() {
    local directory=$1 expected
    resolve_recipe || return
    expected="$key:$build_id:$generator_id"

    # Re-running Docker builds can retag otherwise equivalent images. Run
    # both existing phases on the exact local IDs we fingerprinted instead.
    build=$build_id
    generator=$generator_id
    ensure_fixtures linux/amd64 "$build" "$generator" || return
    capture_environment || return
    if [[ "$key:$build_id:$generator_id" != "$expected" ]]; then
        echo 'SDK fixture builder or generator changed during production; refusing to publish.' >&2
        return 1
    fi
    mkdir "$directory" || return
    cp .work/fixtures/video-h264.mp4 .work/fixtures/video-av1.mp4 "$directory/" || return
    probe_media "$directory"
}

recipe_digest() {
    local digest
    digest=$(git ls-tree -r -z "$1" -- build.xsh bootstrap/buildlib-tasks bootstrap/buildlib-tasks.lock \
        docker patches scripts sources.lock.json profiles/fixtures.json tests/fixtures/gen.sh \
        .github/scripts/sdk_fixtures.xsh .github/scripts/sdk_fixtures_lib.xsh \
        .github/scripts/sdk-fixture-cache.sh .github/workflows/linux-build.yml | sha256sum) || return
    printf '%s\n' "${digest%% *}"
}

recipe=$(recipe_digest HEAD)
if [[ $1 == probe ]]; then
    probe_media .work/fixtures
    # Inspect the images the ordinary cold path just used, without a new build.
    build=ffmpeg-build-build-amd64
    generator=ffmpeg-build-fixtures-amd64
    capture_environment || echo 'No comparable SDK fixture environment recorded for this cold run.'
    exit 0
fi

# Index by tracked inputs first to avoid pulling a generator image on lookup
# miss. The checked receipt additionally binds both resolved environments.
name="ffmpeg-sdk-fixtures-v1-$recipe"
mkdir -p .work/tmp
scratch=$(mktemp -d .work/tmp/sdk-fixtures.XXXXXXXX)
trap 'rm -rf -- "$scratch"' EXIT

if [[ $1 == prove ]]; then
    [[ ${GITHUB_EVENT_NAME:-} == pull_request ]]
    produce_media "$scratch/media"
    echo 'Verified the native media producer without publishing a seed.'
    exit 0
fi

if [[ $1 == seed ]]; then
    if [ "${GITHUB_REF:-}" != refs/heads/main ]; then
        echo 'refusing to seed SDK fixtures outside main' >&2
        exit 1
    fi
    [[ $(git rev-parse HEAD) == "$GITHUB_SHA" && ! -e .work/fixtures && ! -e .work/sdk-fixture-seed ]]
    if timeout 180s bash "$ROOT/.github/scripts/sdk-fixture-cache.sh" restore; then
        echo 'The existing verified main seed remains valid; not rebuilding or extending its retention.'
        exit 0
    fi
    produce_media "$scratch/media"
    sh bootstrap/buildlib-tasks .github/scripts/sdk_fixtures.xsh seal "$scratch/media" "$key" "$GITHUB_SHA" \
        "$build_id" "$generator_id"
    mv -T "$scratch/media" .work/sdk-fixture-seed
    printf 'artifact=%s\n' "$name" >>"$GITHUB_OUTPUT"
    exit 0
fi

# Only a completed, successful push or dispatch of this very workflow on main
# can supply data. Never use artifacts from a PR run or another workflow.
[[ $GITHUB_REPOSITORY =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$ ]]
repo_api="repos/$GITHUB_REPOSITORY"
api="$repo_api/actions"
on_main_history() {
    gh api --method GET "$repo_api/compare/$1...main?per_page=1" | jq -e --arg sha "$1" '
        .merge_base_commit.sha == $sha and (.status == "identical" or .status == "ahead")
    ' >/dev/null
}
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
    on_main_history "$commit" || continue
    if ! git cat-file -e "$commit^{commit}" 2>/dev/null; then
        git fetch --no-tags --depth=1 --filter=blob:none "https://github.com/$GITHUB_REPOSITORY.git" "$commit" || continue
    fi
    producer_recipe=$(recipe_digest "$commit") || continue
    [[ $producer_recipe == "$recipe" ]] || continue
    resolve_recipe
    (ulimit -f 4096; gh api --method GET "$api/artifacts/$id/zip" >"$scratch/media.zip")
    printf '%s  %s\n' "$digest" "$scratch/media.zip" | sha256sum --check --strict
    sh bootstrap/buildlib-tasks .github/scripts/sdk_fixtures.xsh restore "$scratch/media.zip" "$scratch/media" "$key" "$commit"
    on_main_history "$commit"
    [[ ! -e .work/sdk-ci-fixtures && ! -L .work/sdk-ci-fixtures ]]
    mv -T "$scratch/media" .work/sdk-ci-fixtures
    printf 'Using native SDK media from trusted main run %s at %s.\n' "$run" "$commit"
    exit 0
done <"$scratch/candidates"
echo 'No verified same-recipe SDK fixtures from main; full fixture generation required.' >&2
exit 1
