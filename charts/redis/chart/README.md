# Redis on Stakater's hardened Redis image

Story C.3 (`docs/planning/c3-redis-chart.md` in
[stakater/hardened-images](https://github.com/stakater/hardened-images)).
Not published yet: the full README (install, topologies, clients, upgrades)
comes with the first release (plan step 11). This page states what the
chart promises about durability, because the nightly suite measures it.

## On the Valkey image

The same chart runs the factory's Valkey image (`ghcr.io/stakater/ubi/valkey`,
by its approved digest) with `image.flavor: valkey`, which makes it run
`valkey-server`, `valkey-sentinel` and `valkey-cli`; `ci/valkey-values.yaml`
is that scenario. Every topology is tested on it as on Redis (story C.4 step
3a). Harbor's cache is this chart, Sentinel, on Valkey.

## Lost writes: the bound

Redis replicates asynchronously. A master acknowledges a write before any
replica has it, so if the master is lost and a replica takes over, writes
the master acknowledged but had not yet sent are gone. Redis's own
documentation says so for Sentinel: "Sentinel + Redis distributed system
does not guarantee that acknowledged writes are retained during failures,
since Redis uses asynchronous replication" (`redis/docs`,
`content/operate/oss_and_stack/management/sentinel.md`, read 2026-12-28).
The chart narrows the
window and the nightly suite (`tests/e2e/redis_*_test.go`) checks the bound
below, with a writer that records every acknowledged write and a checker
that reads them all back after each fault.

With the defaults (`architecture: sentinel`, `replication.minReplicasToWrite: 1`,
`replication.minReplicasMaxLag: 10`):

| How the client writes | What may be lost when the master fails, is partitioned, drained or upgraded |
|---|---|
| `SET` then `WAIT <replicas> <timeout>` (2 by default), counted as written only when `WAIT` says every replica has it | **Nothing** in the suite's scenarios. ⚠️ Not yet shown by a green nightly run; `WAIT` does not make Redis strongly consistent, and a fault the suite does not make may still lose such a write. While a replica is down, `WAIT` returns fewer and such writes are refused, not lost. |
| `SET` then `WAIT 1 <timeout>` | **Not safe with two replicas.** Sentinel may promote the replica that did not acknowledge. Measured on 2026-12-28 (run 52286564729 of `e2e.yaml`): 173 of 8429 such writes lost in the partition, 168 of 8985 in the upgrade, about the last second before the master changed. The suite keeps measuring it and does not gate on it. |
| `SET` alone, counted as written on `OK` | Only writes acknowledged from 1 s before the fault to `minReplicasMaxLag` + 2 s (12 s by default) after it. A master cut off from every replica refuses writes (`NOREPLICAS`) once no replica has acknowledged within `minReplicasMaxLag` seconds. |

During a failover the writer cannot write for at most
`sentinel.downAfterMilliseconds` + `sentinel.failoverTimeout` + 10 s
(50 s by default); a graceful stop (a drain, an upgrade) hands the master
over first and is much shorter.

What the bound does not cover:

- `replication.minReplicasToWrite: 0` removes the refusal, and a cut-off
  master then takes writes until the partition heals: all of them are lost.
- `persistence.enabled: false` (with `persistence.acknowledgeDataLoss`): a
  master that restarts empty before Sentinel fails over makes every replica
  empty too. The suite shows this fails.
- After a full stop of every pod with no Sentinel state to go by, pod 0
  becomes master even if another pod had newer data (owner's decision,
  2026-12-25), so writes pod 0 never received are lost.
- Writes are durable on disk within a second (`appendfsync everysec`): a
  node that loses power can lose the last second of a pod's writes.
