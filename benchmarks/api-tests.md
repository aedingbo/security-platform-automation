# Integration Service API Tests: Security and Camera Onboarding

Two automated tests measure the integration service API on the AWS site. One run of `benchmarks/automated/run-api-tests-aws.ps1` performs both, and it also checks that the site boots from files delivered through S3.

| Test | Metric | Question it answers | Target |
|---|---|---|---|
| Security test suite | Unauthorized requests rejected | Can anyone reach a protected endpoint who should not? | 100% rejected |
| Onboarding benchmark | Camera onboarding time | How long does adding a camera take now that it is one API call? | Measured; compared with the 16-step BL-02 runbook |

## Results (AWS, run 20261211-121943, m7i.large, 2026-12-11)

| Metric | Result | Target | Status |
|---|---|---|---|
| Unauthorized requests rejected | 64 of 64 (100%) | 100% | **Met** |
| Positive controls passed | 5 of 5 | 5 of 5 | **Met** |
| Refusals in the audit log | 60 of 60 refused requests, 4 of 4 failed logins; hash chain intact | All | **Met** |
| Cameras onboarded | 10 of 10 (HTTP 201) | 10 of 10 | **Met** |
| Onboarding operator steps | 1 API call (manual runbook: 16 steps) | 1 step | **Met** |
| Onboarding time | 50.5 s median, 44.8 to 162.0 s (mean 61.0 s) | Measured | Measured |

Median time per onboarding step:

| Step | Median | Range |
|---|---|---|
| Probe the stream | 2.5 s | 2.4 to 2.5 s |
| Add to Frigate (config save and restart) | 12.1 s | 11.1 to 12.2 s, except 129.2 s in trial 1 |
| Wait until detecting live | 30.3 s | 29.3 to 30.3 s |
| Wait until monitored by Prometheus | 3.5 s | 0 to 10.0 s |
| Wait until recording | 0.01 s | |
| Write the inventory line | 0.00 s | |

**What the numbers show:**
- **The API's own work is small.** Most of each trial is Frigate restarting and starting the new camera; that takes about 42 seconds. The Prometheus wait varies from 0 to 10 s because Prometheus collects every 15 s, so it depends on when the next collection happens.
- **Trial 1 was the slowest (162.0 s).** It was the first Frigate config save and restart after the host booted, and that step took 129.2 s. In trials 2 to 10 the same step took 11.1 to 12.2 s, and the median total was 47.95 s. The trial is kept in the results, not dropped.
- **Recording was ready immediately in every trial**, because Frigate starts recording as soon as the camera is live.

Raw data:
- `benchmarks/automated/results/onboarding-aws.csv` and `security-tests-aws.csv`
- Every request and every trial in `benchmarks/automated/results/raw/`

## How the run works

1. Waits until the Linux host reports READY. That means the host downloaded its files from S3, generated its secrets and started the stack.
2. Copies the two test scripts to the host over AWS Systems Manager. No SSH or inbound ports are used.
3. Runs each script in a container on the stack's network, using the host's own `.env` for the signing key and passwords. No secret leaves the host.
4. Downloads the CSV results into `benchmarks/automated/results/`.

## Security test suite (`security-test.py`)

The suite sends 64 requests that must be refused, and 5 that must succeed.

**Bad tokens: 11 kinds against 5 protected endpoints (55 requests).** The endpoints are `GET /events`, `GET /cameras`, `POST /cameras`, `GET /audit` and `GET /audit/verify`. The kinds of token are:

| Bad token | What it tests |
|---|---|
| No token, empty token, garbage token | Login is required |
| Forged signature (wrong key) | The signature is checked |
| `alg: none` (unsigned) | The algorithm is pinned to HS256; an unsigned token cannot choose its own rules |
| Role edited inside a real token | Editing a signed token breaks the signature |
| Expired | Expiry is enforced |
| Wrong issuer | Only tokens from this service are accepted |
| Missing expiry | The required claims are enforced |
| Unknown role, missing role | Deny by default: a role that is not in the permission table gets nothing |

The last five are signed with the real key and are correct in every way except the one under test, so each case checks exactly one rule.

**Wrong role (5 requests, must be 403):**
- A viewer tries to onboard a camera.
- A viewer tries to read the audit log.
- A viewer tries to verify the audit log.
- An operator tries to read the audit log.
- An operator tries to verify the audit log.

**Failed logins (4 requests, must be 401):**
- A wrong password.
- Another user's password.
- An unknown user.
- An empty password.

**Positive controls (5 requests, must succeed).** Allowed requests by each role. They prove the 64 refusals come from the access check, not from a service that is down or refusing everything. The onboarding control sends an invalid camera name. It gets past the access check and is then refused by validation (422), so nothing changes.

**Audit check.** Every refused request and failed login must appear in the audit log. The log's hash chain must still verify as intact afterwards.

## Onboarding benchmark (`onboarding-test.py`)

The benchmark runs 10 trials. Each trial:
1. Logs in as an operator.
2. Sends `POST /cameras` for a new camera.
3. Records the total time and the time of each step:
   - probe the stream
   - add the camera to Frigate's config
   - wait until it is detecting live
   - wait until Prometheus monitors it
   - wait until recordings exist
   - write the inventory line
4. Removes the camera through the Frigate API, so the next trial starts from the same state.

Before the API, the same work was the 16-step manual runbook in [BL-02](manual-baselines/BL-02-camera-onboarding.md). The manual runbook was not timed, so the result is reported as a step count (16 manual steps vs 1 API call) plus the measured API time. No "percent faster" claim is made.

On the development laptop, single trials took 48 to 201 seconds. Most of that time was Frigate restarting, which is slow on that machine. That is why the official measurement runs on AWS.
