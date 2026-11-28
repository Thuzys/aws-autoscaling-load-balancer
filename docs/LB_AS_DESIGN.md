# Nature@Cloud — LB & AS Design Approach

> Based on project spec, FAQ, and analysis of the current
> `LoadBalancer.java`, `AutoScaler.java`, and `WorkerInfo.java`.

---

## 1. Complexity Score

Every completed request produces three ICount metrics. The single
**complexity score** that drives both the LB and the AS is:

```
score = ninsts × 0.7 + nblocks × 0.2 + nmethods × 0.1
```

| Metric | Weight | Rationale |
|---|---|---|
| `ninsts` (bytecode instructions) | 0.7 | Highest-resolution proxy for CPU work; correlates directly with problem size |
| `nblocks` (basic blocks) | 0.2 | Captures branch-heavy code paths not fully visible in raw instruction count |
| `nmethods` (method calls) | 0.1 | Reflects call-graph depth; low weight because it is a coarser signal |

The score is dimensionless and only meaningful as a relative number
(e.g., "this request is ~4× heavier than that one"). Absolute
thresholds must be calibrated experimentally (see §4.3).

---

## 2. Load Balancer

### 2.1 Current state (checkpoint)

`LoadBalancer.selectWorker()` uses **round-robin** (`AtomicInteger rrIndex`).
`WorkerInfo` tracks only `activeRequests` (raw request count).

**Problem:** a single XL DNA request and a single XS fractal request are
treated as equivalent load. Round-robin distributes requests evenly, not
work evenly.

---

### 2.2 Target strategy — Least Pending Complexity (LPC)

Each incoming request is routed to the worker with the **lowest total
estimated remaining work**, where "remaining work" is the sum of complexity
scores of all requests currently executing on that worker.

#### 2.2.1 Data changes in `WorkerInfo`

Add one field and two methods to `WorkerInfo.java`:

```java
private final AtomicLong pendingComplexity = new AtomicLong(0);

public long getPendingComplexity() { return pendingComplexity.get(); }
public void addPendingComplexity(long c)    { pendingComplexity.addAndGet(c); }
public void removePendingComplexity(long c) { pendingComplexity.addAndGet(-c); }
```

#### 2.2.2 Worker selection (replaces round-robin in `LoadBalancer`)

```
function selectWorkerLPC(estimatedComplexity):
    snapshot = workers (CopyOnWriteArrayList)
    if snapshot is empty:
        return null          // triggers Lambda fallback (§2.3)

    best = worker with min pendingComplexity in snapshot

    if best.pendingComplexity + estimatedComplexity > LAMBDA_OVERFLOW_THRESHOLD:
        return null          // worker pool is saturated → Lambda fallback

    return best
```

After selecting the worker and before forwarding:
```java
worker.addPendingComplexity(estimatedComplexity);
```
In the `finally` block (already present):
```java
worker.removePendingComplexity(estimatedComplexity);
```

#### 2.2.3 Estimating incoming request complexity

The LB does not yet know the complexity of a request — that is determined
only after it runs. The estimate comes from **historical data in the MSS**.

**Step 1 — Local cache (fast path)**

The LB maintains an in-memory `Map<String, Long> complexityCache` keyed by
a normalized parameter string (e.g., `"fractals|w=800|h=600|iter=100"`).
Cache entries expire after 5 minutes (or after N new DynamoDB writes for the
same type). This avoids a DynamoDB round-trip on every request.

**Step 2 — DynamoDB lookup (slow path, cache miss)**

Query the `NatureMetrics` table (§3) for recent records of the same
workload type and closest parameters. Compute the average complexity score
of the K nearest results. Store the result in the local cache.

**Step 3 — Parameter heuristic (cold start / no MSS data)**

If DynamoDB has no data yet, fall back to a parameter-derived estimate.
These are upper-bound approximations calibrated to produce a score in the
same ballpark as the formula above:

| Workload | Heuristic |
|---|---|
| fractals | `w × h × iterations × FRACTAL_COEFF` |
| grayscott | `size² × maxIterations × GS_COEFF` |
| dna | `len(seq1) × len(seq2) × minLength × DNA_COEFF` |

The coefficients (`FRACTAL_COEFF`, etc.) are constants derived by running
representative requests locally and comparing the heuristic output to the
real `score` from the formula. They need to be calibrated once and baked in
as constants.

#### 2.2.4 Full `forwardRequest` pseudocode

```
function forwardRequest(exchange):
    params = parse(exchange.getRequestURI())
    type   = extract workload type from path
    
    estimatedComplexity = estimateComplexity(type, params)
    
    worker = selectWorkerLPC(estimatedComplexity)
    if worker is null:
        invokeL ambda(exchange, type, params)   // §2.3
        return
    
    worker.addPendingComplexity(estimatedComplexity)
    try:
        response = httpClient.send(request to worker)
        send response back to client
    catch ConnectException:
        worker.removePendingComplexity(estimatedComplexity)
        removeWorker(worker.instanceId)
        forwardRequest(exchange)   // retry once
    finally:
        worker.removePendingComplexity(estimatedComplexity)
```

---

### 2.3 Lambda fallback

Route to Lambda when:
1. No VM workers are registered (`workers` list is empty), **or**
2. The least-loaded VM would exceed `LAMBDA_OVERFLOW_THRESHOLD` after
   accepting this request.

Lambda invocation is a direct AWS SDK call from the LB; the response is
streamed back to the client identically to a VM response. This is
transparent to the user.

**Cost vs latency tradeoff:**
- Lambda starts in ~ms; EC2 cold start is ~60–90 s.
- Lambda is more expensive per-instruction.
- Lambda should be used sparingly — only for overflow and burst, not as the
  primary path.

`LAMBDA_OVERFLOW_THRESHOLD` must be set so that Lambda is called only when
VMs are genuinely saturated (not just transiently busy). A reasonable
starting point: `3 × median(score of an XL request)`.

---

## 3. Metrics Storage System (MSS)

### 3.1 DynamoDB table: `NatureMetrics`

| Attribute | Type | Role |
|---|---|---|
| `workloadType` (PK) | S | `"fractals"` / `"grayscott"` / `"dna"` |
| `requestId` (SK) | S | UUID |
| `params` | S | JSON-encoded request parameters |
| `ninsts` | N | Raw instruction count |
| `nblocks` | N | Raw basic-block count |
| `nmethods` | N | Raw method count |
| `complexityScore` | N | `ninsts×0.7 + nblocks×0.2 + nmethods×0.1` |
| `timestamp` | N | Unix epoch ms |

**Write path:** Each worker handler calls `MetricsLogger.record(...)` at
request completion. The logger writes to a local CSV file (current state)
**and** — in the final delivery — pushes the record to DynamoDB
asynchronously (fire-and-forget using a bounded queue, so the handler
thread never blocks on DynamoDB latency).

**Read path (LB):** On cache miss, query DynamoDB:
```
aws dynamodb query
  --table-name NatureMetrics
  --key-condition-expression "workloadType = :t"
  --filter-expression "timestamp > :recent"
  --expression-attribute-values {":t": {"S": "fractals"}, ":recent": {"N": "<5min ago>"}}
  --limit 50
```
Average the `complexityScore` of the returned items. Cache the result.

**Why not query on every request?**
DynamoDB read latency (~5 ms p50) would add visible overhead to every LB
forward. The local cache (TTL 5 min, ~300 items) absorbs the vast majority
of reads for free.

---

## 4. Auto Scaler

### 4.1 Current state (checkpoint)

The AS triggers on `avgActive` (raw request count per worker):
- Scale up if `avgActive > 3.0`
- Scale down if `avgActive < 0.5` for 3 consecutive 30-second checks

**Problem:** Same as the LB — a single XL DNA request counts the same as a
single XS fractal. The AS can leave workers idle (a few very heavy
requests) or fire a new instance for many lightweight requests that finish
in milliseconds.

---

### 4.2 Target strategy — Complexity-weighted reactive scaling

Replace the raw `avgActive` metric with **average pending complexity per
worker** (`avgPendingComplexity`), derived from the `pendingComplexity`
fields that the LB now maintains in `WorkerInfo`.

```
totalPendingComplexity = sum(w.pendingComplexity for w in workers)
avgPendingComplexity   = totalPendingComplexity / numWorkers
```

#### 4.2.1 Scale-up rule

```
if avgPendingComplexity > SCALE_UP_COMPLEXITY_THRESHOLD
   AND numWorkers < MAX_WORKERS
   AND now - lastScaleUpTime > SCALE_UP_COOLDOWN_MS:

    setDesiredCapacity(numWorkers + 1)
    lastScaleUpTime = now
    belowThresholdCount = 0
```

**Why a scale-up cooldown?**
EC2 instances take ~60–90 s to become `InService`. Without a cooldown the
AS could fire multiple scale-up events in rapid succession before any new
worker has joined, overshooting the desired size. `SCALE_UP_COOLDOWN_MS =
90_000` (90 s) prevents this.

#### 4.2.2 Scale-down rule

```
if avgPendingComplexity < SCALE_DOWN_COMPLEXITY_THRESHOLD
   AND numWorkers > MIN_WORKERS:

    belowThresholdCount++
    if belowThresholdCount >= SCALE_DOWN_PATIENCE:
        setDesiredCapacity(numWorkers - 1)
        belowThresholdCount = 0
else:
    belowThresholdCount = 0
```

`SCALE_DOWN_PATIENCE = 3` (same as checkpoint) — requires ~90 s of
sustained low load before removing an instance. This avoids thrashing when
a burst of requests finishes at once.

#### 4.2.3 Full tick pseudocode

```
function tick():
    syncWorkersFromAsg()       // reconcile LB worker list with ASG (existing)

    workers = lb.getWorkers()
    if workers is empty:
        setDesiredCapacity(MIN_WORKERS)
        belowThresholdCount = 0
        return

    totalPending = sum(w.getPendingComplexity() for w in workers)
    avgPending   = totalPending / workers.size()
    currentSize  = workers.size()

    log("workers=%d, totalPending=%.0f, avgPending=%.0f", currentSize, totalPending, avgPending)

    if avgPending > SCALE_UP_COMPLEXITY_THRESHOLD
       AND currentSize < MAX_WORKERS
       AND (now - lastScaleUpTime) > SCALE_UP_COOLDOWN_MS:
        setDesiredCapacity(currentSize + 1)
        lastScaleUpTime = now
        belowThresholdCount = 0

    else if avgPending < SCALE_DOWN_COMPLEXITY_THRESHOLD
            AND currentSize > MIN_WORKERS:
        belowThresholdCount++
        if belowThresholdCount >= SCALE_DOWN_PATIENCE:
            setDesiredCapacity(currentSize - 1)
            belowThresholdCount = 0
    else:
        belowThresholdCount = 0
```

---

### 4.3 Threshold calibration

The thresholds `SCALE_UP_COMPLEXITY_THRESHOLD` and
`SCALE_DOWN_COMPLEXITY_THRESHOLD` must be derived experimentally. The
procedure:

1. Run representative requests locally with the ICount agent active.
2. Record the `complexityScore` for each size class (XS → XL) for each
   workload type.
3. Decide: "one worker should handle at most N concurrent medium requests
   before we scale up." Multiply N by the median score of a medium request
   to get `SCALE_UP_COMPLEXITY_THRESHOLD`.
4. Set `SCALE_DOWN_COMPLEXITY_THRESHOLD` to ~10% of `SCALE_UP` so there is
   a dead zone that prevents oscillation.

Example rough starting values (to be replaced with measured data):

| Constant | Suggested start | Meaning |
|---|---|---|
| `SCALE_UP_COMPLEXITY_THRESHOLD` | 50 000 000 | ~50 M instructions avg per worker |
| `SCALE_DOWN_COMPLEXITY_THRESHOLD` | 5 000 000 | ~5 M instructions avg per worker |
| `SCALE_UP_COOLDOWN_MS` | 90 000 | 90 s (EC2 startup time) |
| `SCALE_DOWN_PATIENCE` | 3 | 3 checks × 30 s = 90 s of sustained low load |
| `LAMBDA_OVERFLOW_THRESHOLD` | 150 000 000 | 3 × typical XL score |

---

## 5. Request routing flow

```
Request arrives
│
├─ EC2 workers available and not saturated → route to least-loaded worker (LPC)
│
└─ All workers saturated (pendingComplexity > LAMBDA_OVERFLOW_THRESHOLD)
        │
        ├─ LB → invoke Lambda immediately (handles this request now)
        │
        └─ AS (independently, next tick) → "avgPendingComplexity > SCALE_UP_THRESHOLD"
                                         → setDesiredCapacity(n+1)
                                         → new EC2 worker joins pool ~90s later
```

**Key principle:** the LB only routes to workers that already exist — it
never launches EC2 instances. Lambda absorbs burst traffic while the AS
catches up by provisioning new workers. Once the new EC2 instance is
`InService`, future requests flow back to EC2 (cheaper per request).

---

## 6. Summary of code changes required

| File | Change |
|---|---|
| `WorkerInfo.java` | Add `pendingComplexity: AtomicLong`, `addPendingComplexity()`, `removePendingComplexity()` |
| `LoadBalancer.java` | Replace `selectWorker()` (round-robin) with `selectWorkerLPC(long est)`; add `estimateComplexity()`; add complexity cache; add Lambda invocation fallback; update `forwardRequest()` to add/remove pendingComplexity |
| `AutoScaler.java` | Replace `avgActive` metric with `avgPendingComplexity`; add `lastScaleUpTime` cooldown; keep `belowThresholdCount` patience for scale-down |
| `MetricsLogger.java` | Add async DynamoDB write path alongside existing CSV write |
| New: `MssClient.java` | DynamoDB read wrapper used by `estimateComplexity()` in the LB; manages the local complexity cache |