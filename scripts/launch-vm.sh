#!/bin/bash

source config.sh

# Run new instance.
aws ec2 run-instances \
	--image-id resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
	--instance-type t3.micro \
	--key-name $AWS_KEYPAIR_NAME \
	--security-group-ids $AWS_SECURITY_GROUP \
	--monitoring Enabled=true | jq -r ".Instances[0].InstanceId" > instance.id
echo "New instance with id $(cat instance.id)."

# Wait for instance to be running.
aws ec2 wait instance-running --instance-ids $(cat instance.id)
echo "New instance with id $(cat instance.id) is now running."

# Extract DNS name (may take a moment after instance-running).
INST_DNS=""
while [ -z "$INST_DNS" ] || [ "$INST_DNS" = "null" ]; do
	INST_DNS=$(aws ec2 describe-instances \
		--instance-ids "$(cat instance.id)" \
		| jq -r ".Reservations[0].Instances[0].PublicDnsName")
	if [ -z "$INST_DNS" ] || [ "$INST_DNS" = "null" ]; then
		echo "  waiting for public DNS assignment..."
		sleep 3
	fi
done
echo "$INST_DNS" > instance.dns
echo "New instance with id $(cat instance.id) has address $(cat instance.dns)."

# Wait for instance to have SSH ready.
while ! nc -z "$(cat instance.dns)" 22; do
	echo "Waiting for $(cat instance.dns):22 (SSH)..."
	sleep 0.5
done
echo "New instance with id $(cat instance.id) is ready for SSH access."
