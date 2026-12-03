import json
import os
from datetime import datetime, timezone
import boto3

iam = boto3.client("iam")
s3 = boto3.client("s3")

AUDIT_BUCKET = os.environ["AUDIT_BUCKET"]
MONITORED_ROLE = os.environ["MONITORED_ROLE_NAME"]

QUARANTINE_POLICY = {
    "Version": "2012-10-17",
    "Statement": [
        {
            "Sid": "AegisVaultEmergencyQuarantineDenyAll",
            "Effect": "Deny",
            "Action": "*",
            "Resource": "*"
        }
    ]
}

def handler(event, context):
    detail = event.get("detail", {})
    event_name = detail.get("eventName", "UnknownEvent")
    source_ip = detail.get("sourceIPAddress", "UnknownIP")
    user_identity = detail.get("userIdentity", {})
    principal_arn = user_identity.get("arn", "UnknownPrincipal")
    event_time = detail.get("eventTime", datetime.now(timezone.utc).isoformat())

    # Safety guardrail: Only quarantine our designated lab role
    if MONITORED_ROLE not in principal_arn:
        return {"status": "ignored", "reason": f"Principal {principal_arn} is not target test role"}

    # 1. CONTAINMENT: Attach explicit Deny-All inline policy to neutralize active tokens immediately
    iam.put_role_policy(
        RoleName=MONITORED_ROLE,
        PolicyName="AegisVaultQuarantineDenyAll",
        PolicyDocument=json.dumps(QUARANTINE_POLICY)
    )

    # 2. FORENSICS: Save tamper-evident incident report to KMS-encrypted Audit Vault
    incident_id = f"INC-{datetime.now(timezone.utc).strftime('%Y%m%d-%H%M%S')}"
    report = {
        "incident_id": incident_id,
        "severity": "HIGH",
        "trigger_event": event_name,
        "event_time": event_time,
        "source_ip": source_ip,
        "compromised_principal": principal_arn,
        "containment_action": f"Attached AegisVaultQuarantineDenyAll inline policy to {MONITORED_ROLE}",
        "status": "CONTAINED"
    }

    s3_key = f"forensics/incidents/{incident_id}.json"
    s3.put_object(
        Bucket=AUDIT_BUCKET,
        Key=s3_key,
        Body=json.dumps(report, indent=2).encode("utf-8"),
        ContentType="application/json"
    )

    print(f"[AEGIS-IR] Contained {MONITORED_ROLE} after {event_name}. Report saved to s3://{AUDIT_BUCKET}/{s3_key}")
    return report
