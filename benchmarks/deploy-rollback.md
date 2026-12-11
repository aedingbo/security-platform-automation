# Deploy and Automatic Rollback Benchmark (AWS)

**Date:** 2026-12-11, AWS security host (`m7i.large`, Ubuntu 24.04, Docker Compose).
**Raw data:** [`automated/results/deploy-rollback-aws.csv`](automated/results/deploy-rollback-aws.csv), and the host's own log in [`automated/results/raw/deploy-log-aws-20261211.csv`](automated/results/raw/deploy-log-aws-20261211.csv)
**Harness:** [`automated/run-deploy-tests-aws.ps1`](automated/run-deploy-tests-aws.ps1). Pipeline: [`.github/workflows/deploy.yml`](../.github/workflows/deploy.yml) and [`stack/deploy/deploy.sh`](../stack/deploy/deploy.sh)

## Result

| | Result |
|---|---|
| Good releases (`main`) | **5 of 5 deployed**, smoke test passed |
| Broken releases (`demo/broken-release`) | **5 of 5 caught by the smoke test and rolled back automatically** |
| Rollbacks that failed | 0 |
| Bad version live before rollback | **3.5 s median** (3.4 to 3.7 s) |
| Start of deploy on the host to rolled back | 6.6 s median (6.3 to 7.6 s) |
| Whole pipeline, button press to rolled back and reported | 50 s median (46 to 55 s), within the 2-minute target |
| Good release, start of deploy on the host to smoke test passed | 4.0 s median (3.9 to 6.8 s) |

## What was tested

Each of 5 pairs ran the real deploy workflow twice through GitHub Actions: first `main`, then `demo/broken-release`.

1. Tests run in the release's own image. The broken release passes them: its bug is not covered by a unit test.
2. The job signs in to AWS with OIDC. No access keys are stored in GitHub; the role only trusts this repository's `lab-site` environment.
3. The release is packaged, uploaded to S3, and `deploy.sh` runs on the host through Systems Manager.
4. `deploy.sh` builds an image tagged with the commit, switches the integration service to it, and smoke-tests behaviour: health, a 401 without a login, a viewer login, 100 devices listed, and events readable.
5. If any check fails, it switches back to the previous image tag, checks health again, and the workflow fails so the team sees it.

**The deliberate bug:** a one-letter typo in a column name in `store.recent()` (`recieved_utc`). Every other endpoint works, so the service is "healthy", but `GET /events` fails. All 5 rollbacks reported `events not readable`. This is the point of a behaviour smoke test: health checks alone would have let this release stay live.

## Method notes

- On-host timings come from `deploy-log.csv`, written by `deploy.sh` itself; pipeline times come from the GitHub Actions run timestamps.
- After the first pair, each `main` deploy redeploys the version already running (the rollback had restored it), so those deploys are faster (about 4 s) than the first (6.8 s).
- Before the timed runs, the first attempt failed at the AWS sign-in: GitHub now sends an immutable subject claim (`owner@id/repo@id`), and the role trusted the older name-only form. The trust policy was corrected in Terraform. That attempt never reached the host and is not counted.
- The last broken-release run was started by hand because GitHub's dispatch API returned HTTP 500; the harness now retries. Its timings come from the same host log.
- The bad version was live for a few seconds. In that window `GET /events` returned errors; other endpoints kept working.
