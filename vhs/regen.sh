#!/usr/bin/env bash
set -euo pipefail

case "$#:${1:-}" in
    0:) mode=docker ;;
    1:--local) mode=local ;;
    *) echo 'Usage: vhs/regen.sh [--local]' >&2; exit 2 ;;
esac

repo="$(cd "$(dirname "$0")/.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

if [[ "$mode" == docker ]]; then
    image=noren-nvim-vhs
    docker build --platform linux/amd64 -t "$image" "$repo/vhs"
    docker run --rm --platform linux/amd64 --network none \
        -v "$repo:/repo:ro" -v "$out:/out" -e NOREN_DEMO_REPO=/repo \
        "$image" /repo/vhs/demo.tape
else
    (
        cd "$out"
        export NOREN_DEMO_REPO="$repo" LANG=C.UTF-8 LC_ALL=C.UTF-8
        export HOME="$out/home"
        export XDG_CONFIG_HOME="$HOME/config" XDG_DATA_HOME="$HOME/data"
        export XDG_STATE_HOME="$HOME/state" XDG_CACHE_HOME="$HOME/cache"
        mkdir -p "$HOME"
        cp "$repo/vhs/bashrc" "$HOME/.bashrc"
        vhs "$repo/vhs/demo.tape"
    )
fi

# VHS can exit successfully even if a screen wait timed out.
if ! grep -Fxq 'Enter: command ran' "$out/progress"; then
    printf 'Demo did not reach shell output. Last verified stage: ' >&2
    cat "$out/progress" >&2 || true
    exit 1
fi

if [[ "$mode" == docker ]]; then
    docker run --rm --platform linux/amd64 --network none --entrypoint bash \
        -v "$repo:/repo:ro" -v "$out:/out:ro" "$image" /repo/vhs/verify.sh /out/demo.gif
else
    bash "$repo/vhs/verify.sh" "$out/demo.gif"
fi

mkdir -p "$repo/assets"
cp "$out/demo.gif" "$repo/assets/demo.gif"
