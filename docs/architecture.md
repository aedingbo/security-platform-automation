# Architecture

This document describes the components of Site-in-a-Pipeline, how data moves between them, and the security model. Its decisions are recorded as ADRs in [`adr/`](adr/).

## Design Principles

1. **A site is code.** Everything needed to stand up a site, including VMs, the security stack, monitoring and device registrations, comes from version-controlled config. The goal is no manual steps in the deploy path; today the site is built with Terraform and the integration service is deployed by pipeline, while a single end-to-end site pipeline is future work.
2. **Anything done twice becomes code.** Recovery, patching, compliance and onboarding are automated rather than written up as runbooks.
3. **Observability first.** Every component exposes Prometheus metrics from day one. If it can't be measured, it can't be benchmarked or auto-remediated.
4. **Every change is reversible.** Integration service releases are versioned, smoke-tested and rolled back automatically on failure; Windows patches are rolled back at the canary.
5. **Measured, not claimed.** Every performance claim comes from a reproducible benchmark with raw results kept in the repo.

## Components

| Component | Role | Why this choice |
|---|---|---|
| **MediaMTX** | Serves prerecorded footage as RTSP streams (virtual cameras) | Lets a real NVR run without physical cameras |
| **Frigate** | Open-source network video recorder; produces camera events | Real REST API, MQTT event stream and Prometheus metrics; a stand-in for commercial VMS platforms |
| **Mosquitto** | MQTT broker for camera events and IoT telemetry | Lightweight, standard IoT protocol; supports ACLs and Last Will & Testament |
| **IoT Simulator** | 100 simulated devices publishing heartbeats and telemetry | Fleet-scale testing without hardware |
| **Integration Service** | Python/FastAPI: event normalization and de-duplication, camera onboarding, device registry, login (JWT) and role checks, hash-chained audit log | Single authenticated, auditable interface to the security platform |
| **SQLite** | Normalized events, device state changes, audit log | Durable state in one file with no database server to run; a primary key makes writes idempotent, a second layer of de-duplication. Postgres is the upgrade path if several service instances ever need to share one database |
| **Operator Portal** | Web UI served by the integration service: devices, events, self-healing log, onboarding form, audit log with in-browser chain check. A demo mode with a guided tour replays recorded data on GitHub Pages | Security staff see site health in plain language without touching config |
| **Prometheus / Alertmanager** | Metrics collection, alert rules and routing | De facto standard; alerts drive automated remediation |
| **Grafana** | One provisioned site overview dashboard | Visual evidence for operators and benchmarks |
| **Remediator** | Receives Alertmanager webhooks, picks a fix from a playbook, verifies it with a Prometheus query, records the result, escalates when unsafe or failing | Removes repeated manual on-call work |
| **Executor** | The only container with Docker socket access; restarts 4 allowlisted services, on a private internal network | Keeps the powerful permission small and separate from the API |
| **Windows Server 2022 Core VMs (x3)** | The Windows fleet under management | Server Core: smaller attack surface and footprint, matches production fleets |
| **AWS VPC** | Private network representing one site | Isolates each site; everything inside talks privately |
| **Linux EC2 instance** | Hosts the security stack and observability in Docker Compose | One host keeps the lab simple and cheap |
| **Terraform** | VPC, security groups, instances, private package bucket, GitHub deploy role | Repeatable provisioning of an entire site |
| **PowerShell DSC** | 10-control compliance baseline and a drift watcher, delivered through Systems Manager | DSC is the native Windows desired-state engine |
| **Chocolatey** | Canary-first patch rollout from a private package source | Standard Windows package manager; versions can be pinned and rolled back |
| **GitHub Actions** | CI on every push; deploy of the integration service through OIDC, with a smoke test and automatic rollback | Pipeline-driven deploys with no stored cloud credentials |

Not built (future work): a Packer golden image, Ansible orchestration, and a single pipeline run that deploys a whole site.

## Data Flows

### 1. Security event processing

```mermaid
sequenceDiagram
    participant Cam as Virtual Camera (RTSP)
    participant F as Frigate
    participant M as Mosquitto
    participant S as Integration Service
    participant DB as SQLite
    participant P as Prometheus

    Cam->>F: Video stream
    F->>M: Publish frigate/events (new / update / end)
    M->>S: Deliver event (QoS 1)
    S->>S: Normalize to common schema
    S->>DB: Upsert by event ID (de-duplication)
    S->>P: Record processing latency + counters
    Note over S,DB: Duplicate deliveries hit the same key,<br/>so each event is stored exactly once
```

### 2. Automated device onboarding

```mermaid
sequenceDiagram
    participant O as Operator (Portal)
    participant S as Integration Service
    participant F as Frigate REST API
    participant DB as SQLite

    O->>S: POST /cameras (token checked, operator or admin role)
    S->>S: Validate request, probe the stream
    S->>F: Add camera to the NVR config
    F-->>S: Config applied, NVR restarts
    S->>F: Wait until live, monitored and recording
    S->>DB: Write audit entry
    S-->>O: Camera onboarded
```

### 3. Device availability and self-healing

```mermaid
sequenceDiagram
    participant D as IoT Device
    participant M as Mosquitto
    participant S as Integration Service
    participant P as Prometheus
    participant A as Alertmanager
    participant R as Remediator
    participant X as Executor

    D->>M: Connect with Last Will "offline", heartbeat every 10 s
    D--xM: Crash, power loss or frozen
    M->>S: Last Will, keepalive timeout, or heartbeats stop
    S->>P: integration_device_up = 0
    P->>A: DeviceOffline fires after 1 minute
    A->>R: Webhook
    R->>R: Playbook and safety guard (cooldown, attempt limit)
    R->>X: Power-cycle device or restart allowlisted service
    R->>P: Verify the fix with a query, record the result
    Note over R: Camera tampering, mass outages and full disks<br/>are escalated to a human, never auto-fixed
```

### 4. Windows compliance and drift

```mermaid
flowchart LR
    git["Baseline in Git<br/>(DSC config)"] --> ssm["Systems Manager"]
    ssm --> vm["Windows VMs"]
    vm --> watcher["Drift watcher<br/>(scheduled task)"]
    watcher -->|"Test-DscConfiguration every 10 s"| drift{"Drift?"}
    drift -->|yes| fix["Log it and re-apply<br/>the baseline"]
    drift -->|no| ok["Compliant"]
```

## Security Model

| Control | Implementation |
|---|---|
| **Authentication** | Short-lived signed JWT bearer tokens for users and the portal |
| **Authorization** | Role-based access control that denies by default: `viewer`, `operator`, `admin` |
| **Audit logging** | Logins, onboarding and every refused request are recorded with user, role, action, target, result and client, in a hash chain so editing or deleting an entry is detectable |
| **Least privilege for self-healing** | Only the executor container can reach the Docker socket; it accepts restarts for 4 named services and sits on an internal network the API cannot reach |
| **Network exposure** | The security host has zero inbound ports; operators connect through Systems Manager port forwarding ([ADR-008](adr/0008-security-host-zero-inbound.md)). The Windows servers allow RDP only from the operator's IP address. Nothing is open to 0.0.0.0/0 |
| **Cloud credentials** | GitHub Actions assumes an AWS IAM role through OIDC, limited to the `lab-site` environment, so no long-lived access keys exist |
| **Portal** | Strict Content Security Policy (same-origin scripts only) and text-only rendering of data |
| **Cost guardrail** | The whole site is destroyed with `terraform destroy` after each session |
| **Secrets** | Kept out of Git in a git-ignored `stack/.env`, or generated on the host at boot |
| **Verification** | An automated security test suite checks that every unauthorized request is rejected |
| **Known lab gap** | MQTT allows anonymous clients. The broker has no published port and is reachable only on the private Docker network; per-client credentials and topic ACLs are future work |

## Lab Environment & Constraints

- **Cloud:** AWS, single region, single VPC representing one site. See [ADR-001](adr/0001-aws-lab-environment.md).
- **Windows fleet:** 3 × Windows Server 2022 Core on `t3.medium` (2 vCPU, 4 GB).
- **Security stack host:** 1 × Linux `m7i.large` (2 vCPU, 8 GB) running Docker Compose.
- **Lifecycle:** the site is created with `terraform apply` at the start of a session and removed with `terraform destroy` at the end, so cost accrues only while working.
- **Workstation:** a Windows 11 laptop runs the editor, the Terraform and AWS CLIs, Docker Desktop for local testing, and a browser.
