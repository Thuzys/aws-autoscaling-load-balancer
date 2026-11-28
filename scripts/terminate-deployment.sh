#!/bin/bash

source config.sh

# Step 1: delete CloudWatch alarms and scaling policies.
aws cloudwatch delete-alarms \
	--alarm-names CNV-HighCPU CNV-LowCPU

aws autoscaling delete-policy \
	--auto-scaling-group-name CNV-AutoScalingGroup \
	--policy-name ScaleOut

aws autoscaling delete-policy \
	--auto-scaling-group-name CNV-AutoScalingGroup \
	--policy-name ScaleIn

# Step 2: delete auto scaling group.
aws autoscaling delete-auto-scaling-group \
	--auto-scaling-group-name CNV-AutoScalingGroup \
	--force-delete

# Step 2: delete launch configuration.
aws autoscaling delete-launch-configuration \
	--launch-configuration-name CNV-LaunchConfiguration

# Step 3: delete load balancer.
aws elb delete-load-balancer \
	--load-balancer-name CNV-LoadBalancer
