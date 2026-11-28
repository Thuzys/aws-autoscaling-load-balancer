#!/bin/bash

source config.sh

# Step 1: Delete Lambda functions.
aws lambda delete-function --function-name $LAMBDA_FRACTALS_FUNCTION
aws lambda delete-function --function-name $LAMBDA_GRAYSCOTT_FUNCTION
aws lambda delete-function --function-name $LAMBDA_DNA_FUNCTION

# Step 2: Delete IAM role (policies must be detached/deleted first).
aws iam detach-role-policy \
	--role-name CNV-LambdaRole \
	--policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole

aws iam delete-role-policy \
	--role-name CNV-LambdaRole \
	--policy-name CNV-DynamoDBAccess

aws iam delete-role --role-name CNV-LambdaRole

# Step 3: Delete DynamoDB tables.
aws dynamodb delete-table --table-name $DYNAMODB_TABLE_FRACTALS
aws dynamodb delete-table --table-name $DYNAMODB_TABLE_GRAYSCOTT
aws dynamodb delete-table --table-name $DYNAMODB_TABLE_DNA
