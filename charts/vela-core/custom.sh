#!/bin/bash
set -x

CHART_DIRECTORY=$1
[ ! -d "$CHART_DIRECTORY" ] && echo "custom shell: error, miss CHART_DIRECTORY $CHART_DIRECTORY " && exit 1

cd $CHART_DIRECTORY
echo "custom shell: CHART_DIRECTORY $CHART_DIRECTORY"
echo "CHART_DIRECTORY $(ls)"

#========================= add your customize bellow ====================
#===============================

set -o errexit
set -o pipefail
set -o nounset

os=$(uname)
sed_in_place=(-i)
if [ "$os" = "Darwin" ]; then
    sed_in_place+=('')
fi

if ! which yq &>/dev/null ; then
    echo " 'yq' no found"
    if [ "$(uname)" == "Darwin" ];then
      exit 1
    fi
    echo "try to install..."
    YQ_VERSION=v4.30.6
    YQ_BINARY="yq_$(uname | tr 'A-Z' 'a-z')_amd64"
    wget https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/${YQ_BINARY}.tar.gz -O /tmp/yq.tar.gz &&
     tar -xzf /tmp/yq.tar.gz -C /tmp &&
     mv /tmp/${YQ_BINARY} /usr/bin/yq
fi

echo '
{{- define "global.images.image" -}}
{{- $registryName := .imageRoot.registry -}}
{{- $repositoryName := .imageRoot.repository -}}
{{- $tag := .imageRoot.tag | toString -}}
{{- if .global }}
    {{- if .global.imageRegistry }}
     {{- $registryName = .global.imageRegistry -}}
    {{- end -}}
    {{- if and .global.repository (eq $repositoryName "") }}
     {{- $repositoryName = .global.repository -}}
    {{- end -}}
    {{- if and .global.tag (eq $tag "")}}
     {{- $tag = .global.tag -}}
    {{- end -}}
{{- end -}}
{{- if .tag }}
    {{- if .tag.imageTag }}
     {{- $tag = .tag.imageTag -}}
    {{- end -}}
{{- end -}}
{{- if $registryName }}
{{- printf "%s/%s:%s" $registryName $repositoryName $tag -}}
{{- else -}}
{{- printf "%s:%s" $repositoryName $tag -}}
{{- end -}}
{{- end -}}

{{- define "dce.velaCore.builtinDefinitionsJobImage" -}}
{{- $job := include "kubevela.builtinDefinitionsJobValues" . | fromYaml -}}
{{- include "global.images.image" (dict "imageRoot" $job.image) -}}
{{- end -}}
'>>charts/vela-core/templates/_helpers.tpl

yq -i '.keywords[0]="oam"' Chart.yaml

yq -i '
  .vela-core.image.registry = "docker.m.daocloud.io" |
  .vela-core.image.repository = "oamdev/vela-core"
' values.yaml

# Offline relocation copies platform manifests, so the upstream index digest
# is not available in the destination registry. Keep the version tag.
yq -i '
  with(.multicluster.clusterGateway.image;
    .registry = "docker.m.daocloud.io" |
    .tag |= split("@")[0]
  ) |
  with(.builtinDefinitions.job.image;
    .registry = "docker.m.daocloud.io" |
    .tag |= split("@")[0]
  )
' charts/vela-core/values.yaml

# The definitions are evaluated through tpl, so relok8s can override their images.
definitions=charts/vela-core/definitions
kaniko_image=$(sed -n 's/.*kanikoExecutor: \*"\([^"]*\)" | string.*/\1/p' "$definitions/build-push-image.yaml")
if [ -z "$kaniko_image" ]; then
    echo "Could not find the upstream Kaniko image in build-push-image" >&2
    exit 1
fi
kaniko_image=${kaniko_image%%@*}
kaniko_path=${kaniko_image#*/}
KANIKO_REGISTRY="${kaniko_image%%/*}" KANIKO_REPOSITORY="${kaniko_path%:*}" KANIKO_TAG="${kaniko_path##*:}" yq -i '
  .definitionImages.kaniko.registry = strenv(KANIKO_REGISTRY) |
  .definitionImages.kaniko.repository = strenv(KANIKO_REPOSITORY) |
  .definitionImages.kaniko.tag = strenv(KANIKO_TAG) |
  .definitionImages.velaCLI.registry = "docker.m.daocloud.io" |
  .definitionImages.velaCLI.repository = "oamdev/vela-cli" |
  .definitionImages.velaCLI.tag = .image.tag
' charts/vela-core/values.yaml
yq -i '
  .vela-core.multicluster.clusterGateway.image = load("charts/vela-core/values.yaml").multicluster.clusterGateway.image |
  .vela-core.builtinDefinitions.job.image = load("charts/vela-core/values.yaml").builtinDefinitions.job.image |
  .vela-core.definitionImages = load("charts/vela-core/values.yaml").definitionImages
' values.yaml

# add global images
originGlobalRepository=$(yq ".vela-core.image.repository" values.yaml)
originGlobalTag=$(yq ".vela-core.image.tag" values.yaml)
yq -i "
  .vela-core.global.imageRegistry=\"docker.m.daocloud.io\" |
  .vela-core.global.repository=\"${originGlobalRepository}\" |
  .vela-core.global.tag=\"${originGlobalTag}\"
" values.yaml

# set default values
yq -i "
  .vela-core.applicationRevisionLimit=10
" values.yaml

# remove test
rm -rf charts/vela-core/templates/test

sed "${sed_in_place[@]}" 's?{{ .Values.imageRegistry }}{{ .Values.image.repository }}:{{ .Values.image.tag }}?{{ include "global.images.image" (dict "imageRoot" .Values.image "global" .Values.global) }}?' charts/vela-core/templates/kubevela-controller.yaml
sed "${sed_in_place[@]}" 's?{{ .Values.imageRegistry }}{{ .Values.multicluster.clusterGateway.image.repository }}:{{ .Values.multicluster.clusterGateway.image.tag }}?{{ include "global.images.image" (dict "imageRoot" .Values.multicluster.clusterGateway.image "global" .Values.global) }}?' charts/vela-core/templates/cluster-gateway/cluster-gateway.yaml
sed "${sed_in_place[@]}" 's?{{ $root.Values.imageRegistry }}{{ $job.image.repository }}:{{ $job.image.tag }}?{{ include "dce.velaCore.builtinDefinitionsJobImage" $root }}?' charts/vela-core/templates/builtin-definitions/_job.tpl
sed "${sed_in_place[@]}" \
  -e 's?Specify the kaniko executor image, default to .*?Specify the kaniko executor image. The default comes from the chart values.?' \
  -e 's?kanikoExecutor: \*"[^"]*" | string?kanikoExecutor: *"{{ include "global.images.image" (dict "imageRoot" .Values.definitionImages.kaniko) }}" | string?' \
  "$definitions/build-push-image.yaml"
sed "${sed_in_place[@]}" 's?image: \*"oamdev/vela-cli:[^"]*" | string?image: *"{{ include "global.images.image" (dict "imageRoot" .Values.definitionImages.velaCLI) }}" | string?' "$definitions/vela-cli.yaml"
sed "${sed_in_place[@]}" 's?image: "bitnami/kubectl:latest"?image: "{{ include "dce.velaCore.builtinDefinitionsJobImage" . }}"?' "$definitions/restart-workflow.yaml"
