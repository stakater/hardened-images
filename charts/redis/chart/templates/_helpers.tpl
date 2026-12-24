{{/* Names. The release name alone when it already says redis (ct-redis), else <release>-redis. */}}
{{- define "redis.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "redis.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := include "redis.name" . -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "redis.selectorLabels" -}}
app.kubernetes.io/name: {{ include "redis.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "redis.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "redis.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/* The users Secret: the customer's, or the one the chart generates. */}}
{{- define "redis.usersSecret" -}}
{{- .Values.auth.existingSecret | default (printf "%s-users" (include "redis.fullname" .)) -}}
{{- end -}}

{{- define "redis.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- .Values.serviceAccount.name | default (include "redis.fullname" .) -}}
{{- else -}}
{{- .Values.serviceAccount.name | default "default" -}}
{{- end -}}
{{- end -}}

{{/*
The image (R1): registry/repository@digest. A tag-only reference only with
image.allowTagOnly and no digest, for an image under test that has none.
*/}}
{{- define "redis.image" -}}
{{- $registry := .Values.global.imageRegistry | default .Values.image.registry -}}
{{- if .Values.image.digest -}}
{{- printf "%s/%s@%s" $registry .Values.image.repository .Values.image.digest -}}
{{- else if .Values.image.allowTagOnly -}}
{{- printf "%s/%s:%s" $registry .Values.image.repository (required "image.tag is required with image.allowTagOnly and no digest" .Values.image.tag) -}}
{{- else -}}
{{- fail "image.digest is required: the chart runs images by digest only (ADR-012 rule 6); image.allowTagOnly is for an image under test" -}}
{{- end -}}
{{- end -}}

{{/* What the chart refuses, checked by every template that renders a workload. */}}
{{- define "redis.validate" -}}
{{- if not .Values.architecture -}}
{{- fail "architecture is required: set architecture: standalone. Sentinel, the default to come, is not in this version yet, so the chart does not choose for you" -}}
{{- end -}}
{{- if and (not .Values.auth.enabled) (not .Values.auth.acknowledgeNoAuth) -}}
{{- fail "auth.enabled: false lets anyone who can reach Redis run every command; set auth.acknowledgeNoAuth: true to say that is intended" -}}
{{- end -}}
{{- end -}}

{{/* The security context of every container (R10). */}}
{{- define "redis.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
runAsNonRoot: true
capabilities:
  drop: [ALL]
{{- end -}}

{{/* The pod's security context (R10): no UID, GID or fsGroup unless given. */}}
{{- define "redis.podSecurityContext" -}}
runAsNonRoot: true
seccompProfile:
  type: RuntimeDefault
{{- with .Values.podSecurityContext }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{/* redis.conf and the ACL rules: the ConfigMap, and the checksum that restarts the pod when they change. No password, ever (R9). */}}
{{- define "redis.configData" -}}
redis.conf: |
  bind * -::*
  port 6379
  protected-mode {{ ternary "yes" "no" .Values.auth.enabled }}
  dir /data
  aclfile /etc/redis/acl/users.acl
  appendonly {{ ternary "yes" "no" .Values.config.appendonly }}
  appendfsync {{ .Values.config.appendfsync }}
  save {{ .Values.config.save | default "\"\"" }}
  {{- with .Values.config.maxmemory }}
  maxmemory {{ . }}
  {{- end }}
  maxmemory-policy {{ .Values.config.maxmemoryPolicy }}
  logfile ""
  {{- with .Values.config.extra }}
  {{- . | nindent 2 }}
  {{- end }}
users.acl.in: |
  {{- if .Values.auth.enabled }}
  user default off resetpass resetkeys resetchannels -@all
  user admin on ~* &* +@all
  user app on ~* &* +@all -@dangerous
  user probe on resetkeys resetchannels -@all +ping +info +role
  {{- else }}
  user default on nopass ~* &* +@all
  {{- end }}
{{- end -}}
