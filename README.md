# AegisVault

**A four layer AWS cloud security that prevents, detects, and automatically contains real attacks & built entirely in Terraform.**

[![Terraform](https://img.shields.io/badge/Terraform-%3E%3D1.5-7B42BC?logo=terraform&logoColor=white)](https://developer.hashicorp.com/terraform)
[![AWS](https://img.shields.io/badge/AWS-ap--south--1-FF9900?logo=amazonaws&logoColor=white)](https://aws.amazon.com/)
[![Checkov](https://img.shields.io/badge/IaC%20scan-Checkov-2E8B57)](.github/workflows/security-ci.yml)
[![Python](https://img.shields.io/badge/Python-3.12-3776AB?logo=python&logoColor=white)](scripts/posture_scanner.py)
[![Cost](https://img.shields.io/badge/cost-%242-3%2Fmo%20deployed%20-%20%240.00%20after%20destroy-brightgreen)](#cost-profile)

AegisVault is a deliberately small, fully reproducible security lab. It demonstrates the four failure modes that produce most cloud breaches over privileged key administrators, broken object level authorization, slow manual incident response, and silent configuration drift and shows a working control for each one.

Every claim below is backed by a captured CLI transcript in [`labs/`](labs) and a screenshot in [`docs/evidence/`](docs/evidence).

---

## Table of Contents

- [Real World Use](#real-world-use)
- [What This Is Not](#what-this-is-not)
- [Threat Model](#threat-model)
- [Architecture](#architecture)
- [Request and Response Paths](#request-and-response-paths)
- [Service Rationale](#service-rationale)
- [Design Decisions and Trade-offs](#design-decisions-and-trade-offs)
- [Control Matrix](#control-matrix)
- [Lab Evidence](#lab-evidence)
- [Repository Layout](#repository-layout)
- [Demo in 60 Seconds](#demo-in-60-seconds)
- [Quick Start](#quick-start)
- [Cost Profile](#cost-profile)
- [Scope and Limitations](#scope-and-limitations)
- [Roadmap](#roadmap)
- [Contributing](#contributing)
- [License](#license)

---

## Real World Use

These four risks are not academic. Each maps to a control class that appears in real cloud security programs n each has a working implementation here.

| Enterprise risk | What it looks like in production | AegisVault's control |
|---|---|---|
| **Admin over privilege on encryption** | A platform admin holds `kms:*`, so a stolen admin session reads customer payloads and audit logs. SOC 2 and PCI both ask how key custody is separated from data access. | A key policy that grants administration and **explicitly denies** all data-plane crypto to the same role. |
| **Broken object level authorization (OWASP API1 / BOLA)** | An API authenticates the caller, then trusts the `order_id` in the query string. `alice` reads `bob`'s records. This is the single most common API finding in the wild. | Ownership check inside the handler: `order.owner_id != caller_id` → `403`, with a vulnerable mode preserved for side-by-side proof. |
| **Slow incident response** | Credentials are stolen at 02:00; a human reads dashboards at 02:30; the data left at 02:04. | CloudTrail → EventBridge → Lambda attaches a `Deny *` policy in seconds, invalidating live session tokens, then files a forensic report. |
| **Configuration drift** | Someone clears an S3 public access block during an outage and never restores it. Compliance quietly rots. | An eight-control CSPM scan that exits non-zero on drift, plus IaC that restores the declared state. |

**Where this pattern shows up.** The shape generalises well beyond this repo: the KMS policy is the standard "key custodian ≠ data consumer" split used in regulated environments; the ownership check is what an authorizer middleware does in any multi-tenant API; the responder is a minimal SOAR playbook of the kind commercial tools sell; the scanner is a hand-rolled subset of what AWS Config and Security Hub charge for.

## What This Is Not

A single-account teaching lab, not an enterprise landing zone. It is deliberately small enough to read end to end, deploy in minutes, and destroy for near zero cost ~ which is the point, but also the boundary. See [Scope and Limitations](#scope-and-limitations) before extending it.

## Threat Model

**In scope.** A compromised IAM principal inside one account; an authenticated API client requesting an object it does not own; an insider with administrative KMS reach; manual out of band configuration changes.

**Out of scope.** Multi account Organizations rollout, host and container runtime security, network level inspection, IdP compromise, and DDoS beyond the WAF rate rule.

**Trust boundaries.** The public edge (WAFv2 → API Gateway) is untrusted. The Lambda execution role, the IR responder role, and the key administrator role are three distinct identities with no overlap in cryptographic privilege and none of them can both change key policy and read data.

## Architecture

All resources live in one region (`ap-south-1`). API Gateway uses a **REGIONAL** endpoint, so TLS terminates in region and no CloudFront distribution sits in the request path.

```mermaid
flowchart TB
    subgraph L1["Layer 1 — Governance & Cryptographic Separation"]
        KMS["KMS CMK<br/>alias/aegisvault-master-key<br/>annual rotation · Deny KeyAdmin data-plane"]
        S3["S3 audit vault<br/>versioned · SSE-KMS · TLS-only · PAB"]
        SCP["SCP guardrail template<br/>region lock · CloudTrail protection · IMDSv2"]
        State["S3 remote state<br/>versioned · SSE · TLS-only"]
        Lock["DynamoDB lock table<br/>one writer at a time"]
    end

    subgraph L2["Layer 2 — Zero-Trust Regional API"]
        Client["Caller<br/>x-user-id header"] --> WAF["WAFv2 Regional ACL<br/>RateLimitBurstProtection · 100 req / 5 min / IP"]
        WAF --> APIGW["API Gateway<br/>REGIONAL · prod stage"]
        APIGW --> ApiFn["Lambda: orders-api<br/>object-level ownership check"]
        ApiFn --> DDB["DynamoDB: aegisvault-orders<br/>SSE-KMS"]
        ApiFn --> Secret["Secrets Manager<br/>KMS-encrypted signing key"]
    end

    subgraph L3["Layer 3 — Automated Incident Response"]
        Attacker["Compromised role"] -->|IAM escalation call| CT["CloudTrail<br/>log-file validation on"]
        CT --> EB["EventBridge<br/>detect-iam-escalation"]
        EB --> IRFn["Lambda: ir-responder"]
        IRFn -->|1 · attach Deny * inline| Attacker
        IRFn -->|2 · write forensic JSON| S3
        IRFn -.->|3 · failed invocation| DLQ["SQS dead-letter queue<br/>14-day retention · SSE"]
    end

    subgraph L4["Layer 4 — Posture & Drift"]
        Scanner["posture_scanner.py<br/>8 live controls"] -.->|audits| L1
        Scanner -.->|audits| L2
        Scanner -.->|audits| L3
        CI["GitHub Actions<br/>fmt · validate · Checkov<br/>baseline-gated"] -.->|gates PRs| L1
    end

    KMS -.encrypts.-> S3
    KMS -.encrypts.-> DDB
    KMS -.encrypts.-> Secret
```

## Request and Response Paths

**Request.** WAF inspects and rate limits → API Gateway proxies to Lambda → Lambda reads the signing secret from Secrets Manager → reads the order from DynamoDB → compares `order.owner_id` against the `x-user-id` header → returns `200` or `403`.

**Containment.** An IAM escalation event on the monitored role matches the EventBridge pattern → the responder attaches `AegisVaultQuarantineDenyAll` (`Effect: Deny`, `Action: *`, `Resource: *`) → every live session token for that role is dead on the next call → `forensics/incidents/INC-<timestamp>.json` lands in the encrypted vault. A failed invocation lands in the SQS dead-letter queue instead of disappearing.

## Service Rationale

Ten services, chosen for what they enforce rather than for novelty.

| Service | Layer | What it does here | Why it is the right tool |
|---|---|---|---|
| AWS KMS | 1 | Customer managed key, annual rotation, explicit deny of data plane crypto for the admin role | Key policy is the only mechanism that survives a compromised admin IAM policy — deny in the key policy cannot be overridden by the caller |
| Amazon S3 | 1, 3 | Forensic vault: SSE-KMS, versioning, TLS only policy, full public access block; plus the versioned remote-state bucket | Versioning plus log file validation makes tampering detectable; no compute needed to store evidence |
| AWS IAM | 1, 2, 3 | Three non overlapping roles plus an inline `Deny *` quarantine | Least privilege caps blast radius; an inline deny is the fastest reliable revocation available without deleting the identity |
| AWS WAFv2 | 2 | Regional ACL, rate based rule, `block` at 100 req / 5 min / IP | Absorbs enumeration and brute force before a single Lambda invocation is billed |
| Amazon API Gateway | 2 | `REGIONAL` `/orders` endpoint on the `prod` stage | Managed TLS and routing with no servers; regional endpoint keeps termination in country |
| AWS Lambda | 2, 3 | Orders handler and IR responder | Millisecond containment with zero idle spend; no patching surface |
| Amazon DynamoDB | 2, 4 | Orders table, SSE with the CMK; plus the apply lock table | Single digit ms reads, per table IAM scoping, customer controlled key; the lock table serializes concurrent applies for free |
| AWS Secrets Manager | 2 | Runtime signing secret, CMK encrypted | Removes secrets from code and environment variables; rotation without redeploy |
| Amazon SQS | 3 | Dead-letter queue for failed responder invocations (14 day retention, SSE) | A failed containment must be retryable and visible, not silently dropped |
| CloudTrail + EventBridge | 3 | Control plane audit plus pattern matching on escalation calls | Turns a log archive into a real time trigger; detection latency drops from minutes to seconds |

## Design Decisions and Trade-offs

- **Deny in the key policy, not the IAM policy.** IAM denies are only as good as the caller's ability to edit them. A resource-policy deny is enforced by KMS itself.
- **Two modes in one handler.** `api_security_mode` toggles vulnerable/hardened in place, so the exploit and the fix are the same request against the same URL. More honest than two branches, cheaper than two stacks.
- **Quarantine by inline policy, not by deleting the role.** Deleting breaks anything referencing the role ARN; an inline deny is reversible and preserves the identity for forensics.
- **Responder matches one role by substring.** Deliberate: a lab responder that quarantines anything it sees would take out its own caller. The cost is that onboarding a second role needs a code change.
- **`force_destroy` on the vault.** Convenient for teardown; in production you would drop it and gate destroy behind a manual step.
- **No CloudFront.** Edge optimised APIs put an AWS-managed distribution in front by default. `REGIONAL` removes it, keeps TLS in region, and makes the WAF association direct.
- **State in S3 behind a lock table, not on a laptop.** A team shares one truth, simultaneous applies serialize instead of colliding, and versioning recovers a bad apply — the bucket survives destroy on purpose.
- **Dead-letter queue on the responder.** EventBridge → Lambda is async: a throttled or crashing invocation would otherwise vanish. The DLQ makes every failed containment retryable and countable.

## Control Matrix

| Layer | Control | Implementation | Service |
|---|---|---|---|
| 1 | Key admin cannot decrypt | `DenyKeyAdminFromDecryptingData` on Encrypt / Decrypt / ReEncrypt / GenerateDataKey | KMS |
| 1 | Automatic rotation | `enable_key_rotation = true`, 7 day deletion window | KMS |
| 1 | Vault confidentiality | Versioning, SSE-KMS with bucket key, public access block, `SecureTransport` deny | S3 |
| 1 | Region containment | SCP template: region deny, CloudTrail/GuardDuty protection, IMDSv2 enforcement | Organizations |
| 2 | Object level authorization | `owner_id != caller_id` → `403` | Lambda |
| 2 | Volumetric abuse control | Rate based rule, `block`, 100 per 5 min per IP | WAFv2 |
| 2 | Regional only ingress | `endpoint_configuration { types = ["REGIONAL"] }` | API Gateway |
| 2 | Least privilege execution | Logs to one group, one secret ARN, `GetItem`/`PutItem` on one table | IAM |
| 2 | No hardcoded secrets | Key fetched at runtime | Secrets Manager |
| 3 | Detection | EventBridge pattern on `AttachRolePolicy`, `PutRolePolicy`, `CreateAccessKey`, `CreateUser`, `ListUsers` | EventBridge |
| 3 | Containment | Inline `Deny *`, scoped to one role ARN | IAM |
| 3 | Evidence integrity | `enable_log_file_validation`, forensics under an encrypted prefix | CloudTrail, S3 |
| 3 | Failure capture | `dead_letter_config` on the responder, 14-day retention, SSE | SQS |
| 4 | Team-safe state | Versioned S3 backend + DynamoDB lock table; state survives destroy | S3, DynamoDB |
| 4 | Drift detection | Eight controls, non-zero exit on failure | Python / Boto3 |
| 4 | Pre merge gate | `fmt -check`, `validate`, Checkov against a committed baseline | GitHub Actions |

## Lab Evidence

Screenshots are from live AWS infrastructure. Raw transcripts live beside each lab.

### Lab 1 — KMS separation of duties

The admin role inspects key metadata and is hard-denied from the data plane.

Transcript: [`labs/01-scp-and-kms-guardrails/proof.txt`](labs/01-scp-and-kms-guardrails/proof.txt)

| Admin denied encrypt | Deny statement in the key policy |
|---|---|
| <img src="docs/evidence/01a-kms-separation-cli.png" width="440" alt="AccessDeniedException for the KMS admin role"> | <img src="docs/evidence/01b-kms-deny-decrypt-policy.png" width="440" alt="DenyKeyAdminFromDecryptingData statement in the console"> |

### Lab 2 — BOLA on a regional API

`alice` reads `bob`'s `ORD-202` with `200` in vulnerable mode, then gets `403` once ownership is enforced — WAF in front, no CloudFront in the path.

Transcript: [`labs/02-api-bola-ssrf-hardening/proof.txt`](labs/02-api-bola-ssrf-hardening/proof.txt)

| Vulnerable: cross-tenant read, 200 | Hardened: same request, 403 |
|---|---|
| <img src="docs/evidence/02a-api-bola-vulnerable-cli.png" width="440" alt="Alice reads bob's order with HTTP 200"> | <img src="docs/evidence/02b-api-bola-hardened-cli.png" width="440" alt="Same request blocked with HTTP 403"> |

Rate-based ACL `aegisvault-api-waf` attached to the `prod` stage:

<img src="docs/evidence/02c-waf-rate-limit-console.png" width="820" alt="WAFv2 rate-based rule in the console">

### Lab 3 — Automated containment

The responder quarantines the role and files a report; the still-valid token then fails `s3:ListAllMyBuckets` with an explicit deny.

Transcript: [`labs/03-automated-ir-simulation/proof.txt`](labs/03-automated-ir-simulation/proof.txt)

| Containment and forensic report | Inline quarantine policy attached |
|---|---|
| <img src="docs/evidence/03a-ir-containment-cli.png" width="440" alt="IR Lambda output with CONTAINED status"> | <img src="docs/evidence/03b-ir-quarantine-policy-console.png" width="440" alt="AegisVaultQuarantineDenyAll inline policy"> |

### Lab 4 — Drift detection and auto-heal

The scanner catches console drift on `CSPM-03`, drops to 7/8 with a non-zero exit, and returns to 8/8 after `terraform apply`.

Transcript: [`labs/04-posture-and-drift-scan/proof.txt`](labs/04-posture-and-drift-scan/proof.txt)

<img src="docs/evidence/04a-drift-scanner-report-cli.png" width="820" alt="Scanner reporting a failed control after drift">

### Lab 5 — Team remote state and IR dead-letter queue

State lives in a shared, versioned S3 bucket behind a DynamoDB lock table, so a team shares one truth and simultaneous applies serialize instead of colliding. The responder's failed invocations land in an SQS dead-letter queue instead of vanishing — after a successful containment run the queue is empty.

Transcript: [`labs/05-remote-state-and-dlq/proof.txt`](labs/05-remote-state-and-dlq/proof.txt)

| State object in S3 + lock table | DLQ configured, empty after a run |
|---|---|
| <img src="docs/evidence/05a-remote-state-cli.png" width="440" alt="terraform.tfstate listed in the S3 state bucket and active DynamoDB lock table"> | <img src="docs/evidence/06a-ir-dead-letter-queue-cli.png" width="440" alt="Lambda DeadLetterConfig pointing at the SQS queue with zero messages"> |

The state file itself, one click into the bucket:

<img src="docs/evidence/05b-remote-state-s3-console.png" width="820" alt="terraform.tfstate object inside the aegisvault-tfstate bucket in the S3 console">

## Repository Layout

```text
aegisvault-aws-security/
├── .github/workflows/security-ci.yml     # fmt, validate, Checkov on push and PR
├── docs/evidence/                        # eleven verified screenshots, Labs 1-5
├── labs/                                 # raw CLI transcripts per lab
├── scripts/bootstrap_state.sh             # one-time remote-state setup (macOS/Linux)
├── scripts/posture_scanner.py            # eight-control CSPM auditor, exits 1 on drift
├── terraform/
│   ├── bootstrap/main.tf                   # one-time: S3 state bucket + DynamoDB lock table
│   ├── envs/lab-single-region/main.tf    # root composition, api_security_mode switch, name_prefix
│   ├── envs/lab-single-region/backend.hcl.example  # remote-state config template
│   ├── modules/
│   │   ├── landing-zone-kms/             # CMK policy, audit vault
│   │   ├── zero-trust-api/               # WAF, REGIONAL API, Lambda, DynamoDB, secret
│   │   └── incident-response/            # CloudTrail, EventBridge, responder, test role
│   ├── policies/scp-guardrails.json      # SCP template, applied at the OU level
│   └── .checkov.baseline                 # known findings — new ones block CI
├── LICENSE                                # MIT
├── DEPLOYMENT.md
└── README.md
```

## Demo in 60 Seconds

Three commands tell the whole story (run the step 4 exports first):

```bash
# 1. Cross-tenant read is blocked — Alice gets nothing
curl -i -H "x-user-id: alice" "$API_URL?order_id=ORD-202"    # 403

# 2. Every control is compliant
.venv/bin/python scripts/posture_scanner.py                  # 8/8

# 3. Containment: IAM console → aegisvault-compromised-test-role
#    → AegisVaultQuarantineDenyAll (Effect: Deny, Action: *)
```

The full runbook — vulnerable-then-hardened BOLA side by side, the WAF burst, and the drift-and-heal exercise — is **[DEPLOYMENT.md §6 Demo Runbook](DEPLOYMENT.md#6-demo-runbook)**.

## Quick Start

```bash
git clone https://github.com/habrok-21/aegisvault-aws-security.git
cd aegisvault-aws-security

# One-time per account: shared S3 state bucket + DynamoDB lock table
./scripts/bootstrap_state.sh

cd terraform/envs/lab-single-region
terraform init -backend-config=backend.hcl
terraform apply -var="api_security_mode=hardened" -auto-approve
```

Full walkthrough — tooling, all five verifications, the drift exercise, and a clean teardown — is in **[DEPLOYMENT.md](DEPLOYMENT.md)**.

## Cost Profile

While deployed, the fixed charges are: one KMS customer-managed key ($1.00/month while enabled), the WAFv2 ACL and rule (about $1–2/month), and one Secrets Manager secret ($0.40/month) — roughly **$2.40–3.40/month while the stack lives** (Lambda, API Gateway, DynamoDB, CloudTrail management events, S3 and EventBridge all sit inside their free tiers at lab volume). After `terraform destroy` the ongoing bill returns to $0.00 (the KMS key lingers in its 7-day deletion window at about $0.23 prorated). A deploy, full verification pass, and destroy in one sitting lands in the low cents: a few Lambda invocations, one secret, a handful of DynamoDB writes, a small CloudTrail and S3 volume.

Three things survive `terraform destroy`: the CMK bills about $1/month while pending deletion (7-day window, roughly $0.23 prorated); Lambda log groups created implicitly by the runtime are not Terraform-managed — DEPLOYMENT.md step 7.4 removes them; and the remote-state bucket + lock table persist by design (about $0.01/month, so teardown never eats your state).

## Scope and Limitations

- **Single account, single region.** `is_multi_region_trail = false`; the SCP is a template you attach by hand.
- **No SSRF surface by design.** The handler reads DynamoDB and Secrets Manager directly and fetches no user-supplied URL. The lab directory name reflects the broader API-hardening theme.
- **The responder guards one role.** It substring-matches `MONITORED_ROLE` and ignores everything else.
- **Quarantine is invisible to Terraform.** The inline policy persists across applies; expect to detach it manually or re-create the role.
- **No authentication.** `x-user-id` is an unverified header. Swap in Cognito or a JWT authorizer for anything real.
- **Demo rows reseed on every request.** Both orders are written on each invocation.
- **Checkov blocks CI.** A committed baseline (`terraform/.checkov.baseline`) records known findings; any *new* finding fails the PR. `fmt -check` and `validate` also block.
- **No API access logging and no log retention policy.** Both are on the roadmap.

## Roadmap

Tracked in [DEPLOYMENT.md § Roadmap](DEPLOYMENT.md#roadmap): a Cognito authorizer replacing the `x-user-id` header, API access logs with retention, GuardDuty finding ingestion, attaching the SCP through Terraform, and a multi-region trail.

## Contributing

Got an idea to make this better? **Contribute here.** Fork → branch → pull request — that's it.

Ideas welcome on: a Cognito authorizer replacing the `x-user-id` header, API access logging, GuardDuty finding ingestion, multi-region support, new drift controls, better Windows support, or anything you'd want in a real cloud security baseline. Full guidelines, including the two rules every PR must keep (the free-tier budget and a green CI run), are in **[CONTRIBUTING.md](CONTRIBUTING.md)**.

## License

MIT — free to use, copy, modify, and redistribute, for any purpose, commercial or not. See [LICENSE](LICENSE).

---

Built by [Jayesh Ahirrao](https://github.com/habrok-21). Every control was deployed to a live account and verified before being written down.
