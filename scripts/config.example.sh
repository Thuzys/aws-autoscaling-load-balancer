#!/bin/bash
# Copy to scripts/config.sh and fill in your own values.
# config.sh is git-ignored: never commit real credentials.

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

export AWS_PAGER=""
export AWS_DEFAULT_REGION="us-east-1"
export AWS_ACCOUNT_ID="<your-account-id>"
export AWS_ACCESS_KEY_ID="<your-access-key-id>"
export AWS_SECRET_ACCESS_KEY="<your-secret-access-key>"
export AWS_EC2_SSH_KEYPAR_PATH="<path-to-your-keypair.pem>"
export AWS_SECURITY_GROUP="<security-group-name>"
export AWS_KEYPAIR_NAME="<keypair-name>"

# --- Load Balancer ---
export LB_PORT=8080
export WORKER_PORT=8000
export ASG_NAME="<auto-scaling-group-name>"

# --- Lambda overflow functions (ARN or function name) ---
export LAMBDA_FRACTALS_FUNCTION="<fractals-function>"
export LAMBDA_GRAYSCOTT_FUNCTION="<grayscott-function>"
export LAMBDA_DNA_FUNCTION="<dna-function>"

# --- DynamoDB tables for the metrics store ---
export DYNAMODB_TABLE_FRACTALS="<fractals-table>"
export DYNAMODB_TABLE_GRAYSCOTT="<grayscott-table>"
export DYNAMODB_TABLE_DNA="<dna-table>"
