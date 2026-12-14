SA-10284: images/vector functional test fails its second run on the same pod

ROOT CAUSE: an upstream Vector bug, not leftover test state. The disk buffer's reader can be woken before the write lands. It then waits for the next write, so the last burst stays in the buffer: https://github.com/vectordotdev/vector/issues/22946. The bug is still in v0.63.0. It was fixed after that release by https://github.com/vectordotdev/vector/pull/27436 (merged 2026-12-10, not yet released). The functional test sends one burst and then waits, so whether it passed was a race. CI failed 3 of the 4 runs that rebuilt vector on 2026-12-13.

EVIDENCE: reproduced on kind with the published v0.63.0-6 (sha256:0f1ac308...), main's disk-buffer config, and the test's pattern of one burst, wait, then the next burst. The 4th burst stuck. The S3 sink's metrics at that point:
- vector_buffer_received_events_total 12
- vector_buffer_sent_events_total 9
- vector_buffer_size_events 3
- sink received 9 and sent 9, with no errors

One more write delivered the 3 stuck events in the same second. The CI pod logs of the failing runs also show no sink request and no error. The other hypotheses (key_prefix caching, batching, the versitygw stub, time partitioning, filter/remap state) don't fit this evidence: the events never left the buffer.

FIX (PR https://github.com/stakater/hardened-images/pull/424, branch fix/vector-functional-rerun):
- images/vector/smoke/deploy.sh: the S3 sink gets a disk buffer only when Vector's data directory is a persistent volume (VECTOR_DATA_CLAIM, used by upgrade.bats). Otherwise it uses Vector's default memory buffer. A disk buffer on an emptyDir outlives nothing. With acks on, the 200 now means the events are in the bucket.
- images/vector/functional/test.bats: on a delivery failure it prints the sink's buffer and component counters, the bucket listing and Vector's log.
- Vector's code is unchanged and no check was weakened.

LOCAL RESULTS: the memory buffer delivered 50 of 50 bursts, and the real functional test passed 3 times on one pod. Red with the real test.sh did not reproduce locally in 8 runs on main's config, because it is a race. The red evidence is the burst reproduction above plus CI's 3 of 4 failures.

CI on PR 424: the image (images/vector) job passed. That covers the functional test, the re-run on the same pod, the do-nothing control and the filter control, plus the upgrade test and its control. verify failed twice on "build-certify: the OpenShift run and Red Hat need the tagged release". That check came in with #417 and does not involve this change. Likely cause: grep -q with pipefail, where awk gets SIGPIPE because the job blocks are 5-10 KB. Filed as SA-10320; a third run is pending. Local ENGINE=docker make verify: 1040 passed, 0 failed.

PRODUCT FINDING: if SCO's audit Vector puts a disk buffer on its S3 sink, Vector up to 0.63.0 can hold the last events until the next event arrives. In quiet periods delivery is delayed without limit, though nothing is lost. Filed as SA-10318.

FOLLOW-UPS: SA-10318 (check SCO, bump Vector, return the functional test to a disk buffer), SA-10319 (aws_s3 drops already-acknowledged events on RequestTimeTooSkewed, seen on an overloaded host), SA-10320 (flaky verify check).
