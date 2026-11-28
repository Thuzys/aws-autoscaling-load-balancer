#!/bin/bash

source config.sh

### Part 1: Worker image ###

# Step 1: launch a vm instance.
$DIR/launch-vm.sh

# Step 2: install software in the VM instance.
$DIR/install-vm.sh

# Step 3: test VM instance.
$DIR/test-vm.sh

# Step 3b: remove the dummy worker-env.sh that test-vm.sh created, so it is NOT
# baked into the AMI. If left in place, the stale file satisfies rc.local's wait
# at deploy time and the webserver starts BEFORE UserData delivers the real env
# (no DYNAMODB_TABLE_* → MetricsLogger silently skips DynamoDB). Deployed workers
# must boot with no worker-env.sh so rc.local waits for the real one from UserData.
ssh -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$(cat instance.dns) \
	"rm -f /home/ec2-user/worker-env.sh"

# Step 4: create worker VM image (AMI).
aws ec2 create-image --instance-id $(cat instance.id) --name CNV-Image | jq -r .ImageId > image.id
echo "New worker image with id $(cat image.id)."

# Step 5: Wait for worker image to become available.
echo "Waiting for worker image to be ready... (this can take a couple of minutes)"
aws ec2 wait image-available --filters Name=name,Values=CNV-Image
echo "Worker image ready."

# Step 6: terminate the worker vm instance.
aws ec2 terminate-instances --instance-ids $(cat instance.id)


### Part 2: Load Balancer / Auto Scaler image ###

# Step 7: Launch a fresh VM for the LB/AS image.
aws ec2 run-instances \
	--image-id resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
	--instance-type t3.micro \
	--key-name $AWS_KEYPAIR_NAME \
	--security-group-ids $AWS_SECURITY_GROUP \
	--monitoring Enabled=true | jq -r ".Instances[0].InstanceId" > lb-instance.id
echo "New LB instance with id $(cat lb-instance.id)."

aws ec2 wait instance-running --instance-ids $(cat lb-instance.id)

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
echo "New LB instance has address $(cat lb-instance.dns)."

while ! nc -z "$(cat lb-instance.dns)" 22; do
	echo "Waiting for $(cat lb-instance.dns):22 (SSH)..."
	sleep 0.5
done
echo "LB instance is ready for SSH access."

# Step 8: Install Java and upload the LB JAR.
LOCAL_LB_JAR="$DIR/../loadbalancer/target/loadbalancer-1.0.0-SNAPSHOT-jar-with-dependencies.jar"

cmd="sudo yum update -y; sudo yum install java-11-amazon-corretto-devel.x86_64 -y;"
ssh -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$(cat lb-instance.dns) "$cmd"

scp -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH \
	"$LOCAL_LB_JAR" ec2-user@$(cat lb-instance.dns):/home/ec2-user/loadbalancer.jar

# Step 9: Configure auto-start, mirroring the worker image's rc.local.
# Waits for lb-env.sh (SCP'd by launch-deployment-template.sh after the instance
# boots), then starts the LB. The wait loop means the image starts the LB on its
# own as soon as the env arrives — no manual SSH start needed.
cat > /tmp/rc.local.lb << 'RCEOF'
#!/bin/bash
# Wait until lb-env.sh is fully written, not merely present: keying on the last
# export line avoids sourcing a half-delivered file (e.g. an in-progress scp).
while ! grep -q '^export AWS_SECRET_ACCESS_KEY=' /home/ec2-user/lb-env.sh 2>/dev/null; do sleep 2; done
source /home/ec2-user/lb-env.sh
setsid nohup java -jar /home/ec2-user/loadbalancer.jar < /dev/null >> /home/ec2-user/lb.log 2>&1 &
RCEOF

scp -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH \
    /tmp/rc.local.lb ec2-user@$(cat lb-instance.dns):/tmp/rc.local.lb
ssh -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$(cat lb-instance.dns) \
    "sudo cp /tmp/rc.local.lb /etc/rc.d/rc.local && sudo chmod +x /etc/rc.d/rc.local"

# Step 10: Create LB/AS VM image (AMI).
aws ec2 create-image --instance-id $(cat lb-instance.id) --name CNV-LB-Image | jq -r .ImageId > lb-image.id
echo "New LB image with id $(cat lb-image.id)."

# Step 11: Wait for LB image to become available.
echo "Waiting for LB image to be ready... (this can take a couple of minutes)"
aws ec2 wait image-available --filters Name=name,Values=CNV-LB-Image
echo "LB image ready."

# Step 12: Terminate the LB vm instance.
aws ec2 terminate-instances --instance-ids $(cat lb-instance.id)