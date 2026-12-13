#!/usr/bin/env bash
# Checks the security defaults of the opencost chart.
#
# For the default values, and for each values file in .github/configs/secure-defaults,
# the chart is rendered and the check fails if:
#   - a pod template does not meet the restricted Pod Security Standard, as reported by a
#     server-side dry run into a namespace with the pod-security.kubernetes.io labels set;
#   - kube-linter reports a finding with .github/configs/kube-linter.yaml;
#   - the pod or the ServiceAccount automounts the API token, or a container other than
#     the exporter mounts it;
#   - the chart renders no NetworkPolicy that isolates the pod for ingress and egress.
#
# With --install, it then installs the chart into that namespace, where Pod Security
# admission enforces the restricted profile, and checks the running pod.
#
# Needs helm, kubectl and kube-linter, and a test cluster, for example kind.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
chart="${repo_root}/charts/opencost"
values_dir="${repo_root}/.github/configs/secure-defaults"
kube_linter_config="${repo_root}/.github/configs/kube-linter.yaml"
release=opencost
namespace="${SECURE_DEFAULTS_NAMESPACE:-opencost-secure-defaults}"
token_dir=/var/run/secrets/kubernetes.io/serviceaccount
exporter_container=opencost
ui_container=opencost-ui

install=false
for arg in "$@"; do
  case "${arg}" in
    --install) install=true ;;
    *) echo "usage: $0 [--install]" >&2; exit 2 ;;
  esac
done

workdir=$(mktemp -d)
trap 'rm -rf "${workdir}"' EXIT

failures=0
fail() {
  echo "::error::$1: $2"
  failures=$((failures + 1))
}

kubectl create namespace "${namespace}" --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespace "${namespace}" --overwrite \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/warn=restricted

# Prints a field of a single rendered object.
field() {
  kubectl create --dry-run=client -o "jsonpath=$2" -f "$1"
}

check() {
  local name=$1
  shift
  local out="${workdir}/${name}.yaml"
  echo "::group::${name}"

  if ! helm template "${release}" "${chart}" --namespace "${namespace}" "$@" > "${out}"; then
    fail "${name}" "helm template failed"
    echo "::endgroup::"
    return
  fi

  # Restricted Pod Security Standard. Pod Security admission checks the pod templates of
  # workload resources in warn mode, so a server-side dry run reports any violation.
  if ! kubectl apply --dry-run=server --namespace "${namespace}" -f "${out}" > /dev/null 2> "${workdir}/${name}.err"; then
    cat "${workdir}/${name}.err"
    fail "${name}" "server-side dry run failed"
  elif grep -q 'would violate PodSecurity' "${workdir}/${name}.err"; then
    cat "${workdir}/${name}.err"
    fail "${name}" "the pod does not meet the restricted Pod Security Standard"
  fi

  if ! kube-linter lint --config "${kube_linter_config}" "${out}"; then
    fail "${name}" "kube-linter reported findings"
  fi

  # Service account token.
  local deployment="${workdir}/${name}-deployment.yaml"
  helm template "${release}" "${chart}" --namespace "${namespace}" "$@" \
    --show-only templates/deployment.yaml > "${deployment}"
  if [[ "$(field "${deployment}" '{.spec.template.spec.automountServiceAccountToken}')" != "false" ]]; then
    fail "${name}" "the pod automounts the service account token into every container"
  else
    local container mounts exporter_has_token=false
    while read -r container mounts; do
      [[ -n "${container}" ]] || continue
      if [[ ",${mounts}," == *",${token_dir},"* ]]; then
        if [[ "${container}" == "${exporter_container}" ]]; then
          exporter_has_token=true
        else
          fail "${name}" "container ${container} mounts the service account token"
        fi
      fi
    done < <(field "${deployment}" '{range .spec.template.spec.initContainers[*]}{.name}{" "}{range .volumeMounts[*]}{.mountPath}{","}{end}{"\n"}{end}{range .spec.template.spec.containers[*]}{.name}{" "}{range .volumeMounts[*]}{.mountPath}{","}{end}{"\n"}{end}')
    if [[ "${exporter_has_token}" != "true" ]]; then
      fail "${name}" "the exporter container does not mount the service account token"
    fi
  fi

  local serviceaccount="${workdir}/${name}-serviceaccount.yaml"
  if helm template "${release}" "${chart}" --namespace "${namespace}" "$@" \
    --show-only templates/serviceaccount.yaml > "${serviceaccount}" 2> /dev/null; then
    if [[ "$(field "${serviceaccount}" '{.automountServiceAccountToken}')" != "false" ]]; then
      fail "${name}" "the ServiceAccount automounts its token"
    fi
  else
    fail "${name}" "the chart renders no ServiceAccount"
  fi

  # NetworkPolicy. kube-linter (dangling-networkpolicy, non-isolated-pod) checks that it
  # selects the pod.
  local networkpolicy="${workdir}/${name}-networkpolicy.yaml"
  if helm template "${release}" "${chart}" --namespace "${namespace}" "$@" \
    --show-only templates/networkpolicy.yaml > "${networkpolicy}" 2> /dev/null \
    && [[ "$(field "${networkpolicy}" '{.kind}')" == "NetworkPolicy" ]]; then
    local policy_types
    policy_types=$(field "${networkpolicy}" '{.spec.policyTypes[*]}')
    if [[ " ${policy_types} " != *" Ingress "* || " ${policy_types} " != *" Egress "* ]]; then
      fail "${name}" "the NetworkPolicy does not cover both ingress and egress"
    fi
  else
    fail "${name}" "the chart renders no NetworkPolicy"
  fi

  echo "::endgroup::"
}

check default
for values in "${values_dir}"/*.yaml; do
  check "$(basename "${values}" .yaml)" --values "${values}"
done

if [[ "${failures}" -gt 0 ]]; then
  echo "${failures} secure defaults check(s) failed"
  exit 1
fi
echo "Secure defaults checks passed for the rendered chart"

if [[ "${install}" != "true" ]]; then
  exit 0
fi

# Install with the default values, using the collector data source so that no
# Prometheus is needed. Pod Security admission enforces the restricted profile in
# the namespace, so the pod is only created if it meets it.
echo "::group::install"
if ! helm install "${release}" "${chart}" --namespace "${namespace}" \
  --set opencost.exporter.collectorDataSource.enabled=true \
  --wait --timeout 10m; then
  kubectl get events --namespace "${namespace}" --sort-by=.lastTimestamp || true
  kubectl describe pods --namespace "${namespace}" || true
  fail install "the chart did not install in a namespace that enforces the restricted profile"
fi
echo "::endgroup::"

if [[ "${failures}" -eq 0 ]]; then
  echo "::group::running pod"
  if ! kubectl exec --namespace "${namespace}" "deploy/${release}" -c "${exporter_container}" -- \
    test -s "${token_dir}/token"; then
    fail install "the exporter container has no service account token"
  fi
  if ! kubectl exec --namespace "${namespace}" "deploy/${release}" -c "${ui_container}" -- \
    test ! -e "${token_dir}/token"; then
    fail install "the UI container has a service account token"
  fi
  # The UI proxies API requests through the Service, back to the same pod, which the
  # NetworkPolicy must allow.
  if ! kubectl exec --namespace "${namespace}" "deploy/${release}" -c "${ui_container}" -- \
    wget -q -O /dev/null -T 10 "http://127.0.0.1:9090/model/healthz"; then
    fail install "the UI cannot reach the API through the Service"
  fi
  echo "::endgroup::"
fi

if [[ "${failures}" -gt 0 ]]; then
  echo "${failures} secure defaults check(s) failed"
  exit 1
fi
echo "Secure defaults checks passed for the installed chart"
