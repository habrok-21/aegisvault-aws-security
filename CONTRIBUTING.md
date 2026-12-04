# Contributing

**Got an idea to upgrade AegisVault? Contribute here.** This project is MIT-licensed and completely free and open source — every contribution, from a typo fix to a new control, is welcome.

## Ways to contribute

- **New controls** — a new drift check in `scripts/posture_scanner.py`, a new Checkov policy, a new guardrail module
- **Hardening** — replace the `x-user-id` header with Cognito or a JWT authorizer, add API access logging with retention, ingest GuardDuty findings
- **Scale** — multi-region support, attaching the SCP through Terraform, a multi-region trail
- **DX** — Windows support fixes, clearer docs, better error messages, new evidence screenshots from your own account
- **Bugs** — something broken? Open an issue with the command you ran and the output you got

The full list lives in [DEPLOYMENT.md § Roadmap](DEPLOYMENT.md#roadmap).

## How to submit a pull request

1. Fork the repository and create a branch: `git checkout -b feat/my-idea`
2. Make your change. Keep it small and focused — one idea per PR.
3. Run the checks locally before pushing:

   ```bash
   terraform fmt -recursive
   terraform -chdir=terraform/envs/lab-single-region validate
   python3 -m py_compile scripts/posture_scanner.py
   ```

   If you touched Terraform policy, also re-run Checkov with the committed baseline:

   ```bash
   checkov -d terraform --framework terraform --baseline terraform/.checkov.baseline
   ```

4. Push and open a pull request. Describe what changed and **why**, and if you deployed it, paste the verification output.

## Two rules every PR must keep

1. **The free-tier budget.** This lab is deliberately deployable for ~$2.40–3.40/month and $0.00 after destroy. A PR that adds an unbounded charge (a second CloudTrail trail, a NAT gateway, multi-AZ RDS, etc.) will be declined or must come with a documented cost note and a teardown step.
2. **A green CI run.** `terraform fmt -check`, `terraform validate`, and Checkov (against `terraform/.checkov.baseline`) are all blocking. A new Checkov finding must be *fixed*, not baselined, unless there is a documented reason.

## Reporting security issues

This is a deliberately vulnerable-by-design lab (BOLA in `vulnerable` mode, an intentionally over-privileged test role). Please don't open public issues for those — they're the point. Anything *else* that's unexpectedly exploitable, email the maintainer via GitHub instead.
