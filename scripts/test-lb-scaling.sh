#!/bin/bash
# End-to-end test of Lambda fallback, scale-out and scale-in.
# Run from the scripts/ directory after a deployment is up.
source config.sh

LB_HOST=$(cat lb-instance.dns)
LB_URL="http://$LB_HOST:$LB_PORT"
SSH="ssh -q -o LogLevel=ERROR -o StrictHostKeyChecking=no -i $AWS_EC2_SSH_KEYPAR_PATH ec2-user@$LB_HOST"

lblog()  { $SSH "grep -a '$1' /home/ec2-user/lb.log | tail -n ${2:-3}"; }
asg_desired() { aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
    --query "AutoScalingGroups[0].DesiredCapacity" --output text 2>/dev/null; }
asg_inservice() { aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
    --query "length(AutoScalingGroups[0].Instances[?LifecycleState=='InService'])" --output text 2>/dev/null; }

# Continuous load generator: $1=url $2=concurrency $3=duration_s
# Uses a sentinel file so stop_load() halts every worker loop promptly — killing
# the backgrounded parent alone orphans the loops, which then keep firing.
LOADGEN_FLAG=/tmp/loadgen.on
load_gen() {
  local url="$1" conc="$2" dur="$3" end=$(( $(date +%s) + $3 ))
  touch "$LOADGEN_FLAG"
  gen() { while [ -f "$LOADGEN_FLAG" ] && [ "$(date +%s)" -lt "$end" ]; do curl -s -o /dev/null --max-time 30 "$url"; done; }
  for _ in $(seq 1 "$conc"); do gen & done
  wait
}
stop_load() { rm -f "$LOADGEN_FLAG"; kill "$LOAD_PID" 2>/dev/null; }

echo "######################################################################"
echo "# LB scaling test — LB=$LB_HOST  ASG=$ASG_NAME"
echo "# start: desired=$(asg_desired) inService=$(asg_inservice)"
echo "######################################################################"

############################ TEST 1: LAMBDA ############################
echo
echo "===== TEST 1: Lambda fallback (single request over the per-request cap) ====="
# Hybrid policy: an idle worker handles big requests, but a request above the
# 15B single-request cap is offloaded. size=160,maxIter=4000 -> 160^2*4000*195
# ~= 20B (> 15B) so it goes to Lambda even with an idle worker.
HEAVY="grayscott?size=160&maxIterations=4000&f=0.030&k=0.062&stopOnExtinction=false&seedMode=center"
echo "Sending one over-cap grayscott (estimate ~20B > 15B single-request cap)..."
curl -s -o /dev/null -w "  response HTTP %{http_code}\n" --max-time 300 "$LB_URL/$HEAVY"
sleep 2
echo "--- LB estimateComplexity + Lambda lines ---"
lblog "estimateComplexity\[grayscott\] inputHash" 3
if $SSH "grep -aq '\[LAMBDA\] handled' /home/ec2-user/lb.log"; then
  lblog "\[LAMBDA\] handled" 2
  echo "TEST 1: PASS ✅  (request routed to Lambda)"
else
  echo "TEST 1: FAIL ❌  (no 'Lambda handled' in LB log)"
fi

############################ TEST 2: SCALE-OUT ############################
echo
echo "===== TEST 2: Scale-out (sustained avgPending > 50M -> desired 1->2) ====="
START_DESIRED=$(asg_desired)
# ~202M each: a worker holds ~4 (≈808M > 500M scale-up) before the rest overflow.
echo "Starting sustained load (concurrency=6, ~180s) on w=600&h=400&iterations=60 ..."
load_gen "$LB_URL/fractals?w=600&h=400&iterations=60" 6 180 &
LOAD_PID=$!
SCALED_UP=0
for i in $(seq 1 14); do          # up to ~210s
  sleep 15
  D=$(asg_desired); IS=$(asg_inservice)
  TICK=$($SSH "grep -a 'AutoScaler: workers=' /home/ec2-user/lb.log | tail -n 1")
  echo "  [t+$((i*15))s] desired=$D inService=$IS | $TICK"
  if [ "$D" -gt "$START_DESIRED" ] 2>/dev/null; then
    echo "  -> ASG desired increased to $D"; SCALED_UP=1
  fi
  if [ "$SCALED_UP" = 1 ] && [ "$IS" -ge 2 ] 2>/dev/null; then
    echo "  -> second worker reached InService"; break
  fi
done
echo "--- scale-up log lines ---"; lblog "Scaling UP" 2
stop_load   # promptly halts all generator loops via the sentinel file
if [ "$SCALED_UP" = 1 ]; then echo "TEST 2: PASS ✅  (scaled out to desired=$(asg_desired))"
else echo "TEST 2: FAIL ❌  (no scale-up observed)"; fi

############################ TEST 3: SCALE-IN ############################
echo
echo "===== TEST 3: Scale-in (idle avgPending < 5M for 3 checks -> desired ->1) ====="
echo "Load stopped. Waiting for scale-down (needs 3 consecutive low ticks ~90s + termination)..."
SCALED_DOWN=0
PREV_DESIRED=$(asg_desired)
for i in $(seq 1 16); do          # up to ~240s
  sleep 15
  D=$(asg_desired); IS=$(asg_inservice)
  TICK=$($SSH "grep -a 'AutoScaler: workers=' /home/ec2-user/lb.log | tail -n 1")
  echo "  [t+$((i*15))s] desired=$D inService=$IS | $TICK"
  if [ "$D" -lt "$PREV_DESIRED" ] 2>/dev/null; then
    echo "  -> ASG desired decreased to $D"; SCALED_DOWN=1; break
  fi
done
echo "--- scale-down log lines ---"; lblog "Scaling DOWN" 2
if [ "$SCALED_DOWN" = 1 ]; then echo "TEST 3: PASS ✅  (scaled in to desired=$(asg_desired))"
else echo "TEST 3: FAIL ❌  (no scale-down observed)"; fi

echo
echo "######################## DONE: desired=$(asg_desired) inService=$(asg_inservice) ########################"
