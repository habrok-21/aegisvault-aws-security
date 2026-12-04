#!/usr/bin/env bash
# One-time remote-state setup (macOS / Linux).
# Creates the S3 state bucket + DynamoDB lock table, then writes backend.hcl.
set -euo pipefail

REGION="${1:-ap-south-1}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"

echo "Bootstrapping remote state in ${REGION} for account ${ACCOUNT_ID}..."
terraform -chdir="$REPO_ROOT/terraform/bootstrap" init -input=false
terraform -chdir="$REPO_ROOT/terraform/bootstrap" apply -input=false -auto-approve -var="region=$REGION"

cat > "$REPO_ROOT/terraform/envs/lab-single-region/backend.hcl" <<EOF
bucket         = "aegisvault-tfstate-${ACCOUNT_ID}"
key            = "aegisvault/lab-single-region/terraform.tfstate"
region         = "${REGION}"
dynamodb_table = "aegisvault-tf-locks"
encrypt        = true
EOF

echo ""
echo "backend.hcl written. Next:"
echo "  cd terraform/envs/lab-single-region"
echo "  terraform init -backend-config=backend.hcl"
echo ""
echo "Have an existing local terraform.tfstate? Add -migrate-state to that init"
echo "command — it moves your current state into S3 safely."
