{{/* harbor-config's names and labels (story C.4 step 4). */}}
{{- define "hc.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* <fullname>: fullnameOverride, else the release name. */}}
{{- define "hc.fullname" -}}
{{- default .Release.Name .Values.fullnameOverride | trunc 40 | trimSuffix "-" -}}
{{- end -}}

{{- define "hc.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/name: {{ include "hc.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/part-of: harbor
{{- end -}}

{{/* <registry>/<repository>[:<tag>]@<digest> */}}
{{- define "hc.image" -}}
{{- $i := . -}}
{{- printf "%s/%s" $i.registry $i.repository -}}{{- if $i.tag -}}:{{ $i.tag }}{{- end -}}@{{ $i.digest }}
{{- end -}}

{{/* Every value the templates cannot do without, with what to set. */}}
{{- define "hc.validate" -}}
{{- $v := .Values -}}
{{- $projects := list -}}
{{- range $v.projects -}}
{{- if has .name $projects -}}
{{- fail (printf "projects: %s is listed twice" .name) -}}
{{- end -}}
{{- $projects = append $projects .name -}}
{{- end -}}
{{- $robots := list -}}
{{- range $v.robotAccounts -}}
{{- $r := . -}}
{{- if has $r.name $robots -}}
{{- fail (printf "robotAccounts: %s is listed twice" $r.name) -}}
{{- end -}}
{{- $robots = append $robots $r.name -}}
{{- if not $r.permissions -}}
{{- fail (printf "robotAccounts: %s needs its permissions" $r.name) -}}
{{- end -}}
{{- $first := toJson (index $r.permissions 0).access -}}
{{- range $r.permissions -}}
{{- if ne (default "project" .kind) "project" -}}
{{- fail (printf "robotAccounts: %s: permission kind %s: only project permissions are applied" $r.name .kind) -}}
{{- end -}}
{{- if ne (toJson .access) $first -}}
{{- fail (printf "robotAccounts: %s: every permission takes the same access (the Job's limit)" $r.name) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
