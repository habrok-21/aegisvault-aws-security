import json
import os
import boto3

dynamodb = boto3.resource("dynamodb")
secrets_client = boto3.client("secretsmanager")
table = dynamodb.Table(os.environ["ORDERS_TABLE"])
SECRET_ARN = os.environ["API_SECRET_ARN"]

ORDERS_SEED = {
    "ORD-101": {"order_id": "ORD-101", "owner_id": "alice", "item": "Hardware Security Key", "amount": 120},
    "ORD-202": {"order_id": "ORD-202", "owner_id": "bob",   "item": "Enterprise HSM Module", "amount": 4500},
}

def get_runtime_secret():
    resp = secrets_client.get_secret_value(SecretId=SECRET_ARN)
    return json.loads(resp["SecretString"])["api_signing_key"]

def handler(event, context):
    mode = os.environ.get("SECURITY_MODE", "vulnerable")
    headers = {k.lower(): v for k, v in (event.get("headers") or {}).items()}
    params = event.get("queryStringParameters") or {}

    caller_id = headers.get("x-user-id", "anonymous")
    order_id = params.get("order_id", "ORD-101")

    # Fetch runtime secret from KMS-encrypted Secrets Manager
    signing_key = get_runtime_secret()

    # Seed demo orders into DynamoDB
    for oid, data in ORDERS_SEED.items():
        table.put_item(Item=data)

    resp = table.get_item(Key={"order_id": order_id})
    order = resp.get("Item")
    if not order:
        return {"statusCode": 404, "body": json.dumps({"error": "Order not found"})}

    # VULNERABLE MODE: Checks authentication only, skips object-level ownership (BOLA)
    if mode == "vulnerable":
        if caller_id == "anonymous":
            return {"statusCode": 401, "body": json.dumps({"error": "Missing x-user-id header"})}
        return {
            "statusCode": 200,
            "body": json.dumps({
                "mode": "VULNERABLE (No Object Ownership Check)",
                "caller": caller_id,
                "secret_loaded": bool(signing_key),
                "order": order
            }, default=str)
        }

    # HARDENED ZERO-TRUST MODE: Enforces strict Object-Level Authorization (owner_id == caller_id)
    if caller_id == "anonymous" or order["owner_id"] != caller_id:
        return {
            "statusCode": 403,
            "body": json.dumps({
                "error": "Forbidden: BOLA/IDOR blocked by object-level authorization policy",
                "caller": caller_id,
                "requested_order": order_id
            })
        }

    return {
        "statusCode": 200,
        "body": json.dumps({
            "mode": "HARDENED (Zero-Trust Object Auth Enforced)",
            "caller": caller_id,
            "secret_loaded": bool(signing_key),
            "order": order
        }, default=str)
    }
