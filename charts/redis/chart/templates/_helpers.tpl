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

{{/*
A program of the image (C.4 step 3a): image.flavor redis runs redis-server,
redis-sentinel and redis-cli; valkey runs the factory's Valkey image, whose
programs are valkey-server, valkey-sentinel and valkey-cli (Red Hat's Valkey
ships no redis-* names, images/valkey parity). Call with (list . "server").
*/}}
{{- define "redis.program" -}}
{{- printf "%s-%s" ((index . 0).Values.image.flavor | default "redis") (index . 1) -}}
{{- end -}}

{{/* REDIS_CLI, the client every script and test runs (files/*.sh). */}}
{{- define "redis.cliEnv" -}}
- name: REDIS_CLI
  value: {{ include "redis.program" (list . "cli") }}
{{- end -}}

{{/* What the chart refuses, checked by every template that renders a workload. */}}
{{- define "redis.validate" -}}
{{- if not .Values.architecture -}}
{{- fail "architecture is required: sentinel (the default), replication or standalone" -}}
{{- end -}}
{{- if eq .Values.architecture "sentinel" -}}
{{- if lt (int .Values.sentinel.replicas) 3 -}}
{{- fail (printf "sentinel.replicas is %d: Sentinel needs at least three, in independent failure domains, so that a majority survives the loss of one (Redis's Sentinel docs)" (int .Values.sentinel.replicas)) -}}
{{- end -}}
{{- if gt (int .Values.sentinel.quorum) (int .Values.sentinel.replicas) -}}
{{- fail (printf "sentinel.quorum (%d) is more than sentinel.replicas (%d): no failover could ever start" (int .Values.sentinel.quorum) (int .Values.sentinel.replicas)) -}}
{{- end -}}
{{- end -}}
{{- if include "redis.replicated" . -}}
{{- if and (not .Values.persistence.enabled) (not .Values.persistence.acknowledgeDataLoss) -}}
{{- fail "persistence.enabled: false with replicas: a master that restarts with no data makes every replica empty itself too. Redis's replication docs: \"In setups where Redis replication is used, it is strongly advised to have persistence turned on in the master and in the replicas.\" Set persistence.acknowledgeDataLoss: true to say that is intended" -}}
{{- end -}}
{{- if gt (int .Values.replication.minReplicasToWrite) (int .Values.replication.replicas) -}}
{{- fail (printf "replication.minReplicasToWrite (%d) is more than replication.replicas (%d): the master would refuse every write" (int .Values.replication.minReplicasToWrite) (int .Values.replication.replicas)) -}}
{{- end -}}
{{- end -}}
{{- if and (not .Values.auth.enabled) (not .Values.auth.acknowledgeNoAuth) -}}
{{- fail "auth.enabled: false lets anyone who can reach Redis run every command; set auth.acknowledgeNoAuth: true to say that is intended" -}}
{{- end -}}
{{- end -}}

{{/* Non-empty when the topology has replicas (every architecture but standalone). */}}
{{- define "redis.replicated" -}}
{{- if ne .Values.architecture "standalone" -}}true{{- end -}}
{{- end -}}

{{/* The pods of the StatefulSet: one, or a master and its replicas. */}}
{{- define "redis.podCount" -}}
{{- if include "redis.replicated" . -}}{{ add1 (int .Values.replication.replicas) }}{{- else -}}1{{- end -}}
{{- end -}}

{{/* The users the chart makes, each a key of the users Secret. */}}
{{- define "redis.users" -}}
{{- $u := list "admin" "app" "probe" -}}
{{- if include "redis.replicated" . -}}{{- $u = append $u "replication" -}}{{- end -}}
{{- if eq .Values.architecture "sentinel" -}}{{- $u = append $u "sentinel" -}}{{- end -}}
{{- join " " $u -}}
{{- end -}}

{{/* A pod's stable name: <fullname>-<ordinal>.<fullname>-headless.<namespace>.svc.<clusterDomain>. */}}
{{- define "redis.podHost" -}}
{{- $f := include "redis.fullname" .root -}}
{{- printf "%s-%v.%s-headless.%s.svc.%s" $f .ordinal $f .root.Release.Namespace .root.Values.clusterDomain -}}
{{- end -}}

{{/* Every Redis pod's stable name, space separated, ordinal 0 first. */}}
{{- define "redis.redisHosts" -}}
{{- $root := . -}}
{{- $h := list -}}
{{- range $i := until (int (include "redis.podCount" .)) -}}{{- $h = append $h (include "redis.podHost" (dict "root" $root "ordinal" $i)) -}}{{- end -}}
{{- join " " $h -}}
{{- end -}}

{{/* Every Sentinel's stable name, space separated. */}}
{{- define "redis.sentinelHosts" -}}
{{- $f := include "redis.fullname" . -}}
{{- $root := . -}}
{{- $h := list -}}
{{- range $i := until (int .Values.sentinel.replicas) -}}{{- $h = append $h (printf "%s-sentinel-%d.%s-sentinel-headless.%s.svc.%s" $f $i $f $root.Release.Namespace $root.Values.clusterDomain) -}}{{- end -}}
{{- join " " $h -}}
{{- end -}}

{{/* The environment the Sentinel scripts share (bootstrap, preStop, sentinel-config). */}}
{{- define "redis.sentinelEnv" -}}
- name: REDIS_HOSTS
  value: {{ include "redis.redisHosts" . | quote }}
- name: SENTINEL_HOSTS
  value: {{ include "redis.sentinelHosts" . | quote }}
- name: MASTER_SET
  value: {{ .Values.sentinel.masterSet | quote }}
- name: REDIS_PORT
  value: "6379"
- name: SENTINEL_PORT
  value: {{ .Values.sentinel.port | quote }}
- name: AUTH_ENABLED
  value: {{ .Values.auth.enabled | quote }}
- name: ANONYMOUS_DISCOVERY
  value: {{ .Values.sentinel.anonymousDiscovery | quote }}
- name: USERS_DIR
  value: /etc/redis/users
{{- end -}}

{{/* Sentinel's own users (R9): no password here, files/sentinel.sh adds each hash. */}}
{{- define "redis.sentinelUsers" -}}
{{- if .Values.auth.enabled }}
{{- $discovery := "+auth +client|getname +client|id +client|setname +command +hello +ping +role +sentinel|get-master-addr-by-name +sentinel|master +sentinel|myid +sentinel|replicas +sentinel|sentinels +sentinel|masters" }}
{{- if .Values.sentinel.anonymousDiscovery }}
user default on nopass resetchannels -@all {{ $discovery }}
{{- else }}
user default off resetpass resetchannels -@all
{{- end }}
user admin on allchannels +@all
user sentinel on allchannels +@all
user app on resetchannels -@all {{ $discovery }}
user probe on resetchannels -@all +ping +info
{{- else }}
user default on nopass allchannels +@all
{{- end }}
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
  {{- if include "redis.replicated" . }}
  # Replicas (plan C.3 steps 3 and 4): read-only, and a master with fewer
  # than min-replicas-to-write replicas in reach refuses writes (R8).
  replica-read-only yes
  min-replicas-to-write {{ .Values.replication.minReplicasToWrite }}
  min-replicas-max-lag {{ .Values.replication.minReplicasMaxLag }}
  {{- end }}
  {{- if eq .Values.architecture "replication" }}
  # Who follows whom: the included file, written per pod by files/replication.sh.
  include /etc/redis/acl/replication.conf
  {{- end }}
  {{- /* sentinel: files/bootstrap.sh writes this pod's lines after these (R5). */}}
  {{- with .Values.config.extra }}
  {{- . | nindent 2 }}
  {{- end }}
users.acl.in: |
  {{- if .Values.auth.enabled }}
  user default off resetpass resetkeys resetchannels -@all
  user admin on ~* &* +@all
  user app on ~* &* +@all -@dangerous
  user probe on resetkeys resetchannels -@all +ping +info +role
  {{- if include "redis.replicated" . }}
  user replication on resetkeys resetchannels -@all +psync +replconf +ping
  {{- end }}
  {{- if eq .Values.architecture "sentinel" }}
  user sentinel on resetchannels &__sentinel__:hello +multi +slaveof +ping +exec +subscribe +config|rewrite +role +publish +info +client|setname +client|kill +script|kill
  {{- end }}
  {{- else }}
  user default on nopass ~* &* +@all
  {{- end }}
{{- if eq .Values.architecture "sentinel" }}
sentinel-users.acl.in: |
  {{- include "redis.sentinelUsers" . | trim | nindent 2 }}
{{- end }}
{{- end -}}
