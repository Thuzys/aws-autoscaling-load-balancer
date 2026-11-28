# Nature@Cloud — Group cnv26-g25

## 1. Project Structure

The project is a Maven multi-module build. Each module produces a self-contained fat JAR.

| Module | Role |
|---|---|
| `javassist` | Bytecode instrumentation agent (`JavassistAgent`), `ICount` tool, `MetricsLogger` |
| `fractals` | Julia-set fractal workload + HTTP handler (`FractalsHandler`) |
| `grayscott` | Gray-Scott reaction-diffusion workload + HTTP handler (`GrayScottHandler`) |
| `dna` | DNA genome matcher workload + HTTP handler (`DnaHandler`) |
| `webserver` | Worker web server — registers all three handlers on port 8000 |
| `loadbalancer` | Round-robin load balancer + in-process auto scaler (port 8080) |

### Build

```bash
export JAVA_HOME=<path to Java 11>
mvn clean package
```

---

## 2. System Architecture

```
Client
  │
  ▼
AWS Classic ELB  (CNV-LoadBalancer, port 80 → 8000)
  │
  ▼
Worker EC2 Instances  (Auto Scaling Group: CNV-AutoScalingGroup)
  │  WebServer (port 8000)  +  Javassist ICount agent
  │  handlers: /fractals  /grayscott  /dna  /test
  │  metrics written to: output/metrics.log (CSV)
  │
  └─ (checkpoint: AWS own ELB + CloudWatch alarms drive scaling)
     (final: custom LoadBalancer on separate EC2 + AutoScaler use complexity estimates from DynamoDB)
```

At checkpoint, the AWS Classic ELB and AWS CloudWatch alarms handle load balancing and auto-scaling respectively. The custom `LoadBalancer` and `AutoScaler` modules are developed and deployed but the AWS-managed stack is used as the primary path.

---

## 3. Bytecode Instrumentation

### 3.1 JavassistAgent

`javassist/src/main/java/.../JavassistAgent.java` — a Java instrumentation agent loaded at JVM startup via `-javaagent`. It rewrites bytecode of the target packages (fractals, grayscott, dna) to inject counter increments at every basic block and method entry.

Launch command on worker:
```
java -cp webserver.jar \
     -Xbootclasspath/a:javassist.jar \
     -Dmetrics.dir=/home/ec2-user/output \
     -javaagent:webserver.jar=ICount:pt.ulisboa.tecnico.cnv.fractals,pt.ulisboa.tecnico.cnv.grayscott,pt.ulisboa.tecnico.cnv.dna:output \
     pt.ulisboa.tecnico.cnv.webserver.WebServer
```

### 3.2 ICount — thread-safe instruction counter

The original `ICount` used plain `static long` fields which would mix counters across concurrent requests. Our implementation uses three `ConcurrentHashMap<Long, Long>` maps keyed by `Thread.currentThread().getId()`, so each request thread maintains independent counters.

Public API called by handlers:
```java
ICount.startRequest();          // reset this thread's counters at request start
ICount.getInstructionCount();   // bytecode instructions executed by this thread
ICount.getBasicBlockCount();    // basic blocks executed
ICount.getMethodCount();        // methods invoked
```

**Why `ConcurrentHashMap` over `ThreadLocal`:** The server uses a cached thread pool; threads are never destroyed, so `ThreadLocal` entries would accumulate without bound and could not be inspected externally. The map makes per-thread state visible and auditable.

### 3.3 MetricsLogger

Appends one CSV line per completed request to `output/metrics.log`:

```
timestamp,requestType,params,ninsts,nblocks,nmethods
```

Writes are `synchronized` to prevent interleaving from concurrent handler threads. The log directory is configurable via the `metrics.dir` JVM property.

Each handler calls:
1. `ICount.startRequest()` — before the workload
2. Workload execution (instrumented by agent)
3. `MetricsLogger.record(type, queryString, ninsts, nblocks, nmethods)` — after the workload

**Planned final state:** `MetricsLogger` will additionally push records asynchronously to an Amazon DynamoDB table (`NatureMetrics`) so the load balancer can query historical complexity data per workload type and parameter profile.

---

## 4. Web Server

`WebServer.java` creates a `com.sun.net.httpserver.HttpServer` on port 8000 with a `CachedThreadPool` executor. Each inbound HTTP request is handled on a separate pool thread, enabling full concurrency between simultaneous requests.

Registered contexts: `/fractals`, `/grayscott`, `/dna`, `/` (health check, returns 200).

---

## 5. Load Balancer (custom — final delivery)

`LoadBalancer.java` is a standalone HTTP server (port 8080) that forwards requests to worker instances.

**Checkpoint state:** round-robin selection using an `AtomicInteger` counter over a `CopyOnWriteArrayList` of `WorkerInfo` entries.

**Worker registry:** `AutoScaler` calls `lb.addWorker()` / `lb.removeWorker()` as EC2 instances join or leave the ASG. Workers can also be seeded via the `WORKERS=ip:port,...` environment variable for local testing.

**Planned final state — Least Pending Complexity (LPC):**
- Each `WorkerInfo` will carry an `AtomicLong pendingComplexity` field.
- Before forwarding, the LB estimates the incoming request's complexity from a local cache backed by DynamoDB (`NatureMetrics` table, queried on cache miss).
- The request is routed to the worker with the lowest `pendingComplexity`.
- If all workers exceed `LAMBDA_OVERFLOW_THRESHOLD`, the request is redirected to an AWS Lambda function (burst overflow).

---

## 6. Auto Scaler (custom — final delivery)

`AutoScaler.java` runs as a daemon thread (period: 30 s) inside the load balancer process.

### 6.1 Checkpoint policy (active requests per worker)

| Condition | Action |
|---|---|
| `avgActive > 3.0` AND `workers < 5` | `setDesiredCapacity(current + 1)` |
| `avgActive < 0.5` for 3 consecutive checks AND `workers > 1` | `setDesiredCapacity(current - 1)` |

**Why a patience counter for scale-down:** EC2 instance-hours are billed in full-hour increments. Requiring 3 consecutive low-load checks (~90 s) avoids oscillation under transient request bursts.

### 6.2 Worker reconciliation

Every tick, `syncWorkersFromAsg()`:
1. Queries the ASG for instances in `InService` state via the AWS SDK.
2. Removes from the LB any worker whose EC2 instance is no longer `InService`.
3. Resolves the public IP of new `InService` instances and registers them with the LB.

### 6.3 Planned final policy (complexity-weighted)

The final auto scaler will replace the raw active-request count with **average pending complexity per worker** (`sum(pendingComplexity) / numWorkers`), where complexity comes from the same `WorkerInfo.pendingComplexity` field maintained by the LB. Thresholds will be calibrated experimentally from ICount measurements of representative requests.

---

## 7. AWS System Configuration

### 7.1 EC2 Instance Configuration

| Parameter | Value |
|---|---|
| Instance type | `t3.micro` |
| AMI | Custom AMI built from Amazon Linux 2 with Java 11 (Amazon Corretto) and the webserver JAR pre-installed |
| Instance monitoring | Detailed monitoring enabled (required for CloudWatch alarms) |
| Startup | `/etc/rc.d/rc.local` launches the webserver JAR with the Javassist agent on boot |

### 7.2 Classic ELB (`CNV-LoadBalancer`)

| Parameter | Value |
|---|---|
| Protocol | HTTP |
| Load balancer port | 80 |
| Instance port | 8000 |
| Availability zone | `us-east-1a` |
| Health check target | `HTTP:8000/test` |
| Health check interval | 30 s |
| Healthy threshold | 10 consecutive successes |
| Unhealthy threshold | 2 consecutive failures |
| Timeout | 5 s |

### 7.3 Auto Scaling Group (`CNV-AutoScalingGroup`)

| Parameter | Value |
|---|---|
| Launch configuration/template | `CNV-LaunchConfiguration` / `CNV-LaunchTemplate` |
| Minimum size | 1 |
| Maximum size | 4 |
| Desired capacity (initial) | 1 |
| Health check type | ELB |
| Health check grace period | 60 s |
| Availability zone | `us-east-1a` |

### 7.4 CloudWatch Alarms and Scaling Policies

#### Scale-out

| Parameter | Value | Rationale |
|---|---|---|
| Policy name | `ScaleOut` |  |
| Adjustment | +1 instance | Incremental to avoid over-provisioning |
| Cooldown | 60 s | Minimum gap between scale-out events |
| Alarm metric | `CPUUtilization` (namespace `AWS/EC2`) |  |
| Statistic | Average across the ASG |  |
| Period | 60 s | Minimum CloudWatch granularity |
| Threshold | > 60 % | Workers are significantly loaded |
| Evaluation periods | 1 | Reacts after a single high-CPU minute |

#### Scale-in

| Parameter | Value | Rationale |
|---|---|---|
| Policy name | `ScaleIn` |  |
| Adjustment | −1 instance | Gradual to avoid removing too many workers at once |
| Cooldown | 120 s | Longer than scale-out to avoid oscillation |
| Alarm metric | `CPUUtilization` (namespace `AWS/EC2`) |  |
| Statistic | Average across the ASG |  |
| Period | 60 s |  |
| Threshold | < 30 % | Workers are lightly loaded |
| Evaluation periods | 3 | Requires 3 consecutive low-CPU minutes (~3 min of sustained low load) before terminating an instance |

**Design rationale:** Scale-out is configured to be fast (1 evaluation period, 60 s cooldown) because user-facing latency degrades immediately under overload. Scale-in is conservative (3 evaluation periods, 120 s cooldown) because EC2 instance-hours are billed in full-hour increments and premature termination followed by a new launch wastes startup time (~60–90 s) and money.

---

## 8. Metrics Storage — Current vs Final

| Aspect | Checkpoint | Final delivery |
|---|---|---|
| Storage | Local CSV file (`output/metrics.log`) on each worker | Amazon DynamoDB table `NatureMetrics` |
| Write path | `MetricsLogger.record()` — synchronised file append | Async fire-and-forget push to DynamoDB (bounded queue, no handler blocking) |
| Read path | Manual SSH + `cat output/metrics.log` | LB queries DynamoDB on cache miss to estimate incoming request complexity |

---

## 9. Planned Final Delivery Changes

| Component | Current | Planned |
|---|---|---|
| LB scheduling | Round-robin | Least Pending Complexity (LPC) with DynamoDB-backed estimates |
| AS metric | Active request count | Average pending complexity score |
| Metrics storage | Local CSV | DynamoDB (`NatureMetrics` table) |
| Lambda fallback | Not implemented | LB routes to Lambda when all EC2 workers exceed overflow threshold |
| AS strategy | Reactive thresholds | Complexity-weighted with scale-up cooldown equal to EC2 boot time |