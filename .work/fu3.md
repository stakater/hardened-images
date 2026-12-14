Found on PR https://github.com/stakater/hardened-images/pull/424 (SA-10284). verify failed with "FAIL - build-certify: the OpenShift run and Red Hat need the tagged release" (1053 passed, 1 failed). The same check passes locally on the same tree, and the workflow file does contain both needs lines.

Likely cause: tests/run.sh runs with set -o pipefail, and later_jobs_need_the_tag (added in #417) pipes job_block (awk) into grep -qx. grep -q exits on the first match, so awk can die of SIGPIPE before it finishes writing the job block, and the pipeline then returns 141 even though the line matched. This is a race and depends on timing. Other checks that pipe into grep -q may have the same problem.

Fix: capture the job block in a variable first and grep it with a here-string, as build_pushes_by_digest and release_tags_last already do, or drop -q and send the output to /dev/null. Then add a case that would catch it.
