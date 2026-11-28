#!/bin/bash

source config.sh

# Create load balancer and configure health check.
aws elb create-load-balancer \
	--load-balancer-name CNV-LoadBalancer \
	--listeners "Protocol=HTTP,LoadBalancerPort=80,InstanceProtocol=HTTP,InstancePort=8000" \
	--availability-zones us-east-1a

aws elb configure-health-check \
	--load-balancer-name CNV-LoadBalancer \
	--health-check Target=HTTP:8000/test,Interval=30,UnhealthyThreshold=2,HealthyThreshold=10,Timeout=5

# Create launch configuration.
aws autoscaling create-launch-configuration \
	--launch-configuration-name CNV-LaunchConfiguration \
	--image-id $(cat image.id) \
	--instance-type t3.micro \
	--security-groups $AWS_SECURITY_GROUP \
	--key-name $AWS_KEYPAIR_NAME \
	--instance-monitoring Enabled=true

# Create auto scaling group.
aws autoscaling create-auto-scaling-group \
	--auto-scaling-group-name CNV-AutoScalingGroup \
	--launch-configuration-name CNV-LaunchConfiguration \
	--load-balancer-names CNV-LoadBalancer \
	--availability-zones us-east-1a \
	--health-check-type ELB \
	--health-check-grace-period 60 \
	--min-size 1 \
	--max-size 4 \
	--desired-capacity 1

# Configure auto-scaling policies and CloudWatch alarms.
POLICY_ARN=$(aws autoscaling put-scaling-policy \
	--auto-scaling-group-name CNV-AutoScalingGroup \
	--policy-name ScaleOut \
	--scaling-adjustment 1 \
	--adjustment-type ChangeInCapacity \
	--cooldown 60 --query PolicyARN --output text)

aws cloudwatch put-metric-alarm \
	--alarm-name CNV-HighCPU \
	--metric-name CPUUtilization \
	--namespace AWS/EC2 \
	--statistic Average \
	--period 60 --threshold 60 \
	--comparison-operator GreaterThanThreshold \
	--dimensions Name=AutoScalingGroupName,Value=CNV-AutoScalingGroup \
	--evaluation-periods 1 \
	--alarm-actions $POLICY_ARN

POLICY_ARN2=$(aws autoscaling put-scaling-policy \
	--auto-scaling-group-name CNV-AutoScalingGroup \
	--policy-name ScaleIn \
	--scaling-adjustment -1 \
	--adjustment-type ChangeInCapacity \
	--cooldown 120 --query PolicyARN --output text)

aws cloudwatch put-metric-alarm \
	--alarm-name CNV-LowCPU \
	--metric-name CPUUtilization \
	--namespace AWS/EC2 \
	--statistic Average \
	--period 60 --threshold 30 \
	--comparison-operator LessThanThreshold \
	--dimensions Name=AutoScalingGroupName,Value=CNV-AutoScalingGroup \
	--evaluation-periods 3 \
	--alarm-actions $POLICY_ARN2
