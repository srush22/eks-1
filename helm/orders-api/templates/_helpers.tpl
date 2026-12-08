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
