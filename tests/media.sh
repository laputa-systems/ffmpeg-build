# shellcheck shell=bash
# Checks on media files for the workflow tests, which run in images without Python.

expect_rows() {
    local rows=$1 want missing=0
    shift
    for want in "$@"; do
        printf '%s\n' "$rows" | grep -Fqx -- "$want" || {
            printf 'missing %s\n' "$want"
            missing=1
        }
    done
    [ "$missing" -eq 0 ] || { printf 'found:\n%s\n' "$rows"; return 1; }
}

bytes_at() {
    od -An -v -tu1 -j "$2" -N "$3" "$1" | tr -s ' \n' ' '
}

expect_faststart() {
    local file=$1 length offset=0 size header order=' '
    length=$(wc -c <"$file") || return
    while [ $((offset + 8)) -le "$length" ]; do
        header=$(bytes_at "$file" "$offset" 16) || return
        set -- $header
        size=$((($1 << 24) + ($2 << 16) + ($3 << 8) + $4))
        case "$5 $6 $7 $8" in
            '109 111 111 118') order="$order"'moov ' ;;
            '109 100 97 116') order="$order"'mdat ' ;;
        esac
        [ "$size" -ne 0 ] || break
        if [ "$size" -eq 1 ]; then
            size=$((($9 << 56) + (${10} << 48) + (${11} << 40) + (${12} << 32) + (${13} << 24) + (${14} << 16) + (${15} << 8) + ${16}))
        fi
        [ "$size" -ge 8 ] || { printf 'bad box size %s at offset %s\n' "$size" "$offset"; return 1; }
        offset=$((offset + size))
    done
    case $order in
        ' moov '*' mdat '* | ' moov mdat '*) return 0 ;;
    esac
    printf 'moov does not precede mdat:%s\n' "$order"
    return 1
}
