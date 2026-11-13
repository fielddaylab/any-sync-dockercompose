#!/usr/bin/env bash
#
# pin-image-digests.sh — pin the image version variables in an env file to the
# immutable digest (tag@sha256:<index digest>) of the image the stack actually
# runs, so that staging and production deployments are reproducible.
#
# Usage:
#   scripts/pin-image-digests.sh [ENV_FILE] [--dry-run] [--compose FILE]
#
#   ENV_FILE      env file to pin (default: .env). A timestamped .bak copy is
#                 written before the first modification.
#   --dry-run     print what would be pinned; do not modify the file.
#   --compose     compose file used to map variables to image repos
#                 (default: docker-compose.yml).
#
# Behavior:
#   - Every line matching  ^[A-Za-z_][A-Za-z0-9_]*VERSION=  is considered.
#   - The image repo for a variable is derived from docker-compose.yml lines of
#     the form  image: "<repo>:${<VAR>}"  (comment lines are ignored).
#   - For each unpinned variable the digest is resolved, in order of preference:
#       1. the image of a currently running container that matches
#          <repo>:<tag>  (docker inspect ... RepoDigests),
#       2. a fresh  docker pull <repo>:<tag>  and its RepoDigests,
#       3. a registry API lookup of the manifest digest for <repo>:<tag>
#          (ghcr.io, quay.io, docker.io, or a generic registry host).
#     The digest used is the manifest-list (multi-arch index) digest, so the
#     pin stays valid regardless of the host architecture.
#   - If the current value is a floating tag (latest/dev/nightly/main/master),
#     the concrete version tag is resolved by
#       a. scanning the registry tag list for a tag whose index digest equals
#          the resolved digest,
#       b. falling back to the image label org.opencontainers.image.version,
#     so the pinned value keeps a human-readable, non-floating tag. If neither
#     works, the value is pinned as <floating-tag>@sha256:<digest> and a
#     warning is printed (check-image-pins.sh will then fail).
#   - Variables that are already pinned are left untouched: the script is
#     idempotent, a second run produces no diff.
#
# Exit codes:
#   0  success (warnings may be printed for skipped variables)
#   1  fatal error
#   2  usage / file / dependency error

set -euo pipefail

ENV_FILE=".env"
COMPOSE_FILE="docker-compose.yml"
DRY_RUN=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)  DRY_RUN=true; shift ;;
        --compose)  COMPOSE_FILE="${2:?--compose requires a file}"; shift 2 ;;
        -h|--help)  grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*)         echo "Error: unknown option '$1'" >&2; exit 2 ;;
        *)          ENV_FILE="$1"; shift ;;
    esac
done

if [[ ! -f "$ENV_FILE" ]]; then
    echo "Error: env file '$ENV_FILE' not found (run: cp .env.example .env)" >&2
    exit 2
fi
if [[ ! -f "$COMPOSE_FILE" ]]; then
    echo "Error: compose file '$COMPOSE_FILE' not found" >&2
    exit 2
fi
for cmd in docker curl jq; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "Error: '$cmd' is required but not installed." >&2; exit 2; }
done

FLOATING_TAGS="latest dev nightly main master"
is_floating_tag() {
    local tag="$1"
    for f in $FLOATING_TAGS; do
        [[ "$tag" == "$f" ]] && return 0
    done
    return 1
}

is_pinned_value() {  # value already <tag>@sha256:<64hex>
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*@sha256:[a-f0-9]{64}$ ]]
}

# ---------------------------------------------------------------------------
# compose: image repo for a ${VAR} (non-comment lines, "repo:${VAR}" form)
# ---------------------------------------------------------------------------
repo_for_var() {
    local var="$1"
    sed -e 's/#.*$//' "$COMPOSE_FILE" \
        | grep -E "image:[[:space:]]*\"[^\"]*:\$\{${var}(:?[^}]*)?\}" \
        | head -n1 \
        | sed -E 's/.*image:[[:space:]]*"([^"]*):\$\{.*/\1/'
}

# ---------------------------------------------------------------------------
# digest (sha256:<hex>) of a currently running container whose image is
# <repo>:<tag>; empty output if none
# ---------------------------------------------------------------------------
running_digest_for() {
    local repo="$1" tag="$2"
    local id img_id rd cand
    for id in $(docker ps --format '{{.ID}}' 2>/dev/null); do
        img_id=$(docker inspect --format '{{.Image}}' "$id" 2>/dev/null || true)
        [[ -n "$img_id" ]] || continue

        # all repo digests of the container image
        while IFS= read -r rd; do
            [[ "$rd" == "${repo}@sha256:"* ]] || continue
            if [[ "$tag" == "any" ]]; then
                echo "${rd#*@}"
                return 0
            fi
            # verify the container image is the one tagged <repo>:<tag>
            if docker image inspect "${repo}:${tag}" --format '{{.Id}}' >/dev/null 2>&1; then
                local want
                want=$(docker image inspect "${repo}:${tag}" --format '{{.Id}}')
                if [[ "$img_id" == "$want" || "$img_id" == "sha256:$want" ]]; then
                    echo "${rd#*@}"
                    return 0
                fi
            fi
        done < <(docker inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$img_id" 2>/dev/null || true)
    done
    return 1
}

# ---------------------------------------------------------------------------
# registry lookups (anonymous pull tokens)
# ---------------------------------------------------------------------------
registry_info() {
    # sets R_HOST / R_REPO_PATH / R_TOKEN_URL for a repo reference
    local repo="$1"
    case "$repo" in
        ghcr.io/*)
            R_HOST="ghcr.io"; R_REPO_PATH="${repo#ghcr.io/}"
            R_TOKEN_URL="https://ghcr.io/token?scope=repository:${R_REPO_PATH}:pull"
            ;;
        quay.io/*)
            R_HOST="quay.io"; R_REPO_PATH="${repo#quay.io/}"
            R_TOKEN_URL="https://quay.io/v2/token?service=quay.io&scope=repository:${R_REPO_PATH}:pull"
            ;;
        docker.io/*)
            R_HOST="registry-1.docker.io"; R_REPO_PATH="${repo#docker.io/}"
            R_TOKEN_URL="https://auth.docker.io/token?service=registry.docker.io&scope=repository:${R_REPO_PATH}:pull"
            ;;
        */*)
            R_HOST="${repo%%/*}"; R_REPO_PATH="${repo#*/}"
            R_TOKEN_URL="https://${R_HOST}/token?scope=repository:${R_REPO_PATH}:pull"
            ;;
        *)
            R_HOST="registry-1.docker.io"; R_REPO_PATH="library/${repo}"
            R_TOKEN_URL="https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/${R_REPO_PATH}:pull"
            ;;
    esac
}

registry_token() {
    curl -fsSL --max-time 10 "$R_TOKEN_URL" 2>/dev/null | jq -r '.token // .access_token // empty' 2>/dev/null
}

registry_digest_for_tag() {  # <repo> <tag> -> sha256:<hex> or empty
    local repo="$1" tag="$2" token
    registry_info "$repo"
    token=$(registry_token) || return 1
    [[ -n "$token" ]] || return 1
    curl -fsSI --max-time 10 \
        -H "Authorization: Bearer $token" \
        -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json" \
        "https://${R_HOST}/v2/${R_REPO_PATH}/manifests/${tag}" 2>/dev/null \
        | awk 'BEGIN{IGNORECASE=1} /^docker-content-digest:/{print $2}' | tr -d '\r'
}

registry_tags() {  # <repo> -> one tag per line
    local repo="$1" token
    registry_info "$repo"
    token=$(registry_token) || return 1
    [[ -n "$token" ]] || return 1
    curl -fsSL --max-time 15 -H "Authorization: Bearer $token" \
        "https://${R_HOST}/v2/${R_REPO_PATH}/tags/list" 2>/dev/null | jq -r '.tags[]' 2>/dev/null
}

find_concrete_tag() {  # <repo> sha256:<hex> -> non-floating tag with that digest, or empty
    local repo="$1" digest="$2" tag d
    while IFS= read -r tag; do
        [[ -n "$tag" ]] || continue
        is_floating_tag "$tag" && continue
        d=$(registry_digest_for_tag "$repo" "$tag" || true)
        if [[ "$d" == "$digest" ]]; then
            echo "$tag"
            return 0
        fi
    done < <(registry_tags "$repo" || true)
    return 1
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
if [[ "$(uname)" == "Darwin" ]]; then
    SED_I=(-i '')
else
    SED_I=(-i)
fi

BACKUP=""
if [[ "$DRY_RUN" != true ]]; then
    BACKUP="${ENV_FILE}.bak-$(date +%Y%m%d%H%M)"
    cp "$ENV_FILE" "$BACKUP"
    echo "Backup written: $BACKUP"
fi

echo "Pinning image version variables in $ENV_FILE (compose: $COMPOSE_FILE)"
[[ "$DRY_RUN" == true ]] && echo "Dry run: no changes will be written."
echo

pinned=0
skipped=0
warned=0

while IFS= read -r line; do
    var="${line%%=*}"
    value="${line#*=}"

    tag=""
    digest=""
    if [[ "$value" == *@* ]]; then
        tag="${value%%@*}"
        digest="${value#*@}"
    else
        tag="$value"
    fi

    if is_pinned_value "$value"; then
        echo "skip:     $var=$value (already pinned)"
        skipped=$((skipped + 1))
        continue
    fi

    repo=$(repo_for_var "$var")
    if [[ -z "$repo" ]]; then
        echo "WARN:     $var=$value — no image:<repo>:\${${var}} line in $COMPOSE_FILE; pin manually"
        warned=$((warned + 1))
        continue
    fi

    [[ -z "$tag" ]] && tag="latest"

    # 1) running container with this repo:tag (floating tags match any running
    #    container of the same repo — that is the image 'latest' resolved to)
    if is_floating_tag "$tag"; then
        digest=$(running_digest_for "$repo" "any" || true)
        source="running container"
    else
        digest=$(running_digest_for "$repo" "$tag" || true)
        source="running container"
    fi

    # 2) pull
    if [[ -z "$digest" ]]; then
        if docker pull --quiet "${repo}:${tag}" >/dev/null 2>&1; then
            rd=$(docker inspect --format '{{index .RepoDigests 0}}' "${repo}:${tag}" 2>/dev/null || true)
            if [[ "$rd" == "${repo}@sha256:"* ]]; then
                digest="${rd#*@}"
                source="docker pull"
            fi
        fi
    fi

    # 3) registry lookup
    if [[ -z "$digest" ]]; then
        digest=$(registry_digest_for_tag "$repo" "$tag" || true)
        [[ -n "$digest" ]] && source="registry lookup"
    fi

    if [[ -z "$digest" || ! "$digest" =~ ^sha256:[a-f0-9]{64}$ ]]; then
        echo "ERROR:    $var=$value — could not resolve a digest for ${repo}:${tag}; pin manually"
        warned=$((warned + 1))
        continue
    fi

    new_tag="$tag"
    if is_floating_tag "$tag"; then
        # a) registry tag whose index digest equals the resolved digest
        new_tag=$(find_concrete_tag "$repo" "$digest" || true)
        # b) image label org.opencontainers.image.version
        if [[ -z "$new_tag" ]]; then
            new_tag=$(docker image inspect "${repo}:${tag}" --format \
                '{{index .Config.Labels "org.opencontainers.image.version"}}' 2>/dev/null || true)
            [[ -n "$new_tag" ]] && echo "note:     $var — concrete tag from image label: $new_tag"
        fi
        if [[ -z "$new_tag" ]]; then
            echo "WARN:     $var — no concrete tag matches digest $digest for ${repo}:${tag}; keeping tag '$tag'"
        else
            echo "note:     $var — floating tag '${tag}' resolved to concrete tag '${new_tag}'"
        fi
    fi

    new_value="${new_tag}@${digest}"
    if [[ "$DRY_RUN" == true ]]; then
        echo "would pin: $var=$new_value  ($source)"
    else
        sed "${SED_I[@]}" "s|^${var}=.*|${var}=${new_value}|" "$ENV_FILE"
        echo "pinned:   $var=$new_value  ($source)"
    fi
    pinned=$((pinned + 1))
done < <(grep -E '^[A-Za-z_][A-Za-z0-9_]*VERSION=' "$ENV_FILE" || true)

echo
echo "Done: $pinned pinned, $skipped already pinned, $warned skipped with warnings."
if [[ $warned -gt 0 ]]; then
    echo "Run scripts/check-image-pins.sh $ENV_FILE to verify the invariant."
fi
