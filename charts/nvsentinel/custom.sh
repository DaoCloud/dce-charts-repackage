#!/usr/bin/env bash

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
CHART_DIRECTORY=${1:-}
[ -d "$CHART_DIRECTORY" ] || {
  echo "custom shell: error, miss CHART_DIRECTORY $CHART_DIRECTORY"
  exit 1
}

cd "$CHART_DIRECTORY"

set -o errexit
set -o nounset
set -o pipefail

command -v yq >/dev/null || {
  echo "custom shell: error, yq is required"
  exit 1
}
command -v perl >/dev/null || {
  echo "custom shell: error, perl is required"
  exit 1
}

export VERSION
export CUSTOM_VERSION="${CUSTOM_VERSION:-$VERSION}"
export GPU_HEALTH_RECORDER_REPO="${GPU_HEALTH_RECORDER_REPO:-oci://release.daocloud.io/nvsentinel/charts}"
export GPU_HEALTH_RECORDER_CHART="${GPU_HEALTH_RECORDER_CHART:-gpu-health-recorder}"
export GPU_HEALTH_RECORDER_VERSION="${GPU_HEALTH_RECORDER_VERSION:-0.1.0-rc.3}"

# Rewrite both registry-qualified repositories and separate registry/repository
# image settings. Upstream leaves several component tags empty so they fall back
# to the chart appVersion; make those tags explicit for relok8s. NVSentinel's
# MongoDB store is switched to the vendored Percona Server for MongoDB Operator
# below because the legacy Bitnami MongoDB image is amd64-only.
# Keep slurm-drain-monitor's tag unchanged so it stays pinned to upstream's tag.
mirror_values() {
  local values_file=$1

  perl -pi -e '
    s/(?<![A-Za-z0-9_.-])ghcr\.io\//ghcr.m.daocloud.io\//g;
    s/(?<![A-Za-z0-9_.-])docker\.io\//docker.m.daocloud.io\//g;
    s/(?<![A-Za-z0-9_.-])quay\.io\//quay.m.daocloud.io\//g;
    s/(?<![A-Za-z0-9_.-])nvcr\.io\//nvcr.m.daocloud.io\//g;
    s/(?<![A-Za-z0-9_.-])(?<!m\.daocloud\.io\/)public\.ecr\.aws\//m.daocloud.io\/public.ecr.aws\//g;
    s/(?<![A-Za-z0-9_.-])(?<!\/)percona\//docker.m.daocloud.io\/percona\//g;
    s/((?:repository|image):\s*["'"'"']?(?:docker\.m\.daocloud\.io\/)?)bitnami\//$1bitnamilegacy\//g;
    s/(?:registry|imageRegistry):\s*["'"'"']?\Kdocker\.io(?=["'"'"']?\s*$)/docker.m.daocloud.io/g;
  ' "$values_file"

  VERSION="$VERSION" yq -i '(
    .. | select(tag == "!!map" and has("repository") and (.repository | tag == "!!str") and
      ((.repository | test("^ghcr\\.m\\.daocloud\\.io/")) or
       (.repository | test("^docker\\.m\\.daocloud\\.io/")) or
       (.repository | test("^quay\\.m\\.daocloud\\.io/")) or
       (.repository | test("^nvcr\\.m\\.daocloud\\.io/")) or
       (.repository | test("^m\\.daocloud\\.io/public\\.ecr\\.aws/"))) and
      ((.repository | test("/slurm-drain-monitor$") | not)) and
      has("tag") and .tag == "") | .tag
  ) = strenv(VERSION)' "$values_file"

  VERSION="$VERSION" yq -i '(
    .. | select(tag == "!!map" and has("repository") and (.repository | tag == "!!str") and
      ((.repository | test("^ghcr\\.m\\.daocloud\\.io/")) or
       (.repository | test("^docker\\.m\\.daocloud\\.io/")) or
       (.repository | test("^quay\\.m\\.daocloud\\.io/")) or
       (.repository | test("^nvcr\\.m\\.daocloud\\.io/")) or
       (.repository | test("^m\\.daocloud\\.io/public\\.ecr\\.aws/"))) and
      ((.repository | test("/slurm-drain-monitor$") | not)) and
      .tag == null)
  ) |= (.tag = strenv(VERSION))' "$values_file"
}

# Rewrite every values profile shipped by the chart, including values-full.yaml
# and the Tilt profiles used to exercise optional modules.
while IFS= read -r -d '' values_file; do
  mirror_values "$values_file"
done < <(find . -type f -name 'values*.yaml' -print0)

# Keep the Percona selection in the mongodb-store subchart defaults below.
# Profile files inherit those defaults; remove profile-local mode flags so they
# do not duplicate the implementation choice or drift on future upgrades.
while IFS= read -r -d '' values_file; do
  if yq -e 'has("mongodb-store")' "$values_file" >/dev/null 2>&1; then
    yq -i '
      del(."mongodb-store".useBitnami, ."mongodb-store".usePerconaOperator)
    ' "$values_file"
  fi
done < <(find . -type f -name 'values*.yaml' -print0)

# Relok8s does not support image paths addressed through list indexes such as
# initContainers[0]. Keep the upstream initContainers list shape, but expose
# named image aliases and make each list item reference its alias. This is the
# same pattern used by the Velero repackaging flow.
while IFS= read -r -d '' values_file; do
  if yq -e '
    .initContainers[0].image.repository != null and
    .initContainers[1].image.repository != null and
    .initContainers[2].image.repository != null
  ' "$values_file" >/dev/null 2>&1; then
    yq -i '
      .image.initContainers = {
        "dcgmDiag": .initContainers[0].image,
        "ncclLoopback": .initContainers[1].image,
        "ncclAllreduce": .initContainers[2].image
      } |
      .initContainers[0].image = "{{ .Values.image.initContainers.dcgmDiag.repository }}:{{ .Values.image.initContainers.dcgmDiag.tag }}" |
      .initContainers[1].image = "{{ .Values.image.initContainers.ncclLoopback.repository }}:{{ .Values.image.initContainers.ncclLoopback.tag }}" |
      .initContainers[2].image = "{{ .Values.image.initContainers.ncclAllreduce.repository }}:{{ .Values.image.initContainers.ncclAllreduce.tag }}"
    ' "$values_file"
  elif yq -e '
    .preflight.initContainers[0].image.repository != null and
    .preflight.initContainers[1].image.repository != null and
    .preflight.initContainers[2].image.repository != null
  ' "$values_file" >/dev/null 2>&1; then
    yq -i '
      .preflight.image.initContainers = {
        "dcgmDiag": .preflight.initContainers[0].image,
        "ncclLoopback": .preflight.initContainers[1].image,
        "ncclAllreduce": .preflight.initContainers[2].image
      } |
      .preflight.initContainers[0].image = "{{ .Values.image.initContainers.dcgmDiag.repository }}:{{ .Values.image.initContainers.dcgmDiag.tag }}" |
      .preflight.initContainers[1].image = "{{ .Values.image.initContainers.ncclLoopback.repository }}:{{ .Values.image.initContainers.ncclLoopback.tag }}" |
      .preflight.initContainers[2].image = "{{ .Values.image.initContainers.ncclAllreduce.repository }}:{{ .Values.image.initContainers.ncclAllreduce.tag }}"
    ' "$values_file"
  fi
done < <(find . -type f -name 'values*.yaml' -print0)

# The preflight chart resolves image maps itself. Evaluate the new template
# strings before formatting the generated init container objects.
while IFS= read -r -d '' helper_file; do
  perl -pi -e 's/\{\{- \$image -\}\}/{{- tpl \$image \$root -}}/' "$helper_file"
done < <(find . -path '*/charts/preflight/templates/_helpers.tpl' -type f -print0)

# PSMDB also accepts sidecars as a list. Keep that upstream list shape, but
# expose the sidecar image through a named map in the mongodb-store values and
# let the PSMDB template evaluate the templated list before writing the custom
# resource. This mirrors the preflight/Velero workaround without changing the
# chart's public layout.
PSMDB_VALUES=$(find . -path '*/charts/mongodb-store/values.yaml' -print -quit)
if [ -n "$PSMDB_VALUES" ]; then
  # Use the existing Percona implementation instead of the Bitnami MongoDB
  # dependency. The Percona images published for this chart are multi-arch.
  yq -i '
    .useBitnami = false |
    .usePerconaOperator = true
  ' "$PSMDB_VALUES"
fi

if [ -n "$PSMDB_VALUES" ] && yq -e '
  ."psmdb-db".replsets.rs0.sidecars[0].image != null
' "$PSMDB_VALUES" >/dev/null 2>&1; then
  yq -i '
    ."psmdb-db".image.sidecars.mongodbExporter =
      ."psmdb-db".replsets.rs0.sidecars[0].image |
    ."psmdb-db".replsets.rs0.sidecars[0].image =
      "{{ .Values.image.sidecars.mongodbExporter }}"
  ' "$PSMDB_VALUES"
fi

while IFS= read -r -d '' psmdb_template; do
  perl -pi -e \
    's/\{\{ \$replset\.sidecars \| toYaml \| indent 6 \}\}/{{ tpl (\$replset.sidecars | toYaml) \$ | indent 6 }}/' \
    "$psmdb_template"
done < <(find . -path '*/charts/psmdb-db/templates/cluster.yaml' -type f -print0)

# The external MongoDB setup job has a source-registry fallback directly in a
# template. Rewrite template literals as well as values-driven image settings.
while IFS= read -r -d '' template_file; do
  perl -pi -e '
    s/(?<![A-Za-z0-9_.-])ghcr\.io\//ghcr.m.daocloud.io\//g;
    s/(?<![A-Za-z0-9_.-])quay\.io\//quay.m.daocloud.io\//g;
    s/(?<![A-Za-z0-9_.-])nvcr\.io\//nvcr.m.daocloud.io\//g;
    s/(?<![A-Za-z0-9_.-])(?<!m\.daocloud\.io\/)public\.ecr\.aws\//m.daocloud.io\/public.ecr.aws\//g;
  ' "$template_file"
done < <(find . -path '*/templates/*' -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.tpl' \) -print0)

# Bundle the DaoCloud gpu-health-recorder RC chart inside the nvsentinel
# subchart so a single release installs both NVSentinel and the gRPC recorder.
rm -rf "charts/nvsentinel/charts/${GPU_HEALTH_RECORDER_CHART}"
helm pull "${GPU_HEALTH_RECORDER_REPO}/${GPU_HEALTH_RECORDER_CHART}" \
  --version "${GPU_HEALTH_RECORDER_VERSION}" \
  --untar --untardir charts/nvsentinel/charts

# Auto-derive datastore ConfigMap, credentials Secret, and TLS certificate
# settings from nvsentinel.global.datastore (or in-cluster MongoDB defaults)
# unless overridden explicitly under nvsentinel.gpu-health-recorder.nvsentinel.
yq -i '
  .nvsentinel.datastoreConfigMap = "" |
  .nvsentinel.clientCertSecret = "" |
  .nvsentinel.certKeys = {}
' "charts/nvsentinel/charts/${GPU_HEALTH_RECORDER_CHART}/values.yaml"

# Wire the DCE progressive automation model (global.actionScope,
# global.remediationMode, global.postRemediationValidation) into the subchart.
# Remove Chart.yaml condition gates on the 6 scope-managed subcharts so their
# templates can be controlled dynamically by global.actionScope while keeping
# full fallback compatibility when global.actionScope is empty.
GPU_HEALTH_RECORDER_VERSION="$GPU_HEALTH_RECORDER_VERSION" yq -i '
  (.dependencies[] | select(
    .name == "fault-quarantine" or
    .name == "node-drainer" or
    .name == "fault-remediation" or
    .name == "janitor" or
    .name == "janitor-provider" or
    .name == "lifecycle-manager"
  )) |= del(.condition) |
  .dependencies += [{
    "condition": "global.gpuHealthRecorder.enabled",
    "name": "gpu-health-recorder",
    "repository": "",
    "version": strenv(GPU_HEALTH_RECORDER_VERSION)
  }]
' charts/nvsentinel/Chart.yaml

cp "${SCRIPT_DIR}/patches/templates/_repackage_helpers.tpl" charts/nvsentinel/templates/
cp "${SCRIPT_DIR}/patches/templates/repackage-validation.yaml" charts/nvsentinel/templates/
cp "${SCRIPT_DIR}/patches/templates/gpu-health-recorder-networkpolicy.yaml" charts/nvsentinel/templates/
bash "${SCRIPT_DIR}/patches/apply_repackage_patches.sh" charts/nvsentinel

# Align subchart default values with the DCE repackage keys so both
# chart-override-check and direct subchart overrides stay consistent.
yq -i '
  .global.mongodbStore.enabled = true |
  .global.gpuHealthRecorder.enabled = false |
  .global.actionScope = "detect-only" |
  .global.remediationMode = "single-gpu" |
  .global.postRemediationValidation.enabled = false
' charts/nvsentinel/values.yaml

yq -i '
  .builtinRuleToggles.gpu = "warn" |
  .builtinRuleToggles.syslog = "warn" |
  .builtinRuleToggles.nic = "auto" |
  .builtinRuleToggles.k8sObject = "auto"
' charts/nvsentinel/charts/fault-quarantine/values.yaml

yq -i '
  .defaultDrainMode = "AllowCompletion"
' charts/nvsentinel/charts/node-drainer/values.yaml

# Expose the DCE form fields and cluster defaults in the wrapper values.yaml so
# they align with values.schema.json and provide out-of-the-box defaults for
# DCE clusters (detect-only scope, host NVIDIA driver, single-member Percona
# MongoDB, and generic reboot provider).
yq -i '
  .nvsentinel.global.mongodbStore.enabled = true |
  .nvsentinel.global.gpuHealthRecorder.enabled = false |
  .nvsentinel.global.actionScope = "detect-only" |
  .nvsentinel.global.remediationMode = "single-gpu" |
  .nvsentinel.global.postRemediationValidation.enabled = false |
  .nvsentinel."gpu-health-monitor".dcgmFieldsMonitoring.gpuTempLimitMonitoringEnabled = true |
  .nvsentinel."gpu-health-monitor".dcgmFieldsMonitoring.gpuTempLimitStoreOnly = true |
  .nvsentinel."syslog-health-monitor".enabledChecks = ["SysLogsXIDError", "SysLogsSXIDError", "SysLogsGPUFallenOff"] |
  .nvsentinel."fault-quarantine".builtinRuleToggles.gpu = "warn" |
  .nvsentinel."fault-quarantine".builtinRuleToggles.syslog = "warn" |
  .nvsentinel."fault-quarantine".builtinRuleToggles.nic = "auto" |
  .nvsentinel."fault-quarantine".builtinRuleToggles.k8sObject = "auto" |
  .nvsentinel."fault-quarantine".circuitBreaker.enabled = true |
  .nvsentinel."fault-quarantine".circuitBreaker.maxCordonedNodes = 0 |
  .nvsentinel."fault-quarantine".circuitBreaker.percentage = 50 |
  .nvsentinel."node-drainer".defaultDrainMode = "AllowCompletion" |
  .nvsentinel."node-drainer".deleteAfterTimeoutMinutes = 60 |
  .nvsentinel."node-drainer".drainGPUPods = false |
  .nvsentinel."fault-remediation".maxRemediationAttempts = 2 |
  .nvsentinel."janitor-provider".csp.provider = "generic"
' values.yaml

LABELER_VALUES=charts/nvsentinel/charts/labeler/values.yaml
if [ -f "$LABELER_VALUES" ] && yq -e '.assumeDriverInstalled != null' "$LABELER_VALUES" >/dev/null 2>&1; then
  yq -i '
    .nvsentinel.labeler.assumeDriverInstalled = true |
    (.nvsentinel.labeler.assumeDriverInstalled | key) head_comment =
      "True when the NVIDIA driver is installed on the host. The labeler then marks\nevery GPU node with nvsentinel.dgxc.nvidia.com/driver.installed=true. Without\nthat label the gpu-health-monitor, syslog-health-monitor and\nmetadata-collector DaemonSets schedule no Pods. Set to false when the GPU\nOperator driver container installs the driver, so the label follows the\ndriver Pods instead."
  ' values.yaml
fi

JANITOR_VALUES=charts/nvsentinel/charts/janitor/values.yaml
if [ -f "$JANITOR_VALUES" ] && yq -e '.config.controllers.gpuReset.resetJob.hostDriverRootPath != null' "$JANITOR_VALUES" >/dev/null 2>&1; then
  yq -i '
    .nvsentinel.janitor.config.controllers.gpuReset.resetJob.hostDriverRootPath = "/" |
    (.nvsentinel.janitor.config.controllers.gpuReset.resetJob.hostDriverRootPath | key) head_comment =
      "Host path mounted into the GPU reset Job at driverRoot. Set to \"/\" for\nhost-installed NVIDIA drivers (matching labeler.assumeDriverInstalled=true).\nChange back to \"/run/nvidia/driver\" when the GPU Operator driver container\ninstalls the driver."
  ' values.yaml
fi

if [ -n "$PSMDB_VALUES" ]; then
  # Upstream runs three members with a required hostname anti-affinity, which
  # leaves members Pending on clusters with fewer than three nodes.
  yq -i '
    .nvsentinel."mongodb-store"."psmdb-db".unsafeFlags.replsetSize = true |
    (.nvsentinel."mongodb-store"."psmdb-db".unsafeFlags.replsetSize | key) head_comment =
      "Must be true to run the replica set with fewer than 3 or an even number of\nmembers, as the single-member default below does." |
    .nvsentinel."mongodb-store"."psmdb-db".replsets.rs0.size = 1 |
    (.nvsentinel."mongodb-store"."psmdb-db".replsets.rs0.size | key) head_comment =
      "Number of MongoDB replica set members. Use 3 for high availability; each\nmember then needs its own node. Lowering it on an existing installation\ndoes not delete the PVCs of the removed members."
  ' values.yaml
fi

# charts-syncer relocates images by rewriting the wrapper chart's values.yaml:
# once the wrapper values define the subchart key (.nvsentinel), every hint is
# applied to that file, and a hint whose path is missing there is skipped
# without an error. Most NVSentinel images are only defined by nested
# subcharts, so without this step an offline import pushes the images but
# leaves the chart pointing at the source registries. Promote every value
# referenced by the relocation hints into the wrapper values.yaml. Parent
# values take precedence in Helm, so the shallowest chart defining a value wins.
yq_path() {
  local expr="" segment
  for segment in "$@"; do
    expr+=".\"${segment}\""
  done
  printf '%s' "$expr"
}

promote_hint_value() {
  local hint_path=$1
  local -a segments
  IFS='.' read -r -a segments <<<"$hint_path"

  local wrapper_expr
  wrapper_expr=$(yq_path "${segments[@]}")
  if yq -e "${wrapper_expr} != null" values.yaml >/dev/null 2>&1; then
    return 0
  fi

  local chart_dir="charts/${segments[0]}"
  local index=1
  local expr value
  while [ -f "${chart_dir}/values.yaml" ] && [ "$index" -lt "${#segments[@]}" ]; do
    expr=$(yq_path "${segments[@]:$index}")
    if yq -e "${expr} != null" "${chart_dir}/values.yaml" >/dev/null 2>&1; then
      value=$(yq -r "${expr}" "${chart_dir}/values.yaml")
      PROMOTED_VALUE="$value" yq -i "${wrapper_expr} = strenv(PROMOTED_VALUE)" values.yaml
      return 0
    fi
    chart_dir="${chart_dir}/charts/${segments[$index]}"
    index=$((index + 1))
  done

  echo "custom shell: error, relocation hint .${hint_path} is not defined by any chart values" >&2
  return 1
}

if [ -f .relok8s-images.yaml ]; then
  while IFS= read -r hint_path; do
    promote_hint_value "$hint_path"
  done < <(
    perl -ne 'print "$1\n" while /\{\{\s*\.([^\s}]+)\s*\}\}/g' .relok8s-images.yaml |
      LC_ALL=C sort -u
  )
fi

# Set the repackaged chart version (e.g. 1.31.0-1) and required keywords.
# Keep values.schema.json and README.md from parent/ intact.
CUSTOM_VERSION="$CUSTOM_VERSION" yq -i '
  .version = strenv(CUSTOM_VERSION) |
  .keywords = ["gpu", "monitoring", "nvsentinel"]
' Chart.yaml
