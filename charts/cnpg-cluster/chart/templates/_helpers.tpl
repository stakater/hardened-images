{{/* cnpg-cluster's names and labels. */}}
{{- define "cpi.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* The Cluster's name: fullnameOverride, else the release name. Short enough
for CloudNativePG's pod and Service names (<name>-rw, <name>-1). */}}
{{- define "cpi.fullname" -}}
{{- default .Release.Name .Values.fullnameOverride | trunc 40 | trimSuffix "-" -}}
{{- end -}}

{{- define "cpi.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/name: {{ include "cpi.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end -}}

{{- define "cpi.objectStore" -}}{{ include "cpi.fullname" . }}-backup{{- end -}}

{{/* <registry>/<repository>[:<tag>]@<digest> */}}
{{- define "cpi.image" -}}
{{- $i := . -}}
{{- printf "%s/%s" $i.registry $i.repository -}}{{- if $i.tag -}}:{{ $i.tag }}{{- end -}}@{{ $i.digest }}
{{- end -}}

{{/* Every value the templates cannot do without, with what to set. */}}
{{- define "cpi.validate" -}}
{{- $b := .Values.backup -}}
{{- if .Values.recovery.enabled -}}
{{- if not .Values.recovery.serverName -}}
{{- fail "recovery.serverName is required: the name the backup was archived as (the source Cluster's, unless it set backup.serverName)" -}}
{{- end -}}
{{- if and $b.enabled (or (not $b.serverName) (eq $b.serverName .Values.recovery.serverName)) -}}
{{- fail "recovery with backups on needs backup.serverName, a name other than recovery.serverName: CloudNativePG archives only into an empty path" -}}
{{- end -}}
{{- end -}}
{{- if $b.enabled -}}
{{- if not $b.destinationPath -}}
{{- fail "backup.destinationPath is required (s3://<bucket>/<path>), or set backup.enabled false" -}}
{{- end -}}
{{- if not $b.existingSecret -}}
{{- fail "backup.existingSecret is required: the Secret with the object store's keys" -}}
{{- end -}}
{{- end -}}
{{- end -}}
