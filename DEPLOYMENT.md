# Deployment and Operations

Deploy AegisVault, run all five live validations, demo it then destroy everything for a $0.00 ongoing bill.

Read this once end to end before starting. Steps 4 and 7 are the only ones that touch your account, and step 7 is the one people skip.

**Commands are given twice: a `macOS / Linux` block and a `Windows` block. Use the pair that matches your machine.** Windows users should read [Windows notes](#windows-notes) first — `curl` and shell variable syntax differ in ways that quietly break copy-paste.

Every command derives its values from `terraform output`, so nothing needs hardcoding. Substitute your own account, region, and IDs only where `<ANGLE_BRACKETS>` appear.

## Contents

1. [Prerequisites](#1-prerequisites)
2. [Install Tooling](#2-install-tooling)
3. [Create a Deployer Identity](#3-create-a-deployer-identity-and-configure-the-cli)
4. [Deploy](#4-deploy)
5. [Verify](#5-verify)
6. [Demo Runbook](#6-demo-runbook)
7. [Teardown](#7-teardown)
8. [Troubleshooting](#troubleshooting)
9. [Operational Notes](#operational-notes)
10. [Roadmap](#roadmap)
11. [Rebuild Checklist](#rebuild-checklist)
12. [Windows Notes](#windows-notes)

---

## 1. Prerequisites

- An AWS account you can afford to break. A sandbox or dedicated member account, **not production**.
- **A personal (standalone) AWS account is strongly recommended.** If your account belongs to an AWS Organization (college, company, or a family/org-managed account), an SCP may deny `s3:CreateBucket` or `dynamodb:CreateTable` and the bootstrap in step 4 will fail with `explicit deny in a service control policy`. There is no code fix for this — use a personal account, or ask your org admin to relax the SCP.
- Permission to create KMS, S3, IAM, Lambda, API Gateway, WAFv2, DynamoDB, Secrets Manager, CloudTrail, and EventBridge resources.
- **Terraform 1.5.0+** (CI pins 1.9.8; the config pins the AWS provider to `~> 5.0`).
- **AWS CLI v2**, **Python 3.10+** with `venv`, plus `git` and `curl`.
- Region: defaults to **`ap-south-1`**. Set any region with `terraform apply -var="region=eu-west-1"` or a `terraform.tfvars` file (see `terraform.tfvars.example`) — no code edits needed. If you change it, also pass `--region <your-region>` to the cleanup commands in step 7.

WAFv2, CloudTrail, and the CMK all cost money in aggregate. Do step 7 when you finish.

## 2. Install Tooling

### macOS

Homebrew is the standard macOS package manager. Check for it:

```bash
brew --version
```

If that fails with `command not found`, install it:

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```

If the installer prints two lines about adding Homebrew to your `PATH`, run those two lines before continuing.

Then install Terraform and the AWS CLI as native Apple Silicon binaries:

```bash
brew tap hashicorp/tap
brew install hashicorp/tap/terraform
brew install awscli

terraform -version   # expect v1.x on darwin_arm64
aws --version        # expect aws-cli/2.x
```

### Linux

Use your distribution's package manager for Python and Git, then the official installers:

```bash
# Debian / Ubuntu example
sudo apt-get update && sudo apt-get install -y python3 python3-venv git curl unzip

# Terraform
curl -fsSL https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp.gpg
echo "deb [signed-by=/usr/share/keyrings/hashicorp.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
  | sudo tee /etc/apt/sources.list.d/hashicorp.list
sudo apt-get update && sudo apt-get install -y terraform

# AWS CLI v2
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o awscliv2.zip
unzip awscliv2.zip && sudo ./aws/install
```

### Windows

`winget` ships with Windows 11 and recent Windows 10. Run PowerShell as your normal user — **not** as Administrator:

```powershell
winget install --id Hashicorp.Terraform -e
winget install --id Amazon.AWSCLI -e
winget install --id Git.Git -e
winget install --id Python.Python.3.12 -e

terraform -version   # expect v1.x on windows_amd64
aws --version        # expect aws-cli/2.x
```

Close and reopen PowerShell afterwards so the new `PATH` entries load. If `winget` is missing, install **App Installer** from the Microsoft Store, or use Chocolatey (`choco install terraform awscli git python`).

> **Easiest Windows path:** install WSL2 (`wsl --install`, then `sudo apt-get install ...` as in the Linux block) and run every `macOS / Linux` command unchanged. Windows-native works fine too — the notes at the end cover the differences.

## 3. Create a Deployer Identity and Configure the CLI

**Never generate access keys for the root account.** A leaked root key cannot be constrained by IAM policy. Create a dedicated deployer user instead.

1. Console → **IAM** → **Users** → **Create user**, name it `aegisvault-admin`, **Next**.
2. **Attach policies directly** → check `AdministratorAccess` → **Next** → **Create user**.
3. Open the user → **Security credentials** → **Access keys** → **Create access key** → **Command Line Interface (CLI)** → confirm → **Create access key**.
4. Keep the key ID and secret on screen.

Configure the CLI (credentials land in `~/.aws/credentials`, never in the repo):

```bash
aws configure
```

```powershell
aws configure
```

| Prompt | Value |
|---|---|
| AWS Access Key ID | your `AKIA...` key |
| AWS Secret Access Key | your secret |
| Default region name | `ap-south-1` |
| Default output format | `json` |

Confirm the CLI can talk to AWS — this call is free:

```bash
aws sts get-caller-identity
```

```powershell
aws sts get-caller-identity
```

Expect an ARN ending `:user/aegisvault-admin`. If it ends `:root`, stop and redo step 3.

**Working as a team:** repeat steps 1–4 once per person — each teammate creates their **own** IAM user (e.g. `alice-dev`, `bob-dev`) with `AdministratorAccess` and runs `aws configure` with their own key. Never share access keys, and never use the root account for day-to-day work.

## 4. Deploy

### Clone and prepare the environment

```bash
#Linux or Mac
git clone https://github.com/habrok-21/aegisvault-aws-security.git
cd aegisvault-aws-security

python3 -m venv .venv
source .venv/bin/activate
pip install boto3

# One-time remote-state setup: creates the shared S3 state bucket +
# DynamoDB lock table, then writes backend.hcl (run once per account).
./scripts/bootstrap_state.sh

cd terraform/envs/lab-single-region
terraform init -backend-config=backend.hcl
```

```powershell
#Windows
git clone https://github.com/habrok-21/aegisvault-aws-security.git
Set-Location $HOME\aegisvault-aws-security

python -m venv .venv
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.venv\Scripts\Activate.ps1
pip install boto3

# One-time remote-state setup (Windows has no bash script — run it by hand):
#   terraform -chdir=terraform\bootstrap init
#   terraform -chdir=terraform\bootstrap apply -auto-approve -var="region=ap-south-1"
# then copy terraform\envs\lab-single-region\backend.hcl.example to
# backend.hcl and replace ACCOUNT_ID with `aws sts get-caller-identity`.
Set-Location terraform\envs\lab-single-region
terraform init -backend-config=backend.hcl
```

The `Set-ExecutionPolicy` line is per-session and only needed the first time; without it PowerShell refuses to run the activation script.

> **Have an existing local `terraform.tfstate`?** Add `-migrate-state` to the `init` command above — Terraform moves your current state into the S3 bucket safely and shows you what it did.
>
> **What this gives you:** the state file now lives in S3 where the whole team reads the same copy, and DynamoDB locking makes a second simultaneous `terraform apply` *wait* instead of corrupting the first one. The bucket and table are tiny (~$0.01/month) and intentionally outlive `terraform destroy` — teardown never eats your state.

### Apply

Hardened mode, the normal path:

```bash
#Linux or Mac
terraform apply -var="api_security_mode=hardened" -auto-approve 
```

```powershell
#Windows
terraform apply -var="api_security_mode=hardened" -auto-approve
```

Vulnerable mode, to reproduce the Lab 2 before/after yourself:

```bash
#Linux or Mac
terraform apply -var="api_security_mode=vulnerable" -auto-approve
```

```powershell
#Windows
terraform apply -var="api_security_mode=vulnerable" -auto-approve
```

Terraform prints its outputs. Load the key ones into your shell so later steps need no editing:

```bash
#Linux or Mac
export API_URL="$(terraform output -raw api_invoke_url)"
export ROLE_ARN="$(terraform output -raw compromised_test_role_arn)"
export BUCKET="$(terraform output -raw audit_bucket_name)"
export KEY_ID="$(terraform output -raw kms_key_id)"

echo "$API_URL"
```

```powershell
#Windows
$env:API_URL  = terraform output -raw api_invoke_url
$env:ROLE_ARN = terraform output -raw compromised_test_role_arn
$env:BUCKET   = terraform output -raw audit_bucket_name
$env:KEY_ID   = terraform output -raw kms_key_id

$env:API_URL
```

| Output | Shape |
|---|---|
| `api_invoke_url` | `https://<id>.execute-api.ap-south-1.amazonaws.com/prod/orders` |
| `audit_bucket_name` | `aegisvault-audit-vault-<account-id>` |
| `compromised_test_role_arn` | `arn:aws:iam::<account-id>:role/aegisvault-compromised-test-role` |
| `kms_key_id` | key UUID |
| `ir_dlq_url` | `https://sqs.<region>.amazonaws.com/<account-id>/aegisvault-ir-dlq` (empty unless containment fails) |
| `ir_dlq_arn` | `arn:aws:sqs:<region>:<account-id>:aegisvault-ir-dlq` |

Switching mode is an in-place environment update on the Lambda, not a redeploy. Exported values survive a mode switch; the URL does not change.

> Rebuilding layer by layer instead of applying the finished repo? The order is `landing-zone-kms` → `zero-trust-api` → `incident-response`. Each later module consumes outputs from the one before it.

## 5. Verify

Run all five checks before demoing anything. A demo that fails mid-pitch is worse than no demo.

### 5.1 Regional endpoint and BOLA enforcement

```bash
#Linux or Mac
curl -i -H "x-user-id: bob"   "$API_URL?order_id=ORD-202"   # 200
curl -i -H "x-user-id: alice" "$API_URL?order_id=ORD-202"   # 403 in hardened mode
```

```powershell
#Windows
curl.exe -i -H "x-user-id: bob"   "$env:API_URL?order_id=ORD-202"   # 200
curl.exe -i -H "x-user-id: alice" "$env:API_URL?order_id=ORD-202"   # 403 in hardened mode
```

On Windows, `curl.exe` with the extension, not bare `curl` — in Windows PowerShell 5.1 `curl` is an alias for `Invoke-WebRequest`, which ignores `-H` and `-i`.

Expected hardened body:

```json
{"error":"Forbidden: BOLA/IDOR blocked by object-level authorization policy","caller":"alice","requested_order":"ORD-202"}
```

Confirm `x-amz-apigw-id` is present and no `x-amz-cf-id`, `x-cache`, or `cloudfront.net` header appears — that proves the endpoint is REGIONAL.

### 5.2 WAF attachment

```bash
#Linux or Mac
API_ID="$(echo "$API_URL" | sed -E 's#https://([^.]+)\..*#\1#')"
REGION="$(echo "$API_URL" | sed -E 's#https://[^.]+\.execute-api\.([a-z0-9-]+)\..*#\1#')"

aws wafv2 get-web-acl-for-resource \
  --resource-arn "arn:aws:apigateway:${REGION}::/restapis/${API_ID}/stages/prod" \
  --query 'WebACL.{Name:Name,Rules:Rules[*].Name}'
```

```powershell
#Windows
$API_ID = ($env:API_URL -split '/')[2].Split('.')[0]
$REGION = ($env:API_URL -split '\.')[2]

aws wafv2 get-web-acl-for-resource `
  --resource-arn "arn:aws:apigateway:$REGION::/restapis/$API_ID/stages/prod" `
  --query 'WebACL.{Name:Name,Rules:Rules[*].Name}'
```

Backticks are PowerShell line continuations; keep them as the last character on the line with no trailing space.

Send more than 100 requests from one IP inside five minutes to see the rule return `403` with `x-amzn-waf-action`.

### 5.3 Automated containment

Writing the event payload to a file avoids every quoting difference between shells.

```bash
#Linux or Mac
printf '{"detail":{"userIdentity":{"arn":"%s"},"eventName":"PutRolePolicy","sourceIPAddress":"198.51.100.42"}}' \
  "$ROLE_ARN" > payload.json

aws lambda invoke \
  --function-name aegisvault-ir-responder \
  --payload file://payload.json \
  --cli-binary-format raw-in-base64-out \
  out.json && cat out.json
```

```powershell
#Windows
'{"detail":{"userIdentity":{"arn":"' + $env:ROLE_ARN + '"},"eventName":"PutRolePolicy","sourceIPAddress":"198.51.100.42"}}' `
  | Set-Content -Path payload.json -Encoding utf8

aws lambda invoke `
  --function-name aegisvault-ir-responder `
  --payload file://payload.json `
  --cli-binary-format raw-in-base64-out `
  out.json
Get-Content out.json
```

Confirm the policy landed and the role is neutered:

```bash
#Linux or Mac
aws iam get-role-policy --role-name aegisvault-compromised-test-role \
  --policy-name AegisVaultQuarantineDenyAll

aws s3 ls "s3://${BUCKET}/forensics/incidents/"
```

```powershell
#Windows
aws iam get-role-policy --role-name aegisvault-compromised-test-role `
  --policy-name AegisVaultQuarantineDenyAll

aws s3 ls "s3://$env:BUCKET/forensics/incidents/"
```

Re-running 5.3 is idempotent: it overwrites the same inline policy. The responder ignores any principal that does not match the monitored role name, so a bad ARN returns `{"status":"ignored"}` rather than breaking anything.

Confirm the dead-letter queue is empty (it only fills if containment *fails* on every retry):

```bash
#Linux or Mac
aws sqs get-queue-attributes \
  --queue-url "$(cd terraform/envs/lab-single-region && terraform output -raw ir_dlq_url)" \
  --attribute-names ApproximateNumberOfMessages
```

```powershell
#Windows
$dlq = (Set-Location terraform\envs\lab-single-region; terraform output -raw ir_dlq_url)
aws sqs get-queue-attributes --queue-url $dlq --attribute-names ApproximateNumberOfMessages
```

Expect `ApproximateNumberOfMessages: 0`. Anything else means a containment run failed and the original event was preserved for replay.

### 5.4 Posture scan and the drift exercise

```bash
#Linux or Mac
cd ~/aegisvault-aws-security
.venv/bin/python scripts/posture_scanner.py
```

```powershell
#Windows
Set-Location $HOME\aegisvault-aws-security
.venv\Scripts\python.exe scripts\posture_scanner.py
```

Expect `Summary: 8/8 controls compliant.` and exit code `0`.

> **Using a non-default name prefix or region?** The scanner looks up `aegisvault-*` names in `ap-south-1` by default. If you deployed with `-var="name_prefix=..."`, export the same value first: `export AEGISVAULT_PREFIX=myname` (PowerShell: `$env:AEGISVAULT_PREFIX = "myname"`). If you deployed in another region, export it too: `export AWS_REGION=eu-west-1` (PowerShell: `$env:AWS_REGION = "eu-west-1"`).

Cause drift: S3 console → the audit vault → **Edit** public access block → clear **Block all public access** → save. Re-run:

```bash
#Linux or Mac
.venv/bin/python scripts/posture_scanner.py; echo "exit=$?"
```

```powershell
#Windows
.venv\Scripts\python.exe scripts\posture_scanner.py; "exit=$LASTEXITCODE"
```

Expect `[FAIL] CSPM-03` and `exit=1`.

Heal it:

```bash
#Linux or Mac
cd terraform/envs/lab-single-region
terraform apply -var="api_security_mode=hardened" -auto-approve
```

```powershell
#Windows
Set-Location terraform\envs\lab-single-region
terraform apply -var="api_security_mode=hardened" -auto-approve
```

Re-run the scanner to return to 8/8.

### 5.5 CI gate

Open a PR. `terraform fmt -check`, `terraform validate`, and Checkov are all **blocking**. Checkov runs against a committed baseline (`terraform/.checkov.baseline`): known findings pass, any *new* finding fails the PR until fixed or deliberately baselined. `fmt -check` fails first in practice — run `terraform fmt -recursive` before pushing.

## 6. Demo Runbook

For showing the platform to a reviewer, interviewer, or teammate. Five minutes of setup, then four beats. Run 5.1–5.5 first so you know each one behaves.

### 6.1 The three-command version

If you only have sixty seconds:

```bash
#Linux or Mac
# 1. Cross-tenant read is blocked
curl -i -H "x-user-id: alice" "$API_URL?order_id=ORD-202"        # 403

# 2. The environment is compliant across all eight controls
.venv/bin/python scripts/posture_scanner.py                       # 8/8

# 3. Console: AegisVaultQuarantineDenyAll on aegisvault-compromised-test-role
```

```powershell
#Windows
# 1. Cross-tenant read is blocked
curl.exe -i -H "x-user-id: alice" "$env:API_URL?order_id=ORD-202"   # 403

# 2. The environment is compliant across all eight controls
.venv\Scripts\python.exe scripts\posture_scanner.py                 # 8/8

# 3. Console: AegisVaultQuarantineDenyAll on aegisvault-compromised-test-role
```

Beat 3 is the console, not the terminal. Open IAM → Roles → `aegisvault-compromised-test-role` → **Permissions policies** → expand `AegisVaultQuarantineDenyAll` so `"Effect": "Deny"` and `"Action": "*"` are visible.

### 6.2 The four-beat version

If you have two minutes, lead with the exploit and the fix, not the service list.

| Beat | Say | Run or show |
|---|---|---|
| 1 | "A KMS admin can rotate the key but cannot read the data it protects." | Lab 1 key policy, or `labs/01-scp-and-kms-guardrails/proof.txt` |
| 2 | "Here is Alice reading Bob's order. Now the same request, after the fix." | Both requests from 5.1 — 200 then 403 |
| 3 | "That escalation call triggered containment. The role is dead." | `aws iam get-role-policy` output, or the console in 6.1 |
| 4 | "Drift was caught and driven back to compliance by Terraform." | `labs/04-posture-and-drift-scan/proof.txt` — 8/8 → 7/8 → 8/8 |

### 6.3 The spoken version

Framed around problems rather than service names:

> "I built a four-layer AWS security platform, fully in Terraform, and validated each layer with a live before-and-after attack. Layer 1 enforces KMS separation of duties so a compromised admin still cannot decrypt data. Layer 2 is an API behind WAF where I demonstrated a real BOLA exploit — Alice reading Bob's order — then patched it to return 403. Layer 3 is closed-loop containment: an IAM escalation call triggers a Lambda that attaches a Deny-All policy, killing active STS sessions and preserving forensics in S3. Layer 4 is a CSPM scanner that caught a manual S3 public-access change and drove it back to 8/8 through Terraform."

Then hand over the README for the architecture and evidence.

### 6.4 Demo failure modes

| Risk | Avoid it |
|---|---|
| WAF rate limit blocks your own IP mid-demo | Do the 100-request burst test last, or from another IP |
| Quarantine from an earlier run makes beat 3 confusing | Re-run 5.3 right before demoing so the output is fresh |
| Drift test leaves the stack at 7/8 | Re-apply before demoing, or skip the drift injection and read the transcript |
| Stack already destroyed | Beats 1, 2, and 4 have transcripts in `labs/` that work offline; only beat 3 needs live infrastructure |
| `403` for every request, including `bob` | Check the `x-user-id` header value matches `owner_id` exactly |
| Windows: `curl` returns a PowerShell object instead of headers | Use `curl.exe`, never bare `curl` |

## 7. Teardown

Do all six steps. Steps 7.1, 7.2, 7.4, and 7.5 exist because Terraform alone leaves residue — the SCP was never Terraform's, the quarantine is an inline policy the Lambda attached, log groups are Lambda-created, and a failed apply can strand objects.

### 7.1 Detach the SCP, if you applied it

Remove `terraform/policies/scp-guardrails.json` from the target OU in AWS Organizations. Terraform never owned it, and a region-restricting SCP will block a redeploy elsewhere.

### 7.2 Clear quarantine residue

```bash
#Linux or Mac
aws iam delete-role-policy \
  --role-name aegisvault-compromised-test-role \
  --policy-name AegisVaultQuarantineDenyAll
```

```powershell
#Windows
aws iam delete-role-policy `
  --role-name aegisvault-compromised-test-role `
  --policy-name AegisVaultQuarantineDenyAll
```

### 7.3 Destroy the stack

The vault uses `force_destroy = true`, so objects are cleared for you. Secrets Manager deletes immediately (`recovery_window_in_days = 0`).

```bash
#Linux or Mac
cd ~/aegisvault-aws-security/terraform/envs/lab-single-region
terraform destroy -auto-approve
```

```powershell
#Windows
Set-Location $HOME\aegisvault-aws-security\terraform\envs\lab-single-region
terraform destroy -auto-approve
```

Wait for `Destroy complete!`.

> The remote-state resources are **not** destroyed — the S3 state bucket and DynamoDB lock table persist by design (`force_destroy = false`), costing about $0.01/month. Delete them by hand (`terraform -chdir=../../bootstrap destroy`) only if you're finished with the account entirely.

### 7.4 Delete orphaned log groups

Lambda creates `/aws/lambda/aegisvault-orders-api` and `/aws/lambda/aegisvault-ir-responder` implicitly. Terraform does not manage them and they outlive destroy:

```bash
#Linux or Mac
aws logs delete-log-group --log-group-name /aws/lambda/aegisvault-orders-api --region ap-south-1
aws logs delete-log-group --log-group-name /aws/lambda/aegisvault-ir-responder --region ap-south-1
```

```powershell
#Windows
aws logs delete-log-group --log-group-name /aws/lambda/aegisvault-orders-api --region ap-south-1
aws logs delete-log-group --log-group-name /aws/lambda/aegisvault-ir-responder --region ap-south-1
```

### 7.5 Purge any leftover versions

If an apply failed mid-run, objects can exist outside Terraform's view:

```bash
#Linux or Mac
aws s3 rm "s3://${BUCKET}" --recursive
```

```powershell
#Windows
aws s3 rm "s3://$env:BUCKET" --recursive
```

### 7.6 Confirm nothing remains

```bash
#Linux or Mac
aws s3 ls | grep aegisvault
aws lambda list-functions --query "Functions[?starts_with(FunctionName,'aegisvault')].FunctionName"
aws kms list-aliases --query "Aliases[?AliasName=='alias/aegisvault-master-key']"
```

```powershell
#Windows
aws s3 ls | Select-String aegisvault
aws lambda list-functions --query "Functions[?starts_with(FunctionName,'aegisvault')].FunctionName"
aws kms list-aliases --query "Aliases[?AliasName=='alias/aegisvault-master-key']"
```

The first two return nothing. The alias may still list during the 7-day pending-deletion window — expected, roughly $0.00, and it completes on its own. `cancel-key-deletion` is the only thing that reverses it.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `zsh: command not found: #...`, `invalid choice '#bash'`, or `no matches found: (comment).` | macOS `zsh` does not treat `#` as a comment when you paste a whole block into an interactive prompt (bash does) | Run `setopt interactivecomments` once, or paste the block and delete any line that starts with `#` — every command in this guide runs on its own line |
| `AccessDenied ... explicit deny in a service control policy` on `CreateBucket` / `CreateTable` | Your AWS account is inside an AWS Organization whose SCP forbids those actions (common for college/company-managed accounts) | Use a personal standalone AWS account, or ask your org admin to allow `s3:CreateBucket` and `dynamodb:CreateTable` |
| `terraform init` rejects the provider | Terraform older than 1.5 | Upgrade Terraform |
| `zsh: command not found: python` (or `ModuleNotFoundError: No module named 'boto3'`) | macOS has no bare `python`, and boto3 lives in the project venv | Activate the venv first (`source .venv/bin/activate`), or call the interpreter directly: `.venv/bin/python scripts/posture_scanner.py` (Windows: `.venv\Scripts\python.exe`) |
| CloudTrail create fails on the bucket policy | Policy not yet applied | Already guarded by `depends_on`; re-run `terraform apply` |
| `Policy contains one or more invalid principals` on `terraform apply` | A role named in the key policy does not exist yet (first-run ordering or IAM propagation delay) | Re-run `terraform apply` — the roles are created during the failed run, so the retry succeeds |
| Every request returns `403` | WAF rate limit tripped | Wait five minutes, or send from another IP |
| Hardened mode returns `403` for `bob` too | Wrong or missing `x-user-id` | Header is case-insensitive; the value must equal `owner_id` exactly |
| `terraform output -raw` prints nothing | Applied from the wrong directory, or state missing | `cd terraform/envs/lab-single-region` and confirm `terraform output` lists values |
| Scanner reports 8 FAIL with one error string | Wrong account or region | Check `sts get-caller-identity` and that the provider region matches the stack (`var.region`) |
| Responder returns `ignored` | ARN lacks the monitored role name | Use the exact `compromised_test_role_arn` output |
| `terraform destroy` leaves the bucket | Objects written after a failed apply | Step 7.5, then destroy again |
| Redeploy within 7 days fails on the alias | Old key still pending deletion | Create the key anyway (alias re-points) or `cancel-key-deletion` first |
| `apply` fails on the WAF association | API Gateway stage not yet created | Re-run `apply`; the association retries once the stage exists |
| Windows: `curl` prints an object, not headers | `curl` is an alias for `Invoke-WebRequest` | Use `curl.exe` |
| Windows: venv activation is blocked | Default execution policy | `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass` |
| Windows: backtick continuation errors | Trailing space after the backtick | Remove it, or put the whole command on one line |

## Operational Notes

- **Repeated applies are safe.** Everything is declarative; only the Lambda environment variable changes between modes.
- **The responder is single-target.** Retarget it by editing `MONITORED_ROLE_NAME` and the EventBridge pattern, then re-apply.
- **Watch for name collisions** in shared accounts. S3 bucket names and IAM role names are global, so a second stack in the same account needs a unique `name_prefix` (`terraform apply -var="name_prefix=aegisvault-eu"`); the account-scoped bucket is unique by construction.
- **CloudTrail logs accumulate** under `s3://<bucket>/cloudtrail/`. There is no lifecycle rule — long-lived deployments need one.
- **Destroy before you switch regions.** The region is fixed at apply time (`var.region`); an existing stack does not move with it — destroy, then re-apply with `-var="region=<new-region>"`.
- **Shell state is per-window.** `export` and `$env:` values vanish when you close the terminal. Re-run the step 4 exports in any new session.

## Roadmap

Improvements that would move this from lab to something closer to production. Roughly in dependency order.

- [ ] Attach the SCP through Terraform with `aws_organizations_policy_attachment`
- [ ] Cognito authorizer replacing the `x-user-id` header
- [ ] API Gateway access logs with a retention policy
- [ ] GuardDuty finding ingestion alongside the EventBridge IAM rule
- [ ] Responder-side detach plus a `terraform import` path for quarantined roles
- [x] Blocking Checkov with a documented baseline (`.checkov.baseline`, pinned actions)
- [ ] Multi-region trail and cross-region vault replication

Notes for whoever picks these up:

- **Organizations SCP.** Requires an Organizations management account or a delegated administrator. The policy file already exists at `terraform/policies/scp-guardrails.json`; what is missing is the attachment resource and an OU target variable. Detach manually before any region change — see 7.1.
- **Cognito authorizer.** Add a user pool, a `COGNITO_USER_POOLS` authorizer on the `GET` method, and map the JWT `sub` claim onto `caller_id` instead of reading the header. The ownership comparison in the handler does not change.
- **Access logs and retention.** Attach an access log group to the `prod` stage and set `retention_in_days`. Do the same for both Lambda log groups, which currently have no policy.
- **GuardDuty ingestion.** Add a second EventBridge rule on `aws.guardduty` findings filtered to `Recon` and `PrivilegeEscalation` types, and widen the responder's allowlist of trigger sources.
- **Responder detach.** Add a second entry point that calls `delete_role_policy` and a small CLI wrapper. Pair it with `terraform import` so a re-apply reconciles a quarantined role instead of leaving drift.
- **Blocking Checkov.** Done: the workflow installs checkov 3.4.14 in a throwaway venv and runs it against the committed `terraform/.checkov.baseline`, so any new finding exits non-zero and fails the run. Regenerate the baseline after intentional infra changes with `uvx --from 'checkov==3.4.14' checkov -d terraform --framework terraform --create-baseline` — it rewrites `terraform/.checkov.baseline` in place (exit 1 is normal: it reports the findings it just baselined). Do **not** add `--baseline` to that command: checkov would load the existing file first and overwrite it with only the *new* findings, wiping the baseline. Keep the version pinned to 3.4.14 — the baseline records resource names exactly as that version writes them.
- **Multi-region.** Set `is_multi_region_trail = true`, add a replica bucket with its own key, and extend the scanner to check both regions.

## Rebuild Checklist

- [ ] Tools installed and `aws sts get-caller-identity` returns a non-root user
- [ ] `terraform apply` completes; key outputs exported (`API_URL`, `ROLE_ARN`, `BUCKET`, `KEY_ID`)
- [ ] 5.3 DLQ check returns `ApproximateNumberOfMessages: 0`
- [ ] 5.1 returns 200 for `bob` and 403 for `alice`
- [ ] 5.2 shows the ACL attached
- [ ] 5.3 shows `CONTAINED` and `AccessDenied`
- [ ] 5.4 shows 8/8 → 7/8 → 8/8
- [ ] 5.5 CI run is green with Checkov against the committed baseline
- [ ] 6.1–6.3 rehearsed; 6.4 failure modes read once
- [ ] 7.1–7.6 run; final checks return empty

## Windows Notes

Read this before running anything on Windows. Four things differ, and each one produces a confusing failure if you copy a Unix command verbatim.

1. **`curl` is an alias.** Windows PowerShell 5.1 maps `curl` to `Invoke-WebRequest`, which ignores `-H` and `-i` and returns a deserialised object. Always type `curl.exe`. PowerShell 7 dropped the alias, but `curl.exe` works in both.
2. **No `export`.** Use `$env:NAME = value` and reference it as `$env:NAME`. Setting a plain `$NAME` creates a PowerShell variable the AWS CLI never sees.
3. **Line continuation is a backtick**, and it must be the final character on the line with no trailing space. A stray space breaks the command in a way that gives no useful error. If in doubt, put the command on one line.
4. **venv activation needs a policy change.** `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass` is per-session and does not weaken the machine-wide setting.

Also worth knowing:

- **Paths.** `~` resolves in PowerShell but `$HOME\...` is unambiguous. Use `Set-Location` rather than `cd` if you script any of this.
- **Screenshots.** `Win + Shift + S` opens Snipping Tool. Save to `docs\evidence\` with the same filenames the README uses.
- **Line endings.** Git for Windows defaults to `core.autocrlf=true`. Harmless here, but do not commit the `terraform fmt` output from a Windows machine without checking it first.
- **If friction piles up**, switch to WSL2 (`wsl --install`, reboot, then follow the Linux block). Every `macOS / Linux` command works there unchanged, and the filesystem is faster than a `/mnt/c` mount.
