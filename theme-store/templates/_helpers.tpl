{{/*
Labels on everything this chart makes itself (the subcharts label their own).
*/}}
{{- define "theme-store.labels" -}}
app.kubernetes.io/name: theme-store
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: theme-store
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}
