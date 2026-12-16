Found while fixing SA-10284 (hardened-images PR https://github.com/stakater/hardened-images/pull/424).

Product finding: Vector up to and including 0.63.0 has a disk-buffer bug, https://github.com/vectordotdev/vector/issues/22946, fixed after 0.63.0 by https://github.com/vectordotdev/vector/pull/27436 (not released as of 2026-12-14). The disk buffer's reader can be woken before a write lands. It then waits for the next write, so the last events of a burst stay in the buffer until another event arrives. They are not lost, because they are on disk, but in a quiet period delivery is delayed without limit.

Reproduced on kind with ghcr.io/stakater/ubi/vector v0.63.0-6 (sha256:0f1ac3087e0b53e89e0ef73d85c965e626986270f070deee3c26bff556cda329), with an http_server source, remap, filter and an aws_s3 sink with a disk buffer and acknowledgements. While stuck, the metrics showed buffer_received_events_total 12, buffer_sent_events_total 9 and buffer_size_events 3, with no sink errors. One more write delivered the stuck 3 at once.

To do:
1. Check whether SCO's audit-vector configuration uses a disk buffer on its S3 sink. If it does, SCO is exposed now.
2. When Vector ships a release containing #27436, bump images/vector to it (Renovate).
3. Then put the functional test's pod back on a disk buffer (images/vector/smoke/deploy.sh gives a disk buffer only with VECTOR_DATA_CLAIM since PR 424), so the factory tests the disk buffer path SCO may run.
