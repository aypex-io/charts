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

{{/*
The database's name: global.database.name, or <release>-db. It reads only
.Values.global and .Release, which Spree's env (rendered in the rails-server
chart) has too, so Spree always reads the secret of the Cluster made here.
*/}}
{{- define "theme-store.dbName" -}}
{{- .Values.global.database.name | default (printf "%s-db" .Release.Name) -}}
{{- end -}}

{{/*
Make a database from another one's backups. Only read when the database is first
made. `from` is the name of the database that saved them; `upTo` stops there, or
empty takes everything saved. They're read from database.restoreStore if that's
set, or else from aws-s3. CNPG writes the owner's new password and `uri` to
<name>-app, as initdb does.
Args: (dict "ctx" . "from" <name> "upTo" <time>)
*/}}
{{- define "theme-store.dbFromBackup" -}}
bootstrap:
  recovery:
    source: backup
    # Named, or CNPG adds an empty database called "app".
    database: spree
    owner: spree
    {{- with .upTo }}
    recoveryTarget:
      targetTime: {{ . | quote }}
    {{- end }}
externalClusters:
  - name: backup
    plugin:
      name: barman-cloud.cloudnative-pg.io
      parameters:
        barmanObjectName: {{ ternary "restore-store" "aws-s3" (not (empty .ctx.Values.database.restoreStore.bucket)) }}
        serverName: {{ .from }}
{{- end -}}
