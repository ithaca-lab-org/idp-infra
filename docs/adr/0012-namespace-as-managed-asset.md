# 0012. A namespace is a managed asset: change request, approvals, CMDB and a directory group

- Status: DRAFT, proposed (nothing built). The owner answered the 16 original questions on 2026-11-29; three points are still open (see "Still open"). Work starts after ADR 0013 (observability) phases 1 to 3.
- Date: 2026-11-29
- Supersedes the plan for Order #02 `NamespaceAccess` (an email list in a CR); see "Alternatives considered". Change-gated delivery (a production push that waits for two leads) is a separate decision: ADR 0014 (not written).

## Context

Today a namespace order creates a `TeamNamespace` at once. Namespace access is two unrelated things:

- **Portal pages** (Secrets, Workloads, Resources, Pipelines) authorize by business-unit group: anyone in the BU group of the namespace's order passes `AuthorizeNamespace`.
- **Kubernetes RBAC** gives the `admin` ClusterRole only to `spec.owner` (one email, today the requester).

The owner wants a namespace handled like a physical server in an enterprise: requested, approved, recorded in a CMDB, audited, with its own directory group whose membership changes follow the same approvals. The platform should be usable in production by whoever reads it, with a documented way to swap the CMDB (iTop to ServiceNow) and the directory (lldap to Active Directory).

Already in place: Keycloak realm `ithaca` federating the lldap user store, seeded groups and fixture users `user01` to `user07` (idp-gitops `workloads/identity/lldap-seed.yaml`), the portal reading `groups` from the token, a notifier fed by Pub/Sub order events, and the separate-service pattern for privileged writes (ADR 0010 `idp-broker`). Not in place: any change request model, a CMDB (iTop is named in the design but nothing in the repos deploys it), a manager or approver per user, any portal write access to the directory, a self-service group page.

## Decision (proposed, with the owner's answers)

### Flow

1. A user requests a namespace. The cloud field defaults to `gcp`; `aws` and `azu` are shown as disabled ("coming soon") and the server rejects them.
2. A namespace order is created and tracked in the portal: `order_number`, `namespace_name`, `requested_by`, `requested_at`, `status`, `change_request`. Statuses: `PENDING_APPROVALS`, `PROVISIONING`, `COMPLETED`, plus `REJECTED`, `CANCELLED`, `EXPIRED` (no decision in 7 days, one reminder at day 3) and `FAILED` (retried with the same change). Each is audited.
3. A Change is created **in iTop** and needs two approvals: the requester's manager and the business unit's designated approver. The order is blocked if the requester has no manager or has more than one (see Directory), or if the same person would approve twice.
4. iTop sends the confirmation email (name, order number with a link to the portal status page, change number with a link to the Change).
5. When the Change is approved the group `cldgrp-gcp-nmspc-access-<namespace_name>` is created in the directory, with a description explaining each segment (`cldgrp` = cloud group, `gcp|aws|azu` = cloud provider, `nmspc` = namespace, `access` = purpose of the group). In the **same step** the requester's manager is made the group's and the namespace's **owner**, and the requesting engineer is added as the **first member**. Status is `PROVISIONING` while the group and the `TeamNamespace` are created, then `COMPLETED`.
6. An email confirms the group name and links to the group self-service page.
7. In the self-service page a member looks up the group and other users (by username, display name or LDAP name) and requests that a user be added. This creates a new Change in iTop. Approvals: **the added user's manager and the namespace owner** (ideally the same person). When the Change is approved, the platform adds the user to the group automatically (see "Group service"). The namespace/group owner and the BU approver have change approval rights on their own namespace's changes.

The requester is a **member**, not the owner: `spec.owner` (and the RBAC `admin` binding) follows the manager.

### Design points

- **Authorization comes from the token's groups.** The portal authorizes a namespace action when the token's groups contain that namespace's group, replacing the BU-group check. No member list in a CR and no second membership system. Keycloak federates the directory (User Federation with an LDAP or Active Directory provider and a group mapper; a Group Membership mapper puts groups in the token), so swapping lldap for Active Directory is a federation configuration change and the portal does not change. A new member sees access after the next login or token refresh; short sessions (15 minutes with refresh) bound the revocation delay.
- **iTop is the system of record for changes and approvals.** Approvers act in the iTop UI. Two distinct approvers need the iTop Approval extension (the owner reports it is free in the community edition; the installed version and extension have not been verified by the agent). Segregation of duties, expiry, reminders and the change audit trail belong to iTop. The portal and operators read the state and never approve.
- **A CMDB with real CIs.** The namespace CI carries owner, BU, size, cost center, group, change numbers, created and changed dates and state. One CMDB event per Change; history is kept after the namespace is deleted. The CI is marked retired when the namespace is torn down.
- **Adapter interfaces, decoupled so an agent can rewrite one side.** `ChangeSystem` (create change, read state and approvers, link CI, add event) with an iTop implementation; `DirectoryProvider` (create group, add and remove member, read members, search users, `GetManager(user)`) with an lldap implementation; `MailSink`. No other code calls iTop or lldap. Each implementation sits in its own package with a contract test suite that any replacement must pass.
- **Directory.**
  - **Manager** is expressed in lldap as a per-manager group `mgr-<username>` whose members are the manager's reports (lldap has no `manager` attribute). `GetManager(user)` finds the single `mgr-*` group the user is in; none or several blocks the order. Active Directory's implementation reads the `manager` attribute.
  - **BU approver** is a directory group per BU.
  - Both are therefore data in the directory and portable to Active Directory or another provider.
- **Group service.** A small separate service (pattern of `idp-broker`), the only holder of the directory write credential. It acts only on an **approved Change**, and it enforces this itself: it takes a change number, reads the Change from iTop, checks it is approved by the required distinct approvers, checks the change describes exactly this action (this group, this user, add or remove), executes it once (replay does nothing) and audits it. It also exposes read-only search (username, display name, LDAP name; no passwords or full attributes). Production deployments that will not automate directory writes can switch it to a manual-task mode: it opens a task for the directory team and closes the change when it sees the user in the group.
- **Operators create, read and wait; they never approve.** The iTop account used by the platform has no approver profile. A production push by an operator (ADR 0014) runs only after two humans approved, and the operator verifies the approval itself, bound to the exact change content, with an expiry and single use.
- **Mail.** iTop sends the emails. With a demo flag on, iTop's SMTP points at a capture service in the cluster; a relay posts each message to an authenticated portal ingest endpoint and the portal stores it per user and shows it in an inbox (a user sees only their own mail). With the flag off, the same path points at a real SMTP service. The notifier uses the same sink.
- **Demo users.** Real Keycloak logins for fixture users (requester, a manager with a `mgr-<user>` group, BU approver); no "act as another user" switch.
- **Read access.** Any member of a namespace can read that namespace's audit and CMDB records; non-members get 404.
- **Kubernetes access stays portal-only for now.** The cluster authenticates admins with Google identity, not Keycloak.
- **Persistence.** Orders live in MongoDB in the cluster; demo history is re-seeded on each `make up` (a small fixed set: changes, approvals, emails). iTop persists across rebuilds, so demo records are tagged and seeding is idempotent, and CIs of torn-down namespaces are marked retired.
- **Spinnaker:** the namespace group is the group that ADR 0011 "Option 1" wanted for Fiat.

### Swapping platforms and enterprise integration (to be written as a guide under `docs/`)

The guide "Running this in an enterprise" is part of the deliverable. It is written for a platform team that already has Active Directory, ServiceNow, its own GCP organization and AWS accounts. Product details below are from general knowledge and must be checked against the customer's versions before the guide is published.

**Rules that make a swap possible (apply to all new code of this ADR).**

- Every external call (iTop or ServiceNow, lldap or Active Directory, mail, later cloud resources) sits behind an interface in its own package. The provider is selected by configuration, never by editing portal code.
- Adapters that hold a privileged credential run as separate services with their own identity and a small, stable API (the pattern of `idp-broker` and the group service), so an enterprise can write one in any language.
- Each interface has a contract test suite. A replacement adapter is accepted when the suite passes. The guide includes a checklist an agent can follow to rewrite one adapter.
- No hard-coded project ID, domain, tailnet name or hostname in new Terraform, YAML or Go.

**Interfaces and what each replacement must provide.**

| Interface | Demo implementation | Enterprise replacement | Must preserve |
|---|---|---|---|
| `ChangeSystem` | iTop (REST, Approval extension) | ServiceNow: Change Request table API with OAuth, approval groups, change state mapping, CI records against the CMDB class model | Create and read a change, read its state and distinct approvers, link a CI, add an event. The platform account may create and read but never approve. Polling, not webhooks (private cluster). |
| `DirectoryProvider` | lldap (GraphQL), `mgr-<username>` groups | Active Directory: LDAP search, group create and member add under a service account limited to one OU, the `manager` attribute for `GetManager`, optional manual-task mode | Create group, add and remove member, read members, search users, `GetManager`, BU approver group lookup |
| `MailSink` | iTop SMTP to a capture service, relay to the portal inbox | The enterprise SMTP relay or ServiceNow notifications | Per-user inbox only when the demo flag is on |
| Identity provider | Keycloak federating lldap | Keycloak federating AD (LDAP vendor `ad`, group mapper), or Keycloak brokering to Entra ID, ADFS or Okta (OIDC or SAML), or the enterprise IdP directly as the portal's OIDC issuer | A `groups` claim in the token that contains the namespace group; the claim name and format are configurable |

**Points that break a naive swap.**

- *Active Directory:* nested groups (use a chain-matching query or flatten), group-claim overage in Entra ID (a token over the limit carries a link instead of the list, so groups must be fetched), group-name length and character limits, the write account scoped to an OU, and replication delay between domain controllers.
- *ServiceNow:* the change state model and approval records differ from iTop, so the adapter maps states and must prove "two distinct approvers" itself if the instance does not enforce it; use a service account with create and read roles only; standard (pre-approved) changes for dev and normal changes for production; the platform's egress must reach the instance (VPN, private connectivity or an allow-listed address); alerts can map to ServiceNow incidents or events when Alertmanager is added (ADR 0013).
- *Token and session:* the revocation delay is the token lifetime plus the identity provider's sync interval; the guide states the value the customer must set.

**Enterprise environment mapping.**

| Area | Demo | Enterprise |
|---|---|---|
| Cloud org and accounts | One GCP project | Platform in a landing-zone folder and project; Shared VPC; org policy exceptions listed in the guide; customer-managed keys; VPC Service Controls may block cross-project calls; their own Terraform pipeline and state backend replace `bootstrap/` |
| AWS and other clouds | Not provisioned (`aws` and `azu` are disabled in the portal) | A cloud-resource provider per cloud behind the broker interface (for example GCS and S3), and workload identity per cloud (GKE Workload Identity, EKS Pod Identity or OIDC federation); the `cldgrp-<cloud>-...` group name already carries the cloud |
| Clusters | One zonal GKE cluster | A management cluster (portal, operators, Argo CD) plus workload clusters per environment, BU or cloud, registered with the management cluster; `TeamNamespace` gets a `cluster` field; one Spinnaker account per cluster (spike 3 of ADR 0011); a pull model (an agent per cluster) is preferred over the hub holding every cluster's credentials |
| Network and access | Tailscale for admin UIs, one public load balancer | Their VPN or zero-trust gateway, internal ingress, their DNS, internal PKI instead of Let's Encrypt, an egress proxy, an image mirror |
| Secrets | Vault (KMS unseal) plus Secret Manager | External Secrets against their vault or CyberArk; note Vault's license is BUSL and some enterprises prefer the OpenBao fork |
| Source and delivery | GitHub, Spinnaker | GitHub Enterprise or GitLab; Spinnaker replaced by their delivery system behind a delivery interface if required |
| Data services | In-cluster Postgres, Mongo, lldap | Managed databases (Cloud SQL, RDS, Atlas), HA Keycloak and Vault, tested backups and restores |
| Logging and observability | Cloud Logging, Prometheus and Grafana (ADR 0013) | Their SIEM and monitoring through OTel or remote write |

**Adoption path (for the guide).** Assess systems and compliance needs; mirror and re-sign images into their registry; create the landing zone and clusters through their pipeline; implement the adapters against the contract tests, read-only first, writes later; pilot one BU on a non-production cluster; harden (HA, backups, DR drill, penetration test, runbooks, SLOs); then roll out BU by BU and migrate existing namespaces.

**Honest scope statement for the guide.** The platform is a reference architecture and a working demo. Production adoption normally takes the pattern and selected parts (the adapters, the approval-gated provisioning flow), not the whole stack. The guide must say which parts are production-grade and which are demo-grade.

**Cheap ways to prove an adapter without the customer.** ServiceNow: a free Developer Program personal instance. Active Directory: a Samba AD domain controller in a container, or a free Entra tenant. AWS: a free-tier account is enough to prove an S3 provider without running EKS.

## Still open

1. **Where iTop runs.** The owner reports an existing iTop behind Tailscale with a persistent default admin user; the hiring manager is to bring their own Tailscale account and GCP project. These do not fit unless iTop is **deployed by this repo** (a small VM or container with a persistent disk in the persistent stack, reachable only over Tailscale, install done unattended, admin password generated into Secret Manager) or the existing instance is shared into their tailnet. Needs a decision.
2. **iTop version and extension.** The owner states the community Approval extension is free. The installed version and extension on the instance, and that the two-approver rule works in it, are unverified.
3. **Approver sets.** Confirm: namespace creation needs the requester's manager and the BU approver; a member add needs the added user's manager and the namespace owner (not the BU). The owner's last answer said "manager and/or owner ... and the BU".

Other sub-points not decided yet: how the directory team (or an `lldap` admin login) plays the manual role in the demo if manual-task mode is shown; the group-name length limit in lldap and Keycloak (the prefix is 24 characters, so a 63-character namespace gives 87) and the matching cap on new namespace names; how an owner change is handled when a manager leaves (its own change); whether the Approval extension supports expiry and reminders as needed.

## Consequences

- A namespace needs two approvals before anything exists, so ordering is slower and stateful. The `TeamNamespace` is created only after approval, with the manager as owner.
- The directory is security-critical: whoever can write a group can grant portal access. The group service holds that power alone and re-checks the approval itself; its tests and review are at the IAM level (Opus).
- The portal authorization rule changes from BU group to namespace group. Existing namespaces (`demo` and others) need a one-time migration (create the group and CI, add the current owner) and the portal reads both rules until it is done.
- Removing access is delayed by the token lifetime.
- Large scope: iTop deployment and seeding, the approval flow, adapters, a mail capture and relay, a group service, portal pages for orders, changes, inbox and self-service. The operator change is small (the group name and owner).

## Alternatives considered

- **`NamespaceAccess` CR with an email list** (the earlier plan). A second membership system with no approvals, audit or directory link. Rejected.
- **BU-group authorization as today.** Cheap, but any BU member can use any namespace of the BU.
- **Portal-native change requests and CMDB.** Simpler for an ephemeral cluster, but the owner wants a real CMDB and a production-credible story.
- **Keycloak groups only (no lldap group writes).** The group would not be in the LDAP directory used by other enterprise systems.
- **Approvals by an operator.** Rejected: it defeats the two-person rule.

## Proposed phases (after ADR 0013 phases 1 to 3)

1. Decide where iTop runs and confirm the extension (Still open 1 and 2).
2. iTop deployment (or connection) and idempotent seeding: users, `mgr-*` groups, BU approver groups, the approval extension.
3. `ChangeSystem` adapter (iTop) with contract tests, and the new order and change model.
4. Mail capture, relay and the portal inbox.
5. Group service, `DirectoryProvider` (lldap), namespace provisioning, owner and first member.
6. Self-service pages and the member-add change flow.
7. Authorization switch to the namespace group, and migration of existing namespaces.
8. ADR 0014 for change-gated delivery (dev and prod lifecycles, operators wait for approval).
9. The enterprise swap guide.
