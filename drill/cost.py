#!/usr/bin/env python3
"""Monthly cost of the store-first receiver in London (eu-west-2), from on-demand list prices.

Prices: AWS Price List API, read 2026-12-19. Free tiers are NOT subtracted (Lambda's always-free
tier would cover the Lambda lines entirely at this volume). The in-app comparison path is not included.
"""
import argparse

P = {  # USD
    "rds_t4g_micro_hour": 0.018,          # PostgreSQL, Single-AZ
    "rds_gp3_gb_month": 0.133,
    "apigw_http_per_million": 1.16,
    "lambda_arm_gb_second": 0.0000133334,
    "lambda_arm_per_request": 0.0000002,
    "sqs_per_million": 0.40,
    "s3_put_per_1000": 0.0053,
    "s3_get_per_10000": 0.0042,
    "s3_gb_month": 0.024,
    "kms_key_month": 1.0,
    "secret_month": 0.40,
    "alarm_month": 0.10,
    "cognito_m2m_token": 0.00225,
}

ap = argparse.ArgumentParser()
ap.add_argument("--updates-per-day", type=int, default=12000)
ap.add_argument("--kb-per-update", type=float, default=10)
ap.add_argument("--days-kept", type=int, default=45, help="how long raw requests stay in S3")
ap.add_argument("--token-minutes", type=int, default=60)
a = ap.parse_args()

n = a.updates_per_day * 30
lines = {
    "RDS db.t4g.micro (730 h)": 730 * P["rds_t4g_micro_hour"],
    "RDS 20 GB gp3": 20 * P["rds_gp3_gb_month"],
    "API Gateway HTTP API": n / 1e6 * P["apigw_http_per_million"],
    "Lambda intake + worker": 2 * n * P["lambda_arm_per_request"] + n * 0.256 * (0.1 + 0.2) * P["lambda_arm_gb_second"],
    # send + receive + delete per message, plus the Lambda poller's empty long-polls (~5 pollers, 20 s)
    "SQS": (3 * n + 5 * 3 * 60 * 24 * 30) / 1e6 * P["sqs_per_million"],
    "S3 requests": n / 1000 * P["s3_put_per_1000"] + n / 10000 * P["s3_get_per_10000"],
    "S3 storage": a.updates_per_day * a.days_kept * a.kb_per_update / 1e6 * P["s3_gb_month"],
    "KMS key": P["kms_key_month"],
    "Secrets Manager (database master password)": P["secret_month"],
    "CloudWatch alarms (4)": 4 * P["alarm_month"],
    "Cognito tokens": 30 * 24 * 60 / a.token_minutes * P["cognito_m2m_token"],
}
for k, v in lines.items():
    print(f"{k:45s} ${v:7.2f}")
print(f"{'total per month':45s} ${sum(lines.values()):7.2f}   ({n:,} updates)")
