#!/usr/bin/env bash
# Apply deterministic DCE repackage template patches to the upstream nvsentinel subchart.

set -o errexit
set -o nounset
set -o pipefail

ROOT=${1:-}
if [ -z "$ROOT" ] || [ ! -f "${ROOT}/Chart.yaml" ]; then
  echo "usage: $0 <nvsentinel-subchart-dir>" >&2
  exit 1
fi

command -v perl >/dev/null || {
  echo "apply_repackage_patches.sh: error, perl is required" >&2
  exit 1
}

replace_exact() {
  local file=$1
  local expected_count=$2
  local old=$3
  local new=$4

  OLD="$old" NEW="$new" EXPECTED="$expected_count" perl -0777 -i -e '
    my $old = $ENV{OLD};
    my $new = $ENV{NEW};
    my $expected = $ENV{EXPECTED};
    my $content = do { local $/; <> };
    my $count = 0;
    my $pos = 0;
    while ((my $idx = index($content, $old, $pos)) != -1) {
      $count++;
      $pos = $idx + length($old);
    }
    if ($count != $expected) {
      die "apply_repackage_patches.sh: $ARGV: expected $expected occurrence(s) of patch snippet, found $count:\n$old\n";
    }
    my $out = "";
    $pos = 0;
    while ((my $idx = index($content, $old, $pos)) != -1) {
      $out .= substr($content, $pos, $idx - $pos) . $new;
      $pos = $idx + length($old);
    }
    $out .= substr($content, $pos);
    print $out;
  ' "$file"
}

wrap_subchart_templates() {
  local subchart_dir=$1
  local helper_name=$2
  local templates_dir="${subchart_dir}/templates"

  if [ ! -d "$templates_dir" ]; then
    echo "apply_repackage_patches.sh: missing templates directory: $templates_dir" >&2
    exit 1
  fi

  local guard="{{- if include \"${helper_name}\" . }}"
  while IFS= read -r -d '' tpl; do
    GUARD="$guard" perl -0777 -i -e '
      my $guard = $ENV{GUARD};
      my $content = do { local $/; <> };
      if (index($content, $guard) == 0) {
        print $content;
        exit 0;
      }
      $content =~ s/\s+\z//;
      print "$guard\n$content\n{{- end }}\n";
    ' "$tpl"
  done < <(find "$templates_dir" -type f \( -name '*.yaml' -o -name '*.yml' \) -print0 | LC_ALL=C sort -z)
}

# 1. Wrap downstream subchart templates with actionScope-aware guards.
wrap_subchart_templates "${ROOT}/charts/fault-quarantine" "nvsentinel.repackage.faultQuarantineEnabled"
wrap_subchart_templates "${ROOT}/charts/node-drainer" "nvsentinel.repackage.nodeDrainerEnabled"
wrap_subchart_templates "${ROOT}/charts/fault-remediation" "nvsentinel.repackage.faultRemediationEnabled"
wrap_subchart_templates "${ROOT}/charts/janitor" "nvsentinel.repackage.janitorEnabled"
wrap_subchart_templates "${ROOT}/charts/janitor-provider" "nvsentinel.repackage.janitorProviderEnabled"
wrap_subchart_templates "${ROOT}/charts/lifecycle-manager" "nvsentinel.repackage.postValidationEnabled"

# 2. Root subchart templates/_helpers.tpl: align lifecycle-manager check.
replace_exact "${ROOT}/templates/_helpers.tpl" 1 \
  '{{- if and ((index (($.Values.global) | default dict) "lifecycleManager") | default dict).enabled ((($lm.controllers) | default dict).maintenanceRequest | default dict).enabled -}}' \
  '{{- if and (include "nvsentinel.repackage.postValidationEnabled" $) ((($lm.controllers) | default dict).maintenanceRequest | default dict).enabled -}}'

# 3. Root subchart templates/platform-connector-deployment-validation.yaml.
replace_exact "${ROOT}/templates/platform-connector-deployment-validation.yaml" 1 \
  '{{- $lmEnabled := and (((.Values.global | default dict).lifecycleManager | default dict).enabled) ((($lm.controllers | default dict).maintenanceRequest | default dict).enabled) }}' \
  '{{- $lmEnabled := and (include "nvsentinel.repackage.postValidationEnabled" .) ((($lm.controllers | default dict).maintenanceRequest | default dict).enabled) }}'

replace_exact "${ROOT}/templates/platform-connector-deployment-validation.yaml" 1 \
'{{- $nodeDrainerEnabled := ($global.nodeDrainer | default dict).enabled }}
{{- $podMapperEnabledRaw := ((index .Values "metadata-collector" | default dict).podMapper | default dict).enabled }}
{{- $podMapperOff := and (not (kindIs "invalid" $podMapperEnabledRaw)) (eq (lower (printf "%v" $podMapperEnabledRaw)) "false") }}
{{- $nd := index .Values "node-drainer" | default dict }}
{{- $globalPartial := $global.partialDrainEnabled }}
{{- $partialRaw := ternary $globalPartial $nd.partialDrainEnabled (not (kindIs "invalid" $globalPartial)) }}' \
'{{- $nodeDrainerEnabled := (include "nvsentinel.repackage.nodeDrainerEnabled" .) }}
{{- $podMapperEnabledRaw := ((index .Values "metadata-collector" | default dict).podMapper | default dict).enabled }}
{{- $podMapperOff := and (not (kindIs "invalid" $podMapperEnabledRaw)) (eq (lower (printf "%v" $podMapperEnabledRaw)) "false") }}
{{- $nd := index .Values "node-drainer" | default dict }}
{{- $partialRaw := include "nvsentinel.repackage.partialDrainEnabled" (dict "global" $global "local" $nd.partialDrainEnabled) }}'

# 4. fault-quarantine templates/clusterrole.yaml: drive validation RBAC from postValidationEnabled.
replace_exact "${ROOT}/charts/fault-quarantine/templates/clusterrole.yaml" 1 \
'{{- if .Values.validation.enabled }}' \
'{{- $scope := include "nvsentinel.repackage.actionScope" . }}
{{- $validationEnabled := ternary (eq (include "nvsentinel.repackage.postValidationEnabled" .) "true") (.Values.validation.enabled) (ne $scope "") }}
{{- if $validationEnabled }}'

# 5. fault-quarantine templates/configmap.yaml: builtinRuleToggles, validation toggle,
#    partialDrainEnabled derivation, and Post-reboot validation expansion when actionScope is set.
FQ_CM="${ROOT}/charts/fault-quarantine/templates/configmap.yaml"
replace_exact "$FQ_CM" 1 \
'    {{- range .Values.ruleSets }}
    [[rule-sets]]
      enabled = {{ if hasKey . "enabled" }}{{ .enabled }}{{ else }}true{{ end }}' \
'    {{- $toggles := .Values.builtinRuleToggles | default dict }}
    {{- range .Values.ruleSets }}
    {{- $origEnabled := true }}
    {{- if hasKey . "enabled" }}
    {{- $origEnabled = .enabled }}
    {{- end }}
    {{- $effectiveEnabled := include "nvsentinel.repackage.ruleToggleEnabled" (dict "toggles" $toggles "name" .name "default" $origEnabled) }}
    [[rule-sets]]
      enabled = {{ $effectiveEnabled }}'

replace_exact "$FQ_CM" 1 \
'    {{- if .Values.validation.enabled }}
    [validation]
      enabled = {{ .Values.validation.enabled }}' \
'    {{- $scope := include "nvsentinel.repackage.actionScope" . }}
    {{- $validationEnabled := ternary (eq (include "nvsentinel.repackage.postValidationEnabled" .) "true") (.Values.validation.enabled) (ne $scope "") }}
    {{- if $validationEnabled }}
    [validation]
      enabled = true'

replace_exact "$FQ_CM" 1 \
'      partialDrainEnabled = {{ if and (hasKey $global "partialDrainEnabled") (not (kindIs "invalid" (index $global "partialDrainEnabled"))) }}{{ $global.partialDrainEnabled }}{{ else if and (hasKey .Values.validation "partialDrainEnabled") (not (kindIs "invalid" (index .Values.validation "partialDrainEnabled"))) }}{{ .Values.validation.partialDrainEnabled }}{{ else }}false{{ end }}' \
'      partialDrainEnabled = {{ include "nvsentinel.repackage.partialDrainEnabled" (dict "global" $global "local" .Values.validation.partialDrainEnabled) }}'

replace_exact "$FQ_CM" 1 \
'    {{- range .Values.validation.ruleSets }}
    [[validation.ruleSets]]' \
'    {{- $remediationMode := include "nvsentinel.repackage.remediationMode" . }}
    {{- range .Values.validation.ruleSets }}
    {{- $ruleName := .name }}
    [[validation.ruleSets]]'

replace_exact "$FQ_CM" 1 \
'      {{- if .match.all }}
      {{- range .match.all }}

      [[validation.ruleSets.match.all]]
        kind = {{ .kind | quote }}
        expression = {{ if contains "\n" .expression }}'\'''\'''\''
            {{ .expression | trim }}
        '\'''\'''\''{{ else }}{{ .expression | quote }}{{ end }}' \
'      {{- if .match.all }}
      {{- range .match.all }}
      {{- $expr := .expression }}
      {{- if and (ne $scope "") (eq $remediationMode "node-reboot") (eq $ruleName "Post-reboot validation") (eq .kind "HealthEvent") (contains "event.recommendedAction in [15, 24]" $expr) }}
        {{- $expr = replace "event.recommendedAction in [15, 24]" "event.recommendedAction in [2, 15, 24]" $expr }}
      {{- end }}

      [[validation.ruleSets.match.all]]
        kind = {{ .kind | quote }}
        expression = {{ if contains "\n" $expr }}'\'''\'''\''
            {{ $expr | trim }}
        '\'''\'''\''{{ else }}{{ $expr | quote }}{{ end }}'

replace_exact "$FQ_CM" 1 \
  '  {{- if and .Values.validation.enabled .Values.validation.templates }}' \
  '  {{- if and $validationEnabled .Values.validation.templates }}'

# 6. fault-remediation templates/clusterrole.yaml & configmap.yaml:
#    single-gpu mode maps COMPONENT_RESET to GPUReset and injects gpureset-template.yaml
#    only when global.actionScope is active (preserving upstream behavior when actionScope == "").
replace_exact "${ROOT}/charts/fault-remediation/templates/clusterrole.yaml" 1 \
'{{- range $actionName, $config := .Values.maintenance.actions }}' \
'{{- $scope := include "nvsentinel.repackage.actionScope" . }}
{{- $remediationMode := include "nvsentinel.repackage.remediationMode" . }}
{{- $useGpuReset := and (ne $scope "") (eq $remediationMode "single-gpu") }}
{{- range $actionName, $rawConfig := .Values.maintenance.actions }}
  {{- $config := $rawConfig }}
  {{- if and $useGpuReset (eq $actionName "COMPONENT_RESET") (eq $rawConfig.kind "RebootNode") }}
    {{- $config = dict "apiGroup" "janitor.dgxc.nvidia.com" "kind" "GPUReset" }}
  {{- end }}'

FR_CM="${ROOT}/charts/fault-remediation/templates/configmap.yaml"
replace_exact "$FR_CM" 1 \
'    # Multi-template remediation configuration
    {{- range $actionName, $config := .Values.maintenance.actions }}' \
'    {{- $scope := include "nvsentinel.repackage.actionScope" . }}
    {{- $remediationMode := include "nvsentinel.repackage.remediationMode" . }}
    {{- $useGpuReset := and (ne $scope "") (eq $remediationMode "single-gpu") }}
    # Multi-template remediation configuration
    {{- range $actionName, $rawConfig := .Values.maintenance.actions }}
    {{- $config := $rawConfig }}
    {{- if and $useGpuReset (eq $actionName "COMPONENT_RESET") (eq $rawConfig.kind "RebootNode") }}
      {{- $config = dict "apiGroup" "janitor.dgxc.nvidia.com" "version" "v1alpha1" "kind" "GPUReset" "scope" "Cluster" "completeConditionType" "Complete" "templateFileName" "gpureset-template.yaml" "equivalenceGroup" "reset" "impactedEntityScope" "GPU_UUID" "supersedingEquivalenceGroups" (list "restart") }}
    {{- end }}'

replace_exact "$FR_CM" 1 \
'  {{- if .Values.logCollector.enabled }}
  log-collector-job.yaml: |' \
'  {{- if and $useGpuReset (not (hasKey (.Values.maintenance.templates | default dict) "gpureset-template.yaml")) }}
  gpureset-template.yaml: |
    apiVersion: {{ "{{ .ApiGroup }}/{{ .Version }}" }}
    kind: GPUReset
    metadata:
      name: {{ "maintenance-{{ .HealthEvent.NodeName }}-{{ .HealthEventID }}" }}
      labels:
        app.kubernetes.io/managed-by: nvsentinel
      annotations:
        nvsentinel.nvidia.com/trace-id: "{{ "{{ .TraceID }}" }}"
        nvsentinel.nvidia.com/span-id: "{{ "{{ .SpanID }}" }}"
        nvsentinel.nvidia.com/ttl: "336h"
    spec:
      nodeName: {{ "{{ .HealthEvent.NodeName }}" }}
      selector:
        uuids:
          - {{ "{{ .ImpactedEntityScopeValue }}" }}
  {{- end }}

  {{- if .Values.logCollector.enabled }}
  log-collector-job.yaml: |'

# 7. node-drainer templates/configmap.yaml: fail-fast drain strategy validation,
#    defaultDrainMode conflict detection, partialDrainEnabled derivation, and wildcard mode.
ND_CM="${ROOT}/charts/node-drainer/templates/configmap.yaml"
replace_exact "$ND_CM" 1 \
'{{- if and .Values.userNamespaces .Values.podDrainPolicies }}
{{- fail "userNamespaces and podDrainPolicies are mutually exclusive; set userNamespaces: [] when using podDrainPolicies" }}
{{- end }}' \
'{{- if and .Values.userNamespaces .Values.podDrainPolicies }}
{{- fail "userNamespaces and podDrainPolicies are mutually exclusive; set userNamespaces: [] when using podDrainPolicies" }}
{{- end }}
{{- $hasUserNs := gt (len (.Values.userNamespaces | default list)) 0 }}
{{- $hasPodPolicies := gt (len (.Values.podDrainPolicies | default list)) 0 }}
{{- $customDrain := .Values.customDrain | default dict }}
{{- $fullClusterCustomDrain := and $customDrain.enabled (not $customDrain.nodeSelector) }}
{{- if and (not $hasUserNs) (not $hasPodPolicies) (not $fullClusterCustomDrain) }}
{{- fail "node-drainer requires at least one drain strategy: configure non-empty userNamespaces, podDrainPolicies, or cluster-wide customDrain (customDrain.enabled=true with empty customDrain.nodeSelector)" }}
{{- end }}
{{- $defaultMode := .Values.defaultDrainMode | default "" }}
{{- $isSingleWildcard := and (eq (len (.Values.userNamespaces | default list)) 1) (eq (index .Values.userNamespaces 0).name "*") }}
{{- if and $isSingleWildcard $defaultMode }}
  {{- $nsMode := (index .Values.userNamespaces 0).mode }}
  {{- if and (ne $nsMode "AllowCompletion") (ne $nsMode $defaultMode) }}
    {{- fail (printf "Conflicting drain modes: node-drainer.userNamespaces[0] (name=\"*\") sets mode=%q while node-drainer.defaultDrainMode is %q. Set node-drainer.defaultDrainMode=%q to match (or configure node-drainer.defaultDrainMode directly instead of overriding the single \"*\" userNamespaces entry)." $nsMode $defaultMode $nsMode) }}
  {{- end }}
{{- end }}'

replace_exact "$ND_CM" 1 \
  '    partialDrainEnabled = {{ if and (hasKey $global "partialDrainEnabled") (not (kindIs "invalid" (index $global "partialDrainEnabled"))) }}{{ $global.partialDrainEnabled }}{{ else }}{{ .Values.partialDrainEnabled }}{{ end }}' \
  '    partialDrainEnabled = {{ include "nvsentinel.repackage.partialDrainEnabled" (dict "global" $global "local" .Values.partialDrainEnabled) }}'

replace_exact "$ND_CM" 1 \
'    {{- range .Values.userNamespaces }}
    [[userNamespaces]]
    name = {{ .name | quote }}
    mode = {{ .mode | quote }}' \
'    {{- $applyDefaultMode := and $defaultMode $isSingleWildcard }}
    {{- range .Values.userNamespaces }}
    [[userNamespaces]]
    name = {{ .name | quote }}
    mode = {{ ternary $defaultMode .mode $applyDefaultMode | quote }}'

# 8. Bundled gpu-health-recorder subchart: isolate object names and selectors
#    from the parent nvsentinel release, align MongoDB cert/datastore derivation
#    with upstream nvsentinel.mongodb.certVolume, and inherit global scheduling.
REC_TPL="${ROOT}/charts/gpu-health-recorder/templates"
if [ ! -d "$REC_TPL" ]; then
  echo "apply_repackage_patches.sh: missing bundled gpu-health-recorder templates: $REC_TPL" >&2
  exit 1
fi

replace_exact "${REC_TPL}/serviceaccount.yaml" 1 \
  '  name: {{ .Release.Name }}' \
  '  name: {{ .Chart.Name }}'

replace_exact "${REC_TPL}/rbac.yaml" 8 \
  'name: {{ .Release.Name }}' \
  'name: {{ .Chart.Name }}'

replace_exact "${REC_TPL}/service.yaml" 1 \
  '  name: {{ .Release.Name }}' \
  '  name: {{ .Chart.Name }}'

replace_exact "${REC_TPL}/service.yaml" 1 \
'  selector:
    app.kubernetes.io/instance: {{ .Release.Name | quote }}' \
'  selector:
    app.kubernetes.io/name: {{ .Chart.Name | quote }}
    app.kubernetes.io/instance: {{ .Release.Name | quote }}'

REC_DEPLOY="${REC_TPL}/deployment.yaml"
replace_exact "$REC_DEPLOY" 1 \
'apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .Release.Name }}' \
'{{- $global := .Values.global | default dict }}
{{- $ds := $global.datastore | default dict }}
{{- $hasDs := not (empty $ds) }}
{{- $useExternal := and $hasDs (eq ($ds.provider | default "mongodb") "mongodb") (not (($global.mongodbStore | default dict).enabled)) }}
{{- $datastoreConfigMap := .Values.nvsentinel.datastoreConfigMap | default (ternary (printf "%s-datastore-config" .Release.Name) "mongodb-config" $hasDs) }}
{{- $mongoUriSecret := .Values.nvsentinel.mongoUriSecret }}
{{- if and (not $mongoUriSecret) $useExternal }}
  {{- $mongoUriSecret = ($ds.credentialsFromSecret | default dict).name | default "" }}
{{- end }}
{{- $authMechanism := ($ds.auth | default dict).mechanism | default "scram" }}
{{- $dsClientCert := ($ds.auth | default dict).clientCertSecretName | default "" }}
{{- $dsCaSecret := ($ds.tls | default dict).caSecretName | default "" }}
{{- $dsCerts := $ds.certificates | default dict }}
{{- $clientCertSecret := .Values.nvsentinel.clientCertSecret }}
{{- $caOnly := .Values.nvsentinel.caOnly }}
{{- $certOptional := false }}
{{- if not $clientCertSecret }}
  {{- if not $useExternal }}
    {{- $clientCertSecret = $dsCerts.secretName | default "mongo-app-client-cert-secret" }}
    {{- $certOptional = true }}
  {{- else if and (eq $authMechanism "x509") (ne $dsClientCert "") }}
    {{- $clientCertSecret = $dsClientCert }}
  {{- else if ne $dsCaSecret "" }}
    {{- $clientCertSecret = $dsCaSecret }}
    {{- $caOnly = true }}
  {{- end }}
{{- end }}
{{- $keys := .Values.nvsentinel.certKeys | default dict }}
{{- $certKey := $keys.cert | default ($dsCerts.certKey | default "tls.crt") }}
{{- $keyKey := $keys.key | default ($dsCerts.keyKey | default "tls.key") }}
{{- $caKey := $keys.ca | default ($dsCerts.caKey | default "ca.crt") }}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .Chart.Name }}'

replace_exact "$REC_DEPLOY" 1 \
'  selector:
    matchLabels:
      app.kubernetes.io/instance: {{ .Release.Name | quote }}' \
'  selector:
    matchLabels:
      app.kubernetes.io/name: {{ .Chart.Name | quote }}
      app.kubernetes.io/instance: {{ .Release.Name | quote }}'

replace_exact "$REC_DEPLOY" 1 \
'  template:
    metadata:
      labels:
        app.kubernetes.io/instance: {{ .Release.Name | quote }}' \
'  template:
    metadata:
      labels:
        app.kubernetes.io/name: {{ .Chart.Name | quote }}
        app.kubernetes.io/instance: {{ .Release.Name | quote }}'

replace_exact "$REC_DEPLOY" 1 \
'      serviceAccountName: {{ .Release.Name }}' \
'      serviceAccountName: {{ .Chart.Name }}
      {{- with $global.systemPriorityClassName }}
      priorityClassName: {{ . | quote }}
      {{- end }}
      {{- with $global.imagePullSecrets }}
      imagePullSecrets:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with $global.systemNodeSelector }}
      nodeSelector:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with $global.affinity }}
      affinity:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with $global.systemNodeTolerations }}
      tolerations:
        {{- toYaml . | nindent 8 }}
      {{- end }}'

replace_exact "$REC_DEPLOY" 1 \
'            {{- if .Values.nvsentinel.clientCertSecret }}
            - name: MONGODB_CLIENT_CERT_MOUNT_PATH
              value: /etc/ssl/client-certs
            {{- end }}
          envFrom:
            - configMapRef:
                name: {{ required "nvsentinel.datastoreConfigMap required" .Values.nvsentinel.datastoreConfigMap | quote }}
            {{- if .Values.nvsentinel.mongoUriSecret }}
            - secretRef:
                name: {{ .Values.nvsentinel.mongoUriSecret | quote }}
            {{- end }}' \
'            {{- if $clientCertSecret }}
            - name: MONGODB_CLIENT_CERT_MOUNT_PATH
              value: /etc/ssl/client-certs
            {{- end }}
          envFrom:
            - configMapRef:
                name: {{ $datastoreConfigMap | quote }}
            {{- if $mongoUriSecret }}
            - secretRef:
                name: {{ $mongoUriSecret | quote }}
            {{- end }}'

replace_exact "$REC_DEPLOY" 1 \
'          {{- if or .Values.nvsentinel.clientCertSecret .Values.tls.secretName }}
          volumeMounts:
            {{- if .Values.nvsentinel.clientCertSecret }}
            - {name: event-store-cert, mountPath: /etc/ssl/client-certs, readOnly: true}
            {{- end }}
            {{- if .Values.tls.secretName }}
            - {name: tls, mountPath: /tls/server, readOnly: true}
            {{- end }}
          {{- end }}
      {{- if or .Values.nvsentinel.clientCertSecret .Values.tls.secretName }}
      volumes:
        {{- if .Values.nvsentinel.clientCertSecret }}
        - name: event-store-cert
          secret:
            secretName: {{ .Values.nvsentinel.clientCertSecret | quote }}
            defaultMode: 0440
            items:
              {{- $keys := .Values.nvsentinel.certKeys | default dict }}
              {{- if not .Values.nvsentinel.caOnly }}
              - {key: {{ $keys.cert | default "tls.crt" | quote }}, path: tls.crt}
              - {key: {{ $keys.key | default "tls.key" | quote }}, path: tls.key}
              {{- end }}
              - {key: {{ $keys.ca | default "ca.crt" | quote }}, path: ca.crt}
        {{- end }}' \
'          {{- if or $clientCertSecret .Values.tls.secretName }}
          volumeMounts:
            {{- if $clientCertSecret }}
            - {name: event-store-cert, mountPath: /etc/ssl/client-certs, readOnly: true}
            {{- end }}
            {{- if .Values.tls.secretName }}
            - {name: tls, mountPath: /tls/server, readOnly: true}
            {{- end }}
          {{- end }}
      {{- if or $clientCertSecret .Values.tls.secretName }}
      volumes:
        {{- if $clientCertSecret }}
        - name: event-store-cert
          secret:
            secretName: {{ $clientCertSecret | quote }}
            defaultMode: 0440
            {{- if $certOptional }}
            optional: true
            {{- end }}
            items:
              {{- if not $caOnly }}
              - {key: {{ $certKey | quote }}, path: tls.crt}
              - {key: {{ $keyKey | quote }}, path: tls.key}
              {{- end }}
              - {key: {{ $caKey | quote }}, path: ca.crt}
        {{- end }}'
