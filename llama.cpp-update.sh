#!/usr/bin/env bash
set -Eeuo pipefail

SRC_DIR="${HOME}/Projects/ai/llama.cpp"
DEST_ROOT="/var/mnt/data/projects/ai/llama.cpp"
BUILD_DIR="${DEST_ROOT}/build-rocm-7.2.3"
APP_DIR="${HOME}/Apps/llama.cpp"
TOOLBOX_CONTAINER="${TOOLBOX_CONTAINER:-rocm-7.2.3}"
LLAMA_SWAP_SERVICE="${LLAMA_SWAP_SERVICE:-llama-swap.service}"
ALLOW_DIRTY=false
BUILD_RECORD="$APP_DIR/.updater-build"
VULKAN_BUILD_DIR="${DEST_ROOT}/build-vulkan"
VULKAN_APP_DIR="${HOME}/Apps/llama.cpp-vulkan"
VULKAN_CONTAINER="${VULKAN_CONTAINER:-vulkan-build}"
VULKAN_RECORD="$VULKAN_APP_DIR/.updater-build"

info() {
    printf '%s\n' "$*"
}

usage() {
    cat <<'EOF'
Usage: llama.cpp-update.sh [--allow-dirty]

Without arguments, fast-forward a clean master checkout before building.
With --allow-dirty, pull and build master even with local modifications.
EOF
}

case "${1:-}" in
    "") ;;
    --allow-dirty) ALLOW_DIRTY=true ;;
    -h|--help)
        usage
        exit 0
        ;;
    *)
        printf 'error: unknown argument: %s\n' "$1" >&2
        usage >&2
        exit 2
        ;;
esac

if (( $# > 1 )); then
    printf 'error: expected at most one argument\n' >&2
    usage >&2
    exit 2
fi

require_dir() {
    if [[ ! -d "$1" ]]; then
        printf 'error: required directory does not exist: %s\n' "$1" >&2
        exit 1
    fi
}

require_dir "$SRC_DIR"
require_dir "$DEST_ROOT"
require_dir "$APP_DIR"

resolved_dest="$(readlink -f "$DEST_ROOT")"
if [[ "$resolved_dest" != "/var/mnt/data/projects/ai/llama.cpp" ]]; then
    printf 'error: destination resolved unexpectedly: %s\n' "$resolved_dest" >&2
    exit 1
fi

resolved_app="$(readlink -f "$APP_DIR")"
if [[ "$resolved_app" != "$(readlink -f "${HOME}/Apps/llama.cpp")" ]]; then
    printf 'error: app install directory resolved unexpectedly: %s\n' "$resolved_app" >&2
    exit 1
fi

if ! git -C "$SRC_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    printf 'error: source is not a git checkout: %s\n' "$SRC_DIR" >&2
    exit 1
fi

branch="$(git -C "$SRC_DIR" branch --show-current || true)"
old_rev="$(git -C "$SRC_DIR" rev-parse HEAD)"

info "source: origin/master ($SRC_DIR)"
info "destination: $APP_DIR"
info "current source revision: $old_rev"

if [[ "$branch" != "master" ]]; then
    printf "error: source branch is '%s'; expected 'master'\n" \
        "${branch:-detached HEAD}" >&2
    exit 1
fi

if [[ "$ALLOW_DIRTY" == true ]]; then
    info "local source modifications allowed; pull will proceed if Git can preserve them"
else
    if ! git -C "$SRC_DIR" diff --quiet ||
        ! git -C "$SRC_DIR" diff --cached --quiet; then
        printf 'error: source checkout has modified tracked files; refusing to pull\n' >&2
        exit 1
    fi
fi

info "pulling latest llama.cpp master"
git -C "$SRC_DIR" pull --ff-only origin master
new_rev="$(git -C "$SRC_DIR" rev-parse HEAD)"

if [[ "$old_rev" == "$new_rev" ]]; then
    info "source is already up to date: $new_rev"
else
    info "source updated: $old_rev -> $new_rev"
fi

# Compare the installed build, not just HEAD before/after pull: a previous
# build may have failed after Git already advanced the source checkout.
build_key="$new_rev $TOOLBOX_CONTAINER $BUILD_DIR"
vulkan_key="$new_rev $VULKAN_CONTAINER $VULKAN_BUILD_DIR"
rocm_current=false
vulkan_current=false
if [[ "$ALLOW_DIRTY" == false && -f "$BUILD_RECORD" &&
      "$(<"$BUILD_RECORD")" == "$build_key" && -x "$APP_DIR/llama-server" ]]; then
    rocm_current=true
fi
if [[ "$ALLOW_DIRTY" == false && -f "$VULKAN_RECORD" &&
      "$(<"$VULKAN_RECORD")" == "$vulkan_key" && -x "$VULKAN_APP_DIR/llama-server" ]]; then
    vulkan_current=true
fi
if [[ "$rocm_current" == true && "$vulkan_current" == true ]]; then
    toolbox run -c "$TOOLBOX_CONTAINER" "$APP_DIR/llama-server" --version
    toolbox run -c "$VULKAN_CONTAINER" "$VULKAN_APP_DIR/llama-server" --version
    info "installed ROCm and Vulkan llama.cpp builds are already up to date; skipping build and restart"
    exit 0
fi

if [[ "$rocm_current" == true ]]; then
    info "ROCm build is already up to date; skipping it"
else

# Invalidate before attempting an install, including explicit dirty builds.
rm -f "$BUILD_RECORD"
info "building llama.cpp from $SRC_DIR"
info "build output root: $BUILD_DIR"
info "toolbox container: $TOOLBOX_CONTAINER"

mkdir -p "$BUILD_DIR"

toolbox run -c "$TOOLBOX_CONTAINER" \
    env SRC_DIR="$SRC_DIR" BUILD_DIR="$BUILD_DIR" \
    bash -lc '
        set -Eeuo pipefail
        cd "$SRC_DIR"
        export HIPCXX="$(hipconfig -l)/clang"
        export HIP_PATH="$(hipconfig -R)"
        cmake --fresh -S "$SRC_DIR" -B "$BUILD_DIR" \
            -DGGML_HIP=ON \
            -DCMAKE_BUILD_TYPE=Release \
            -DBUILD_SHARED_LIBS=ON
        cmake --build "$BUILD_DIR" --config Release --parallel "$(nproc)"
    '

info "built llama-server:"
toolbox run -c "$TOOLBOX_CONTAINER" "$BUILD_DIR/bin/llama-server" --version

if [[ ! -x "$BUILD_DIR/bin/llama-server" ]]; then
    printf 'error: expected built llama-server missing: %s\n' "$BUILD_DIR/bin/llama-server" >&2
    exit 1
fi

info "syncing build output into $APP_DIR for llama-swap"
# This app directory is a generated flat copy of build/bin. Keep updater
# scripts outside it so --delete can remove stale binaries and libraries.
rsync -a --delete "$BUILD_DIR/bin/" "$APP_DIR/"

info "installed llama-server:"
toolbox run -c "$TOOLBOX_CONTAINER" "$APP_DIR/llama-server" --version

if [[ "$ALLOW_DIRTY" == false ]]; then
    printf '%s\n' "$build_key" > "$BUILD_RECORD"
fi
fi  # end ROCm build

# Vulkan (RADV) build of the same commit, served by llama-swap routes that
# use ~/Apps/llama.cpp-vulkan. Built in its own toolbox with the Vulkan SDK.
if [[ "$vulkan_current" == true ]]; then
    info "Vulkan build is already up to date; skipping it"
elif ! toolbox list -c 2>/dev/null | awk 'NR>1 {print $2}' | grep -qx "$VULKAN_CONTAINER"; then
    printf 'warning: toolbox %s not found; Vulkan build skipped and may now lag ROCm\n' "$VULKAN_CONTAINER" >&2
else
    rm -f "$VULKAN_RECORD"
    info "building Vulkan llama.cpp in toolbox $VULKAN_CONTAINER -> $VULKAN_BUILD_DIR"
    mkdir -p "$VULKAN_BUILD_DIR" "$VULKAN_APP_DIR"
    toolbox run -c "$VULKAN_CONTAINER" \
        env SRC_DIR="$SRC_DIR" BUILD_DIR="$VULKAN_BUILD_DIR" \
        bash -lc '
            set -Eeuo pipefail
            cmake --fresh -S "$SRC_DIR" -B "$BUILD_DIR" -G Ninja \
                -DGGML_VULKAN=ON \
                -DCMAKE_BUILD_TYPE=Release \
                -DBUILD_SHARED_LIBS=ON
            cmake --build "$BUILD_DIR" --config Release --parallel "$(nproc)"
        '
    if [[ ! -x "$VULKAN_BUILD_DIR/bin/llama-server" ]]; then
        printf 'error: expected built Vulkan llama-server missing: %s\n' "$VULKAN_BUILD_DIR/bin/llama-server" >&2
        exit 1
    fi
    info "syncing Vulkan build output into $VULKAN_APP_DIR"
    rsync -a --delete "$VULKAN_BUILD_DIR/bin/" "$VULKAN_APP_DIR/"
    info "installed Vulkan llama-server:"
    toolbox run -c "$VULKAN_CONTAINER" "$VULKAN_APP_DIR/llama-server" --version
    if [[ "$ALLOW_DIRTY" == false ]]; then
        printf '%s\n' "$vulkan_key" > "$VULKAN_RECORD"
    fi
fi

info "restarting $LLAMA_SWAP_SERVICE"
systemctl --user restart "$LLAMA_SWAP_SERVICE"
systemctl --user is-active --quiet "$LLAMA_SWAP_SERVICE"
info "done"
