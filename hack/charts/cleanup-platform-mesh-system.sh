#!/usr/bin/env bash

# Copyright The Platform Mesh Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail

namespace=platform-mesh-system
timeout=${CLEANUP_TIMEOUT:-15m}
confirm=false

usage() {
  cat <<'EOF'
Usage: cleanup-platform-mesh-system.sh [--yes]

Deletes platform-mesh-system and every namespaced resource in it. Managed
HelmReleases and their resources are removed before their controllers.
If graceful deletion times out, namespace deletion clears known orphaned
finalizers after their controllers are removed.

Options:
  --yes     Skip the interactive confirmation.
  -h, --help
            Show this help.

Environment:
  CLEANUP_TIMEOUT  Timeout used for each deletion wait (default: 15m).
  KUBECONFIG       Kubeconfig used by kubectl and Helm.
EOF
}

while (($# > 0)); do
  case "$1" in
    --yes)
      confirm=true
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

for command in kubectl helm jq; do
  if ! command -v "${command}" >/dev/null 2>&1; then
    echo "Required command not found: ${command}" >&2
    exit 1
  fi
done

context=$(kubectl config current-context)

echo "Kubernetes context: ${context}"
echo "Namespace to delete: ${namespace}"
echo
echo "WARNING: This permanently deletes the namespace and all resources in it."

if [[ "${confirm}" != true ]]; then
  read -r -p "Type '${namespace}' to continue: " response
  if [[ "${response}" != "${namespace}" ]]; then
    echo "Cleanup cancelled."
    exit 1
  fi
fi

namespace_json=$(kubectl get namespace "${namespace}" --ignore-not-found --output=json)
if [[ -z "${namespace_json}" ]]; then
  echo "Namespace ${namespace} does not exist; checking owned cluster resources."
fi

remove_orphaned_finalizers() {
  local resource_type=$1 controller=$2 finalizer=$3 controller_app=$4
  local controller_resource crd resources resource patch
  local -a scope=(--namespace "${namespace}")
  [[ "${resource_type}" != clusteraccesses.gateway.platform-mesh.io ]] || scope=()

  controller_resource=$(kubectl get deployments --all-namespaces --output=json |
    jq -r --arg controller "${controller}" --arg app "${controller_app}" '
      .items[] | select(.metadata.name == $controller or
        .metadata.labels["app.kubernetes.io/name"] == $app) | .metadata.name')
  [[ -z "${controller_resource}" ]] || return 0
  crd=$(kubectl get customresourcedefinition "${resource_type}" --ignore-not-found --output=name)
  [[ -n "${crd}" ]] || return 0
  if ! resources=$(kubectl "${scope[@]}" get "${resource_type}" --output=json); then
    crd=$(kubectl get crd "${resource_type}" --ignore-not-found --output=name)
    [[ -z "${crd}" ]] && return 0
    return 1
  fi
  while IFS=$'\t' read -r resource patch; do
    [[ -n "${resource}" ]] || continue
    echo "Removing orphaned ${finalizer} from ${resource_type}/${resource}..."
    kubectl "${scope[@]}" patch "${resource_type}" "${resource}" --type=json --patch "${patch}"
  done < <(jq -r --arg finalizer "${finalizer}" --arg namespace "${namespace}" '
    .items[] | select(.metadata.namespace == $namespace or
      .metadata.annotations["meta.helm.sh/release-namespace"] == $namespace) |
    select(.metadata.deletionTimestamp != null) |
    select((.metadata.finalizers // []) | index($finalizer)) |
    [.metadata.name, ([
      {op: "test", path: "/metadata/uid", value: .metadata.uid},
      {op: "test", path: "/metadata/finalizers", value: .metadata.finalizers},
      {op: "replace", path: "/metadata/finalizers", value: (.metadata.finalizers - [$finalizer])}
    ] | tojson)] | @tsv' <<< "${resources}")
}

recover_orphaned_resources() {
  local resource_type resource_plural
  remove_orphaned_finalizers clusteraccesses.gateway.platform-mesh.io kubernetes-graphql-gateway-listener gateway.platform-mesh.io/schema-cleanup kubernetes-graphql-gateway-listener
  remove_orphaned_finalizers databases.postgresql.cnpg.io platform-mesh-prerequisites-cloudnative-pg cnpg.io/deleteDatabase cloudnative-pg
  remove_orphaned_finalizers etcds.druid.gardener.cloud etcd-druid druid.gardener.cloud/etcd-druid etcd-druid
  remove_orphaned_finalizers shards.operator.kcp.io kcp-operator operator.kcp.io/cleanup-shard kcp-operator
  remove_orphaned_finalizers platformmeshes.core.platform-mesh.io platform-mesh-operator platform-mesh.core.platform-mesh.io/finalizer platform-mesh-operator
  remove_orphaned_finalizers helmreleases.helm.toolkit.fluxcd.io helm-controller finalizers.fluxcd.io helm-controller
  for resource_type in ocirepositories helmcharts helmrepositories; do
    remove_orphaned_finalizers "${resource_type}.source.toolkit.fluxcd.io" source-controller finalizers.fluxcd.io source-controller
  done
  for resource_type in resource component repository; do
    resource_plural=${resource_type}s
    [[ "${resource_type}" != repository ]] || resource_plural=repositories
    remove_orphaned_finalizers "${resource_plural}.delivery.ocm.software" platform-mesh-prerequisites-ocm-k8s-toolkit-controller-manager "finalizers.ocm.software/${resource_type}" ocm-k8s-toolkit
  done
}

finish_namespace_cleanup() {
  local crd resources resource resource_type resource_types
  local -a cluster_resources=()

  # ClusterAccess is cluster-scoped and survives namespace deletion. Only delete
  # objects belonging to this installation, before removing their listener.
  crd=$(kubectl get crd clusteraccesses.gateway.platform-mesh.io --ignore-not-found --output=name)
  if [[ -n "${crd}" ]]; then
    resources=$(kubectl get clusteraccesses.gateway.platform-mesh.io --output=json |
      jq -r --arg namespace "${namespace}" '.items[] |
        select(.metadata.annotations["meta.helm.sh/release-namespace"] == $namespace) | .metadata.name')
    while IFS= read -r resource; do
      [[ -n "${resource}" ]] || continue
      cluster_resources+=("clusteraccesses.gateway.platform-mesh.io/${resource}")
      kubectl delete clusteraccesses.gateway.platform-mesh.io "${resource}" --ignore-not-found --wait=false
    done <<< "${resources}"
  fi
  # Namespace deletion does not remove chart-owned cluster resources. Use Helm
  # ownership, not names, so RBAC and webhooks from other installations survive.
  resources=$(kubectl get clusterroles,clusterrolebindings,mutatingwebhookconfigurations,validatingwebhookconfigurations,apiservices --output=json |
    jq -r --arg namespace "${namespace}" '.items[] |
      select(.metadata.annotations["meta.helm.sh/release-namespace"] == $namespace) |
      ((.kind | ascii_downcase) + "." + (.apiVersion | split("/")[0]) + "/" + .metadata.name)')
  while IFS= read -r resource; do
    [[ -n "${resource}" ]] || continue
    cluster_resources+=("${resource}")
    kubectl delete "${resource}" --ignore-not-found --wait=false
  done <<< "${resources}"
  echo "Deleting namespace ${namespace}..."
  kubectl delete namespace "${namespace}" --ignore-not-found --wait=false
  kubectl --namespace "${namespace}" delete deployment --all --ignore-not-found --cascade=background --wait=false
  kubectl --namespace "${namespace}" wait --for=delete deployment --all --timeout="${timeout}"
  # Explicitly initiate CR deletion; namespace garbage collection is asynchronous.
  for resource_type in databases.postgresql.cnpg.io etcds.druid.gardener.cloud shards.operator.kcp.io \
    platformmeshes.core.platform-mesh.io helmreleases.helm.toolkit.fluxcd.io \
    ocirepositories.source.toolkit.fluxcd.io helmcharts.source.toolkit.fluxcd.io helmrepositories.source.toolkit.fluxcd.io \
    resources.delivery.ocm.software components.delivery.ocm.software repositories.delivery.ocm.software; do
    crd=$(kubectl get crd "${resource_type}" --ignore-not-found --output=name)
    [[ -n "${crd}" ]] || continue
    if ! kubectl --namespace "${namespace}" delete "${resource_type}" --all --ignore-not-found --wait=false; then
      crd=$(kubectl get crd "${resource_type}" --ignore-not-found --output=name)
      [[ -z "${crd}" ]] || return 1
    fi
  done
  # Also remove ordinary resources explicitly when namespace GC is delayed.
  resource_types=$(kubectl api-resources --namespaced --verbs=list,delete --output=name)
  while IFS= read -r resource_type; do
    [[ -n "${resource_type}" ]] || continue
    kubectl --namespace "${namespace}" delete "${resource_type}" --all --ignore-not-found --wait=false
  done <<< "${resource_types}"
  recover_orphaned_resources
  for resource in "${cluster_resources[@]}"; do
    if [[ "${resource}" == clusteraccesses.gateway.platform-mesh.io/* ]]; then
      crd=$(kubectl get crd clusteraccesses.gateway.platform-mesh.io --ignore-not-found --output=name)
      [[ -n "${crd}" ]] || continue
    fi
    kubectl wait --for=delete "${resource}" --timeout="${timeout}"
  done
  if ! kubectl wait --for=delete "namespace/${namespace}" --timeout="${timeout}"; then
    kubectl get namespace "${namespace}" --output=jsonpath='{.status.conditions}'
    echo
    echo "Resources still blocking namespace deletion:" >&2
    resource_types=$(kubectl api-resources --namespaced --verbs=list --output=name)
    while IFS= read -r resource_type; do
      kubectl --namespace "${namespace}" get "${resource_type}" --output=json |
        jq -r '.items[] | "\(.kind)/\(.metadata.name) finalizers=\(.metadata.finalizers // [])"'
    done <<< "${resource_types}"
    return 1
  fi
  echo "Cleanup complete."
}

wait_for_deletion() {
  if ! kubectl --namespace "${namespace}" wait --for=delete "$1" --timeout="${timeout}"; then
    echo "Graceful deletion of $1 failed; finishing namespace cleanup..."
    finish_namespace_cleanup
    exit 0
  fi
}

if [[ -z "${namespace_json}" ]] || jq -e '.metadata.deletionTimestamp != null' <<< "${namespace_json}" >/dev/null; then
  finish_namespace_cleanup
  exit 0
fi

delete_controller_resources() {
  local resource_type=$1 resource_label=$2
  local crd resource_names
  local -a resources=()

  crd=$(kubectl get customresourcedefinition "${resource_type}" --ignore-not-found --output=name)
  [[ -n "${crd}" ]] || return 0
  resource_names=$(kubectl --namespace "${namespace}" get "${resource_type}" --output=name)
  [[ -n "${resource_names}" ]] || return 0
  mapfile -t resources <<< "${resource_names}"

  echo "Deleting ${resource_label} resources..."
  kubectl --namespace "${namespace}" delete "${resources[@]}" --wait=false
  recover_orphaned_resources
  for resource in "${resources[@]}"; do
    wait_for_deletion "${resource}"
  done
}

# Stop PMO before deleting its generated HelmReleases, otherwise reconciliation
# can recreate them while cleanup is in progress.
if kubectl --namespace "${namespace}" get deployment platform-mesh-operator >/dev/null 2>&1; then
  echo "Scaling Platform Mesh Operator down..."
  kubectl --namespace "${namespace}" scale deployment platform-mesh-operator --replicas=0
  kubectl --namespace "${namespace}" rollout status deployment platform-mesh-operator --timeout="${timeout}"
fi

delete_helmrelease() {
  local release=$1

  echo "Deleting HelmRelease ${release}..."
  kubectl --namespace "${namespace}" delete helmrelease "${release}" --wait=false
  recover_orphaned_resources
  wait_for_deletion "helmrelease/${release}"
}

force_delete_helmrelease() {
  local release=$1

  echo "Removing finalizers from HelmRelease ${release} because its APIs are already gone..."
  kubectl --namespace "${namespace}" delete helmrelease "${release}" \
    --ignore-not-found \
    --wait=false
  kubectl --namespace "${namespace}" patch helmrelease "${release}" \
    --type=merge \
    --patch '{"metadata":{"finalizers":[]}}' \
    2>/dev/null || true
  kubectl --namespace "${namespace}" wait \
    --for=delete \
    "helmrelease/${release}" \
    --timeout="${timeout}"
}

if kubectl get customresourcedefinition helmreleases.helm.toolkit.fluxcd.io >/dev/null 2>&1; then
  mapfile -t helmreleases < <(
    kubectl --namespace "${namespace}" get helmrelease \
      --output jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
  )

  for release in "${helmreleases[@]}"; do
    [[ -n "${release}" ]] || continue
    case "${release}" in
      infra|kubernetes-graphql-gateway|kcp-operator)
        continue
        ;;
    esac

    # An interrupted cleanup may already have removed the ClusterAccess CRD
    # with kubernetes-graphql-gateway. Helm cannot then decode the
    # ClusterAccess stored in the marketplace release manifest (virtual-workspaces
    # before the service was split).
    if [[ "${release}" == marketplace || "${release}" == virtual-workspaces ]] &&
      ! kubectl get customresourcedefinition clusteraccesses.gateway.platform-mesh.io >/dev/null 2>&1; then
      force_delete_helmrelease "${release}"
    else
      delete_helmrelease "${release}"
    fi
  done

  # marketplace creates ClusterAccess objects whose finalizers are
  # handled by kubernetes-graphql-gateway. Keep the gateway running until all
  # other application releases, including marketplace, are gone.
  if kubectl --namespace "${namespace}" get helmrelease kubernetes-graphql-gateway >/dev/null 2>&1; then
    delete_helmrelease kubernetes-graphql-gateway
  fi

  # Database finalization needs PostgreSQL; shard finalization needs the root
  # shard. Remove these first, while infra and its controllers still exist.
  delete_controller_resources databases.postgresql.cnpg.io Database
  delete_controller_resources shards.operator.kcp.io Shard

  if kubectl --namespace "${namespace}" get helmrelease infra >/dev/null 2>&1; then
    delete_helmrelease infra
  fi
  if kubectl --namespace "${namespace}" get helmrelease kcp-operator >/dev/null 2>&1; then
    delete_helmrelease kcp-operator
  fi
fi

delete_controller_resources databases.postgresql.cnpg.io Database
delete_controller_resources shards.operator.kcp.io Shard
delete_controller_resources etcds.druid.gardener.cloud Etcd

# These resources have controller-specific finalizers. Delete them while the
# Flux source-controller and OCM controller from prerequisites are still alive.
delete_controller_resources ocirepositories.source.toolkit.fluxcd.io OCIRepository
delete_controller_resources resources.delivery.ocm.software "OCM Resource"
delete_controller_resources components.delivery.ocm.software "OCM Component"
delete_controller_resources repositories.delivery.ocm.software "OCM Repository"

# PMO is stopped, so remove its finalizers after all managed releases have been
# uninstalled. This prevents the PlatformMesh resource from blocking teardown.
mapfile -t platform_meshes < <(
  kubectl --namespace "${namespace}" get platformmesh \
    --output name \
    --ignore-not-found 2>/dev/null || true
)
for platform_mesh in "${platform_meshes[@]}"; do
  [[ -n "${platform_mesh}" ]] || continue
  echo "Removing finalizers from ${platform_mesh}..."
  kubectl --namespace "${namespace}" patch "${platform_mesh}" \
    --type=merge \
    --patch '{"metadata":{"finalizers":[]}}'
  kubectl --namespace "${namespace}" delete "${platform_mesh}" --ignore-not-found
done

uninstall_release() {
  local release=$1

  if helm status "${release}" --namespace "${namespace}" >/dev/null 2>&1; then
    echo "Uninstalling Helm release ${release}..."
    helm uninstall "${release}" --namespace "${namespace}" --timeout "${timeout}"
  fi
}

uninstall_release platform-mesh-operator
uninstall_release platform-mesh-prerequisites

finish_namespace_cleanup
