#!/bin/bash

source config.sh

# Create a dummy worker-env.sh so rc.local doesn't wait forever during the test
# (real env vars are injected via UserData when workers launch from the ASG).
# rc.local waits for the last export line, so the dummy must include it — an empty
# touched file would never satisfy the wait. No real creds needed: the boot test
# only checks that the webserver opens its port; with no DYNAMODB_TABLE_* the
# MetricsLogger simply runs in file-only mode.
ssh -n -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$(cat instance.dns) \
	"printf 'export AWS_SECRET_ACCESS_KEY=dummy\n' > /home/ec2-user/worker-env.sh"

# Requesting an instance reboot.
aws ec2 reboot-instances --instance-ids $(cat instance.id)
echo "Rebooting instance to test web server auto-start."

# Wait for SSH to go away (instance actually rebooting) then come back.
sleep 20
while ! nc -z "$(cat instance.dns)" 22; do
	echo "Waiting for SSH on $(cat instance.dns):22..."
	sleep 2
done

# Wait for web server port to become available.
while ! nc -z "$(cat instance.dns)" $WORKER_PORT; do
	echo "Waiting for $(cat instance.dns):$WORKER_PORT..."
	sleep 2
done
echo "Web server is up on $(cat instance.dns):$WORKER_PORT."
