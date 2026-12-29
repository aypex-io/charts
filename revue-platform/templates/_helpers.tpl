{{/*
Target namespace: default to "revue-{env}"; allow override via .Values.namespace.
*/}}
{{- define "revue.namespace" -}}
{{- if .Values.namespace -}}
{{ .Values.namespace }}
{{- else if .Values.env -}}
{{ .Values.name }}-{{ .Values.env }}
{{- else -}}
{{ .Release.Namespace }}
{{- end -}}
{{- end -}}

{{/*
Build a product-scoped resource name. Args: (dict "ctx" . "suffix" "<suffix>")
*/}}
{{- define "revue.resourceName" -}}
{{- printf "%s-%s" .ctx.Values.name .suffix | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Standard labels.
*/}}
{{- define "revue.labels" -}}
app.kubernetes.io/name: revue
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: revue
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
revue.aypex.io/env: {{ .Values.env | quote }}
{{- end -}}

{{/*
The database roles, the same on the live database and on a restored one.
*/}}
{{- define "revue.cnpgManaged" -}}
# The runtime role: a NON-OWNER login the web/worker pods connect as, so RLS
# engages (a table's owner bypasses RLS). CNPG keeps its password in sync with
# the ESO-fed secret. DML grants are applied by the migrate Job
# (db/migrate/*_grant_runtime_app_role), which runs as the owner.
roles:
- name: {{ .Values.cnpg.appRole }}
  ensure: present
  login: true
  passwordSecret:
    name: {{ .Values.cnpg.appRolePasswordSecret }}
# The owner, managed only to make it a MEMBER of the runtime role. The worker
# creates the pgbus queue tables as the runtime role, so it owns them, and a
# PGMQ upgrade migration (run as the owner) must re-create their NOTIFY
# triggers, which it can only do with the runtime role's privileges. The runtime
# role gains nothing: membership runs owner -> runtime only, so RLS still
# binds the runtime role.
# Listing a role here ADOPTS it: CNPG forces every attribute to this entry
# and resets omitted ones to its defaults, and login defaults to FALSE. So
# login stays explicit, and the rest match bootstrap's `CREATE ROLE <owner>
# LOGIN`. No passwordSecret (and no disablePassword): the password is left as
# bootstrap set it.
- name: {{ .Values.cnpg.owner }}
  ensure: present
  login: true
  inRoles:
  - {{ .Values.cnpg.appRole }}
{{- end -}}

{{/*
Make a database from another one's backups. Only read when the database is first made. `from`
is the name of the database that saved them; `upTo` stops there, or empty takes everything saved.
They're read from cnpg.restoreStore if that's set, or else from cnpg.objectStore.
Args: (dict "ctx" . "from" <name> "upTo" <time>)
*/}}
{{- define "revue.cnpgFromBackup" -}}
{{- $second := .ctx.Values.cnpg.restoreStore.bucket -}}
{{- if not (or $second .ctx.Values.cnpg.objectStore.enabled) }}{{ fail "restoring a database needs cnpg.objectStore or cnpg.restoreStore, where the backups are" }}{{ end -}}
bootstrap:
  recovery:
    source: backup
    # Named, or CNPG adds an empty database called "app".
    database: {{ .ctx.Values.cnpg.database }}
    owner: {{ .ctx.Values.cnpg.owner }}
    secret:
      name: {{ .ctx.Values.cnpg.ownerPasswordSecret }}
    {{- with .upTo }}
    recoveryTarget:
      targetTime: {{ . | quote }}
    {{- end }}
externalClusters:
  - name: backup
    plugin:
      name: barman-cloud.cloudnative-pg.io
      parameters:
        barmanObjectName: {{ ternary "aws-s3-restore" "aws-s3" (not (empty $second)) }}
        serverName: {{ .from }}
{{- end -}}
