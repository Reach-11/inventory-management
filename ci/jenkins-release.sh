#!/usr/bin/env bash
set -euo pipefail
umask 077

fail() { printf '%s\n' "$*" >&2; exit 1; }

read_release() {
    local fields
    mapfile -t fields < release.txt
    [[ ${#fields[@]} == 2 && ${fields[0]} =~ ^[0-9a-f]{40}$ &&
        ${fields[1]} =~ ^sha256:[0-9a-f]{64}$ ]] || fail 'Invalid staging release record.'
    [[ "${fields[0]}" == "$(git rev-parse HEAD)" ]] ||
        fail 'Production must point to the exact commit tested in staging.'
    printf '%s\n' "${fields[1]}"
}

mode=${1:-}
case "$mode" in
    verify) read_release; exit ;;
    staging|production) ;;
    *) fail 'Usage: jenkins-release.sh staging|verify|production' ;;
esac

: "${INVENTORY_DOCKER_CONTEXT:?Set the environment-specific Docker context}"
: "${INVENTORY_DOCKERHUB_IMAGE:?Set docker.io/namespace/image}"
: "${INVENTORY_HEALTH_URL:?Set the full URL to the app health endpoint}"
: "${INVENTORY_APP_PORT:?Set the published port}"
: "${POSTGRES_USER:?Missing database credential}"
: "${POSTGRES_PASSWORD:?Missing database credential}"
: "${HUB_USER:?Missing Docker Hub credential}"
: "${HUB_PASSWORD:?Missing Docker Hub credential}"
[[ "$INVENTORY_HEALTH_URL" =~ ^https?:// ]] || fail 'Expected an HTTP(S) app health URL.'
[[ "$INVENTORY_DOCKER_CONTEXT" == "inventory-$mode" ]] ||
    fail "Expected Docker context inventory-$mode."
[[ "$INVENTORY_DOCKERHUB_IMAGE" =~ ^docker\.io/[a-z0-9._-]+/[a-z0-9._-]+$ ]] ||
    fail 'Expected an untagged docker.io/namespace/image.'

if [[ "$mode" == production ]]; then
    [[ "${STAGING_BUILD:-}" =~ ^[1-9][0-9]*$ ]] || fail 'Invalid staging build number.'
    digest=$(read_release)
    [[ "$digest" == "${VERIFIED_DIGEST:-}" && "$(git rev-parse HEAD)" == "${PRODUCTION_COMMIT:-}" ]] ||
        fail 'The checked-out release changed after approval.'
    : "${INVENTORY_HARBOR_IMAGE:?Set the Harbor host/project/image}"
    : "${HARBOR_USER:?Missing Harbor credential}"
    : "${HARBOR_PASSWORD:?Missing Harbor credential}"
    [[ "$INVENTORY_HARBOR_IMAGE" =~ ^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9._-]+/[a-z0-9._-]+$ &&
        "${INVENTORY_HARBOR_IMAGE%%/*}" != docker.io ]] || fail 'Expected an untagged Harbor host/project/image.'
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/config"
unset DOCKER_HOST DOCKER_CONTEXT DOCKER_TLS DOCKER_TLS_VERIFY DOCKER_CERT_PATH
docker context export "$INVENTORY_DOCKER_CONTEXT" "$work/context.tar"
docker --config "$work/config" context import "$INVENTORY_DOCKER_CONTEXT" "$work/context.tar" >/dev/null
rm -f "$work/context.tar"
dc=(docker --config "$work/config" --context "$INVENTORY_DOCKER_CONTEXT")
auth="$work/config/config.json"
printf '%s\n' '{"auths":{"https://index.docker.io/v1/":{}}}' > "$auth"
commit=$(git rev-parse HEAD)

printf '%s\n' "$HUB_PASSWORD" | "${dc[@]}" login --username "$HUB_USER" --password-stdin docker.io
if [[ "$mode" == staging ]]; then
    [[ "${BUILD_NUMBER:-}" =~ ^[1-9][0-9]*$ ]] || fail 'Missing staging build number.'
    tag="$INVENTORY_DOCKERHUB_IMAGE:$commit-$BUILD_NUMBER"
    "${dc[@]}" build --tag "$tag" .
    "${dc[@]}" push "$tag" | tee "$work/push.log"
    digest=$(sed -nE 's/^.*digest: (sha256:[a-f0-9]{64}) size: [0-9]+.*$/\1/p' "$work/push.log" | tail -n 1)
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || fail 'Could not determine the pushed digest.'
    export INVENTORY_IMAGE="$INVENTORY_DOCKERHUB_IMAGE@$digest"
else
    printf '%s\n' "$HARBOR_PASSWORD" | "${dc[@]}" login --username "$HARBOR_USER" --password-stdin "${INVENTORY_HARBOR_IMAGE%%/*}"
    skopeo copy --all --preserve-digests --authfile "$auth" --digestfile "$work/digest" \
        "docker://$INVENTORY_DOCKERHUB_IMAGE@$digest" \
        "docker://$INVENTORY_HARBOR_IMAGE:staging-$STAGING_BUILD-${commit:0:12}"
    [[ "$(cat "$work/digest")" == "$digest" ]] || fail 'Harbor did not preserve the approved digest.'
    export INVENTORY_IMAGE="$INVENTORY_HARBOR_IMAGE@$digest"
fi

export POSTGRES_DB="${POSTGRES_DB:-inventory}"
export INVENTORY_BIND_IP="${INVENTORY_BIND_IP:-127.0.0.1}"
export SPRING_PROFILES_ACTIVE="$mode"
compose=("${dc[@]}" compose --env-file /dev/null --project-name "inventory-$mode" --file deploy/compose.yaml)
"${compose[@]}" pull
"${compose[@]}" up -d --no-build --wait --wait-timeout 120
for ((attempt=1; attempt<=30; attempt++)); do
    if curl --fail --silent --show-error --max-time 4 "$INVENTORY_HEALTH_URL" 2>/dev/null |
        jq -e '.status == "UP"' >/dev/null 2>&1; then
        printf 'Healthy: %s (%s)\n' "$mode" "$INVENTORY_IMAGE"
        if [[ "$mode" == staging ]]; then
            printf '%s\n%s\n' "$commit" "$digest" > release.txt
        fi
        exit 0
    fi
    sleep 3
done
fail "$mode health check failed for $INVENTORY_IMAGE. Inspect Compose logs; no automatic rollback was performed."
