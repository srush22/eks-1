{{- define "orders-api.name" -}}{{ .Chart.Name }}{{- end }}
{{- define "orders-api.fullname" -}}{{ printf "%s" .Release.Name | trunc 63 | trimSuffix "-" }}{{- end }}
{{- define "orders-api.labels" -}}
app.kubernetes.io/name: {{ include "orders-api.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Values.image.tag | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}
{{- define "orders-api.selector" -}}
app.kubernetes.io/name: {{ include "orders-api.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}
{{- define "orders-api.redisHost" -}}
{{- if .Values.redis.enabled }}{{ include "orders-api.fullname" . }}-redis{{ else }}{{ .Values.redis.host }}{{ end }}
{{- end }}
{{- define "orders-api.dbHost" -}}
{{- if .Values.postgres.enabled }}{{ include "orders-api.fullname" . }}-postgres{{ else }}{{ .Values.database.host }}{{ end }}
{{- end }}
{{- define "orders-api.dbSecret" -}}
{{- if .Values.postgres.enabled }}{{ include "orders-api.fullname" . }}-postgres{{ else }}{{ required "database.credentialsSecret is required when postgres.enabled=false" .Values.database.credentialsSecret }}{{ end }}
{{- end }}
{{- define "orders-api.dbEnv" -}}
- name: DB_USERNAME
  valueFrom:
    secretKeyRef: { name: {{ include "orders-api.dbSecret" . }}, key: username }
# Password is read from a mounted file (refreshed in place when the Secret changes)
- name: DB_PASSWORD_FILE
  value: /var/run/secrets/db/password
{{- end }}
