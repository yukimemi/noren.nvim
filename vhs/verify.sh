#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
gif="${1:-$repo/assets/demo.gif}"

case "$(head -c 6 "$gif")" in
    GIF87a|GIF89a) ;;
    *) printf 'Invalid GIF header: %s\n' "$gif" >&2; exit 1 ;;
esac

# Match the tape's canvas and decode every frame, rejecting repeated stills.
size=$(ffprobe -v error -f gif -select_streams v:0 -show_entries stream=width,height \
    -of csv=p=0:s=x "$gif" | tr -d '\r')
counts=$(ffmpeg -v error -xerror -f gif -i "$gif" -f framemd5 - \
    | awk -F, '/^[0-9]+,/ { frames++; if (!seen[$NF]++) distinct++ } END { print frames+0, distinct+0 }')
read -r frames distinct <<< "$counts"
if [[ "$size" != 760x340 ]] || (( frames < 2 || distinct < 2 )); then
    printf 'Unexpected GIF: %s, %s frames (%s distinct)\n' "$size" "$frames" "$distinct" >&2
    exit 1
fi
if ! grep -Eq '^!\[[^]]*[^][:space:]][^]]*\]\(assets/demo\.gif\)' "$repo/README.md"; then
    echo 'README.md must embed assets/demo.gif with nonempty alt text' >&2
    exit 1
fi
printf 'Verified %s: %s, %s frames (%s distinct)\n' "$gif" "$size" "$frames" "$distinct"
