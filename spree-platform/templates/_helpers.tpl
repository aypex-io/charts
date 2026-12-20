{{/*
Resolve the target namespace for this release.
Default to `{customer.slug}-{env}`; allow override via .Values.namespace.
*/}}
{{- define "spree-store.namespace" -}}
{{- if .Values.namespace -}}
{{ .Values.namespace }}
{{- else if and .Values.customer.slug .Values.env -}}
{{ .Values.customer.slug }}-{{ .Values.env }}
{{- else -}}
{{ .Release.Namespace }}
{{- end -}}
{{- end -}}

{{/*
Build a customer-scoped resource name.
Used for secrets + CNPG cluster names so xtrnutrition's resources don't
collide with tkf's if they share a namespace (they don't, but the prefix
keeps things grep-able and makes the customer obvious from any get-all).
Args: (dict "ctx" . "suffix" "<suffix>")
*/}}
{{- define "spree-store.resourceName" -}}
{{- printf "%s-%s" .ctx.Values.customer.slug .suffix | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Standard labels for resources owned by the umbrella.
*/}}
{{- define "spree-store.labels" -}}
app.kubernetes.io/name: spree-store
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: spree-store
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
spree-store.aypex.io/customer: {{ .Values.customer.slug | quote }}
spree-store.aypex.io/env: {{ .Values.env | quote }}
{{- end -}}

{{/*
The name of an object this chart names itself (a Dragonfly instance, Typesense,
a NetworkPolicy, the ReferenceGrant, a CNPG Database or ObjectStore).
Unprefixed by default: one release per namespace, so the namespace already
isolates it. With sharedNamespace, several releases share one namespace, so the
name starts with the release's. Args: (dict "ctx" $ "name" "<name>")
*/}}
{{- define "spree-store.ownName" -}}
{{- if .ctx.Values.sharedNamespace -}}
{{- printf "%s-%s" .ctx.Release.Name .name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- .name -}}
{{- end -}}
{{- end -}}

{{/*
Whether migrate runs before the apps: the overlay made it an Argo CD Sync hook
(migrate.argocd.hook). See the note above migrate in values.yaml.
*/}}
{{- define "spree-store.migrateFirst" -}}
{{- if dig "argocd" "hook" "" .Values.migrate -}}true{{- end -}}
{{- end -}}

{{/*
An Argo CD sync-wave annotation for an object the migrate, seed and fill Jobs
need, only while migrate runs before the apps; nothing otherwise, so a release
that doesn't renders exactly as before. Put it on the line before `spec:`.
Args: (dict "ctx" $ "wave" "-7")
*/}}
{{- define "spree-store.migrateFirstWave" -}}
{{- if include "spree-store.migrateFirst" .ctx }}
  annotations:
    argocd.argoproj.io/sync-wave: {{ .wave | quote }}
{{- end -}}
{{- end -}}

{{/*
The Service name of a workload subchart (web, storefront, cms), worked out as
the subchart's own common.names.fullname does: its fullnameOverride when set
(`web` on a release alone in its namespace), otherwise from the release name
(`<release>-web`, when an overlay blanks fullnameOverride in a shared namespace).
Args: (dict "ctx" $ "alias" "web")
*/}}
{{- define "spree-store.workloadName" -}}
{{- $v := index .ctx.Values .alias -}}
{{- if $v.fullnameOverride -}}
{{- $v.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .alias $v.nameOverride -}}
{{- $releaseName := regexReplaceAll "(-?[^a-z\\d\\-])+-?" (lower .ctx.Release.Name) "-" -}}
{{- if contains $name $releaseName -}}
{{- $releaseName | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" $releaseName $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Security context for the staging-refresh CNPG-operand phases (uid 26).
*/}}
{{- define "spree-store.refreshPgSecurity" -}}
runAsNonRoot: true
runAsUser: 26
runAsGroup: 26
allowPrivilegeEscalation: false
readOnlyRootFilesystem: false
capabilities:
  drop: [ALL]
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{/*
Security context for the staging-refresh Rails/Payload phases (uid 1000).
readOnlyRootFilesystem is relaxed — the throwaway job runs migrate/seed which
write Rails tmp; the pod is short-lived and holds no secrets on disk.
*/}}
{{- define "spree-store.refreshRailsSecurity" -}}
runAsNonRoot: true
runAsUser: 1000
runAsGroup: 1000
allowPrivilegeEscalation: false
readOnlyRootFilesystem: false
capabilities:
  drop: [ALL]
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{/*
Env for the staging-refresh Rails phases: DATABASE_URL pinned at the in-pod
Postgres (local trust auth — no password) plus the overlay-supplied railsEnv
(SMTP_FROM_ADDRESS for the prod boot-guard, REDIS_URL for the Sidekiq clear,
STORE_URL / RAILS_HOST / TKF_ALLOW_SANITIZE / STAGING_SPREE_PUBLISHABLE_KEY for
the sanitize task). Args: (dict "ctx" $ "db" "spree")
*/}}
{{- define "spree-store.refreshRailsEnv" -}}
- name: DATABASE_URL
  value: "postgresql://{{ .db }}@127.0.0.1:5432/{{ .db }}"
{{- with .ctx.Values.jobs.stagingRefresh.railsEnv }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{/*
Common ExternalSecret skeleton: define once, reuse via fromYaml.
Args: (dict "name" "..." "asmKey" "..." "data" (list "FIELD" ...) "context" $)
*/}}
{{- define "spree-store.externalSecret" -}}
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: {{ .name }}
  namespace: {{ include "spree-store.namespace" .context }}
  labels: {{- include "spree-store.labels" .context | nindent 4 }}
spec:
  refreshInterval: {{ .context.Values.externalSecrets.refreshInterval }}
  secretStoreRef:
    name: {{ .context.Values.externalSecrets.storeName }}
    kind: {{ .context.Values.externalSecrets.storeKind }}
  target:
    name: {{ .name }}
    creationPolicy: Owner
  data:
    {{- range .data }}
    - secretKey: {{ . }}
      remoteRef:
        key: {{ $.asmKey }}
        property: {{ . }}
    {{- end }}
{{- end -}}

{{/*
Annotations that make an object run only after the release is deleted, and go once
it has done its work (templates/delete-disks.yaml). Argo CD reads the first pair,
plain Helm the second.
*/}}
{{- define "spree-store.deleteDisksHook" -}}
argocd.argoproj.io/hook: PostDelete
argocd.argoproj.io/hook-delete-policy: HookSucceeded
helm.sh/hook: post-delete
helm.sh/hook-delete-policy: hook-succeeded
{{- end }}
