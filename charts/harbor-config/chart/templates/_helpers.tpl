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
{{- if not $v.harbor.credentialsSecret.name -}}
{{- fail "harbor.credentialsSecret.name is required: the Secret with the provider's login to Harbor (JSON username and password)" -}}
{{- end -}}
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
{{- range $r.permissions -}}
{{- if ne (default "project" .kind) "project" -}}
{{- fail (printf "robotAccounts: %s: permission kind %s: only project permissions are made here" $r.name .kind) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Harbor's address for the provider. */}}
{{- define "hc.url" -}}
{{- default (printf "http://%s-core" .Values.harbor.fullname) .Values.harbor.url -}}
{{- end -}}

{{/* A Kubernetes name for a Harbor name. */}}
{{- define "hc.k8sName" -}}
{{- . | lower | replace "_" "-" | replace "." "-" | trunc 63 | trimSuffix "-" -}}
{{- end -}}
