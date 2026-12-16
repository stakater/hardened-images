## Why

`images/vector`'s functional test passed its first run and failed the required second run on the same pod (`scripts/smoke-test.sh`'s re-run check) in 3 of the 4 CI runs before this one that rebuilt it. Vector answered 200, and nothing under the second run's prefix reached the bucket.

## Root cause

This is an upstream Vector bug, not test state: [vectordotdev/vector#22946](https://github.com/vectordotdev/vector/issues/22946). It is still in v0.63.0 and was fixed after that release by [#27436](https://github.com/vectordotdev/vector/pull/27436), which is not released yet. The disk buffer's reader can be woken before the bytes reach the data file. It finds an incomplete record and then waits for the next write. A test that sends one burst and then waits sees that burst stay in the buffer.

Reproduced on kind with the published `v0.63.0-6`, using main's config (disk buffer) and the test's pattern of one burst, wait, then another burst:
- When the burst was stuck, the S3 sink's metrics showed `vector_buffer_received_events_total 12` against `vector_buffer_sent_events_total 9`, with `vector_buffer_size_events 3`. The sink itself had received 9 and sent 9, with no errors.
- One more write delivered the 3 stuck events in the same second.
- With this change, the same loop delivered 50 of 50 bursts, and the real functional test passed 3 times in a row on one pod.

## Change

- `smoke/deploy.sh`: the S3 sink gets a disk buffer only when Vector's data directory is a persistent volume (`VECTOR_DATA_CLAIM`, used by `upgrade.bats`). Without a volume it uses Vector's default memory buffer. A disk buffer on an emptyDir outlives nothing. With acknowledgements on, the 200 now means the events are in the bucket. The upgrade test still covers the disk buffer and its hand-over.
- `functional/test.bats`: when the kept events do not arrive, the test prints the S3 sink's buffer and component counters, the bucket's objects and Vector's log.

The controls are unchanged. The filter control still asserts that no debug events arrive and exactly 3 do. The do-nothing stand-in still fails, because it serves no HTTP.

## Product finding

If SCO's audit pipeline puts a disk buffer on its S3 sink, Vector up to and including 0.63.0 can hold the last events of a burst until the next event arrives. They are not lost, because they are on disk, but in a quiet period delivery can be delayed without limit. The fix ships in the first Vector release that includes #27436.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
