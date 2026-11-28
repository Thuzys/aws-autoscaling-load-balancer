#!/bin/bash

source config.sh

# Step 1: Verify DynamoDB tables are active.
echo "Checking DynamoDB tables..."
for TABLE in $DYNAMODB_TABLE_FRACTALS $DYNAMODB_TABLE_GRAYSCOTT $DYNAMODB_TABLE_DNA; do
	STATUS=$(aws dynamodb describe-table --table-name $TABLE --query "Table.TableStatus" --output text 2>/dev/null)
	if [ "$STATUS" != "ACTIVE" ]; then
		echo "ERROR: DynamoDB table '$TABLE' is not ACTIVE (got: '$STATUS'). Run create-resources.sh first."
		exit 1
	fi
	echo "  $TABLE: ACTIVE"
done

# Step 2: Verify Lambda functions are active.
echo "Checking Lambda functions..."
for FN in $LAMBDA_FRACTALS_FUNCTION $LAMBDA_GRAYSCOTT_FUNCTION $LAMBDA_DNA_FUNCTION; do
	STATE=$(aws lambda get-function --function-name $FN --query "Configuration.State" --output text 2>/dev/null)
	if [ "$STATE" != "Active" ]; then
		echo "ERROR: Lambda function '$FN' is not Active (got: '$STATE'). Run create-resources.sh first."
		exit 1
	fi
	echo "  $FN: Active"
done

# Step 3: Ensure the security group allows inbound traffic on LB_PORT.
echo "Ensuring security group allows inbound TCP on port $LB_PORT..."
aws ec2 authorize-security-group-ingress \
	--group-id $AWS_SECURITY_GROUP \
	--protocol tcp \
	--port $LB_PORT \
	--cidr 0.0.0.0/0 2>/dev/null \
	&& echo "  Rule added." || echo "  Rule already exists (OK)."

# Step 4: Launch the LB/AS instance.
aws ec2 run-instances \
	--image-id $(cat lb-image.id) \
	--instance-type t3.micro \
	--key-name $AWS_KEYPAIR_NAME \
	--security-group-ids $AWS_SECURITY_GROUP \
	--monitoring Enabled=true | jq -r ".Instances[0].InstanceId" > lb-instance.id
echo "LB instance launched: $(cat lb-instance.id)."

aws ec2 wait instance-running --instance-ids $(cat lb-instance.id)

# Wait for public DNS to be assigned (may take a moment after instance-running).
LB_DNS=""
while [ -z "$LB_DNS" ] || [ "$LB_DNS" = "null" ]; do
	LB_DNS=$(aws ec2 describe-instances \
		--instance-ids "$(cat lb-instance.id)" \
		| jq -r ".Reservations[0].Instances[0].PublicDnsName")
	if [ -z "$LB_DNS" ] || [ "$LB_DNS" = "null" ]; then
		echo "  waiting for public DNS assignment..."
		sleep 3
	fi
done
echo "$LB_DNS" > lb-instance.dns
echo "LB instance address: $(cat lb-instance.dns)."

while ! nc -z "$(cat lb-instance.dns)" 22; do
	echo "Waiting for $(cat lb-instance.dns):22 (SSH)..."
	sleep 0.5
done

# Step 4: Write env config to the LB instance. The image's rc.local waits for
# this file to appear and then starts the load balancer automatically.
cat > /tmp/lb-env.sh << EOF
export LB_PORT=$LB_PORT
export WORKER_PORT=$WORKER_PORT
export ASG_NAME=$ASG_NAME
export LAMBDA_FRACTALS_FUNCTION=$LAMBDA_FRACTALS_FUNCTION
export LAMBDA_GRAYSCOTT_FUNCTION=$LAMBDA_GRAYSCOTT_FUNCTION
export LAMBDA_DNA_FUNCTION=$LAMBDA_DNA_FUNCTION
export DYNAMODB_TABLE_FRACTALS=$DYNAMODB_TABLE_FRACTALS
export DYNAMODB_TABLE_GRAYSCOTT=$DYNAMODB_TABLE_GRAYSCOTT
export DYNAMODB_TABLE_DNA=$DYNAMODB_TABLE_DNA
export AWS_DEFAULT_REGION=$AWS_DEFAULT_REGION
export AWS_REGION=$AWS_DEFAULT_REGION
export AWS_ACCESS_KEY_ID=$AWS_ACCESS_KEY_ID
export AWS_SECRET_ACCESS_KEY=$AWS_SECRET_ACCESS_KEY
EOF

LB_HOST=$(cat lb-instance.dns)
# Deliver atomically: scp creates the destination empty first and streams into it,
# so rc.local could detect (and source) a still-empty file. SCP to a temp name and
# rename into place — mv is atomic on the same filesystem, so rc.local only ever
# sees the complete file.
scp -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH \
	/tmp/lb-env.sh ec2-user@$LB_HOST:/home/ec2-user/lb-env.sh.tmp
ssh -q -o LogLevel=ERROR -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$LB_HOST \
	"mv /home/ec2-user/lb-env.sh.tmp /home/ec2-user/lb-env.sh"

# Step 5: Wait for the load balancer to be ready (checked from inside the instance
# to avoid depending on security group rule propagation). rc.local picks up the
# env file we just delivered and starts the LB on its own.
# Use bash's built-in /dev/tcp instead of `nc` — Amazon Linux 2023 does not ship
# nc by default, and a missing nc makes the readiness probe fail forever.
echo "Waiting for load balancer on port $LB_PORT..."
TRIES=0
while ! ssh -q -o LogLevel=ERROR -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$LB_HOST \
		"timeout 2 bash -c 'echo > /dev/tcp/127.0.0.1/$LB_PORT' 2>/dev/null"; do
	# After a grace period (to let rc.local detect lb-env.sh and boot the JVM),
	# fail fast if the LB process has died rather than waiting out the full timeout.
	if [ "$TRIES" -ge 4 ] && ! ssh -q -o LogLevel=ERROR -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$LB_HOST \
			"pgrep -f loadbalancer.jar > /dev/null"; then
		echo "ERROR: Load balancer process is no longer running. Log:"
		ssh -q -o LogLevel=ERROR -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$LB_HOST \
			"cat /home/ec2-user/lb.log"
		exit 1
	fi
	echo "  still waiting... ($TRIES/60)"
	sleep 5
	TRIES=$((TRIES + 1))
	if [ "$TRIES" -ge 60 ]; then
		echo "ERROR: Load balancer did not come up on port $LB_PORT after 5 minutes."
		echo "Check logs: ssh -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$LB_HOST 'cat /home/ec2-user/lb.log'"
		exit 1
	fi
done
echo "Load Balancer is up at $(cat lb-instance.dns):$LB_PORT."

# Step 6: Create Launch Template for worker instances.
# UserData writes worker-env.sh so rc.local can start the webserver with the
# correct DynamoDB table names and AWS credentials for MetricsLogger.
#
# This MUST be a #cloud-config (write_files), NOT a #!/bin/bash script. A shell
# UserData runs in the "scripts-user" module, which is part of cloud-final.service
# — and on Amazon Linux cloud-final.service is ordered `After=rc-local.service`.
# The image's rc.local blocks waiting for worker-env.sh, so a shell UserData
# deadlocks: rc.local waits for the file, cloud-final waits for rc.local to exit,
# the file is never written, the webserver never starts, and the worker refuses
# connections on :8000 (LB then evicts it and can never scale out).
# write_files runs in the early cloud-init init stage, before rc-local.service,
# so worker-env.sh exists by the time rc.local checks for it.
WORKER_USERDATA=$(cat << EOF
#cloud-config
write_files:
  - path: /home/ec2-user/worker-env.sh
    owner: ec2-user:ec2-user
    permissions: '0644'
    content: |
      export DYNAMODB_TABLE_FRACTALS=$DYNAMODB_TABLE_FRACTALS
      export DYNAMODB_TABLE_GRAYSCOTT=$DYNAMODB_TABLE_GRAYSCOTT
      export DYNAMODB_TABLE_DNA=$DYNAMODB_TABLE_DNA
      export AWS_DEFAULT_REGION=$AWS_DEFAULT_REGION
      export AWS_REGION=$AWS_DEFAULT_REGION
      export AWS_ACCESS_KEY_ID=$AWS_ACCESS_KEY_ID
      export AWS_SECRET_ACCESS_KEY=$AWS_SECRET_ACCESS_KEY
EOF
)
WORKER_USERDATA_B64=$(printf '%s' "$WORKER_USERDATA" | base64 | tr -d '\n')

aws ec2 create-launch-template \
	--launch-template-name CNV-LaunchTemplate \
	--version-description "v1" \
	--launch-template-data "{
		\"ImageId\": \"$(cat image.id)\",
		\"InstanceType\": \"t3.micro\",
		\"KeyName\": \"$AWS_KEYPAIR_NAME\",
		\"SecurityGroupIds\": [\"$AWS_SECURITY_GROUP\"],
		\"Monitoring\": {\"Enabled\": true},
		\"UserData\": \"$WORKER_USERDATA_B64\"
}"

# Step 7: Create Auto Scaling Group for workers (managed by the Java AutoScaler).
aws autoscaling create-auto-scaling-group \
	--auto-scaling-group-name $ASG_NAME \
	--launch-template LaunchTemplateName=CNV-LaunchTemplate,Version=1 \
	--availability-zones us-east-1a \
	--min-size 1 \
	--max-size 4 \
	--desired-capacity 1