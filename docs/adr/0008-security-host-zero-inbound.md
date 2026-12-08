# ADR-008: Security stack host with zero inbound ports

- **Status:** Accepted
- **Date:** 2026-12-07

## Context

Each site runs a Linux host for the physical security stack: virtual cameras, Frigate (video recording and person detection), an MQTT broker for security events, and monitoring (Prometheus, Alertmanager, Grafana).

This host holds camera footage and the alerting for the whole site. If an attacker reached it, they could watch the cameras, delete recordings, or silence alerts. Its web interfaces are a particular risk:

- Frigate's port 5000 has **no login** by design. It is meant for trusted local use only.
- Grafana, Prometheus and Alertmanager would each be another login page or API exposed to the internet.

Operators still need to reach Grafana and Frigate to watch the site and investigate alerts.

## Decision

1. **Zero inbound firewall rules.** The host's security group allows no inbound traffic at all, not even SSH or traffic from the operator's IP address. Outbound is allowed for packages, container images and AWS Systems Manager.
2. **Operator access through AWS Systems Manager port forwarding.** The operator signs in to AWS (single sign-on with MFA), and Systems Manager opens a private, encrypted tunnel to one port on the host. `http://localhost:3000` on the operator's laptop then reaches Grafana on the host. Every session is logged by AWS.
3. **Web interfaces bind to 127.0.0.1 only**, inside the host as well. Even another server in the same network cannot reach them. This is a second layer if the firewall is ever misconfigured.
4. **No SSH key.** Administration goes through Systems Manager too, so there is no key to leak or rotate.
5. **The whole stack is one Docker Compose file**, identical on the laptop and on the host, copied in at first boot by cloud-init. The Grafana admin password is generated on the host at first boot and never stored in code.
6. **Instance size chosen from measurement:** m7i.large (2 vCPUs, 8 GB, fixed performance). The stack measured about 1.5 CPUs in constant use. A burstable t3.large would pay surplus CPU charges all the time, which costs more than a fixed-performance size.

## Alternatives Considered

| Option | Why not chosen |
|---|---|
| **Open ports 3000 and 5000 to the operator's IP address** | Simple, but home IP addresses change, and Frigate's port has no login. One firewall mistake exposes live camera feeds. |
| **SSH with a key, then SSH tunnels** | Works, but adds an inbound port and a private key to protect, rotate and revoke. Systems Manager gives the same tunnel with AWS sign-in, MFA and logging. |
| **A VPN into the site** | The usual answer for a real site, but it is a separate service to run and pay for. Port forwarding meets the lab's needs at no cost. |
| **A public load balancer with a login page** | Adds cost and a public attack surface for a few operators. |

## Consequences

**Positive**

- Nothing on the host is reachable from the internet. There is no port to scan and no login page to attack.
- Every operator session goes through AWS sign-in and is recorded.
- The same Compose file runs on the laptop and in AWS, so what is tested locally is what runs on the site.

**Negative**

- Operators need the AWS CLI and the Session Manager plugin installed, and an AWS sign-in. That is fine for engineers, but too much for non-technical staff. The operator portal (planned) addresses this.
- One tunnel reaches one port, so viewing Grafana and Frigate together needs two tunnels.
- The host depends on Systems Manager being reachable for any access at all. If the agent stops, the host can only be replaced, not repaired. That is acceptable because it is rebuilt from code in minutes.

## Known Deviations from Best Practice

- **Public subnet with a public IP for outbound traffic.** The host has a public IP only so it can download packages and images without a NAT gateway (about $33 a month, see ADR-007). Inbound traffic is still blocked by the security group. A production site would use a private subnet with NAT, or VPC endpoints.
- **MQTT accepts anonymous clients inside the stack.** The broker is not published outside Docker's internal network. Authentication for devices is added with the integration service.
- **Recordings are kept for 6 hours** to keep disk use small (measured at about 1 GB per hour for two cameras). A real site's retention would follow its policy, often 30 days or more.
