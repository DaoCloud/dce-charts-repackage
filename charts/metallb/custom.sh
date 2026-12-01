#!/bin/bash

CHART_DIRECTORY=$1
[ ! -d "$CHART_DIRECTORY" ] && echo "custom shell: error, miss CHART_DIRECTORY $CHART_DIRECTORY " && exit 1

cd $CHART_DIRECTORY
echo "custom shell: CHART_DIRECTORY $CHART_DIRECTORY"
echo "CHART_DIRECTORY: $(ls)"

#========================= add your customize bellow ====================
#===============================

set -o errexit
set -o pipefail
set -o nounset

if ! which yq &>/dev/null ; then
    echo " 'yq' no found, try to install..."
    YQ_VERSION=v4.30.6
    YQ_BINARY="yq_$(uname | tr 'A-Z' 'a-z')_amd64"
    wget https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/${YQ_BINARY}.tar.gz -O /tmp/yq.tar.gz &&
     tar -xzf /tmp/yq.tar.gz -C /tmp &&
     mv /tmp/${YQ_BINARY} /usr/bin/yq
fi

if ! which helm-docs &>/dev/null ; then
    echo " 'helm-docs' no found, try to install..."
    wget https://github.com/norwoodj/helm-docs/releases/download/v1.11.0/helm-docs_1.11.0_Linux_x86_64.tar.gz -O /tmp/helm-docs_1.11.0_Linux_x86_64.tar.gz &&
     tar -xzf /tmp/helm-docs_1.11.0_Linux_x86_64.tar.gz -C /tmp &&
     mv /tmp/helm-docs /usr/local/bin/helm-docs
fi

export CHART_VERSION=$(helm show chart charts/metallb | grep '^version' |grep -E '[0-9].*.[0-9]' | awk -F ':' '{print $2}' | tr -d ' ')
export IMAGE_VERSION="v${CHART_VERSION}"
export FRRK8S_IMAGE_VERSION="v$(yq '.appVersion' charts/metallb/charts/frr-k8s/Chart.yaml | sed 's/^v//')"

echo "CHART_VERSION: ${CHART_VERSION}"
echo "IMAGE_VERSION: ${IMAGE_VERSION}"
echo "FRRK8S_IMAGE_VERSION: ${FRRK8S_IMAGE_VERSION}"

yq -i '
   .metallb.prometheus.rbacPrometheus=false |
   .metallb.prometheus.serviceMonitor.speaker.additionalLabels."operator.insight.io/managed-by"="insight" |
   .metallb.prometheus.serviceMonitor.controller.additionalLabels."operator.insight.io/managed-by"="insight" |
   .metallb.prometheus.prometheusRule.additionalLabels."operator.insight.io/managed-by"="insight" |
   .metallb.controller.image.tag=strenv(IMAGE_VERSION) |
   .metallb.controller.image.registry="quay.m.daocloud.io" |
   .metallb.controller.image.repository="metallb/controller" |
   .metallb.controller.resources.requests.cpu="50m" |
   .metallb.controller.resources.requests.memory="100Mi" |
   .metallb.controller.resources.limits.cpu="500m" |
   .metallb.controller.resources.limits.memory="500Mi" |
   .metallb.speaker.image.registry="quay.m.daocloud.io" |
   .metallb.speaker.image.repository="metallb/speaker" |
   .metallb.speaker.image.tag=strenv(IMAGE_VERSION) |
   .metallb.speaker.resources.requests.cpu="60m" |
   .metallb.speaker.resources.requests.memory="80Mi" |
   .metallb.speaker.resources.limits.cpu="200m" |
   .metallb.speaker.resources.limits.memory="300Mi" |
   .metallb.speaker.frr.enabled=false |
   .metallb.speaker.frr.image.registry="quay.m.daocloud.io" |
   .metallb.speaker.frr.image.repository="frrouting/frr" |
   .metallb.frrk8s.enabled=false |
   .metallb."frr-k8s".frrk8s.image.registry="quay.m.daocloud.io" |
   .metallb."frr-k8s".frrk8s.image.repository="metallb/frr-k8s" |
   .metallb."frr-k8s".frrk8s.image.tag=strenv(FRRK8S_IMAGE_VERSION) |
   .metallb."frr-k8s".frrk8s.frr.image.registry="quay.m.daocloud.io" |
   .metallb."frr-k8s".frrk8s.frr.image.repository="frrouting/frr"
' values.yaml

# change origin chart template:
if [ "$(uname)" == "Darwin" ];then
  sed  -i '' 's?{{ .Values.controller.image.repository }}?{{ .Values.controller.image.registry }}/{{ .Values.controller.image.repository }}?'   charts/metallb/templates/controller.yaml
  sed  -i '' 's?{{ .Values.speaker.image.repository }}?{{ .Values.speaker.image.registry }}/{{ .Values.speaker.image.repository }}?'   charts/metallb/templates/speaker.yaml
  sed  -i '' 's?{{ .Values.speaker.frr.image.repository }}?{{ .Values.speaker.frr.image.registry }}/{{ .Values.speaker.frr.image.repository }}?'   charts/metallb/templates/speaker.yaml
  sed  -i '' 's?{{ .Values.frrk8s.image.repository }}?{{ .Values.frrk8s.image.registry }}/{{ .Values.frrk8s.image.repository }}?g'   charts/metallb/charts/frr-k8s/templates/*.yaml
  sed  -i '' 's?{{ .Values.frrk8s.frr.image.repository }}?{{ .Values.frrk8s.frr.image.registry }}/{{ .Values.frrk8s.frr.image.repository }}?g'   charts/metallb/charts/frr-k8s/templates/*.yaml
else
  sed  -i  's?{{ .Values.controller.image.repository }}?{{ .Values.controller.image.registry }}/{{ .Values.controller.image.repository }}?'   charts/metallb/templates/controller.yaml
  sed  -i  's?{{ .Values.speaker.image.repository }}?{{ .Values.speaker.image.registry }}/{{ .Values.speaker.image.repository }}?'   charts/metallb/templates/speaker.yaml
  sed  -i  's?{{ .Values.speaker.frr.image.repository }}?{{ .Values.speaker.frr.image.registry }}/{{ .Values.speaker.frr.image.repository }}?'   charts/metallb/templates/speaker.yaml
  sed  -i  's?{{ .Values.frrk8s.image.repository }}?{{ .Values.frrk8s.image.registry }}/{{ .Values.frrk8s.image.repository }}?g'   charts/metallb/charts/frr-k8s/templates/*.yaml
  sed  -i  's?{{ .Values.frrk8s.frr.image.repository }}?{{ .Values.frrk8s.frr.image.registry }}/{{ .Values.frrk8s.frr.image.repository }}?g'   charts/metallb/charts/frr-k8s/templates/*.yaml
fi

yq -i '
   .version=strenv(CHART_VERSION) |
   .appVersion=strenv(CHART_VERSION) |
   .dependencies[0].version=strenv(CHART_VERSION)
' Chart.yaml

# Auto README.md
mv README.md readme
helm-docs
LINE=$(cat README.md | grep -n 'helm-docs' | awk -F ':' '{print $1}')
eval sed '${LINE}d' README.md > README.tmp
echo "" >> README.tmp
cat readme >> README.tmp
# sed -n '$(LINE)p' README.md >> README.tmp

mv README.tmp README.md
rm readme

exit 0


