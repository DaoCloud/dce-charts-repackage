#!/bin/bash
set -euo pipefail

KIND_KUBECONFIG=$1
[ -f "$KIND_KUBECONFIG" ] || { echo "error, failed to find kubeconfig $KIND_KUBECONFIG"; exit 1; }

helm repo update chart-museum --kubeconfig "$KIND_KUBECONFIG"

# Kind has no NVIDIA GPUs. Render the packaged chart to exercise its values validation.
chart_dir="$(dirname "$0")/../../charts/nvidia-vgpu/nvidia-vgpu"
helm template nvidia-vgpu chart-museum/nvidia-vgpu \
  --version "$(yq -r '.version' "$chart_dir/Chart.yaml")" \
  --kube-version "${K8S_VERSION:-v1.30.0}" \
  --kubeconfig "$KIND_KUBECONFIG" >/dev/null
