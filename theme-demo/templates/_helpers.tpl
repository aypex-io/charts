{{/*
Labels on everything this chart makes itself (the subcharts label their own).
*/}}
{{- define "theme-demo.labels" -}}
app.kubernetes.io/name: theme-demo
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: theme-demos
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
aypex.io/demo: {{ .Release.Name | quote }}
{{- end -}}

{{/*
The HTTPRoute filter every route carries.
*/}}
{{- define "theme-demo.robotsFilter" -}}
- type: ResponseHeaderModifier
  responseHeaderModifier:
    set:
      - name: X-Robots-Tag
        value: {{ .Values.robotsTag | quote }}
{{- end -}}

{{/*
What this release is: "store" (spree.enabled) or "theme" (shop.enabled). Fails
unless exactly one is on.
*/}}
{{- define "theme-demo.mode" -}}
{{- if eq (and .Values.spree.enabled .Values.shop.enabled | toString) (or .Values.spree.enabled .Values.shop.enabled | toString) -}}
{{- fail "set spree.enabled or shop.enabled, not both: a release is the store or one theme" -}}
{{- end -}}
{{- ternary "store" "theme" (.Values.spree.enabled | default false) -}}
{{- end -}}
