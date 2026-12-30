#!/usr/bin/env python3
"""Apply deterministic DCE repackage template patches to the upstream nvsentinel chart."""

import pathlib
import sys


def replace_exact(path: pathlib.Path, old: str, new: str, count: int = 1) -> None:
    text = path.read_text(encoding="utf-8")
    occurrences = text.count(old)
    if occurrences != count:
        raise RuntimeError(
            f"{path}: expected {count} occurrence(s) of patch snippet, found {occurrences}:\n{old}"
        )
    path.write_text(text.replace(old, new, count), encoding="utf-8")


def wrap_subchart_templates(subchart_dir: pathlib.Path, helper_name: str) -> None:
    templates_dir = subchart_dir / "templates"
    if not templates_dir.is_dir():
        raise RuntimeError(f"missing templates directory: {templates_dir}")

    guard = f'{{{{- if include "{helper_name}" . }}}}'
    for tpl in sorted(templates_dir.glob("*.yaml")):
        text = tpl.read_text(encoding="utf-8")
        if text.startswith(guard):
            continue
        wrapped = f"{guard}\n{text.rstrip()}\n{{{{- end }}}}\n"
        tpl.write_text(wrapped, encoding="utf-8")


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit(f"usage: {sys.argv[0]} <nvsentinel-subchart-dir>")

    root = pathlib.Path(sys.argv[1]).resolve()
    if not (root / "Chart.yaml").is_file():
        raise RuntimeError(f"invalid nvsentinel subchart directory: {root}")

    # 1. Wrap downstream subchart templates with actionScope-aware guards.
    subchart_guards = [
        ("fault-quarantine", "nvsentinel.repackage.faultQuarantineEnabled"),
        ("node-drainer", "nvsentinel.repackage.nodeDrainerEnabled"),
        ("fault-remediation", "nvsentinel.repackage.faultRemediationEnabled"),
        ("janitor", "nvsentinel.repackage.janitorEnabled"),
        ("janitor-provider", "nvsentinel.repackage.janitorProviderEnabled"),
        ("lifecycle-manager", "nvsentinel.repackage.postValidationEnabled"),
    ]
    for subchart, helper in subchart_guards:
        wrap_subchart_templates(root / "charts" / subchart, helper)

    # 2. Root subchart templates/_helpers.tpl: align lifecycle-manager check.
    replace_exact(
        root / "templates/_helpers.tpl",
        '{{- if and ((index (($.Values.global) | default dict) "lifecycleManager") | default dict).enabled ((($lm.controllers) | default dict).maintenanceRequest | default dict).enabled -}}',
        '{{- if and (include "nvsentinel.repackage.postValidationEnabled" $) ((($lm.controllers) | default dict).maintenanceRequest | default dict).enabled -}}',
    )

    # 3. Root subchart templates/platform-connector-deployment-validation.yaml.
    replace_exact(
        root / "templates/platform-connector-deployment-validation.yaml",
        '{{- $lmEnabled := and (((.Values.global | default dict).lifecycleManager | default dict).enabled) ((($lm.controllers | default dict).maintenanceRequest | default dict).enabled) }}',
        '{{- $lmEnabled := and (include "nvsentinel.repackage.postValidationEnabled" .) ((($lm.controllers | default dict).maintenanceRequest | default dict).enabled) }}',
    )
    replace_exact(
        root / "templates/platform-connector-deployment-validation.yaml",
        """{{- $nodeDrainerEnabled := ($global.nodeDrainer | default dict).enabled }}
{{- $podMapperEnabledRaw := ((index .Values "metadata-collector" | default dict).podMapper | default dict).enabled }}
{{- $podMapperOff := and (not (kindIs "invalid" $podMapperEnabledRaw)) (eq (lower (printf "%v" $podMapperEnabledRaw)) "false") }}
{{- $nd := index .Values "node-drainer" | default dict }}
{{- $globalPartial := $global.partialDrainEnabled }}
{{- $partialRaw := ternary $globalPartial $nd.partialDrainEnabled (not (kindIs "invalid" $globalPartial)) }}""",
        """{{- $nodeDrainerEnabled := (include "nvsentinel.repackage.nodeDrainerEnabled" .) }}
{{- $podMapperEnabledRaw := ((index .Values "metadata-collector" | default dict).podMapper | default dict).enabled }}
{{- $podMapperOff := and (not (kindIs "invalid" $podMapperEnabledRaw)) (eq (lower (printf "%v" $podMapperEnabledRaw)) "false") }}
{{- $nd := index .Values "node-drainer" | default dict }}
{{- $partialRaw := include "nvsentinel.repackage.partialDrainEnabled" (dict "global" $global "local" $nd.partialDrainEnabled) }}""",
    )

    # 4. fault-quarantine templates/clusterrole.yaml: drive validation RBAC from postValidationEnabled.
    replace_exact(
        root / "charts/fault-quarantine/templates/clusterrole.yaml",
        "{{- if .Values.validation.enabled }}",
        """{{- $scope := include "nvsentinel.repackage.actionScope" . }}
{{- $validationEnabled := ternary (eq (include "nvsentinel.repackage.postValidationEnabled" .) "true") (.Values.validation.enabled) (ne $scope "") }}
{{- if $validationEnabled }}""",
    )

    # 5. fault-quarantine templates/configmap.yaml: builtinRuleToggles, validation toggle,
    #    partialDrainEnabled derivation, and Post-reboot validation expansion under node-reboot.
    fq_cm = root / "charts/fault-quarantine/templates/configmap.yaml"
    replace_exact(
        fq_cm,
        """    {{- range .Values.ruleSets }}
    [[rule-sets]]
      enabled = {{ if hasKey . "enabled" }}{{ .enabled }}{{ else }}true{{ end }}""",
        """    {{- $toggles := .Values.builtinRuleToggles | default dict }}
    {{- range .Values.ruleSets }}
    {{- $origEnabled := true }}
    {{- if hasKey . "enabled" }}
    {{- $origEnabled = .enabled }}
    {{- end }}
    {{- $effectiveEnabled := include "nvsentinel.repackage.ruleToggleEnabled" (dict "toggles" $toggles "name" .name "default" $origEnabled) }}
    [[rule-sets]]
      enabled = {{ $effectiveEnabled }}""",
    )
    replace_exact(
        fq_cm,
        """    {{- if .Values.validation.enabled }}
    [validation]
      enabled = {{ .Values.validation.enabled }}""",
        """    {{- $scope := include "nvsentinel.repackage.actionScope" . }}
    {{- $validationEnabled := ternary (eq (include "nvsentinel.repackage.postValidationEnabled" .) "true") (.Values.validation.enabled) (ne $scope "") }}
    {{- if $validationEnabled }}
    [validation]
      enabled = true""",
    )
    replace_exact(
        fq_cm,
        '      partialDrainEnabled = {{ if and (hasKey $global "partialDrainEnabled") (not (kindIs "invalid" (index $global "partialDrainEnabled"))) }}{{ $global.partialDrainEnabled }}{{ else if and (hasKey .Values.validation "partialDrainEnabled") (not (kindIs "invalid" (index .Values.validation "partialDrainEnabled"))) }}{{ .Values.validation.partialDrainEnabled }}{{ else }}false{{ end }}',
        '      partialDrainEnabled = {{ include "nvsentinel.repackage.partialDrainEnabled" (dict "global" $global "local" .Values.validation.partialDrainEnabled) }}',
    )
    replace_exact(
        fq_cm,
        """    {{- range .Values.validation.ruleSets }}
    [[validation.ruleSets]]""",
        """    {{- $remediationMode := include "nvsentinel.repackage.remediationMode" . }}
    {{- range .Values.validation.ruleSets }}
    {{- $ruleName := .name }}
    [[validation.ruleSets]]""",
    )
    replace_exact(
        fq_cm,
        """      {{- if .match.all }}
      {{- range .match.all }}

      [[validation.ruleSets.match.all]]
        kind = {{ .kind | quote }}
        expression = {{ if contains "\\n" .expression }}'''
            {{ .expression | trim }}
        '''{{ else }}{{ .expression | quote }}{{ end }}""",
        """      {{- if .match.all }}
      {{- range .match.all }}
      {{- $expr := .expression }}
      {{- if and (eq $remediationMode "node-reboot") (eq $ruleName "Post-reboot validation") (eq .kind "HealthEvent") (contains "event.recommendedAction in [15, 24]" $expr) }}
        {{- $expr = replace "event.recommendedAction in [15, 24]" "event.recommendedAction in [2, 15, 24]" $expr }}
      {{- end }}

      [[validation.ruleSets.match.all]]
        kind = {{ .kind | quote }}
        expression = {{ if contains "\\n" $expr }}'''
            {{ $expr | trim }}
        '''{{ else }}{{ $expr | quote }}{{ end }}""",
    )
    replace_exact(
        fq_cm,
        "  {{- if and .Values.validation.enabled .Values.validation.templates }}",
        "  {{- if and $validationEnabled .Values.validation.templates }}",
    )

    # 6. fault-remediation templates/clusterrole.yaml & configmap.yaml:
    #    single-gpu mode maps COMPONENT_RESET to GPUReset and injects gpureset-template.yaml.
    replace_exact(
        root / "charts/fault-remediation/templates/clusterrole.yaml",
        "{{- range $actionName, $config := .Values.maintenance.actions }}",
        """{{- $remediationMode := include "nvsentinel.repackage.remediationMode" . }}
{{- $useGpuReset := eq $remediationMode "single-gpu" }}
{{- range $actionName, $rawConfig := .Values.maintenance.actions }}
  {{- $config := $rawConfig }}
  {{- if and $useGpuReset (eq $actionName "COMPONENT_RESET") (eq $rawConfig.kind "RebootNode") }}
    {{- $config = dict "apiGroup" "janitor.dgxc.nvidia.com" "kind" "GPUReset" }}
  {{- end }}""",
    )
    fr_cm = root / "charts/fault-remediation/templates/configmap.yaml"
    replace_exact(
        fr_cm,
        """    # Multi-template remediation configuration
    {{- range $actionName, $config := .Values.maintenance.actions }}""",
        """    {{- $remediationMode := include "nvsentinel.repackage.remediationMode" . }}
    {{- $useGpuReset := eq $remediationMode "single-gpu" }}
    # Multi-template remediation configuration
    {{- range $actionName, $rawConfig := .Values.maintenance.actions }}
    {{- $config := $rawConfig }}
    {{- if and $useGpuReset (eq $actionName "COMPONENT_RESET") (eq $rawConfig.kind "RebootNode") }}
      {{- $config = dict "apiGroup" "janitor.dgxc.nvidia.com" "version" "v1alpha1" "kind" "GPUReset" "scope" "Cluster" "completeConditionType" "Complete" "templateFileName" "gpureset-template.yaml" "equivalenceGroup" "reset" "impactedEntityScope" "GPU_UUID" "supersedingEquivalenceGroups" (list "restart") }}
    {{- end }}""",
    )
    replace_exact(
        fr_cm,
        """  {{- if .Values.logCollector.enabled }}
  log-collector-job.yaml: |""",
        """  {{- if and $useGpuReset (not (hasKey (.Values.maintenance.templates | default dict) "gpureset-template.yaml")) }}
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
  log-collector-job.yaml: |""",
    )

    # 7. node-drainer templates/configmap.yaml: fail-fast drain strategy validation,
    #    defaultDrainMode conflict detection, partialDrainEnabled derivation, and wildcard mode.
    nd_cm = root / "charts/node-drainer/templates/configmap.yaml"
    replace_exact(
        nd_cm,
        """{{- if and .Values.userNamespaces .Values.podDrainPolicies }}
{{- fail "userNamespaces and podDrainPolicies are mutually exclusive; set userNamespaces: [] when using podDrainPolicies" }}
{{- end }}""",
        """{{- if and .Values.userNamespaces .Values.podDrainPolicies }}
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
    {{- fail (printf "Conflicting drain modes: node-drainer.userNamespaces[0] (name=\\"*\\") sets mode=%q while node-drainer.defaultDrainMode is %q. Set node-drainer.defaultDrainMode=%q to match (or configure node-drainer.defaultDrainMode directly instead of overriding the single \\"*\\" userNamespaces entry)." $nsMode $defaultMode $nsMode) }}
  {{- end }}
{{- end }}""",
    )
    replace_exact(
        nd_cm,
        '    partialDrainEnabled = {{ if and (hasKey $global "partialDrainEnabled") (not (kindIs "invalid" (index $global "partialDrainEnabled"))) }}{{ $global.partialDrainEnabled }}{{ else }}{{ .Values.partialDrainEnabled }}{{ end }}',
        '    partialDrainEnabled = {{ include "nvsentinel.repackage.partialDrainEnabled" (dict "global" $global "local" .Values.partialDrainEnabled) }}',
    )
    replace_exact(
        nd_cm,
        """    {{- range .Values.userNamespaces }}
    [[userNamespaces]]
    name = {{ .name | quote }}
    mode = {{ .mode | quote }}""",
        """    {{- $applyDefaultMode := and $defaultMode $isSingleWildcard }}
    {{- range .Values.userNamespaces }}
    [[userNamespaces]]
    name = {{ .name | quote }}
    mode = {{ ternary $defaultMode .mode $applyDefaultMode | quote }}""",
    )

    # 8. Bundled gpu-health-recorder subchart: isolate object names and selectors
    #    from the parent nvsentinel release, auto-derive datastore ConfigMap /
    #    credentials / certificates from nvsentinel.global.datastore (with
    #    in-cluster Percona MongoDB defaults), and inherit global scheduling.
    rec_tpl = root / "charts/gpu-health-recorder/templates"
    if not rec_tpl.is_dir():
        raise RuntimeError(f"missing bundled gpu-health-recorder templates: {rec_tpl}")

    replace_exact(
        rec_tpl / "serviceaccount.yaml",
        "  name: {{ .Release.Name }}",
        "  name: {{ .Chart.Name }}",
    )
    replace_exact(
        rec_tpl / "rbac.yaml",
        "name: {{ .Release.Name }}",
        "name: {{ .Chart.Name }}",
        count=8,
    )
    replace_exact(
        rec_tpl / "service.yaml",
        "  name: {{ .Release.Name }}",
        "  name: {{ .Chart.Name }}",
    )
    replace_exact(
        rec_tpl / "service.yaml",
        """  selector:
    app.kubernetes.io/instance: {{ .Release.Name | quote }}""",
        """  selector:
    app.kubernetes.io/name: {{ .Chart.Name | quote }}
    app.kubernetes.io/instance: {{ .Release.Name | quote }}""",
    )
    rec_deploy = rec_tpl / "deployment.yaml"
    replace_exact(
        rec_deploy,
        """apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .Release.Name }}""",
        """{{- $global := .Values.global | default dict }}
{{- $ds := $global.datastore | default dict }}
{{- $hasDs := not (empty $ds) }}
{{- $datastoreConfigMap := .Values.nvsentinel.datastoreConfigMap | default (ternary (printf "%s-datastore-config" .Release.Name) "mongodb-config" $hasDs) }}
{{- $mongoUriSecret := .Values.nvsentinel.mongoUriSecret | default (($ds.credentialsFromSecret | default dict).name | default "") }}
{{- $dsClientCert := ($ds.auth | default dict).clientCertSecretName | default "" }}
{{- $dsCaSecret := ($ds.tls | default dict).caSecretName | default "" }}
{{- $clientCertSecret := .Values.nvsentinel.clientCertSecret }}
{{- $caOnly := .Values.nvsentinel.caOnly }}
{{- if not $clientCertSecret }}
  {{- if not $hasDs }}
    {{- $clientCertSecret = "mongo-app-client-cert-secret" }}
  {{- else if $dsClientCert }}
    {{- $clientCertSecret = $dsClientCert }}
  {{- else if $dsCaSecret }}
    {{- $clientCertSecret = $dsCaSecret }}
    {{- $caOnly = true }}
  {{- end }}
{{- end }}
{{- $dsCerts := $ds.certificates | default dict }}
{{- $keys := .Values.nvsentinel.certKeys | default dict }}
{{- $certKey := $keys.cert | default ($dsCerts.certKey | default "tls.crt") }}
{{- $keyKey := $keys.key | default ($dsCerts.keyKey | default "tls.key") }}
{{- $caKey := $keys.ca | default ($dsCerts.caKey | default "ca.crt") }}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .Chart.Name }}""",
    )
    replace_exact(
        rec_deploy,
        """  selector:
    matchLabels:
      app.kubernetes.io/instance: {{ .Release.Name | quote }}""",
        """  selector:
    matchLabels:
      app.kubernetes.io/name: {{ .Chart.Name | quote }}
      app.kubernetes.io/instance: {{ .Release.Name | quote }}""",
    )
    replace_exact(
        rec_deploy,
        """  template:
    metadata:
      labels:
        app.kubernetes.io/instance: {{ .Release.Name | quote }}""",
        """  template:
    metadata:
      labels:
        app.kubernetes.io/name: {{ .Chart.Name | quote }}
        app.kubernetes.io/instance: {{ .Release.Name | quote }}""",
    )
    replace_exact(
        rec_deploy,
        "      serviceAccountName: {{ .Release.Name }}",
        """      serviceAccountName: {{ .Chart.Name }}
      {{- with $global.imagePullSecrets }}
      imagePullSecrets:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with $global.systemNodeSelector }}
      nodeSelector:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with $global.systemNodeTolerations }}
      tolerations:
        {{- toYaml . | nindent 8 }}
      {{- end }}""",
    )
    replace_exact(
        rec_deploy,
        """            {{- if .Values.nvsentinel.clientCertSecret }}
            - name: MONGODB_CLIENT_CERT_MOUNT_PATH
              value: /etc/ssl/client-certs
            {{- end }}
          envFrom:
            - configMapRef:
                name: {{ required "nvsentinel.datastoreConfigMap required" .Values.nvsentinel.datastoreConfigMap | quote }}
            {{- if .Values.nvsentinel.mongoUriSecret }}
            - secretRef:
                name: {{ .Values.nvsentinel.mongoUriSecret | quote }}
            {{- end }}""",
        """            {{- if $clientCertSecret }}
            - name: MONGODB_CLIENT_CERT_MOUNT_PATH
              value: /etc/ssl/client-certs
            {{- end }}
          envFrom:
            - configMapRef:
                name: {{ $datastoreConfigMap | quote }}
            {{- if $mongoUriSecret }}
            - secretRef:
                name: {{ $mongoUriSecret | quote }}
            {{- end }}""",
    )
    replace_exact(
        rec_deploy,
        """          {{- if or .Values.nvsentinel.clientCertSecret .Values.tls.secretName }}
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
        {{- end }}""",
        """          {{- if or $clientCertSecret .Values.tls.secretName }}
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
            items:
              {{- if not $caOnly }}
              - {key: {{ $certKey | quote }}, path: tls.crt}
              - {key: {{ $keyKey | quote }}, path: tls.key}
              {{- end }}
              - {key: {{ $caKey | quote }}, path: ca.crt}
        {{- end }}""",
    )


if __name__ == "__main__":
    main()
