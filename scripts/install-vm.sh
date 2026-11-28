#!/bin/bash

source config.sh

# 1. Install Java 11 on the EC2 instance
cmd="sudo yum update -y; sudo yum install java-11-amazon-corretto-devel.x86_64 -y;"
ssh -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$(cat instance.dns) $cmd

# 2. Upload Web Server JAR (Renamed to webserver.jar)
LOCAL_WS_JAR="$DIR/../webserver/target/webserver-1.0.0-SNAPSHOT-jar-with-dependencies.jar"
scp -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH "$LOCAL_WS_JAR" ec2-user@$(cat instance.dns):/home/ec2-user/webserver.jar

# 3. Upload Javassist Wrapper JAR (Renamed to javassist.jar)
LOCAL_JA_JAR="$DIR/../javassist/target/JavassistWrapper-1.0-jar-with-dependencies.jar"
scp -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH "$LOCAL_JA_JAR" ec2-user@$(cat instance.dns):/home/ec2-user/javassist.jar

# 4. Setup web server with Javassist to start on instance launch.
# rc.local waits for worker-env.sh (written by UserData at deploy time) so the
# webserver always starts with the correct DynamoDB env vars.
cat > /tmp/rc.local.worker << 'RCEOF'
#!/bin/bash
# Wait until worker-env.sh is fully written, not merely present: keying on the
# last export line avoids sourcing a half-delivered file, which would leave the
# webserver JVM without DYNAMODB_TABLE_*/AWS_* and silently disable DynamoDB
# metrics (MetricsLogger only starts its writer thread when those vars are set).
while ! grep -q '^export AWS_SECRET_ACCESS_KEY=' /home/ec2-user/worker-env.sh 2>/dev/null; do sleep 2; done
source /home/ec2-user/worker-env.sh
mkdir -p /home/ec2-user/output
nohup java -cp /home/ec2-user/webserver.jar \
    -Xbootclasspath/a:/home/ec2-user/javassist.jar \
    -Dmetrics.dir=/home/ec2-user/output \
    -javaagent:/home/ec2-user/webserver.jar=ICount:pt.ulisboa.tecnico.cnv.fractals,pt.ulisboa.tecnico.cnv.grayscott,pt.ulisboa.tecnico.cnv.dna:output \
    pt.ulisboa.tecnico.cnv.webserver.WebServer \
    < /dev/null >> /home/ec2-user/webserver.log 2>&1 &
RCEOF

scp -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH \
    /tmp/rc.local.worker ec2-user@$(cat instance.dns):/tmp/rc.local.worker
ssh -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$(cat instance.dns) \
    "sudo cp /tmp/rc.local.worker /etc/rc.d/rc.local && sudo chmod +x /etc/rc.d/rc.local"