#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$script_dir"

registry="${REGISTRY:-localhost:5000}"
while [[ "$registry" == */ ]]; do
    registry="${registry%/}"
done
image_name="${IMAGE_NAME:-docker-video-duplicate-finder}"
platform="${PLATFORM:-linux/amd64}"
builder="${BUILDX_BUILDER:-unraid}"
push_image="${PUSH_IMAGE:-1}"
promote_latest="${PROMOTE_LATEST:-$push_image}"
# Every registry push includes latest; PROMOTE_LATEST only controls local tags.
if [[ "$push_image" == 1 ]]; then
    promote_latest=1
fi
require_clean="${REQUIRE_CLEAN:-0}"
allow_dirty_latest="${ALLOW_DIRTY_LATEST:-0}"
allow_tag_overwrite="${ALLOW_TAG_OVERWRITE:-0}"
pull_base="${PULL_BASE:-1}"
no_cache="${NO_CACHE:-0}"
dry_run="${DRY_RUN:-0}"

for flag in push_image promote_latest require_clean allow_dirty_latest allow_tag_overwrite pull_base no_cache dry_run; do
    case "${!flag}" in
        0|1) ;;
        *) echo "$flag must be 0 or 1" >&2; exit 2 ;;
    esac
done
if [[ -z "$registry" || "$registry" =~ [[:space:]] || "$registry" == /* || "$registry" == *://* ]]; then
    echo "REGISTRY must be a registry path without a URL scheme, leading slash, or whitespace" >&2
    exit 2
fi
if [[ -z "$platform" || "$platform" =~ [[:space:]] ]]; then
    echo "PLATFORM must be non-empty and contain no whitespace" >&2
    exit 2
fi
if [[ "$push_image" == 0 && "$platform" == *,* ]]; then
    echo "PUSH_IMAGE=0 uses --load and therefore supports only one PLATFORM" >&2
    exit 2
fi
if [[ ! "$image_name" =~ ^[a-z0-9]+([._-][a-z0-9]+)*$ ]]; then
    echo "IMAGE_NAME is invalid: $image_name" >&2
    exit 2
fi
if [[ ! "$builder" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
    echo "BUILDX_BUILDER is invalid: $builder" >&2
    exit 2
fi

build_date="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
tag_timestamp="$(date -u +%Y%m%d%H%M%S)"
revision=""
dirty=0
git_error=""
status_output=""
git_cmd=(git -c "safe.directory=$script_dir" -C "$script_dir")
git_stderr="$(mktemp "${TMPDIR:-/tmp}/build-push-git.XXXXXX")"
trap 'rm -f "$git_stderr"' EXIT
if "${git_cmd[@]}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if ! revision="$("${git_cmd[@]}" rev-parse --verify 'HEAD^{commit}' 2>"$git_stderr")"; then
        git_error="$(<"$git_stderr")"
        revision=""
    elif [[ ! "$revision" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
        git_error="Git returned an invalid HEAD object ID: $revision"
        revision=""
    elif ! status_output="$("${git_cmd[@]}" status --porcelain -- . 2>"$git_stderr")"; then
        git_error="$(<"$git_stderr")"
        status_output=""
    elif [[ -n "$status_output" ]]; then
        dirty=1
    fi
fi
if [[ -n "$git_error" ]]; then
    if [[ "$push_image" == 1 ]]; then
        echo "Git metadata is invalid; refusing a release build." >&2
        echo "$git_error" >&2
        exit 1
    fi
    echo "Warning: ignoring invalid Git metadata for this non-push build: $git_error" >&2
fi
if [[ "$push_image" == 1 && "$dirty" == 1 && "$require_clean" == 1 ]]; then
    echo "Build inputs are dirty; commit them or use REQUIRE_CLEAN=0 for an explicitly non-release build." >&2
    exit 1
fi
if [[ -n "${IMAGE_TAG:-}" ]]; then
    image_tag="$IMAGE_TAG"
elif [[ -n "$revision" && "$dirty" == 0 ]]; then
    image_tag="git-${revision:0:12}"
elif [[ -n "$revision" ]]; then
    image_tag="dirty-${revision:0:8}-$tag_timestamp"
else
    image_tag="build-$tag_timestamp"
fi
if [[ ! "$image_tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
    echo "IMAGE_TAG is invalid: $image_tag" >&2
    exit 2
fi
if [[ "$push_image" == 1 && "$dirty" == 1 &&
      ( "$promote_latest" == 1 || "$image_tag" == latest ) &&
      "$allow_dirty_latest" != 1 ]]; then
    echo "Refusing to publish dirty inputs as latest; set ALLOW_DIRTY_LATEST=1 only for an intentional exception." >&2
    exit 1
fi

release_ref="$registry/$image_name:$image_tag"
latest_ref="$registry/$image_name:latest"
build_args=(
    build
    --builder "$builder"
    --progress=plain
    --platform "$platform"
    --tag "$release_ref"
    --label "org.opencontainers.image.created=$build_date"
    --label "org.opencontainers.image.version=$image_tag"
    # Shown by the baseimage in the container log and the GUI title.
    --build-arg "DOCKER_IMAGE_VERSION=$image_tag"
)
if [[ -n "$revision" ]]; then
    build_args+=(--label "org.opencontainers.image.revision=$revision")
fi
if [[ "$pull_base" == 1 ]]; then
    build_args+=(--pull)
fi
if [[ "$no_cache" == 1 ]]; then
    build_args+=(--no-cache)
fi
if [[ "$promote_latest" == 1 && "$release_ref" != "$latest_ref" ]]; then
    build_args+=(--tag "$latest_ref")
fi
if [[ "$push_image" == 1 ]]; then
    build_args+=(--attest "type=provenance,mode=max" --attest "type=sbom" --push)
else
    build_args+=(--load)
fi

echo "Builder: $builder"
echo "Image:   $release_ref"
if [[ "$dry_run" == 1 ]]; then
    printf "Command:"
    printf " %q" docker buildx "${build_args[@]}" "$script_dir"
    printf "\n"
    exit 0
fi

if ! details="$(docker buildx inspect "$builder" 2>&1)"; then
    echo "Buildx builder is unavailable: $builder" >&2
    echo "$details" >&2
    exit 1
fi
driver="$(awk -F: '/^Driver:/ { value=$2; sub(/^[[:space:]]+/, "", value); print value; exit }' <<<"$details")"
if [[ "$push_image" == 1 && "$driver" != docker-container ]]; then
    echo "Pushed attested builds require a docker-container builder; $builder uses ${driver:-unknown}." >&2
    exit 1
fi
authority="${registry%%/*}"
case "$authority" in
    localhost|localhost:*|127.*|'[::1]'|'[::1]':*)
        if [[ "$driver" == docker-container ]] && ! grep -Eq 'Driver Options:.*network="?host"?' <<<"$details"; then
            echo "$builder must use host networking to reach $authority from its BuildKit container." >&2
            exit 1
        fi
        ;;
esac
if [[ "$push_image" == 1 && "$allow_tag_overwrite" != 1 && "$release_ref" != "$latest_ref" ]]; then
    inspect_error=""
    if inspect_error="$(docker buildx imagetools inspect "$release_ref" 2>&1)"; then
        echo "Immutable tag already exists; refusing overwrite: $release_ref" >&2
        exit 1
    elif ! grep -Eqi 'manifest unknown|name unknown|404[[:space:]]+not found|: not found$' <<<"$inspect_error"; then
        echo "Could not verify that the immutable tag is absent; refusing a fail-open push." >&2
        echo "$inspect_error" >&2
        exit 1
    fi
fi

docker buildx "${build_args[@]}" "$script_dir"
echo "Built $release_ref"

# A pushed build lives only in the registry; pull latest so this host's next
# container rebuild (Unraid template or docker compose) uses it.
if [[ "$push_image" == 1 ]]; then
    docker pull "$latest_ref"
fi
