{{/*
Harbor, the factory's own chart (ADR-012 revision 6, its third case; story
C.4, docs/planning/c4-harbor-chart.md). The behaviour of each template is
ported from goharbor/harbor-helm v1.20.0 (Apache-2.0, see NOTICE); what
differs, and why, is in the ledger, ../chart.yaml.
*/}}

{{/* Names. The release name alone when it already says harbor (ct-harbor), else <release>-harbor. */}}
{{- define "harbor.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "harbor.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 50 | trimSuffix "-" -}}
{{- else -}}
{{- $name := include "harbor.name" . -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 50 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 50 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* <fullname>-<part>: (list . "core") */}}
{{- define "harbor.part" -}}
{{- printf "%s-%s" (include "harbor.fullname" (index . 0)) (index . 1) -}}
{{- end -}}

{{- define "harbor.selectorLabels" -}}
app.kubernetes.io/name: {{ include "harbor.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "harbor.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "harbor.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: harbor
{{- end -}}

{{/* (list . "core"): a part's selector labels */}}
{{- define "harbor.partSelector" -}}
{{ include "harbor.selectorLabels" (index . 0) }}
app.kubernetes.io/component: {{ index . 1 }}
{{- end -}}

{{/* (list . "core"): a part's labels */}}
{{- define "harbor.partLabels" -}}
{{ include "harbor.labels" (index . 0) }}
app.kubernetes.io/component: {{ index . 1 }}
{{- end -}}

{{/*
An image, (list . .Values.core.image): registry/repository@digest. A
tag-only reference only with allowTagOnly and no digest, for an image under
test that has none (a kind run loads a build by tag).
*/}}
{{- define "harbor.image" -}}
{{- $root := index . 0 -}}
{{- $i := index . 1 -}}
{{- $registry := $root.Values.global.imageRegistry | default $i.registry -}}
{{- if $i.digest -}}
{{- printf "%s/%s@%s" $registry $i.repository $i.digest -}}
{{- else if $i.allowTagOnly -}}
{{- printf "%s/%s:%s" $registry $i.repository (required (printf "%s: a tag is required with allowTagOnly and no digest" $i.repository) $i.tag) -}}
{{- else -}}
{{- fail (printf "%s: a digest is required: the chart runs images by digest only (ADR-012 rule 6); allowTagOnly is for an image under test" $i.repository) -}}
{{- end -}}
{{- end -}}

{{/* Pod and container security (ADR-012 rule 10): no fixed UID, GID or fsGroup. */}}
{{- define "harbor.podSecurityContext" -}}
runAsNonRoot: true
seccompProfile:
  type: RuntimeDefault
{{- with .Values.podSecurityContext }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{- define "harbor.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
runAsNonRoot: true
capabilities:
  drop: [ALL]
{{- end -}}

{{/*
Where a part may run, (list . "core" .Values.core): spread over nodes and
zones, and kept apart from its own replicas; a part's own
topologySpreadConstraints or affinity replace the chart's.
*/}}
{{- define "harbor.placement" -}}
{{- $root := index . 0 -}}
{{- $part := index . 1 -}}
{{- $v := index . 2 -}}
{{- $sel := include "harbor.partSelector" (list $root $part) -}}
topologySpreadConstraints:
{{- if $v.topologySpreadConstraints }}
{{- range $v.topologySpreadConstraints }}
  - {{ omit . "labelSelector" | toYaml | nindent 4 | trim }}
    labelSelector:
      matchLabels:
        {{- $sel | nindent 8 }}
{{- end }}
{{- else }}
{{- range $root.Values.placement.spread }}
  - maxSkew: 1
    topologyKey: {{ .topologyKey }}
    whenUnsatisfiable: {{ .whenUnsatisfiable }}
    labelSelector:
      matchLabels:
        {{- $sel | nindent 8 }}
{{- end }}
{{- end }}
affinity:
{{- if $v.affinity }}
  {{- toYaml $v.affinity | nindent 2 }}
{{- else }}
  podAntiAffinity:
    preferredDuringSchedulingIgnoredDuringExecution:
      - weight: 100
        podAffinityTerm:
          topologyKey: kubernetes.io/hostname
          labelSelector:
            matchLabels:
              {{- $sel | nindent 14 }}
{{- end }}
{{- with $v.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $v.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $v.priorityClassName }}
priorityClassName: {{ . }}
{{- end }}
{{- end -}}

{{/* The Secret of the chart's own keys: the customer's, or the one generated once and kept. */}}
{{- define "harbor.internalSecret" -}}
{{- .Values.internal.existingSecret | default (include "harbor.part" (list . "internal")) -}}
{{- end -}}

{{- define "harbor.adminSecret" -}}
{{- .Values.admin.existingSecret | default (include "harbor.internalSecret" .) -}}
{{- end -}}

{{/* In-cluster addresses of the parts (plain HTTP inside the namespace; TLS ends at the Route or Ingress, harbor-config). */}}
{{- define "harbor.coreURL" -}}http://{{ include "harbor.part" (list . "core") }}:80{{- end -}}
{{- define "harbor.jobserviceURL" -}}http://{{ include "harbor.part" (list . "jobservice") }}:80{{- end -}}
{{- define "harbor.portalURL" -}}http://{{ include "harbor.part" (list . "portal") }}:80{{- end -}}
{{- define "harbor.registryURL" -}}http://{{ include "harbor.part" (list . "registry") }}:5000{{- end -}}
{{- define "harbor.registryControllerURL" -}}http://{{ include "harbor.part" (list . "registry") }}:8080{{- end -}}
{{- define "harbor.tokenServiceURL" -}}{{ include "harbor.coreURL" . }}/service/token{{- end -}}
{{- define "harbor.trivyAdapterURL" -}}http://{{ include "harbor.part" (list . "trivy") }}:8080{{- end -}}

{{/*
A Redis URL for Harbor, (list . <db index> <query> [false: no credentials]). The password is never in
it: $(REDIS_PASSWORD) is expanded by Kubernetes from the env var of that name,
which comes from redis.existingSecret, so the URL lives only in the pod's
environment, never in a ConfigMap. Sentinel: redis+sentinel://<sentinels>/<set>/<db>.
*/}}
{{- define "harbor.redisURL" -}}
{{- $root := index . 0 -}}
{{- $r := $root.Values.redis -}}
{{- $scheme := ternary "redis+sentinel" "redis" (ne $r.sentinelMasterSet "") -}}
{{- if $r.tls }}{{ $scheme = printf "rediss%s" (trimPrefix "redis" $scheme) }}{{ end -}}
{{- $cred := "" -}}
{{- if and $r.existingSecret (or (lt (len .) 4) (index . 3)) -}}
{{- $cred = printf "%s:$(REDIS_PASSWORD)@" ($r.username | default "") -}}
{{- end -}}
{{- $path := ternary (printf "/%s" $r.sentinelMasterSet) "" (ne $r.sentinelMasterSet "") -}}
{{- printf "%s://%s%s%s/%v%s" $scheme $cred $r.addr $path (index . 1) (index . 2) -}}
{{- end -}}

{{/* REDIS_PASSWORD, from the Secret by reference; first in a list, before what expands it. */}}
{{- define "harbor.redisPasswordEnv" -}}
{{- if .Values.redis.existingSecret }}
- name: REDIS_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ .Values.redis.existingSecret }}
      key: {{ .Values.redis.existingSecretKey }}
{{- end }}
{{- end -}}

{{/*
The CAs a part trusts besides the system's (caBundleSecret): Go reads
SSL_CERT_DIR besides /etc/pki's bundle, so nothing is written into the
read-only root filesystem (upstream's install_cert.sh copies into /etc/pki).
*/}}
{{- define "harbor.trustEnv" -}}
{{- if .Values.caBundleSecret }}
- name: SSL_CERT_DIR
  value: /etc/harbor/trust
{{- end }}
{{- end -}}
{{- define "harbor.trustMount" -}}
{{- if .Values.caBundleSecret }}
- name: trust
  mountPath: /etc/harbor/trust
  readOnly: true
{{- end }}
{{- end -}}
{{- define "harbor.trustVolume" -}}
{{- if .Values.caBundleSecret }}
- name: trust
  secret:
    secretName: {{ .Values.caBundleSecret }}
{{- end }}
{{- end -}}

{{/* What the chart refuses, checked by every template that renders a workload. */}}
{{/* The host of the Route or Ingress: expose.host, else externalURL's (story
C.4, the split: the Route or Ingress and its certificate are Harbor's own). */}}
{{- define "harbor.host" -}}
{{- default (urlParse .Values.externalURL).host .Values.expose.host -}}
{{- end -}}

{{- define "harbor.tlsSecret" -}}
{{- default (printf "%s-tls" (include "harbor.fullname" .)) .Values.tls.secretName -}}
{{- end -}}

{{/* The paths Harbor's core serves; every other path is the portal's. */}}
{{- define "harbor.corePaths" -}}
{{- list "/api/" "/service/" "/v2/" "/c/" | toJson -}}
{{- end -}}

{{- define "harbor.validate" -}}
{{- $x := .Values.expose -}}
{{- if ne $x.type "none" -}}
{{- if and (not $x.host) (not (hasPrefix "https://" .Values.externalURL)) -}}
{{- fail (printf "expose.type %s terminates TLS at the edge: externalURL must be https://<host>, got %s (or name the host in expose.host)" $x.type .Values.externalURL) -}}
{{- end -}}
{{- if and (eq .Values.tls.source "routerDefault") (ne $x.type "route") -}}
{{- fail "tls.source routerDefault is only for expose.type route: an Ingress needs a certificate (certManager or secret)" -}}
{{- end -}}
{{- if and (eq .Values.tls.source "certManager") (not .Values.tls.certManager.issuerRef.name) -}}
{{- fail "tls.source certManager needs tls.certManager.issuerRef.name" -}}
{{- end -}}
{{- if and (eq .Values.tls.source "secret") (not .Values.tls.secretName) -}}
{{- fail "tls.source secret needs tls.secretName, a kubernetes.io/tls Secret of yours" -}}
{{- end -}}
{{- end -}}
{{- if not .Values.externalURL -}}
{{- fail "externalURL is required: the address clients use (https://registry.example.com); the chart has no default host" -}}
{{- end -}}
{{- if not .Values.database.host -}}
{{- fail "database.host is required: Harbor's PostgreSQL (harbor-config's CloudNativePG cluster); the chart runs no database of its own" -}}
{{- end -}}
{{- if not .Values.database.existingSecret -}}
{{- fail "database.existingSecret is required: the database password, by reference only; the chart takes no password in values" -}}
{{- end -}}
{{- if not .Values.redis.addr -}}
{{- fail "redis.addr is required: Harbor's cache (host:port, or the Sentinels host:port,host:port with redis.sentinelMasterSet); the chart runs no Redis of its own" -}}
{{- end -}}
{{- if and (contains "," .Values.redis.addr) (not .Values.redis.sentinelMasterSet) -}}
{{- fail "redis.addr lists several addresses, which only Sentinel takes: set redis.sentinelMasterSet" -}}
{{- end -}}
{{- if and .Values.redis.username (not .Values.redis.existingSecret) -}}
{{- fail "redis.username needs its password: set redis.existingSecret" -}}
{{- end -}}
{{- if eq .Values.storage.type "s3" -}}
{{- if not .Values.storage.s3.bucket -}}
{{- fail "storage.s3.bucket is required" -}}
{{- end -}}
{{- if not .Values.storage.s3.existingSecret -}}
{{- fail "storage.s3.existingSecret is required: the S3 keys, by reference only (an ObjectBucketClaim's Secret has them as AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY)" -}}
{{- end -}}
{{- end -}}
{{- if and (eq .Values.storage.type "filesystem") (not .Values.storage.filesystem.existingClaim) -}}
{{- fail "storage.type filesystem needs storage.filesystem.existingClaim, a ReadWriteMany claim every registry replica mounts (the chart makes no volume: a ReadWriteOnce one would pin the registry to one node); object storage (s3) is the default" -}}
{{- end -}}
{{- if and (has "file" .Values.jobservice.jobLoggers) (gt (int .Values.jobservice.replicas) 1) -}}
{{- fail "jobservice.jobLoggers file keeps each job's log on one replica's own volume, which another replica cannot read: with more than one replica use database (the default)" -}}
{{- end -}}
{{- end -}}

{{/* The registry's and the registry controller's shared environment. */}}
{{- define "harbor.registryEnv" -}}
- name: REGISTRY_HTTP_SECRET
  valueFrom: { secretKeyRef: { name: {{ include "harbor.internalSecret" . }}, key: REGISTRY_HTTP_SECRET } }
{{- if .Values.redis.existingSecret }}
- name: REGISTRY_REDIS_PASSWORD
  valueFrom: { secretKeyRef: { name: {{ .Values.redis.existingSecret }}, key: {{ .Values.redis.existingSecretKey }} } }
{{- end }}
{{- if eq .Values.storage.type "s3" }}
- name: REGISTRY_STORAGE_S3_ACCESSKEY
  valueFrom: { secretKeyRef: { name: {{ .Values.storage.s3.existingSecret }}, key: {{ .Values.storage.s3.accessKeyKey }} } }
- name: REGISTRY_STORAGE_S3_SECRETKEY
  valueFrom: { secretKeyRef: { name: {{ .Values.storage.s3.existingSecret }}, key: {{ .Values.storage.s3.secretKeyKey }} } }
{{- end }}
{{- include "harbor.trustEnv" . }}
{{- end -}}

{{- define "harbor.registryMounts" -}}
- name: config
  mountPath: /etc/registry/config.yml
  subPath: config.yml
- name: storage
  mountPath: {{ .Values.storage.filesystem.rootdirectory }}
- name: tmp
  mountPath: /tmp
{{- include "harbor.trustMount" . }}
{{- end -}}
