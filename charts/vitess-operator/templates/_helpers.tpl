{{/*
Expand the name of the chart.
*/}}
{{- define "vitess-operator-chart.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Keep the historic default resource name for upgrades. */}}
{{- define "vitess-operator-chart.fullname" -}}
{{- default (include "vitess-operator-chart.name" .) .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "vitess-operator-chart.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Chart-owned label keys cannot be overridden by user labels. */}}
{{- define "vitess-operator-chart.validateLabels" -}}
{{- range $labels := list .Values.labels .Values.selectorLabels -}}
{{- range $key, $value := $labels -}}
{{- if has $key (list "helm.sh/chart" "app.kubernetes.io/name" "app.kubernetes.io/instance" "app.kubernetes.io/version" "app.kubernetes.io/managed-by") -}}
{{- fail (printf "label %s is reserved by the chart" $key) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{- define "vitess-operator-chart.labels" -}}
{{- include "vitess-operator-chart.validateLabels" . -}}
{{- $labels := mergeOverwrite (dict) (.Values.labels | default dict) (.Values.selectorLabels | default dict) -}}
{{- $_ := set $labels "helm.sh/chart" (include "vitess-operator-chart.chart" .) -}}
{{- $_ := set $labels "app.kubernetes.io/name" (include "vitess-operator-chart.name" .) -}}
{{- $_ := set $labels "app.kubernetes.io/instance" .Release.Name -}}
{{- $_ := set $labels "app.kubernetes.io/version" .Chart.AppVersion -}}
{{- $_ := set $labels "app.kubernetes.io/managed-by" .Release.Service -}}
{{- toYaml $labels -}}
{{- end }}

{{- define "vitess-operator-chart.selectorLabels" -}}
{{- include "vitess-operator-chart.validateLabels" . -}}
{{- $labels := deepCopy (.Values.selectorLabels | default dict) -}}
{{- $_ := set $labels "app.kubernetes.io/name" (include "vitess-operator-chart.name" .) -}}
{{- $_ := set $labels "app.kubernetes.io/instance" .Release.Name -}}
{{- toYaml $labels -}}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "vitess-operator-chart.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "vitess-operator-chart.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/* Validate one explicit watch scope and share it between cache and RBAC. */}}
{{- define "vitess-operator-chart.namespaces" -}}
{{- $scope := .Values.namespaceScope -}}
{{- if not (kindIs "map" $scope) -}}{{ fail "namespaceScope must be a map" }}{{- end -}}
{{- if not (has $scope.mode (list "single" "multiple")) -}}
{{- fail "namespaceScope.mode must be single or multiple" -}}
{{- end -}}
{{- if not (kindIs "slice" $scope.namespaces) -}}{{ fail "namespaceScope.namespaces must be a list" }}{{- end -}}
{{- if and (eq $scope.mode "single") (gt (len $scope.namespaces) 0) -}}
{{- fail "namespaceScope.namespaces must be empty in single mode" -}}
{{- end -}}
{{- if and (eq $scope.mode "multiple") (eq (len $scope.namespaces) 0) -}}
{{- fail "namespaceScope.namespaces must be nonempty in multiple mode" -}}
{{- end -}}
{{- $seen := dict -}}
{{- $namespaces := list .Release.Namespace -}}
{{- range $ns := $scope.namespaces -}}
{{- if not (kindIs "string" $ns) -}}{{ fail "namespaceScope namespaces must be strings" }}{{- end -}}
{{- if or (gt (len $ns) 63) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $ns)) -}}
{{- fail (printf "invalid namespaceScope namespace: %s" $ns) -}}
{{- end -}}
{{- if hasKey $seen $ns -}}{{ fail (printf "duplicate namespaceScope namespace: %s" $ns) }}{{- end -}}
{{- $_ := set $seen $ns true -}}
{{- if ne $ns $.Release.Namespace -}}{{- $namespaces = append $namespaces $ns -}}{{- end -}}
{{- end -}}
{{- range $env := list .Values.deployment.envVars .Values.deployment.defaultEnvVars -}}
{{- if hasKey ($env | default dict) "WATCH_NAMESPACE" -}}{{ fail "WATCH_NAMESPACE is generated from namespaceScope; remove the environment override" }}{{- end -}}
{{- end -}}
{{- toJson $namespaces -}}
{{- end -}}

{{/* Cluster identities must differ even across equal release names/namespaces. */}}
{{- define "vitess-operator-chart.namespaceRoleName" -}}
{{- $identity := printf "%s/%s" .Release.Namespace .Release.Name -}}
{{- printf "%s-%s" (printf "%s-%s-namespaces" .Release.Name .Release.Namespace | trunc 50 | trimSuffix "-") (sha256sum $identity | trunc 12) -}}
{{- end -}}
