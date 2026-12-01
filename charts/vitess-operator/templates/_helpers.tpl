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
