#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
image=noren-nvim-vhs

docker build --platform linux/amd64 -t "$image" "$repo/vhs"
docker run --rm --platform linux/amd64 --network none \
    -v "$repo:/repo:ro" -v "$out:/out" "$image" /repo/vhs/demo.tape

# VHS can exit successfully even if a screen wait timed out.
if ! grep -Fxq 'Enter: command ran' "$out/progress"; then
    printf 'Demo did not reach shell output. Last verified stage: ' >&2
    cat "$out/progress" >&2 || true
    exit 1
fi

# Decode every frame as GIF and reject static images, including repeated stills.
counts=$(docker run --rm --platform linux/amd64 --network none --entrypoint ffmpeg \
    -v "$out:/out:ro" "$image" -v error -xerror -f gif -i /out/demo.gif -f framemd5 - \
    | awk -F, '/^[0-9]+,/ { frames++; if (!seen[$NF]++) distinct++ } END { print frames+0, distinct+0 }')
read -r frames distinct <<< "$counts"
if (( distinct < 2 )); then
    printf 'Expected an animated GIF; decoded %s frames (%s distinct)\n' "$frames" "$distinct" >&2
    exit 1
fi
cp "$out/demo.gif" "$repo/assets/demo.gif"
printf 'Verified assets/demo.gif: %s frames (%s distinct)\n' "$frames" "$distinct"
