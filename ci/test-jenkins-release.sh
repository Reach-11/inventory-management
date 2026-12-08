#!/usr/bin/env bash
set -euo pipefail
project=$(cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
export MOCK_LOG="$tmp/log"
export MOCK_DIGEST="sha256:$(printf 'a%.0s' {1..64})"
cat > "$tmp/bin/docker" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MOCK_LOG"
case " $* " in
  *' context export '*) touch "${@: -1}" ;;
  *' login '*) read -r token ;;
  *' push '*) printf 'tag: digest: %s size: 777\n' "$MOCK_DIGEST" ;;
esac
MOCK
cat > "$tmp/bin/skopeo" <<'MOCK'
#!/bin/bash
printf 'skopeo %s\n' "$*" >> "$MOCK_LOG"
while (($#)); do
    if [[ "$1" == --digestfile ]]; then printf '%s\n' "${MOCK_COPY_DIGEST:-$MOCK_DIGEST}" > "$2"; break; fi
    shift
done
MOCK
cat > "$tmp/bin/curl" <<'MOCK'
#!/bin/bash
printf '{"status":"UP"}\n'
MOCK
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"
export INVENTORY_DOCKERHUB_IMAGE=docker.io/example/inventory INVENTORY_HARBOR_IMAGE=harbor.example.org/apps/inventory
export INVENTORY_HEALTH_URL=https://inventory.example.org/actuator/health INVENTORY_APP_PORT=8081
export POSTGRES_USER=mock POSTGRES_PASSWORD=mock HUB_USER=mock HUB_PASSWORD=mock HARBOR_USER=mock HARBOR_PASSWORD=mock
export BUILD_NUMBER=41 STAGING_BUILD=41
cd "$tmp"
git init --quiet
git -c user.name=Test -c user.email=test@example.invalid commit --quiet --allow-empty -m initial
export PRODUCTION_COMMIT=$(git rev-parse HEAD)
export VERIFIED_DIGEST="$MOCK_DIGEST"
export INVENTORY_DOCKER_CONTEXT=inventory-staging
bash "$project/ci/jenkins-release.sh" staging
test "$(bash "$project/ci/jenkins-release.sh" verify)" = "$MOCK_DIGEST"
grep -q 'build --tag docker.io/example/inventory:' "$MOCK_LOG"
grep -q 'project-name inventory-staging' "$MOCK_LOG"
: > "$MOCK_LOG"
export INVENTORY_DOCKER_CONTEXT=inventory-production
if VERIFIED_DIGEST="sha256:$(printf 'b%.0s' {1..64})" bash "$project/ci/jenkins-release.sh" production; then exit 1; fi
test ! -s "$MOCK_LOG"
if MOCK_COPY_DIGEST=bad bash "$project/ci/jenkins-release.sh" production; then exit 1; fi
if grep -q ' compose ' "$MOCK_LOG"; then exit 1; fi
: > "$MOCK_LOG"
bash "$project/ci/jenkins-release.sh" production
grep -q -- "--preserve-digests.*docker.io/example/inventory@$MOCK_DIGEST" "$MOCK_LOG"
grep -q 'project-name inventory-production' "$MOCK_LOG"
if grep -q ' build --tag ' "$MOCK_LOG"; then exit 1; fi
git -c user.name=Test -c user.email=test@example.invalid commit --quiet --allow-empty -m wrong-commit
if bash "$project/ci/jenkins-release.sh" verify; then exit 1; fi
printf 'Staging archive, production promotion and all negative tests passed. No live services contacted.\n'
