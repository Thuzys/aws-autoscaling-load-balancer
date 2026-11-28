package pt.ulisboa.tecnico.cnv.loadbalancer;

import com.amazonaws.services.autoscaling.AmazonAutoScaling;
import com.amazonaws.services.autoscaling.AmazonAutoScalingClientBuilder;
import com.amazonaws.services.autoscaling.model.AutoScalingGroup;
import com.amazonaws.services.autoscaling.model.DescribeAutoScalingGroupsRequest;
import com.amazonaws.services.autoscaling.model.Instance;
import com.amazonaws.services.autoscaling.model.SetDesiredCapacityRequest;
import com.amazonaws.services.ec2.AmazonEC2;
import com.amazonaws.services.ec2.AmazonEC2ClientBuilder;
import com.amazonaws.services.ec2.model.DescribeInstancesRequest;
import com.amazonaws.services.ec2.model.Reservation;

import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.logging.Logger;

/**
 * Complexity-weighted reactive auto scaler.
 *
 * Monitors the average pending complexity per worker (sum of estimated
 * complexity scores of in-flight requests divided by the number of workers)
 * and adjusts the ASG desired capacity accordingly.
 *
 * Scale-up  — when avgPendingComplexity > SCALE_UP_COMPLEXITY_THRESHOLD
 *              and the scale-up cooldown has elapsed (prevents launching
 *              multiple instances before any one is InService).
 * Scale-down — when avgPendingComplexity < SCALE_DOWN_COMPLEXITY_THRESHOLD
 *              for SCALE_DOWN_PATIENCE consecutive checks (~90 s of low load).
 */
public class AutoScaler implements Runnable {

    private static final Logger LOG = Logger.getLogger(AutoScaler.class.getName());

    private static final int  CHECK_INTERVAL_MS  = 30_000;

    private static final long SCALE_UP_COMPLEXITY_THRESHOLD   = 500_000_000L;
    private static final long SCALE_DOWN_COMPLEXITY_THRESHOLD =  50_000_000L;

    private static final long SCALE_UP_COOLDOWN_MS = 90_000L; // EC2 cold-start time
    private static final int  SCALE_DOWN_PATIENCE  = 3;       // consecutive low checks before shrink
    private static final int  MIN_WORKERS          = 1;
    private static final int  MAX_WORKERS          = 5;

    private final LoadBalancer    lb;
    private final String          asgName;
    private final AmazonAutoScaling asClient;
    private final AmazonEC2        ec2Client;

    private int  belowThresholdCount = 0;
    private long lastScaleUpTime     = 0L;

    public AutoScaler(LoadBalancer lb, String asgName) {
        this.lb        = lb;
        this.asgName   = asgName;
        this.asClient  = AmazonAutoScalingClientBuilder.defaultClient();
        this.ec2Client = AmazonEC2ClientBuilder.defaultClient();
    }

    @Override
    public void run() {
        LOG.info("AutoScaler started for ASG: " + asgName);
        while (!Thread.currentThread().isInterrupted()) {
            try {
                Thread.sleep(CHECK_INTERVAL_MS);
                tick();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                break;
            } catch (Exception e) {
                LOG.warning("AutoScaler error: " + e.getMessage());
            }
        }
    }

    private void tick() {
        syncWorkersFromAsg();

        List<WorkerInfo> workers = lb.getWorkers();
        if (workers.isEmpty()) {
            LOG.info("AutoScaler: no healthy workers — ensuring MIN_WORKERS=" + MIN_WORKERS);
            setDesiredCapacity(MIN_WORKERS);
            belowThresholdCount = 0;
            return;
        }

        long totalPending = workers.stream().mapToLong(WorkerInfo::getPendingComplexity).sum();
        int  currentSize  = workers.size();
        long avgPending   = totalPending / currentSize;
        long now          = System.currentTimeMillis();

        LOG.info(String.format(
            "AutoScaler: workers=%d, totalPending=%d, avgPending=%d, belowCount=%d",
            currentSize, totalPending, avgPending, belowThresholdCount));

        if (avgPending > SCALE_UP_COMPLEXITY_THRESHOLD
                && currentSize < MAX_WORKERS
                && (now - lastScaleUpTime) > SCALE_UP_COOLDOWN_MS) {

            int newSize = Math.min(currentSize + 1, MAX_WORKERS);
            LOG.info("Scaling UP to " + newSize + " (avgPending=" + avgPending + ")");
            setDesiredCapacity(newSize);
            lastScaleUpTime     = now;
            belowThresholdCount = 0;

        } else if (avgPending < SCALE_DOWN_COMPLEXITY_THRESHOLD && currentSize > MIN_WORKERS) {

            belowThresholdCount++;
            if (belowThresholdCount >= SCALE_DOWN_PATIENCE) {
                int newSize = Math.max(currentSize - 1, MIN_WORKERS);
                LOG.info("Scaling DOWN to " + newSize + " (avgPending=" + avgPending + ")");
                setDesiredCapacity(newSize);
                belowThresholdCount = 0;
            }

        } else {
            belowThresholdCount = 0;
        }
    }

    /**
     * Reconcile the LB's worker list with the ASG's currently InService instances.
     */
    private void syncWorkersFromAsg() {
        try {
            AutoScalingGroup asg = asClient.describeAutoScalingGroups(
                new DescribeAutoScalingGroupsRequest().withAutoScalingGroupNames(asgName)
            ).getAutoScalingGroups().stream().findFirst().orElse(null);

            if (asg == null) {
                LOG.warning("ASG not found: " + asgName);
                return;
            }

            Set<String> inServiceIds = new HashSet<>();
            for (Instance inst : asg.getInstances()) {
                if ("InService".equals(inst.getLifecycleState())) {
                    inServiceIds.add(inst.getInstanceId());
                }
            }

            // Remove workers that left the ASG
            Set<String> knownIds = new HashSet<>();
            for (WorkerInfo w : lb.getWorkers()) {
                knownIds.add(w.getInstanceId());
                if (!inServiceIds.contains(w.getInstanceId())) {
                    LOG.info("Removing worker: " + w.getInstanceId());
                    lb.removeWorker(w.getInstanceId());
                }
            }

            // Add newly InService instances
            for (String id : inServiceIds) {
                if (!knownIds.contains(id)) {
                    String ip = resolvePublicIp(id);
                    if (ip != null) {
                        LOG.info("Adding new worker: " + id + " @ " + ip);
                        lb.addWorker(new WorkerInfo(id, ip, LoadBalancer.WORKER_PORT));
                    }
                }
            }
        } catch (Exception e) {
            LOG.warning("syncWorkersFromAsg failed: " + e.getMessage());
        }
    }

    private String resolvePublicIp(String instanceId) {
        try {
            List<Reservation> reservations = ec2Client.describeInstances(
                new DescribeInstancesRequest().withInstanceIds(instanceId)
            ).getReservations();
            if (!reservations.isEmpty() && !reservations.get(0).getInstances().isEmpty()) {
                return reservations.get(0).getInstances().get(0).getPublicIpAddress();
            }
        } catch (Exception e) {
            LOG.warning("resolvePublicIp failed for " + instanceId + ": " + e.getMessage());
        }
        return null;
    }

    private void setDesiredCapacity(int desired) {
        try {
            asClient.setDesiredCapacity(new SetDesiredCapacityRequest()
                .withAutoScalingGroupName(asgName)
                .withDesiredCapacity(desired));
            LOG.info("setDesiredCapacity(" + desired + ") sent to ASG " + asgName);
        } catch (Exception e) {
            LOG.warning("setDesiredCapacity failed: " + e.getMessage());
        }
    }
}
