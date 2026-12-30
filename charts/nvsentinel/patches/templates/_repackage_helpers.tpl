{{/*
Repackage helpers aligning NVSentinel v1.31.0 with the DCE GPU Fault Protection
configuration model (prototype v3).

Compatibility contract:
- When global.actionScope is set ("detect-only" | "quarantine" | "drain" | "remediate"),
  it drives which downstream pipeline components are rendered:
    detect-only : monitors + platform-connectors (+ datastore)
    quarantine  : + fault-quarantine
    drain       : + node-drainer
    remediate   : + fault-remediation + janitor + janitor-provider
                  (+ lifecycle-manager & fault-quarantine validation when
                     global.postRemediationValidation.enabled is true)
- When global.actionScope is empty/unset, every helper falls back to upstream's
  original global.<component>.enabled boolean flags.
*/}}

{{- define "nvsentinel.repackage.actionScope" -}}
{{- $scope := ((.Values.global | default dict).actionScope | default "") -}}
{{- if $scope -}}
  {{- if not (has $scope (list "detect-only" "quarantine" "drain" "remediate")) -}}
    {{- fail (printf "global.actionScope must be one of detect-only, quarantine, drain, remediate; got %q" $scope) -}}
  {{- end -}}
  {{- $scope -}}
{{- end -}}
{{- end -}}

{{- define "nvsentinel.repackage.faultQuarantineEnabled" -}}
{{- $scope := include "nvsentinel.repackage.actionScope" . -}}
{{- if $scope -}}
  {{- if has $scope (list "quarantine" "drain" "remediate") -}}true{{- end -}}
{{- else if (((.Values.global | default dict).faultQuarantine | default dict).enabled) -}}
  true
{{- end -}}
{{- end -}}

{{- define "nvsentinel.repackage.nodeDrainerEnabled" -}}
{{- $scope := include "nvsentinel.repackage.actionScope" . -}}
{{- if $scope -}}
  {{- if has $scope (list "drain" "remediate") -}}true{{- end -}}
{{- else if (((.Values.global | default dict).nodeDrainer | default dict).enabled) -}}
  true
{{- end -}}
{{- end -}}

{{- define "nvsentinel.repackage.faultRemediationEnabled" -}}
{{- $scope := include "nvsentinel.repackage.actionScope" . -}}
{{- if $scope -}}
  {{- if eq $scope "remediate" -}}true{{- end -}}
{{- else if (((.Values.global | default dict).faultRemediation | default dict).enabled) -}}
  true
{{- end -}}
{{- end -}}

{{- define "nvsentinel.repackage.janitorEnabled" -}}
{{- $scope := include "nvsentinel.repackage.actionScope" . -}}
{{- if $scope -}}
  {{- if eq $scope "remediate" -}}true{{- end -}}
{{- else if (((.Values.global | default dict).janitor | default dict).enabled) -}}
  true
{{- end -}}
{{- end -}}

{{- define "nvsentinel.repackage.janitorProviderEnabled" -}}
{{- $scope := include "nvsentinel.repackage.actionScope" . -}}
{{- if $scope -}}
  {{- if eq $scope "remediate" -}}true{{- end -}}
{{- else if (((.Values.global | default dict).janitorProvider | default dict).enabled) -}}
  true
{{- end -}}
{{- end -}}

{{- define "nvsentinel.repackage.postValidationEnabled" -}}
{{- $scope := include "nvsentinel.repackage.actionScope" . -}}
{{- $global := .Values.global | default dict -}}
{{- if $scope -}}
  {{- if and (eq $scope "remediate") (($global.postRemediationValidation | default dict).enabled) -}}true{{- end -}}
{{- else if (($global.lifecycleManager | default dict).enabled) -}}
  true
{{- end -}}
{{- end -}}

{{- define "nvsentinel.repackage.remediationMode" -}}
{{- $mode := ((.Values.global | default dict).remediationMode | default "") -}}
{{- if $mode -}}
  {{- if not (has $mode (list "single-gpu" "node-reboot")) -}}
    {{- fail (printf "global.remediationMode must be \"single-gpu\" or \"node-reboot\"; got %q" $mode) -}}
  {{- end -}}
  {{- $mode -}}
{{- end -}}
{{- end -}}

{{/*
Resolves whether partialDrainEnabled is active.
Priority:
  1. Explicit global.partialDrainEnabled (boolean, non-nil)
  2. Derived from actionScope == "remediate" && remediationMode == "single-gpu"
  3. Subchart local fallback passed via dict or .Values.partialDrainEnabled
Usage: include "nvsentinel.repackage.partialDrainEnabled" (dict "global" .Values.global "local" .Values.partialDrainEnabled)
*/}}
{{- define "nvsentinel.repackage.partialDrainEnabled" -}}
{{- $global := .global | default dict -}}
{{- $local := .local -}}
{{- if and (hasKey $global "partialDrainEnabled") (not (kindIs "invalid" (index $global "partialDrainEnabled"))) -}}
  {{- index $global "partialDrainEnabled" -}}
{{- else -}}
  {{- $scope := $global.actionScope | default "" -}}
  {{- $mode := $global.remediationMode | default "" -}}
  {{- if and (eq $scope "remediate") (eq $mode "single-gpu") -}}
    true
  {{- else if not (kindIs "invalid" $local) -}}
    {{- $local -}}
  {{- else -}}
    false
  {{- end -}}
{{- end -}}
{{- end -}}

{{/*
Returns "true" when a fault-quarantine built-in ruleset is allowed by builtinRuleToggles.
Accepts either string ("auto" | "warn") or boolean (true | false). Unset means allowed.
Usage: include "nvsentinel.repackage.ruleToggleEnabled" (dict "toggles" $toggles "name" .name "default" $origEnabled)
*/}}
{{- define "nvsentinel.repackage.ruleToggleEnabled" -}}
{{- $toggles := .toggles | default dict -}}
{{- $name := .name -}}
{{- $enabled := .default -}}
{{- $key := "" -}}
{{- if eq $name "GPU fatal error ruleset" -}}
  {{- $key = "gpu" -}}
{{- else if eq $name "Syslog fatal error ruleset" -}}
  {{- $key = "syslog" -}}
{{- else if eq $name "NIC health monitor fatal error ruleset" -}}
  {{- $key = "nic" -}}
{{- else if eq $name "Kubernetes object monitor fatal error ruleset" -}}
  {{- $key = "k8sObject" -}}
{{- end -}}
{{- if and $key (hasKey $toggles $key) -}}
  {{- $val := index $toggles $key -}}
  {{- if kindIs "bool" $val -}}
    {{- $enabled = and $enabled $val -}}
  {{- else -}}
    {{- $s := lower (printf "%v" $val) -}}
    {{- if eq $s "warn" -}}
      {{- $enabled = false -}}
    {{- else if eq $s "auto" -}}
      {{- $enabled = $enabled -}}
    {{- else -}}
      {{- fail (printf "fault-quarantine.builtinRuleToggles.%s must be \"auto\" or \"warn\" (or boolean); got %v" $key $val) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- $enabled -}}
{{- end -}}
