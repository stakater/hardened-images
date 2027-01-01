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

{{- define "hc.tlsSecret" -}}
{{- default (printf "%s-tls" (include "hc.fullname" .)) .Values.tls.secretName -}}
{{- end -}}

{{- define "hc.cluster" -}}{{ include "hc.fullname" . }}-db{{- end -}}
{{- define "hc.objectStore" -}}{{ include "hc.fullname" . }}-db-backup{{- end -}}

{{/* <registry>/<repository>[:<tag>]@<digest> */}}
{{- define "hc.image" -}}
{{- $i := . -}}
{{- printf "%s/%s" $i.registry $i.repository -}}{{- if $i.tag -}}:{{ $i.tag }}{{- end -}}@{{ $i.digest }}
{{- end -}}

{{/* The paths Harbor's core serves; every other path is the portal's. */}}
{{- define "hc.corePaths" -}}
{{- list "/api/" "/service/" "/v2/" "/c/" | toJson -}}
{{- end -}}

{{/* Every value the templates cannot do without, with what to set. */}}
{{- define "hc.validate" -}}
{{- $v := .Values -}}
{{- if not $v.host -}}
{{- fail "host is required: the host clients use, e.g. registry.example.com" -}}
{{- end -}}
{{- if and (eq $v.tls.source "routerDefault") (ne $v.expose.type "route") -}}
{{- fail "tls.source routerDefault is only for expose.type route: an Ingress needs a certificate (certManager or secret)" -}}
{{- end -}}
{{- if and (eq $v.tls.source "certManager") (ne $v.expose.type "none") (not $v.tls.certManager.issuerRef.name) -}}
{{- fail "tls.source certManager needs tls.certManager.issuerRef.name" -}}
{{- end -}}
{{- if and (eq $v.tls.source "secret") (not $v.tls.secretName) -}}
{{- fail "tls.source secret needs tls.secretName, a kubernetes.io/tls Secret of yours" -}}
{{- end -}}
{{- if and $v.database.enabled $v.database.backup.enabled -}}
{{- if not $v.database.backup.destinationPath -}}
{{- fail "database.backup.destinationPath is required (s3://<bucket>/<path>), or set database.backup.enabled false" -}}
{{- end -}}
{{- if not $v.database.backup.existingSecret -}}
{{- fail "database.backup.existingSecret is required: the Secret with the object store's keys" -}}
{{- end -}}
{{- end -}}
{{- if $v.bootstrap.enabled -}}
{{- $projects := list -}}
{{- range $v.bootstrap.projects -}}
{{- if has .name $projects -}}
{{- fail (printf "bootstrap.projects: %s is listed twice" .name) -}}
{{- end -}}
{{- $projects = append $projects .name -}}
{{- end -}}
{{- $robots := list -}}
{{- range $v.bootstrap.robots -}}
{{- if has .name $robots -}}
{{- fail (printf "bootstrap.robots: %s is listed twice" .name) -}}
{{- end -}}
{{- $robots = append $robots .name -}}
{{- end -}}
{{- end -}}
{{- end -}}
