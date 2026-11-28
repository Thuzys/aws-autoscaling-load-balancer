package pt.ulisboa.tecnico.cnv.loadbalancer;

import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Tracks the state of a single VM worker.
 */
public class WorkerInfo {

    private final String instanceId;
    private final String ip;
    private final int port;
    private final AtomicInteger activeRequests = new AtomicInteger(0);
    private final AtomicLong pendingComplexity = new AtomicLong(0);

    public WorkerInfo(String instanceId, String ip, int port) {
        this.instanceId = instanceId;
        this.ip = ip;
        this.port = port;
    }

    public String getInstanceId() { return instanceId; }
    public String getIp()        { return ip; }
    public int getPort()         { return port; }
    public int getActiveRequests()   { return activeRequests.get(); }
    public long getPendingComplexity() { return pendingComplexity.get(); }

    public void incrementRequests()      { activeRequests.incrementAndGet(); }
    public void decrementRequests()      { activeRequests.decrementAndGet(); }
    public void addPendingComplexity(long c)    { pendingComplexity.addAndGet(c); }
    public void removePendingComplexity(long c) { pendingComplexity.addAndGet(-c); }

    public String getBaseUrl() {
        return "http://" + ip + ":" + port;
    }

    @Override
    public String toString() {
        return String.format("Worker[id=%s, ip=%s, port=%d, active=%d, pending=%d]",
            instanceId, ip, port, activeRequests.get(), pendingComplexity.get());
    }
}
