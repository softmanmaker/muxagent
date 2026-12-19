#!/usr/bin/env bash
# Run on a networked Linux build host, from an unpacked deployment artifact.
set -euo pipefail
cd "$(dirname "$0")"

arch=$(dpkg --print-architecture)
case "$arch" in
  amd64|arm64) ;;
  *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
esac
out="$PWD/../muxagent-offline-$arch.tar.gz"
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
mkdir "$stage/deploy"
# Allowlist public files. Do not include runtime secrets or the build context.
cp LICENSE README.md keygen init.py init-db.sh verify.py nginx-locations.conf nginx-site.conf.in "$stage/deploy/"

postgres=$(awk '$1=="image:" && $2 ~ /^postgres:/ {print $2}' compose.yaml)
test -n "$postgres"
docker pull "$postgres"
docker build --pull --iidfile "$stage/relay.id" .
relay_id=$(cat "$stage/relay.id")
db_id=$(docker image inspect --format '{{.Id}}' "$postgres")
for id in "$db_id" "$relay_id"; do
  test "$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$id")" = "linux/$arch"
done

# Dedicated, content-specific names prevent replacement of unrelated local tags.
db_tag="muxagent-offline/postgres:${db_id#sha256:}"
relay_tag="muxagent-offline/relay:${relay_id#sha256:}"
docker image tag "$db_id" "$db_tag"
docker image tag "$relay_id" "$relay_tag"
awk -v db="$db_tag" -v relay="$relay_tag" '
  /^    image: postgres:/ { print "    image: " db; print "    pull_policy: never"; next }
  /^    build: [.]$/ { print "    image: " relay; print "    pull_policy: never"; next }
  { print }
' compose.yaml > "$stage/deploy/compose.yaml"
test "$(grep -c '^    pull_policy: never$' "$stage/deploy/compose.yaml")" = 2
if grep -q '^[[:space:]]*build:' "$stage/deploy/compose.yaml"; then
  echo 'Unexpected build in offline Compose file' >&2
  exit 1
fi
cd "$stage/deploy"
docker image save --output images.tar "$db_tag" "$relay_tag"
sha256sum images.tar > images.sha256
tar -C "$stage" -czf "$out" deploy
