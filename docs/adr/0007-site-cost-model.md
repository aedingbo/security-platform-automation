# ADR-007: Site cost model: build to test, not to develop

- **Status:** Accepted
- **Date:** 2026-12-04

## Context

The full lab site (`infra/terraform/site/`) is a VPC with three Windows Server 2022 Core servers (`t3.medium`). AWS bills these by the hour whether or not anything is happening on them, and AWS has no hard spending cap; a budget only sends alerts.

Estimated running cost, from AWS on-demand pricing in `us-east-2`:

| Item | Approximate cost |
|---|---|
| 3 × Windows `t3.medium` (compute + Windows license) | about $0.18/hour |
| 3 × public IPv4 address | about $0.015/hour |
| 3 × 30 GB gp3 disk | about $0.01/hour |
| **Total** | **about $0.20/hour (about $150/month if left running)** |

Most of the project's work (writing Terraform, PowerShell DSC configurations, pipelines) does not need running servers. `terraform validate` and `terraform plan` check the code for free without building anything.

## Decision

1. **Develop offline, build only to test.** Code is written and checked with `validate` and `plan` first. The site is built only when there is something ready to test on it (for example, a finished DSC configuration), then destroyed in the same session.
2. **No NAT gateway.** Servers sit in a public subnet with public IPs; the security group allows inbound RDP only from the operator's single IPv4 address, and servers may talk to each other. Outbound traffic is allowed for updates and Systems Manager.
3. **Guardrails stay on.** Every server schedules its own shutdown after 4 hours, and `instance_initiated_shutdown_behavior = "terminate"` turns that shutdown into deletion, so a forgotten server removes itself. A $25 monthly budget alert is the backstop.

## Alternatives Considered

| Option | Why not chosen |
|---|---|
| **Keep the site running while developing** | Pays about $0.20/hour for idle servers. Over a multi-day build this adds up with no benefit |
| **Private subnet + NAT gateway** (the usual production pattern) | A NAT gateway costs about $33/month even when idle, plus data charges. For a lab that runs a few hours at a time, the security group already limits inbound access to one IP address |
| **Stop instances instead of destroying them** | Stopped instances still pay for disks and public IPs, and rebuilding from code each time is the point of the project |

## Consequences

**Positive**

- Spend scales with testing time, not calendar time.
- Every test session starts from a fresh build, so the provisioning code is exercised constantly.

**Negative**

- Each test session waits a few minutes for the site to build. Acceptable: the BL-01 build takes about 2.4 minutes per server.
- Servers have public IP addresses, which a production site would avoid.

## Known Deviations from Best Practice

- **Public subnet instead of private subnet + NAT gateway.** In production, servers would sit in private subnets with no public IPs, and operators would connect through Systems Manager Session Manager or a bastion. Here the deviation is limited by a security group that allows inbound RDP from one IPv4 address only.
