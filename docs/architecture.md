# Architecture

This document describes the components of Site-in-a-Pipeline, how data moves between them, and the security model. Its decisions are recorded as ADRs in [`adr/`](adr/).

## Design Principles

1. **A site is code.** Everything needed to stand up a site, including VMs, the security stack, monitoring and device registrations, comes from version-controlled config. There are no manual steps in the deploy path.
2. **Anything done twice becomes code.** Recovery, patching, compliance and onboarding are automated rather than written up as runbooks.
3. **Observability first.** Every component exposes Prometheus metrics from day one. If it can't be measured, it can't be benchmarked or auto-remediated.
4. **Every change is reversible.** Deployments are versioned, smoke-tested and rolled back automatically on failure.
5. **Measured, not claimed.** Every performance claim comes from a reproducible benchmark with raw results kept in the repo.

## Components

| Component | Role | Why this choice |
|---|---|---|
| **MediaMTX** | Serves prerecorded footage as RTSP streams (virtual cameras) | Lets a real NVR run without physical cameras |
| **Frigate** | Open-source network video recorder; produces camera events | Real REST API, MQTT event stream and Prometheus metrics; a stand-in for commercial VMS platforms |
| **Mosquitto** | MQTT broker for camera events and IoT telemetry | Lightweight, standard IoT protocol; supports ACLs and Last Will & Testament |
| **IoT Simulator** | 100 simulated devices publishing heartbeats and telemetry | Fleet-scale testing without hardware |
| **Integration Service** | Python/FastAPI: event normalization, de-duplication, device onboarding, health tracking, AuthN/Z, audit log, retries | Single authenticated, auditable interface to the security platform |
| **Postgres** | Device registry, normalized events, audit log | Durable state; supports idempotent writes for de-duplication |
| **Operator Portal** | Self-service web UI for security staff | Non-engineers onboard devices and check health without touching config |
| **Prometheus / Alertmanager** | Metrics collection and alert routing | De facto standard; alerts drive automated remediation |
| **Grafana** | Dashboards | Visual evidence for operators and benchmarks |
| **Remediation Engine** | Receives Alertmanager webhooks and runs a fix | Removes repeated manual on-call work |
| **Windows Server 2022 Core VMs (×3)** | The Windows fleet under management | Server Core: smaller attack surface and footprint, matches production fleets |
| **Packer / Terraform** | Golden image build and VM provisioning | Repeatable, fast provisioning |
| **Ansible + PowerShell DSC** | Compliance baseline, drift detection, patch rings | Ansible orchestrates; DSC is the native Windows desired-state engine |
| **GitHub Actions** | CI/CD with a self-hosted runner on the lab host | Pipeline-driven deploys with tests and rollback |

## Data Flows

### 1. Security event processing

```mermaid
sequenceDiagram
    participant Cam as Virtual Camera (RTSP)
    participant F as Frigate
    participant M as Mosquitto
    participant S as Integration Service
    participant DB as Postgres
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
    participant DB as Postgres

    O->>S: POST /devices (authenticated, RBAC checked)
    S->>DB: Register device, write audit entry
    S->>F: Add camera config (retry with backoff on failure)
    F-->>S: Config applied
    S->>F: Verify camera is streaming
    S-->>O: Device online
```

### 3. Device availability and self-healing

```mermaid
sequenceDiagram
    participant D as IoT Device
    participant M as Mosquitto
    participant S as Integration Service
    participant P as Prometheus
    participant A as Alertmanager
    participant R as Remediation Engine

    D->>M: Connect with Last Will "offline"
    D--xM: Connection lost
    M->>S: Broker publishes Last Will "offline"
    S->>P: device_up = 0
    P->>A: Alert fires
    A->>R: Webhook
    R->>R: Run matching remediation (restart / reconfigure)
    R->>P: Record remediation outcome + MTTR
```

### 4. Windows compliance and drift

```mermaid
flowchart LR
    git["Baseline in Git<br/>(DSC config)"] --> ans["Ansible"]
    ans -->|WinRM| vm["Windows VMs"]
    vm --> lcm["DSC Local<br/>Configuration Manager"]
    lcm -->|"test every ~15 s"| drift{"Drift?"}
    drift -->|yes| alert["Metric + alert"] --> fix["Auto-correct"]
    drift -->|no| ok["Compliant"]
```

## Security Model

| Control | Implementation |
|---|---|
| **Authentication** | JWT bearer tokens for users and portal; separate service credentials per component |
| **Authorization** | Role-based access control: `viewer`, `operator`, `admin` |
| **MQTT security** | Per-client usernames/passwords and topic ACLs; anonymous access disabled |
| **Audit logging** | Every state-changing API call is recorded with actor, action, target, timestamp and outcome |
| **Network exposure** | Only the portal and read-only Grafana are reachable outside the host; Frigate, MQTT and Postgres stay internal |
| **Secrets** | Kept out of Git; injected through environment and GitHub Actions secrets |
| **Verification** | An automated security test suite checks that every unauthorized request is rejected |

## Lab Environment & Constraints

- **Host:** single Windows 11 Pro laptop, Intel i7-1355U (10 cores), 15.5 GB RAM, Hyper-V + WSL2.
- **Memory budget:** 3 × Server Core VMs (~2 GB each, dynamic) plus the WSL2/Docker stack capped at ~4 GB.
- **Benchmark isolation:** fleet benchmarks and security-stack benchmarks run in separate phases to avoid resource contention.
