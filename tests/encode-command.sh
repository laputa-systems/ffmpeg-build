#!/bin/bash
set -uo pipefail

usage() {
    printf 'usage: %s <tools-prefix> [fixture-dir]\n' "$0" >&2
    exit 2
}

[ $# -ge 1 ] && [ $# -le 2 ] || usage
[ "$(uname -s)" = Darwin ] || {
    printf 'error: encode uses VideoToolbox and AudioToolbox and runs only on macOS\n' >&2
    exit 1
}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/tests/media.sh"
prefix=$(cd "$1" && pwd)
fixtures=$(cd "${2:-$ROOT/.work/fixtures}" && pwd)
ffmpeg=$prefix/bin/ffmpeg
ffprobe=$prefix/bin/ffprobe
work=$ROOT/.work/tmp/encode-command
rm -rf "$work"
mkdir -p "$work"
export TMPDIR=$ROOT/.work/tmp

passed=0
failed=0
check() {
    local name=$1
    shift
    if "$@" >"$work/last.log" 2>&1; then
        printf 'PASS encode: %s\n' "$name"
        passed=$((passed + 1))
    else
        printf 'FAIL encode: %s\n' "$name"
        tail -5 "$work/last.log" | sed 's/^/    /'
        failed=$((failed + 1))
    fi
}

has_encoder() {
    "$ffmpeg" -hide_banner -encoders | awk -v want="$1" '$2 == want { found = 1 } END { exit !found }'
}

archive_hevc_encode() {
    local src=$1 output=$2 cap=$3
    "$ffmpeg" -nostdin -hide_banner -loglevel error -i "$src" \
        -map "0:V:0" -map "0:a:0" -map "0:s?" \
        -c:v hevc_videotoolbox \
        -pix_fmt yuv420p \
        -colorspace bt709 \
        -color_primaries bt709 \
        -color_trc bt709 \
        -q:v 52 \
        -tag:v hvc1 \
        -vf "scale='if(gt(iw,ih),-2,min(iw,$cap))':'if(gt(iw,ih),min(ih,$cap),-2)'" \
        -fps_mode passthrough \
        -c:a aac_at \
        -ac 2 \
        -b:a 128k \
        -c:s mov_text \
        -map_metadata -1 \
        -map_chapters -1 \
        -movflags +faststart \
        "$output"
}

expect_output() {
    local rows
    rows=$("$ffprobe" -v error -show_entries stream=codec_name,codec_type,codec_tag_string -of csv=p=0 "$1") || return
    if [ "$2" = yes ]; then
        expect_rows "$rows" hevc,video,hvc1 aac,audio,mp4a mov_text,subtitle,tx3g
    else
        expect_rows "$rows" hevc,video,hvc1 aac,audio,mp4a
    fi
}

for encoder in hevc_videotoolbox aac_at mov_text; do
    check "encoder $encoder available" has_encoder "$encoder"
done

for input in movie-srt.mkv movie-ass.mkv movie-movtext.mp4 legacy.mp4 legacy.webm legacy.avi legacy.wmv; do
    subtitles=no
    case $input in movie-*) subtitles=yes ;; esac
    output="$work/${input%.*}-encoded-archive-720p-cq52.mp4"
    check "archive-720p-cq52 $input" archive_hevc_encode "$fixtures/$input" "$output" 720
    check "$input output is hvc1 HEVC + AAC$([ $subtitles = yes ] && printf ' + mov_text')" expect_output "$output" "$subtitles"
    check "$input output has faststart" expect_faststart "$output"
done

printf 'TOTAL %d passed, %d failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
