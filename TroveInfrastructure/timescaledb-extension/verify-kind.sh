#!/usr/bin/env bash
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

set -euo pipefail
umask 077

if [[ $# != 6 ]]; then
    echo 'Usage: verify-kind.sh {amd64|arm64} chart.tgz candidate-dir revision run attempt' >&2
    exit 2
fi
arch=$1
chart=$2
artifact=$(cd "$3" && pwd)
fixture=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
test ! -e "$artifact/runtime-proof.json"
for override in "${!HELM_KUBE@}"; do
    if [[ -n "${!override}" ]]; then
        unset "$override"
        printf 'Unexpected Helm Kubernetes override: %s\n' "$override" >&2
        exit 2
    fi
    unset "$override"
done
unset KUBERNETES_MASTER

work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/trove-extension.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
verified="$work/verified-artifact.json"
python3 -B "$fixture/../../scripts/release-artifact.py" verify-component \
  --artifact "$artifact" --component timescaledb-oss --architecture "$arch" \
  --revision "$4" --run "$5" --attempt "$6" --output "$verified"
candidate=$(jq -er .image "$verified")

chart_sha=b53d3991fe84bcf38767e7702cae78666265427a127a26fff168ab4207d2b1df
if [[ "$(shasum -a 256 "$chart" | awk '{print $1}')" != "$chart_sha" ]]; then
  printf 'CNPG chart checksum verification failed.\n' >&2
  exit 1
fi
extension_repo=ghcr.io/schmiedmayerlab/trove-timescaledb-oss
python3 -B "$fixture/name-oci-import.py" "$artifact/image.tar" "$work/extension-named.tar" \
  "$extension_repo" "$candidate" "$arch" --candidate > "$work/extension.identity"
read -r extension_digest extension_config < "$work/extension.identity"

case "$arch" in
  amd64)
    machine=x86_64
    operator_digest=sha256:b0f9805bd5f98592e7320b5ea624dd10a7a6ef8e477df5650655c94f0b242497
    postgres_digest=sha256:4f8d030cd461fb13257be5b44cd64dbe0cd84d8984b8cc2b9526b659f0bb7ad7
    ;;
  arm64)
    machine=aarch64
    operator_digest=sha256:9a10dd7d7466310d5d543f618478cb905093cfc7a5463b538f449da626660083
    postgres_digest=sha256:1821993178401f4528db03acf292a54ff1cd01f72ec6be32d4462db70c9a4bd2
    ;;
  *) exit 2 ;;
esac
test "$(uname -s)/$(uname -m)" = "Linux/$machine"
export KIND_EXPERIMENTAL_PROVIDER=docker
docker_host=${DOCKER_HOST:-$(docker context inspect "$(docker context show)" --format '{{.Endpoints.docker.Host}}')}
[[ "$docker_host" == unix:///* && -S "${docker_host#unix://}" ]]
[[ -z "${DOCKER_CONTEXT:-}" || -z "${DOCKER_HOST:-}" ]]
test "$(docker info --format '{{.OSType}}/{{.Architecture}}')" = "linux/$machine"
kind version | grep -Eq "^kind v0\.33\.0 .* linux/$arch$"

operator_tag="1.30.1@$operator_digest"
operator_repo=ghcr.io/cloudnative-pg/cloudnative-pg
postgres_repo=ghcr.io/cloudnative-pg/postgresql
operator_runtime=$operator_repo:$operator_tag
postgres_runtime=$postgres_repo:18.7-minimal-trixie@$postgres_digest
cluster=trove-extension-$(basename "$work" | awk -F. '{print tolower($NF)}')
export KUBECONFIG="$work/kubeconfig"
context="kind-$cluster"
k() { kubectl --kubeconfig "$KUBECONFIG" --context "$context" "$@"; }
extension_runtime=$extension_repo:2.32.3-18-trixie@$extension_digest
extension_canonical=$extension_repo@$extension_digest
for input in "$operator_repo@$operator_digest" "$postgres_repo@$postgres_digest"; do
  docker pull --platform "linux/$arch" "$input"
done
clusters=$(kind get clusters)
if grep -Fxq "$cluster" <<< "$clusters"; then
  printf 'Cluster name already exists: %s\n' "$cluster" >&2
  exit 1
fi
cleanup_imagevolume() {
  local result=$?
  if [ "$result" -ne 0 ] && [ -s "$KUBECONFIG" ]; then
    for namespace in cnpg-system imagevolume-test; do
      k --request-timeout=5s -n "$namespace" get deploy,pods -o wide > "$work/$namespace-resources.log" 2>&1 || true
      k --request-timeout=5s -n "$namespace" get events --sort-by='.lastTimestamp' \
        > "$work/$namespace-events.log" 2>&1 || true
    done
    k --request-timeout=5s -n cnpg-system logs deployment/cnpg-imagevolume-cloudnative-pg --tail=80 \
      > "$work/cnpg-operator.log" 2>&1 || true
    printf 'Local failure diagnostics: %s\n' "$work" >&2
  fi
  if kind delete cluster --name "$cluster" --kubeconfig "$KUBECONFIG" >&2; then
    rm -f -- "$KUBECONFIG"
    if [ "$result" -eq 0 ]; then rm -rf -- "$work"; fi
  else
    printf 'Cleanup failed for local cluster %s. Private kubeconfig is in %s.\n' "$cluster" "$work" >&2
    result=1
  fi
  exit "$result"
}
trap cleanup_imagevolume EXIT
kind create cluster --name "$cluster" --kubeconfig "$KUBECONFIG" \
  --config "$fixture/kind-imagevolume.yaml" --wait 120s
api_server=$(k config view --minify -o jsonpath='{.clusters[0].cluster.server}')
[[ "$api_server" =~ ^https://127\.0\.0\.1:[0-9]+$ ]]
k get nodes -o json | jq -e --arg arch "$arch" '
  if (.items | length) == 1 then .items[0].status.nodeInfo else error("Expected one node") end
  | select(.architecture == $arch and .kubeletVersion == "v1.35.8" and
           (.containerRuntimeVersion | test("^containerd://(2\\.[1-9][0-9]*|[3-9][0-9]*\\.[0-9]+)\\.")))
  | {architecture, kubeletVersion, containerRuntimeVersion}
' | tee "$work/node-info.json"
k get storageclass standard >/dev/null

node() { docker exec "$cluster-control-plane" "$@"; }
snapshotter=$(node containerd config dump | python3 -c '
import sys, tomllib
config = tomllib.loads(sys.stdin.read())
print(config["plugins"]["io.containerd.cri.v1.images"]["snapshotter"])
')
test -n "$snapshotter"
import_alias='(^|/)import-[0-9]{4}-[0-9]{2}-[0-9]{2}([:@]|$)'
import_aliases() {
  node ctr --namespace k8s.io images list |
    awk -v pattern="$import_alias" '$1 ~ pattern {print $1, $3}' | LC_ALL=C sort -u
}
cri_matches() {
  node crictl inspecti "$1" 2>/dev/null | jq -e --arg id "$2" --arg canonical "$3" --arg pattern "$import_alias" '
    .status as $s
    | ($s.repoDigests // []) as $digests
    | $s.id == $id and ($digests | index($canonical)) != null
      and all(($digests + ($s.repoTags // []))[]; test($pattern) | not)
  ' >/dev/null
}
load_image() {
  local name=$1 reference=$2 canonical=$3 config_id=$4
  local digest=${canonical##*@} imported_config attempt
  import_aliases > "$work/$name-aliases-before"
  docker exec -i "$cluster-control-plane" ctr --namespace k8s.io images import \
    --local --platform "linux/$arch" --snapshotter "$snapshotter" - < "$work/$name-named.tar"
  import_aliases > "$work/$name-aliases-after"
  LC_ALL=C comm -13 "$work/$name-aliases-before" "$work/$name-aliases-after" > "$work/$name-new-aliases"
  if [ -s "$work/$name-new-aliases" ]; then
    printf 'Import added unexpected synthetic aliases for %s:\n' "$name" >&2
    cat "$work/$name-new-aliases" >&2
    return 1
  fi
  node ctr --namespace k8s.io images list | awk -v r="$canonical" -v d="$digest" \
    '$1 == r && $3 == d { found=1; print } END { exit !found }'
  imported_config=$(node ctr --namespace k8s.io content get "$digest" | jq -er '.config.digest')
  test "$imported_config" = "$config_id"
  for ((attempt=0; attempt<15; attempt++)); do
    if cri_matches "$canonical" "$config_id" "$canonical" &&
       cri_matches "$reference" "$config_id" "$canonical" &&
       cri_matches "$config_id" "$config_id" "$canonical"; then
      printf 'CRI resolved %s and %s to config %s without importer aliases\n' "$canonical" "$reference" "$config_id"
      rm -f -- "$work/$name-named.tar"
      return
    fi
    sleep 1
  done
  printf 'CRI did not resolve %s and %s to config %s.\n' "$canonical" "$reference" "$config_id" >&2
  return 1
}
prepare_operand() {
  local name=$1 repository=$2 digest=$3 config_id runtime_digest
  local canonical=$repository@$digest
  docker image save --platform "linux/$arch" -o "$work/$name.tar" "$canonical"
  python3 "$fixture/name-oci-import.py" "$work/$name.tar" "$work/$name-named.tar" \
    "$repository" "$digest" "$arch" > "$work/$name.identity"
  rm -- "$work/$name.tar"
  read -r runtime_digest config_id < "$work/$name.identity"
  test "$runtime_digest" = "$digest"
  load_image "$name" "$4" "$canonical" "$config_id"
}
prepare_operand operator "$operator_repo" "$operator_digest" "$operator_runtime"
prepare_operand postgres "$postgres_repo" "$postgres_digest" "$postgres_runtime"
load_image extension "$extension_runtime" "$extension_canonical" "$extension_config"

helm --kubeconfig "$KUBECONFIG" --kube-context "$context" --kube-apiserver "$api_server" \
  install cnpg-imagevolume "$chart" \
  --namespace cnpg-system --create-namespace --set-string "image.tag=$operator_tag" \
  --set-string image.pullPolicy=Never --wait --timeout 3m
k wait --for=condition=Established --timeout=90s \
  crd/clusters.postgresql.cnpg.io crd/databases.postgresql.cnpg.io
sed -e "s|POSTGRES_IMAGE|$postgres_runtime|" -e "s|EXTENSION_IMAGE|$extension_runtime|" \
  "$fixture/cnpg-imagevolume.yaml" > "$work/cluster.yaml"
k apply -f "$work/cluster.yaml"
k -n imagevolume-test wait --for=condition=Ready --timeout=300s cluster/imagevolume-test
k -n imagevolume-test wait --for=jsonpath='{.status.applied}'=true --timeout=120s database/synthetic
pod=$(k -n imagevolume-test get cluster imagevolume-test -o jsonpath='{.status.currentPrimary}')
test -n "$pod"
k -n imagevolume-test get pod "$pod" -o json > "$work/pod.json"
jq -e --arg ext "$extension_runtime" --arg postgres "$postgres_runtime" '
  .spec as $spec
  | ($spec.volumes[] | select(.image.reference == $ext and .image.pullPolicy == "Never")).name as $name
  | any($spec.containers[]; .name == "postgres" and .image == $postgres and
        any(.volumeMounts[]; .name == $name and .mountPath == "/extensions/timescaledb-oss"))
' "$work/pod.json"
db() { k -n imagevolume-test exec -i "$pod" -c postgres -- "$@"; }
for receipt in packages.sha256 payload.sha256; do
  db cat "/extensions/timescaledb-oss/licenses/$receipt" | cmp - "$artifact/$receipt"
done
# Expand the mount path and awk fields in the pod.
# shellcheck disable=SC2016
db sh -eu -c '
  path=/extensions/timescaledb-oss
  test -s "$path/lib/timescaledb.so"
  test -s "$path/share/extension/timescaledb.control"
  awk -v p="$path" '\''$5 == p && $6 ~ /^ro(,|$)/ { print; found=1 } END { exit !found }'\'' /proc/self/mountinfo
  cd "$path"
  sha256sum -c licenses/payload.sha256
'
db psql -X -v ON_ERROR_STOP=1 -U postgres -d synthetic < "$fixture/imagevolume-seed.sql"
db psql -X -v ON_ERROR_STOP=1 -U postgres -d synthetic < "$fixture/imagevolume-check.sql"
db pg_dump -U postgres -Fc --no-owner --no-acl synthetic > "$work/synthetic.dump"
db createdb -U postgres synthetic_restored
db psql -X -v ON_ERROR_STOP=1 -U postgres -d synthetic_restored <<'SQL'
CREATE EXTENSION timescaledb VERSION '2.32.3';
DO $$ BEGIN
    IF NOT timescaledb_pre_restore() THEN RAISE EXCEPTION 'Restore preflight failed'; END IF;
END $$;
SQL
test "$(db psql -X -At -U postgres -d synthetic_restored -c 'SHOW timescaledb.restoring')" = on
db pg_restore --exit-on-error --no-owner --no-acl -U postgres -d synthetic_restored < "$work/synthetic.dump"
db psql -X -v ON_ERROR_STOP=1 -U postgres -d synthetic_restored <<'SQL'
DO $$ BEGIN
    IF NOT timescaledb_post_restore() THEN RAISE EXCEPTION 'Restore completion failed'; END IF;
END $$;
SQL
test "$(db psql -X -At -U postgres -d synthetic_restored -c 'SHOW timescaledb.restoring')" = off
test "$(db psql -X -At -U postgres -d synthetic_restored -c 'SHOW timescaledb.max_background_workers')" = 0
db psql -X -v ON_ERROR_STOP=1 -U postgres -d synthetic_restored < "$fixture/imagevolume-check.sql"
printf 'PASS real CNPG ImageVolume, scheduler off, hypertable and logical restore\n'
jq -n --arg platform "linux/$arch" --arg image "$candidate" \
  --arg manifest "$extension_digest" --arg config "$extension_config" \
  --arg operator "$operator_runtime" --arg postgres "$postgres_runtime" --arg chartSHA256 "$chart_sha" \
  --slurpfile node "$work/node-info.json" --slurpfile verified "$verified" \
  '{platform:$platform, image:$image, manifest:$manifest, config:$config,
    operator:$operator, postgres:$postgres, chartSHA256:$chartSHA256, node:$node[0],
    imageVolume:true, schedulerDisabled:true,
    hypertable:true, logicalRestore:true}
   + ($verified[0] | {source, run, attempt, archiveSHA256})' > "$artifact/runtime-proof.json"
