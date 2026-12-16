#!/usr/bin/env bash
# send run A, wait for delivery, send run B at once, wait; on a miss, dump metrics, poke, wait again
NS=vt; NAME=vector-smoke
send() { for i in 1 2 3 4 5; do printf '{"run":"%s","id":%d,"level":"%s","user":"u"}\n' "$1" $i "$([ $((i%2)) = 0 ] && echo debug || echo info)"; done > .work/ev.json; kubectl create --raw "/api/v1/namespaces/$NS/pods/$NAME:8080/proxy/" -f .work/ev.json >/dev/null; }
count() { kubectl -n $NS exec $NAME-s3 -- sh -c "find /data/audit -path '*/$1/*' -type f -exec cat {} +" | grep -c .; }
waitfor() { local d=$(($(date +%s)+${2:-30})); while [ $(date +%s) -lt $d ]; do [ "$(count $1)" -ge 3 ] && { echo "$(date +%T) $1 delivered"; return 0; }; sleep 1; done; echo "$(date +%T) $1 NOT delivered"; return 1; }
metrics() { kubectl get --raw "/api/v1/namespaces/$NS/pods/$NAME:9598/proxy/metrics" | grep -E 'audit_s3|audit_filter' | grep -E '^vector_(buffer|component_(received|sent)_events_total|component_errors)' ; }
for k in $(seq 1 ${N:-5}); do
  a=run-a$k-$RANDOM; b=run-b$k-$RANDOM
  send $a; waitfor $a; send $b
  if ! waitfor $b ${W:-40}; then
    metrics > .work/metrics-stuck.txt; cat .work/metrics-stuck.txt
    kubectl -n $NS logs $NAME --tail=20
    c=run-poke-$RANDOM; send $c; waitfor $c 30; waitfor $b 5; metrics; exit 1
  fi
done
