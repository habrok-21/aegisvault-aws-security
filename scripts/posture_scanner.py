import json
import os
import sys
import boto3

REGION = os.environ.get("AWS_REGION", "ap-south-1")
PREFIX = os.environ.get("AEGISVAULT_PREFIX", "aegisvault")
sts = boto3.client("sts", region_name=REGION)
kms = boto3.client("kms", region_name=REGION)
s3 = boto3.client("s3", region_name=REGION)
dynamodb = boto3.client("dynamodb", region_name=REGION)
cloudtrail = boto3.client("cloudtrail", region_name=REGION)
events = boto3.client("events", region_name=REGION)
wafv2 = boto3.client("wafv2", region_name=REGION)

account_id = sts.get_caller_identity()["Account"]
bucket_name = f"{PREFIX}-audit-vault-{account_id}"

findings = []

def record(control_id, title, passed, detail):
    status = "PASS" if passed else "FAIL (DRIFT DETECTED)"
    findings.append({"id": control_id, "title": title, "status": status, "detail": detail})
    icon = "[PASS]" if passed else "[FAIL]"
    print(f"{icon} {control_id} - {title}: {detail}")

print(f"=== AEGISVAULT CONTINUOUS POSTURE & DRIFT SCANNER ({REGION}) ===\n")

# 1. KMS Rotation & Separation of Duties
try:
    key_meta = kms.describe_key(KeyId=f"alias/{PREFIX}-master-key")["KeyMetadata"]
    key_id = key_meta["KeyId"]
    rot = kms.get_key_rotation_status(KeyId=key_id)["KeyRotationEnabled"]
    pol = json.loads(kms.get_key_policy(KeyId=key_id, PolicyName="default")["Policy"])
    has_deny = any(s.get("Sid") == "DenyKeyAdminFromDecryptingData" and s.get("Effect") == "Deny" for s in pol["Statement"])
    record("CSPM-01", "KMS Automatic Key Rotation", rot, f"KeyRotationEnabled={rot}")
    record("CSPM-02", "KMS Key Admin Decrypt Separation", has_deny, f"ExplicitDenyPresent={has_deny}")
except Exception as e:
    record("CSPM-01", "KMS Controls", False, str(e))

# 2. S3 Audit Vault Public Access Block & Versioning
try:
    pab = s3.get_public_access_block(Bucket=bucket_name)["PublicAccessBlockConfiguration"]
    all_blocked = all(pab.values())
    ver = s3.get_bucket_versioning(Bucket=bucket_name).get("Status") == "Enabled"
    record("CSPM-03", "S3 Audit Vault Block Public Access", all_blocked, f"Config={pab}")
    record("CSPM-04", "S3 Audit Vault Versioning", ver, f"VersioningEnabled={ver}")
except Exception as e:
    record("CSPM-03", "S3 Audit Vault Controls", False, str(e))

# 3. DynamoDB Customer-Managed KMS Encryption
try:
    tbl = dynamodb.describe_table(TableName=f"{PREFIX}-orders")["Table"]
    sse = tbl.get("SSEDescription", {})
    kms_encrypted = sse.get("Status") == "ENABLED" and sse.get("SSEType") == "KMS"
    record("CSPM-05", "DynamoDB CMK Encryption", kms_encrypted, f"SSEType={sse.get('SSEType')}, Status={sse.get('Status')}")
except Exception as e:
    record("CSPM-05", "DynamoDB Encryption", False, str(e))

# 4. WAFv2 Web ACL Active
try:
    acls = wafv2.list_web_acls(Scope="REGIONAL")["WebACLs"]
    waf_active = any(w["Name"] == f"{PREFIX}-api-waf" for w in acls)
    record("CSPM-06", "API Gateway WAFv2 Protection", waf_active, f"WafDeployed={waf_active}")
except Exception as e:
    record("CSPM-06", "WAFv2 Protection", False, str(e))

# 5. CloudTrail Logging & EventBridge IR Rule Active
try:
    trail_status = cloudtrail.get_trail_status(Name=f"{PREFIX}-control-plane-trail")["IsLogging"]
    rule_state = events.describe_rule(Name=f"{PREFIX}-detect-iam-escalation")["State"] == "ENABLED"
    record("CSPM-07", "CloudTrail Control-Plane Logging", trail_status, f"IsLogging={trail_status}")
    record("CSPM-08", "EventBridge Automated IR Rule", rule_state, f"RuleEnabled={rule_state}")
except Exception as e:
    record("CSPM-07", "Detection & IR Controls", False, str(e))

failed = [f for f in findings if "FAIL" in f["status"]]
print(f"\nSummary: {len(findings) - len(failed)}/{len(findings)} controls compliant.")
sys.exit(1 if failed else 0)
