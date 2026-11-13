#!/usr/bin/env bash
#
# check-image-pins.sh — verify that every image version variable in an env
# file is pinned to an immutable digest, so the deployment is reproducible.
#
# Usage:
#   scripts/check-image-pins.sh [ENV_FILE]     # default: .env
#
# Every line matching  ^[A-Za-z_][A-Za-z0-9_]*VERSION=  is checked. Each value
# must be of the form  <concrete-tag>@sha256:<64 lowercase hex>  where the tag
# is not a floating tag (latest/dev/nightly/main/master).
#
# Exit codes:
#   0  all *_VERSION variables are digest-pinned
#   1  one or more variables are floating / malformed
#   2  usage or file error

set -euo pipefail

ENV_FILE="${1:-.env}"

if [[ ! -f "$ENV_FILE" ]]; then
    echo "Error: env file '$ENV_FILE' not found (run: cp .env.example .env)" >&2
    exit 2
fi

FLOATING_TAGS="latest dev nightly main master"

is_floating_tag() {
    local tag="$1"
    for f in $FLOATING_TAGS; do
        [[ "$tag" == "$f" ]] && return 0
    done
    return 1
}

DIGEST_RE='^sha256:[a-f0-9]{64}$'
TAG_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'

violations=0
checked=0

while IFS= read -r line; do
    var="${line%%=*}"
    value="${line#*=}"
    checked=$((checked + 1))

    tag=""
    digest=""
    if [[ "$value" == *@* ]]; then
        tag="${value%%@*}"
        digest="${value#*@}"
    else
        tag="$value"
    fi

    status=""
    if [[ -z "$value" ]]; then
        status="empty value"
    elif [[ ! "$digest" =~ $DIGEST_RE ]]; then
        status="no @sha256:<digest> — bare/floating tag"
    elif is_floating_tag "$tag"; then
        status="tag '$tag' is a floating tag"
    elif [[ -z "$tag" || ! "$tag" =~ $TAG_RE ]]; then
        status="malformed tag part"
    fi

    if [[ -n "$status" ]]; then
        violations=$((violations + 1))
        echo "FLOATING: $var=$value ($status)"
    else
        echo "ok:       $var=$value"
    fi
done < <(grep -E '^[A-Za-z_][A-Za-z0-9_]*VERSION=' "$ENV_FILE" || true)

echo
if [[ $violations -gt 0 ]]; then
    echo "FAIL: $violations of $checked image version variable(s) in $ENV_FILE are not pinned to an immutable digest."
    echo "Pin them with: scripts/pin-image-digests.sh $ENV_FILE  (see docs/image-pins.md)"
    exit 1
fi

if [[ $checked -eq 0 ]]; then
    echo "WARN: no *_VERSION variables found in $ENV_FILE"
    exit 0
fi

echo "OK: $checked image version variable(s) in $ENV_FILE are pinned to immutable digests."
exit 0
