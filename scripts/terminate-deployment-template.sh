#!/bin/bash

source config.sh

# Step 1: Delete Auto Scaling Group (drain instances first).
aws autoscaling update-auto-scaling-group \
	--auto-scaling-group-name $ASG_NAME \
	--min-size 0 \
	--max-size 0 \
	--desired-capacity 0

echo "Waiting for worker instances to terminate..."
sleep 60

aws autoscaling delete-auto-scaling-group \
	--auto-scaling-group-name $ASG_NAME \
	--force-delete

# Step 2: Delete Launch Template.
aws ec2 delete-launch-template \
	--launch-template-name CNV-LaunchTemplate

# Step 3: Terminate the LB/AS instance.
aws ec2 terminate-instances --instance-ids $(cat lb-instance.id)