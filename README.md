# Site-in-a-Pipeline

**Infrastructure-as-code platform that stands up, secures, monitors, and self-heals a data center site's physical security stack from code, with every result measured on AWS.**

[![CI](https://github.com/aedingbo/security-platform-automation/actions/workflows/ci.yml/badge.svg)](https://github.com/aedingbo/security-platform-automation/actions/workflows/ci.yml)
![Status](https://img.shields.io/badge/status-lab%20complete-brightgreen)
![IaC](https://img.shields.io/badge/IaC-Terraform%20%7C%20PowerShell%20DSC-blue)
![CI/CD](https://img.shields.io/badge/CI%2FCD-GitHub%20Actions-black)
![Observability](https://img.shields.io/badge/observability-Prometheus%20%7C%20Grafana-red)

**Try the interactive demo:** https://aedingbo.github.io/security-platform-automation/ (the operator portal replaying data and incidents recorded on AWS, with a 3-minute guided tour). Cut a camera feed, break a device, freeze a service or ship a broken release, and watch the platform detect, fix or escalate it on the measured timings.

[![A camera feed cut in the operator portal: the feed goes dark, the alert is confirmed and escalated to a person with the last frame as evidence](docs/images/portal-camera-outage.png)](https://aedingbo.github.io/security-platform-automation/)

*A camera feed cut, replayed on the measured timings. [Full page screenshot](docs/images/portal-overview.png).*

---

## Current Status

**Lab build complete.** Every part below was built and measured in an AWS lab site. Future work is listed at the end of this section.

**Built and measured:**
- Windows Server build and hardening automated with Terraform and PowerShell: 83.8% faster than the manual runbook (14.66 min to 2.38 min), 45 operator steps reduced to 1.
- PowerShell DSC compliance baseline (10 CIS-based controls) with a drift watcher: drift detected in 6.2 s median and auto-fixed in 9.6 s median, 10/10 trials.
- Canary-first Windows patch pipeline (Chocolatey, private package source): a deliberately broken patch was stopped at the canary, rolled back and alerted in 10/10 trials.
- Physical security stack (Frigate NVR, MQTT, virtual cameras, Prometheus, Alertmanager, Grafana) on an AWS host with zero inbound ports: camera outages alerted 10/10 and cleared in a 14.7 s median.
- Python event integration service (MQTT, FastAPI, SQLite) that normalizes and de-duplicates camera events: 100% of 10,000 events delivered and all 1,000 duplicates dropped in 9/9 runs on AWS, 1.85 ms p95 latency. Profiling and database write-path tuning cut p95 latency 99.7% (710.7 ms to 1.85 ms) on the same workload ([investigation](benchmarks/event-latency-investigation.md)).
- Camera onboarding API: a 16-step manual runbook replaced by 1 authenticated API call. It validates the request, adds the camera to the NVR, and confirms the camera is live, monitored and recording. On AWS it onboarded 10/10 cameras with a 50.5 s median ([API tests](benchmarks/api-tests.md)).
- API security: short-lived signed tokens, role-based access control that denies by default, and a tamper-evident hash-chained audit log. A security test suite rejected 64/64 unauthorized requests (forged, unsigned, expired, edited tokens and wrong roles), and every refusal was audited.
- IoT device monitoring: 100 simulated site devices (door, badge, motion, temperature sensors) over MQTT, with three layers of failure detection: Last Will, broker keepalive and an application heartbeat check. On AWS, 30 of 30 injected failures were detected: crash in 1.0 s, power or network loss in 15.1 s, and a frozen sensor in 27.5 s (medians). There were 0 false alerts over a 5-minute quiet period, and a separate alert for mass outages ([results](benchmarks/device-outage.md)).
- Self-healing: Prometheus alerts trigger a remediation playbook that power-cycles devices or restarts frozen services through a least-privilege executor, verifies the fix, and escalates anything risky (a dark camera may be tampering) to a person. On AWS it fixed 38 of 38 injected failures with 0 human interventions; devices and services were healthy again in a median of about 95 s, most of it the deliberate 1-minute alert confirmation window ([results](benchmarks/self-healing.md)).
- CI/CD with automatic rollback: GitHub Actions tests every push; a deploy workflow signs in to AWS with OIDC (no stored keys), ships a versioned release of the integration service through Systems Manager, and smoke-tests its behaviour. A deliberately broken release that passes the unit tests was caught and rolled back automatically in 5 of 5 runs on AWS, live for a median of 3.5 s; 5 of 5 good releases deployed ([results](benchmarks/deploy-rollback.md)).

**Also built:** an operator portal with a guided interactive demo, and a provisioned Grafana site overview dashboard.

**Future work:** a single pipeline run that deploys a whole site (and its manual baseline, BL-04), a Packer golden image, Ansible orchestration, and MQTT client credentials with topic ACLs.

The Solution table below describes what is built.

---

## For Recruiters & Hiring Managers (2-minute summary)

### The Problem

Physical security for data centers, including cameras, access control, IoT sensors, and the Windows servers that run them, is still managed the way it was when companies had one building:

- **Sites are built by hand.** Every new campus means someone follows a runbook to provision servers, install software, and register hundreds of devices. It is slow, inconsistent, and doesn't scale when you are opening sites across continents.
- **Changes are risky.** There is rarely a tested, versioned path to production for security infrastructure, so a bad change is discovered by an outage, and rolled back by hand.
- **Windows fleets drift.** Security servers slowly fall out of their hardened configuration and fall behind on patches, and nobody notices until an audit or an incident.
- **On-call doesn't scale.** When a camera goes offline or a service crashes, a human gets paged and fixes it manually, applying the same fix over and over.
- **Security events are noisy.** Devices emit duplicate, inconsistent events with no single, authenticated, auditable place to consume them.

### The Solution

A single, reproducible platform where **an entire site's security stack is built from code**, changes ship through a tested pipeline, and the platform keeps itself healthy afterwards:

| Problem | What this platform does |
|---|---|
| Sites built by hand | **Terraform** provisions an entire site (network, 3 hardened Windows servers, security stack host, private package source) on **AWS**; **Docker Compose** deploys the security stack |
| Risky changes | **GitHub Actions** tests every push; a deploy pipeline signs in to AWS with **OIDC** (no stored keys), ships a versioned release of the integration service, smoke-tests its behaviour, and **automatically rolls back** a failed release |
| Windows drift & patching | **PowerShell DSC** enforces a 10-control compliance baseline, **detects drift within seconds** and fixes it; a **Chocolatey patch pipeline** rolls updates out canary-first with automatic halt |
| Manual on-call | **Prometheus alerts trigger a remediation playbook** that power-cycles devices and restarts frozen services, verifies the fix, and escalates to a human when it is not safe or not working |
| Noisy security events | An **integration service** consumes **Frigate** (open-source NVR) events over **MQTT** and its **REST API**, then normalizes, de-duplicates, authenticates, audits, and exposes them |
| Device onboarding | **One authenticated API call** onboards a camera and confirms it is live, monitored and recording; an **operator portal** shows devices, events, self-healing actions and the audit log in plain language |

### Results

> Every number below is produced by the reproducible benchmark suite in [`benchmarks/`](benchmarks/) and traced to raw result files. Manual baselines were measured by performing the same task by hand on the same lab, before automation was built. **Results are filled in only after measurement, and nothing here is estimated.**

| Metric | Manual baseline | Automated | Target | Status |
|---|---|---|---|---|
| Windows Server provisioning + hardening time (per server) | 14.66 min (median of 3) | 2.38 min (median of 10) | n/a | **83.8% reduction** |
| Operator steps to build and harden one server | 45 | 1 | n/a | **97.8% reduction** |
| Manual administrative steps per site deploy (BL-04) | Not measured | Not measured | n/a | Future work |
| Camera onboarding (operator steps; the manual runbook was not timed) | 16 steps ([BL-02 runbook](benchmarks/manual-baselines/BL-02-camera-onboarding.md)) | 1 API call; 50.5 s median, 10/10 onboarded on AWS (44.8 to 162.0 s; the slowest was the first trial after boot) | 1 step | **Met (10/10)** |
| Automated recovery time (failure injected until healthy; 30 device failures and 8 frozen services on AWS) | Not measured (no manual baseline, by decision) | Devices 95.0 s median (79.6 to 114.5 s); services 95.6 s median (92.7 to 109.4 s); the fix itself took about 5 s after the alert | Recovery without a human | Measured |
| Incidents resolved without a human (self-healing, 38 injected on AWS) | n/a | 38 of 38; 0 human interventions; 1 camera alert escalated to a person by design | All injected failures | **Met (38/38)** |
| Configuration drift detection (firewall disabled on purpose, 10 trials across 3 servers) | n/a | 6.2 s median, 16.8 s max detect; 9.6 s median to auto-fix | ≤ 30 s | **Met (10/10)** |
| Bad patch blast radius (deliberately broken package, canary-first rollout, 10 trials) | n/a | 1 of 3 servers in 10/10 trials; halted, rolled back and alerted in 10/10; fleet healthy after 10/10 | Canary only | **Met (10/10)** |
| Bad patch recovery (broken package installed until canary healthy again) | n/a | 58.0 s median (55.9 to 68.2 s): 39.0 s to detect, 19.5 s to roll back | n/a | Measured |
| Camera outage alerting (camera feed stopped on purpose on the AWS security host, 10 trials) | n/a | Alerted 10/10, 84.3 s median (71.0 to 99.8 s, including a deliberate 60 s confirmation window); cleared 10/10, 14.7 s median after recovery | n/a | Measured |
| Security event processing latency (p95, MQTT publish to stored, 10,000 events at 200/s, AWS, median of 3 runs) | 710.7 ms (SQLite out of the box) | 1.85 ms (after write-path tuning) | < 1 s | **Met; 99.7% reduction** |
| IoT device failure detection (100 devices, 30 injected failures on AWS: 10 crash, 10 power/network loss, 10 frozen sensor) | n/a | Detected 30/30: 1.0 s crash, 15.1 s power/network loss, 27.5 s frozen sensor (medians); alerted 30/30 after a deliberate 1-minute confirmation window; 0 false alerts in a 5-minute quiet period | n/a | Measured |
| Failed deployment recovery (auto-rollback; 5 broken and 5 good releases through GitHub Actions on AWS) | n/a | Broken release rolled back 5/5: live 3.5 s median (3.4 to 3.7 s); 50 s median for the whole pipeline run; 5/5 good releases deployed | ≤ 2 min | **Met (5/5)** |
| Consecutive successful automated server builds (BL-01, 10 runs) | n/a | 10 / 10 | 10 / 10 | **Met** |
| Unauthorized requests rejected (security test suite: 64 attack requests plus 5 allowed controls, AWS) | n/a | 100% (64 of 64); 5/5 controls passed; 60/60 refusals and 4/4 failed logins audited; audit chain intact | 100% | **Met** |
| Windows configuration compliance (10 controls) | n/a | 100% on all 10 BL-01 deployments; 3/3 servers compliant under DSC | 100% | **Met** |
| Security event delivery success (10,000 events plus 1,000 duplicates and 1,000 noise messages per run, 9 runs on AWS) | n/a | 100% (90,000 of 90,000 stored; 9,000 of 9,000 duplicates dropped) | ≥ 99.9% | **Met (9/9)** |

**Test workload:** 3 Windows Server 2022 Core VMs on AWS EC2 · 100 simulated IoT devices · 10,000 synthetic security events · virtual cameras streaming prerecorded footage.

### Skills Demonstrated

`Infrastructure as Code` · `CI/CD for infrastructure` · `Automated rollback` · `Windows fleet automation` · `Patch management` · `Configuration compliance & drift detection` · `Self-healing / auto-remediation` · `Observability & alerting` · `Event-driven integration (MQTT, REST)` · `API security (AuthN/AuthZ, audit logging)` · `Python production code` · `Benchmarking & SRE metrics` · `Internal tooling for non-engineers`

---

## Architecture

```mermaid
flowchart LR
    dev["Engineer<br/>git push"] --> gha["GitHub Actions<br/>lint, test, build,<br/>deploy, smoke test,<br/>auto-rollback"]
    gha -->|"OIDC role<br/>(no stored keys)"| host

    subgraph host["AWS VPC: one site"]
        direction LR

        subgraph docker["Security Stack (Linux EC2, Docker Compose)"]
            direction TB
            rtsp["MediaMTX<br/>virtual cameras<br/>(prerecorded footage)"] -->|RTSP| frigate["Frigate NVR"]
            frigate -->|events| mqtt[("Mosquitto<br/>MQTT broker")]
            iot["IoT Simulator<br/>100 devices<br/>heartbeat + LWT"] -->|telemetry| mqtt
            mqtt --> svc["Integration Service<br/>(Python / FastAPI)<br/>normalize, dedup,<br/>onboard, health,<br/>AuthN/Z, audit, retries"]
            svc -->|REST API| frigate
            svc --> db[("SQLite<br/>events, device registry,<br/>audit log")]
            portal["Operator Portal<br/>self-service onboarding"] --> svc
        end

        subgraph obs["Observability & Remediation"]
            direction TB
            prom["Prometheus"] --> am["Alertmanager"]
            am -->|webhook| rem["Remediation<br/>Engine"]
            prom --> graf["Grafana<br/>dashboards"]
        end

        subgraph fleet["Windows Fleet (EC2)"]
            direction TB
            vm1["Win Server 2022 Core<br/>VM 1 (canary)"]
            vm2["Win Server 2022 Core<br/>VM 2"]
            vm3["Win Server 2022 Core<br/>VM 3"]
        end

        svc -. metrics .-> prom
        frigate -. metrics .-> prom
        rem -->|"restart / power-cycle<br/>(allowlisted executor)"| docker
    end

    tf["Terraform<br/>VPC, instances,<br/>package source"] --> host
    ans["PowerShell DSC<br/>compliance, drift,<br/>Chocolatey patch rings"] --> fleet
    operator["Security Operator<br/>(non-engineer)"] --> portal
```

See [`docs/architecture.md`](docs/architecture.md) for component details, data flows, and the security model.

### Key Engineering Decisions

Each significant decision is recorded as an Architecture Decision Record (ADR) in [`docs/adr/`](docs/adr/), including the alternatives considered and the trade-offs accepted.

| ADR | Decision |
|---|---|
| [001](docs/adr/0001-aws-lab-environment.md) | AWS VPC as the lab site, torn down between sessions, instead of a local Hyper-V lab *(host RAM constraint)* |
| 002 | Frigate + MQTT as an open, API-driven stand-in for commercial VMS platforms (e.g., Genetec) |
| 003 | MQTT Last Will & Testament for device availability instead of custom polling |
| 004 | *(Future work)* Packer golden AMI; servers are currently built from the stock AMI and hardened at boot |
| 005 | *(Future work)* Ansible orchestration; PowerShell DSC is currently delivered through Systems Manager |
| [006](docs/adr/0006-canary-patch-rings.md) | Canary-first patch rings with automatic halt; private, fingerprint-checked package source |
| [007](docs/adr/0007-site-cost-model.md) | Site cost model: develop offline, build only to test, no NAT gateway |
| [008](docs/adr/0008-security-host-zero-inbound.md) | Security stack host with zero inbound ports; operators connect through Systems Manager port forwarding |

*(ADRs are added as each part of the project is built.)*

---

## Tech Stack

| Layer | Tools |
|---|---|
| Cloud & provisioning | AWS (VPC, EC2, IAM, OIDC, S3, Systems Manager), Terraform, Windows Server 2022 Core |
| Configuration & compliance | PowerShell DSC, Chocolatey |
| Security platform | Frigate NVR, Mosquitto MQTT, MediaMTX (virtual RTSP cameras) |
| Integration service | Python 3.12, FastAPI, paho-mqtt, SQLite, JWT + RBAC, pytest |
| CI/CD | GitHub Actions (OIDC to AWS), Docker Compose |
| Observability | Prometheus, Alertmanager, Grafana |
| Testing & benchmarks | pytest, load generator, failure-injection scripts |

## Repository Layout

```text
.
├── docs/
│   ├── architecture.md      # Component details, data flows, security model
│   └── adr/                 # Architecture Decision Records
├── infra/
│   ├── terraform/           # Site provisioning (network, Windows fleet, security host, package source) and the GitHub deploy role
│   └── windows/             # DSC baseline, drift watcher, Chocolatey bootstrap, test package
├── pipelines/
│   └── patch/               # Canary-first patch rollout (Chocolatey + Systems Manager)
├── stack/                   # Docker Compose: virtual cameras, Frigate, MQTT, Prometheus, Alertmanager, Grafana, deploy script
├── services/
│   ├── integration/         # Event + device integration service; operator portal in app/portal
│   ├── remediator/          # Alert-driven remediation playbook and the allowlisted executor
│   └── iot-simulator/       # 100 simulated IoT devices
├── tools/                   # Demo data, snapshot and screenshot helpers
├── benchmarks/              # Reproducible benchmark scripts + raw results
└── .github/workflows/       # CI and deploy pipelines
```

## Project Roadmap and Authorship

This project was built with an AI pair-programming assistant. To be transparent about what I wrote myself, each component is labeled:

- **Hand-written:** I designed and wrote it. Changes were reviewed through pull requests.
- **Paired:** the assistant scaffolded the structure; I wrote the core logic.
- **Generated:** boilerplate generated by the assistant, then reviewed and understood by me.

| Part | Scope | Authorship | Status |
|---|---|---|---|
| 0 | Foundations: repo, ADRs, prerequisites | Paired | Done |
| 1 | Manual baselines, measured by hand | Hand-written (methodology and measurements) | BL-01 done; BL-02 runbook written (steps counted, not timed); BL-03 skipped by decision (self-healing reported as absolute recovery time); BL-04 future work |
| 1b | BL-01 automation: Terraform server build, PowerShell hardening, Systems Manager verification, benchmark harness | Generated (AI-written from my runbook; I reviewed, debugged and benchmarked it) | Done |
| 2 | Observability: Prometheus, Alertmanager, Grafana | Paired (alert rules hand-written; base config and dashboard generated) | Done |
| 3 | Security platform: Frigate, MQTT, virtual cameras, Linux host on AWS with zero inbound ports | Generated (Docker Compose, service configs, host Terraform and test harness; reviewed and run by me) | Done |
| 4 | Integration service: event consumer, normalization, de-duplication | Hand-written (normalize and de-duplicate logic); Paired (MQTT listener, storage, API and tests generated) | Done and measured |
| 4 | Integration service: camera onboarding API, auth (JWT + RBAC), audit logging | Paired | Done and measured |
| 5 | IoT simulator and device availability (Last Will, keepalive, heartbeat) | Paired (device state rule hand-written; simulator and registry generated) | Done and measured |
| 6 | Windows fleet: Terraform site (VPC + 3 Windows servers) | Generated (reviewed and run by me) | Done |
| 6 | Windows fleet: Packer golden AMI | n/a | Future work |
| 6 | Windows fleet: PowerShell DSC baseline (10 controls) and drift watcher | Paired (controls hand-written with guidance; bootstrap and watcher generated) | Done |
| 7 | Windows patch pipeline: Chocolatey, private package source, canary rings, automatic halt | Paired (canary rollout logic hand-written; package source, packaging, helpers and bad-package test generated) | Done |
| 8 | Self-healing: remediation playbook, safety guard, allowlisted executor, failure-injection test | Generated (reviewed and run by me) | Done and measured |
| 9 | CI/CD: GitHub Actions tests, OIDC deploy, smoke test, automatic rollback | Generated (reviewed and run by me) | Done and measured |
| 10 | Operator portal with guided interactive demo | Generated (front end); Paired (API integration) | Done |
| 11 | Benchmark suite | Paired (methodology hand-written; timing harness generated) | Done |
| 11 | Full-site deploy from one pipeline run (BL-04) | n/a | Future work |

## Limitations & Honesty Notes

- This is a **lab environment** in a single AWS VPC, not a production deployment. A VPC stands in for one data center site; real sites would run the same design on an on-premises hypervisor or bare metal (see [ADR-001](docs/adr/0001-aws-lab-environment.md)). The environment is created from code at the start of each session and destroyed at the end.
- Instance sizes are small to keep costs low: burstable `t3.medium` for the Windows servers, and a fixed-performance `m7i.large` for the security host, chosen because the stack measured about 1.5 CPUs in constant use. Latency results are reported with the instance types used, so they can be reproduced.
- Physical cameras and IoT hardware are replaced by **virtual RTSP streams of prerecorded footage** and **simulated MQTT devices**. The Frigate integration itself is real, not mocked.
- Computer vision is intentionally out of scope, and Frigate's built-in detector is used as-is. This is a platform engineering project.

## Getting Started

**Run the security stack locally** (Docker Desktop):

```powershell
cd stack
copy .env.example .env      # then set the passwords and token key in .env
docker compose up -d --build
```

The portal is at http://localhost:8000/portal/ and Grafana at http://localhost:3000. To try the portal without running anything, open it in demo mode by adding `?demo` to the URL; it replays recorded data and starts a guided tour.

**Build the lab site on AWS** (costs money while running; destroy it after):

```powershell
terraform -chdir=infra/terraform/site init
terraform -chdir=infra/terraform/site apply
terraform -chdir=infra/terraform/site destroy
```

Each benchmark has a runner in [`benchmarks/automated/`](benchmarks/automated/) and a write-up in [`benchmarks/`](benchmarks/).
