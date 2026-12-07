# ADR-006: Canary-first patch rings with automatic halt

- **Status:** Accepted
- **Date:** 2026-12-07

## Context

Each site runs Windows servers that the physical security platform depends on: a domain controller (sign-ins), a video management server, and a management server. Software on them must be patched regularly. Two common approaches both carry risk:

- **Patching by hand** (logging in to each server) is slow, inconsistent, and does not scale to many sites.
- **Patching everything at once** is fast, but one bad update breaks every server at the same moment. For a security platform, that can mean cameras and door controllers going dark across every site.

The most dangerous bad patch is one that **installs successfully and then breaks the software**. An install exit code alone will not catch it.

There is also a supply-chain risk: a server that installs packages from the public internet by name can be handed something nobody approved.

## Decision

1. **Chocolatey** installs exact package versions from the command line, so every server gets the same, repeatable result.
2. **Private package source.** Packages live in a site S3 bucket (no public access, HTTPS only, versioned). The public Chocolatey source is removed from every server at first boot, so servers can only install what the pipeline hands them.
3. **Least privilege for downloads.** Servers have **no** S3 permissions. For each install, the pipeline gives the server a presigned link to one package that expires after 15 minutes.
4. **Integrity check.** The pipeline records each package's SHA-256 fingerprint when it is built. The server refuses to install a download whose fingerprint does not match.
5. **Rings, ordered by risk**, defined in `pipelines/patch/rings.json` (data, not code):
   - canary: `SITE01-MGMT01` (lowest risk)
   - ring1: `SITE01-VMS01` (video)
   - ring2: `SITE01-DC01` (domain controller, most critical, last)
6. **Health check after every server, not just "did it install":** the expected version is installed, the application is alive on that version (heartbeat newer than 15 seconds, waiting up to 30 seconds), and the DSC security baseline is still compliant.
7. **Automatic halt.** On a failed health check, the rollout reinstalls the previous version, confirms the rollback is healthy, raises an alert, and stops. Later rings never receive the bad version.
8. **Orchestration through AWS Systems Manager**, so no inbound ports are opened for patching.

## Alternatives Considered

| Option | Why not chosen |
|---|---|
| **WSUS** (Windows Server Update Services) | Handles Microsoft updates only, not third-party or in-house software, and needs its own server. Chocolatey covers any package. |
| **Microsoft Intune** | Built for user devices and needs Entra ID licensing. Site servers here are not enrolled devices. |
| **Public Chocolatey community source** | Anyone can publish there. Removing it is the supply-chain control. |
| **Give servers read access to the bucket** | Every server could read every package at any time. Presigned links limit each server to one file for 15 minutes. |
| **Patch all servers at once** | Fastest, but the blast radius of a bad patch is the whole fleet. |
| **Trust the install exit code** | Misses the worst case: a package that installs cleanly and then fails at runtime. The bad-package test uses exactly this case. |

## Consequences

**Positive**

- A bad patch reaches one server (the canary), is rolled back automatically, and a human is alerted.
- Ring order and membership change by editing `rings.json`, with no code change.
- Only approved, fingerprint-checked packages reach servers.

**Negative**

- Rollouts are slower than patching everything at once: each server waits for its health check before the next one starts.
- The health check waits up to 30 seconds for a heartbeat. Shorter waits detect failures faster but risk false alarms from slow starts. This is a tunable trade-off.
- A patch that breaks something the health check does not look at would get through. Health checks must grow with the software.

## Known Deviations from Best Practice

- **One server per ring.** A real fleet would use larger rings (for example: a few test machines, then 10% of sites, then the rest). The code handles any number of servers per ring; only `rings.json` changes.
- **The test package is a stand-in** (`siteagent`, a heartbeat agent) rather than real site software. Version 1.2.0 is broken on purpose for the bad-package test.
- **Alerts go to a log file and the console** for now. Routing them to the alerting stack comes with the observability phase.
