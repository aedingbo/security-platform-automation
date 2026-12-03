# ADR-001: AWS VPC as the lab site

- **Status:** Accepted
- **Date:** 2026-12-02

## Context

The platform needs a realistic "site" to deploy into: a fleet of three Windows Server VMs plus a Linux host for the security stack (Frigate, MQTT, integration service, Prometheus, Grafana).

Real data center security systems usually run on-premises, on a hypervisor at each site, because cameras and door controllers are physically in the building and must keep working if the internet connection drops.

The first plan was a local Hyper-V lab on the development laptop. Measurements on the laptop showed:

- 15.5 GB total RAM, with typically 0.3 to 3.3 GB free during normal use.
- Three Windows Server VMs need at least 6 GB, and the container stack needs about 4 GB more.

The local lab could only run with all other applications closed, and resource contention would distort benchmark results (for example, a slow VM inflates the manual provisioning baseline).

## Decision

Run the lab in **AWS**. One **VPC represents one site**:

- 3 × Windows Server 2022 Core EC2 instances (`t3.medium`)
- 1 × Linux EC2 instance (`t3.large`) running the security stack with Docker Compose
- Everything is created with Terraform at the start of a session and destroyed at the end.

## Alternatives Considered

| Option | Why not chosen |
|---|---|
| **Local Hyper-V** | Free and closest to on-premises reality, but the laptop does not have enough RAM for the full fleet. It would also distort benchmarks |
| **Hybrid** (Windows VMs in AWS, stack on the laptop) | Prometheus on the laptop would need a VPN into AWS to scrape the VMs. More moving parts for little saving |
| **Azure** | Technically equivalent. AWS was chosen because its Terraform provider and Packer builder are the most widely used and documented, which makes the build faster |

## Consequences

**Positive**

- No local resource limits; benchmarks are not distorted by the workstation.
- Tearing the site down and rebuilding it each session exercises the provisioning pipeline constantly, which is the core claim of the project: standing up a site is a pipeline run.
- Adds cloud security practices: OIDC from GitHub Actions (no stored keys), least-privilege IAM, security groups restricted to the operator's IP address.

**Negative**

- Costs money: about $0.26/hour while running, plus small storage costs. Mitigated by a budget alarm and destroying the site after each session.
- Less like on-premises reality. Mitigated by keeping the design hypervisor-agnostic: the golden image, configuration management and patch pipeline are the same on VMware, Hyper-V or bare metal. Only the Terraform provider changes.
- Burstable `t3` instances can be throttled under sustained CPU load. Benchmark reports record the instance types used.

## Known Deviations from Best Practice

- **Workloads run in the AWS Organizations management account.** AWS recommends keeping the management account free of workloads and running them in member accounts. For a single-person lab, a second account adds login and billing complexity without a security benefit. In production, each environment (or site) would get its own member account, with guardrails applied through service control policies.
- **Region:** all resources live in `us-east-2` (Ohio), the same region as IAM Identity Center.
