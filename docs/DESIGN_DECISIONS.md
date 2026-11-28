# Nature@Cloud — Design & Implementation Decisions

**Group:** cnv26-g25  
**Checkpoint deadline:** May 22nd, 23:59  
**Report deadline:** May 23rd, 23:59

---

## 1. Project Structure

The project is organised as a Maven multi-module build:

| Module | Role |
|---|---|
| `javassist` | Bytecode instrumentation agent + `ICount` tool + `MetricsLogger` (CSV + DynamoDB) |
| `fractals` | Julia-set fractal workload + HTTP/Lambda handler |
| `grayscott` | Gray-Scott reaction-diffusion workload + HTTP/Lambda handler |
| `dna` | DNA genome matcher workload + HTTP/Lambda handler |
| `webserver` | Worker web server — registers all three handlers on port 8000 |
| `loadbalancer` | LPC load balancer + complexity-weighted Auto Scaler (port 8080) |

**Why this split?**  
The specification requires workers and a load balancer to be independent deployable units. Keeping them in separate modules allows us to build a fat JAR for each one independently and deploy them to different EC2 instances.

---

## 2. Multi-threaded Worker

The `WebServer` uses `Executors.newCachedThreadPool()` as its executor.

**Why cached thread pool?**  
Each HTTP request arrives on a separate thread from the pool, which means concurrent requests do not block each other. A cached pool grows dynamically under load and recycles idle threads, making it a natural fit for a web server with bursty traffic.

---

## 3. Instrumentation: Thread-safe ICount

### Problem with the original ICount
The provided `ICount` used plain `static long` fields (`nblocks`, `nmethods`, `ninsts`). In a multi-threaded server, all requests would accumulate into the same counters, making it impossible to attribute metrics to individual requests.

### Solution: ConcurrentHashMap keyed by thread ID
All three counters are stored in `ConcurrentHashMap<Long, Long>` maps keyed by `Thread.currentThread().getId()`. Each request thread reads and writes only its own entry.

**Why ConcurrentHashMap over ThreadLocal?**
`ThreadLocal` ties data to the thread object itself and is cleaned up when the thread dies — which never happens with a cached thread pool. Entries would accumulate silently. A `ConcurrentHashMap` makes the per-thread state explicit and externally visible.

**Public API (used by handlers):**
```java
ICount.startRequest();          // reset this thread's counters
ICount.getInstructionCount();   // bytecode instructions executed
ICount.getBasicBlockCount();    // basic blocks executed
ICount.getMethodCount();        // methods executed
```

**Why instructions (ninsts) as the primary complexity metric?**  
The number of executed bytecode instructions is a faithful proxy for CPU work: it is architecture-independent, not affected by GC pauses or OS scheduling, and correlates well with wall-clock time at a fixed load level.

---

## 4. Complexity Score

Every completed request produces a single dimensionless **complexity score** used by both the LB and the AS:

```
score = ninsts × 0.7 + nblocks × 0.2 + nmethods × 0.1
```

| Metric | Weight | Rationale |
|---|---|---|
| `ninsts` (bytecode instructions) | 0.7 | Highest-resolution proxy for CPU work |
| `nblocks` (basic blocks) | 0.2 | Captures branch-heavy paths not visible in raw instruction count |
| `nmethods` (method calls) | 0.1 | Reflects call-graph depth; low weight as it is a coarser signal |

The score is only meaningful as a relative number. Absolute thresholds are calibrated experimentally (see §7.3).

---

## 5. Metrics Storage System (MSS)

### 5.1 DynamoDB table: `NatureMetrics`

| Attribute | Type | Role |
|---|---|---|
| `workloadType` (PK) | S | `"fractals"` / `"grayscott"` / `"dna"` |
| `requestId` (SK) | S | UUID |
| `params` | S | Raw query string of the request |
| `ninsts` | N | Raw instruction count |
| `nblocks` | N | Raw basic-block count |
| `nmethods` | N | Raw method count |
| `complexityScore` | N | `ninsts×0.7 + nblocks×0.2 + nmethods×0.1` |
| `timestamp` | N | Unix epoch ms |

### 5.2 Write path — MetricsLogger (worker side)

`MetricsLogger.record(...)` is called by each handler at request completion. It:
1. **Synchronously** appends a CSV line to `output/metrics.log` (for local debugging).
2. **Asynchronously** enqueues the record to a bounded `LinkedBlockingQueue<Object[]>` (capacity 1000) and returns immediately — the handler thread never blocks on DynamoDB latency.

A single daemon background thread drains the queue and calls `DynamoDB.putItem(...)`. If DynamoDB is unreachable the write is dropped with a warning (CSV is still written). The DynamoDB write path is enabled only when the `DYNAMODB_TABLE` environment variable is set.

**Why fire-and-forget with a bounded queue?**  
DynamoDB `putItem` takes ~5 ms p50. Blocking the handler thread on every request would add visible latency to every response. The bounded queue prevents unbounded memory growth under sustained high load.

### 5.3 Read path — MssClient (LB side)

`MssClient.estimateComplexity(workloadType, params)` follows a three-level lookup:

1. **Local cache (fast path):** a `ConcurrentHashMap<String, CacheEntry>` keyed by workload type with 5-minute TTL. Avoids a DynamoDB round-trip on every request.
2. **DynamoDB query (slow path, cache miss):** queries `NatureMetrics` for records of the same workload type with `timestamp > now − 5 min`, averages their `complexityScore`. Enabled only when `DYNAMODB_TABLE` is set.
3. **Parameter heuristic (cold start / no MSS data):** if DynamoDB returns no rows, uses a parameter-derived estimate:

| Workload | Heuristic |
|---|---|
| fractals | `w × h × iterations × 0.10` |
| grayscott | `size² × maxIterations × 0.015` |
| dna | `len(seq1) × len(seq2) × minLength × 0.001 + minLength × 1_000_000` |

The coefficients were set to produce values in the same order of magnitude as the scaling thresholds; they should be recalibrated after collecting real ICount data.

---

## 6. Load Balancer

### 6.1 Architecture

`LoadBalancer` is a standalone Java HTTP server (port 8080, configurable via `LB_PORT`) that:
- Accepts requests on `/fractals`, `/grayscott`, `/dna`
- Selects a worker via **Least Pending Complexity (LPC)** and forwards the request using Java 11's `HttpClient`
- Tracks in-flight load via `WorkerInfo.pendingComplexity` (not raw request count)
- Falls back to **AWS Lambda** when all workers are saturated
- Removes unhealthy workers on connection failure (with one retry)

### 6.2 Worker discovery

- **Static mode:** set `WORKERS=ip1:port1,ip2:port2,...` (useful for local testing)
- **Dynamic mode:** `AutoScaler` calls `lb.addWorker()` / `lb.removeWorker()` as EC2 instances join or leave the ASG

### 6.3 Scheduling strategy — Least Pending Complexity (LPC)

Each worker maintains an `AtomicLong pendingComplexity` = sum of estimated complexity scores of all currently in-flight requests.

**Selection:**
```
best = worker with min(pendingComplexity)
if best.pendingComplexity + estimatedComplexity > LAMBDA_OVERFLOW_THRESHOLD (150 M):
    return null  →  Lambda fallback
return best
```

Before forwarding: `worker.addPendingComplexity(estimated)`.  
In the `finally` block: `worker.removePendingComplexity(estimated)`.

**Why LPC over round-robin?**  
Round-robin treats a 5-second DNA alignment and a 50 ms fractal as identical load. LPC distributes *work*, not *requests*, so a worker that is already running heavy jobs will not receive additional heavy jobs until it catches up.

**Why estimated complexity (not measured)?**  
The real complexity is known only after the request completes. The LB uses the MSS estimate (DynamoDB average or heuristic) as a pre-routing proxy. The estimate does not need to be exact — it only needs to rank workers correctly relative to each other.

### 6.4 Lambda fallback

The LB invokes Lambda when:
1. The worker pool is **empty** (no InService instances), **or**
2. The least-loaded worker would **exceed `LAMBDA_OVERFLOW_THRESHOLD`** (150 M) after accepting the request.

Lambda invocation is synchronous (`InvokeRequest` with `RequestResponse` invocation type). The function name is read from env vars `LAMBDA_FRACTALS_FUNCTION`, `LAMBDA_GRAYSCOTT_FUNCTION`, `LAMBDA_DNA_FUNCTION`. The response (a JSON-encoded string) is deserialized and streamed back to the client identically to a VM response.

**Why Lambda for overflow, not as primary path?**  
Lambda starts in milliseconds (no cold-start penalty for pre-warmed functions) but costs more per instruction than EC2. EC2 handles the baseline load cheaply; Lambda absorbs burst traffic while the AS provisions new instances.

---

## 7. Auto Scaler

### 7.1 Architecture

`AutoScaler` runs as a background daemon thread (period: 30 s) and adjusts the ASG desired capacity based on **average pending complexity per worker** (`avgPendingComplexity`).

### 7.2 Scaling policy

```
totalPending = Σ w.pendingComplexity  for all InService workers
avgPending   = totalPending / numWorkers
```

| Condition | Action |
|---|---|
| `avgPending > 50 M` AND `workers < 5` AND `>90 s since last scale-up` | Increase desired capacity by 1 |
| `avgPending < 5 M` AND `workers > 1` for 3 consecutive checks | Decrease desired capacity by 1 |

### 7.3 Threshold values

| Constant | Value | Meaning |
|---|---|---|
| `SCALE_UP_COMPLEXITY_THRESHOLD` | 50 000 000 | ~10 concurrent medium requests per worker → scale up |
| `SCALE_DOWN_COMPLEXITY_THRESHOLD` | 5 000 000 | ~1 medium request per worker → scale down |
| `SCALE_UP_COOLDOWN_MS` | 90 000 ms | EC2 cold-start time; prevents multi-launch before any instance is InService |
| `SCALE_DOWN_PATIENCE` | 3 checks | 90 s of sustained low load before shrinking |
| `MIN_WORKERS` | 1 | Always keep at least one instance running |
| `MAX_WORKERS` | 5 | Hard cap on pool size |
| `LAMBDA_OVERFLOW_THRESHOLD` | 150 000 000 | ≈ 3 × typical XL request score |

These constants were derived from the heuristic complexity estimates and should be recalibrated after collecting real ICount measurements.

**Why a scale-up cooldown?**  
Without a cooldown, the AS could fire three scale-up events in rapid succession before any new worker is InService, overshooting the required size. The 90 s cooldown matches the EC2 cold-start time so at most one new instance is in flight at any time.

**Why patience for scale-down?**  
Scale-up must be fast to avoid user-visible latency. Scale-down can be conservative because terminating and relaunching costs real startup time (~90 s) and money. Requiring 3 consecutive low-load checks (~90 s of sustained low load) avoids thrashing when a burst of requests finishes simultaneously.

**Why complexity, not CPU (CloudWatch)?**  
CloudWatch CPU metrics have a 1-minute publication lag, whereas `pendingComplexity` is updated in-process with zero latency. Under sudden burst traffic, a 1-minute lag can cause the AS to react too late.

### 7.4 Worker reconciliation

Every tick, `AutoScaler.syncWorkersFromAsg()`:
1. Queries the ASG for instances in `InService` state.
2. Removes from the LB any workers whose EC2 instance is no longer InService.
3. Adds new InService instances (resolving their public IP via EC2 `DescribeInstances`).

---

## 8. AWS Deployment Plan

1. **AMI:** An EC2 instance is manually configured to install Java 11, copy the webserver fat JAR, and set a `systemd` unit that runs the webserver on startup (with the Javassist agent). A snapshot AMI is created from this instance.
2. **Auto Scaling Group:** References the AMI, target VPC/subnets, min=1 / max=5. The LB and AS code run on a separate EC2 instance.
3. **Security groups:** Workers allow inbound TCP on port 8000 from the LB's security group. The LB allows inbound TCP on port 8080 from the world.
4. **Instance type:** `t3.micro` for both workers and LB (per spec).
5. **DynamoDB table:** `NatureMetrics` with partition key `workloadType` (S) and sort key `requestId` (S). Provisioned on-demand to avoid capacity planning overhead.
6. **Lambda functions:** One function per workload type (`FractalsHandler`, `GrayScottHandler`, `DnaHandler`). The LB reads their names from `LAMBDA_FRACTALS_FUNCTION`, `LAMBDA_GRAYSCOTT_FUNCTION`, `LAMBDA_DNA_FUNCTION` env vars.

### Required environment variables

| Variable | Set on | Value |
|---|---|---|
| `DYNAMODB_TABLE` | Workers + LB | `NatureMetrics` |
| `ASG_NAME` | LB | Auto Scaling Group name |
| `LAMBDA_FRACTALS_FUNCTION` | LB | Lambda function name |
| `LAMBDA_GRAYSCOTT_FUNCTION` | LB | Lambda function name |
| `LAMBDA_DNA_FUNCTION` | LB | Lambda function name |
| `LB_PORT` | LB | `8080` (default) |
| `WORKER_PORT` | LB | `8000` (default) |

---

## 9. Implementation Status

| Component | Status | Notes |
|---|---|---|
| Multi-threaded worker | Done | CachedThreadPool; ICount per-thread isolation |
| Instrumentation (ICount) | Done | ConcurrentHashMap keyed by thread ID |
| MetricsLogger — CSV | Done | Synchronised append to `output/metrics.log` |
| MetricsLogger — DynamoDB | Done | Async fire-and-forget via bounded queue + daemon thread |
| MssClient (LB-side MSS read) | Done | Cache → DynamoDB → heuristic; 5-min TTL |
| Load balancer — LPC routing | Done | Replaces round-robin; uses `WorkerInfo.pendingComplexity` |
| Load balancer — Lambda fallback | Done | Triggered on empty pool or `pendingComplexity > 150 M` |
| Auto Scaler — complexity metric | Done | `avgPendingComplexity` replaces `avgActive` |
| Auto Scaler — scale-up cooldown | Done | 90 s cooldown prevents multi-launch |
| AWS deployment | Pending | Scripts exist; needs AMI + ASG creation |
| Threshold calibration | Pending | Requires real ICount measurements from representative requests |
