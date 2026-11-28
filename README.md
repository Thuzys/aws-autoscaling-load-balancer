# Nature@Cloud

An elastic, self-scaling compute service on AWS. Clients send CPU-heavy scientific workloads
(Julia-set fractals, Gray-Scott reaction-diffusion simulations and DNA sequence matching), and the
system decides **where** each request should run, **how many** workers it needs, and **when** to
burst to serverless.

Built in Java 11 as a group project for the Cloud Computing and Virtualization course at
Instituto Superior Técnico (2025/26).

## Architecture

```
                    ┌──────────────────────────────────────────┐
Client ── HTTP ──▶  │  Load Balancer + Auto Scaler (EC2)       │
                    │  · estimates request complexity          │
                    │  · routes to least-loaded worker (LPC)   │
                    │  · grows/shrinks the Auto Scaling Group  │
                    └───────┬──────────────────┬───────────────┘
                            │                  │ all workers saturated
                            ▼                  ▼
              ┌──────────────────────┐   ┌────────────────┐
              │ Worker EC2 instances │   │  AWS Lambda    │
              │ (Auto Scaling Group) │   │  (overflow)    │
              │ WebServer + Javassist│   └────────────────┘
              │ instrumentation agent│
              └──────────┬───────────┘
                         │ per-request complexity metrics (async)
                         ▼
                ┌──────────────────┐
                │    DynamoDB      │ ◀── read by the LB on cache miss
                └──────────────────┘
```

## Key design points

- **Measuring real work with bytecode instrumentation.** A Javassist agent rewrites the workload
  classes at load time to count executed instructions, basic blocks and method calls per request.
  Counters are kept per thread in a `ConcurrentHashMap` (not `ThreadLocal`), because the worker's
  cached thread pool never destroys threads.
- **Least Pending Complexity (LPC) load balancing.** Round-robin treats a multi-second DNA alignment
  and a 50 ms fractal as equal. The load balancer instead tracks the pending complexity of every
  worker and sends each request to the one with the least outstanding work.
- **Complexity estimates from a metrics store.** Workers push each request's measured complexity to
  DynamoDB through a bounded, asynchronous queue, so request threads never wait on DynamoDB. The load
  balancer estimates incoming requests from a local cache (5-minute TTL), then DynamoDB, then a
  parameter-based heuristic for cold starts.
- **Complexity-weighted auto scaling.** The auto scaler scales on average pending complexity per
  worker, not CPU. Scale-up has a 90 s cooldown (about EC2 boot time) to avoid over-provisioning,
  and scale-down waits for 3 consecutive low readings to avoid oscillation.
- **Lambda for bursts.** When every worker is saturated, or a single request is too large, the load
  balancer invokes the matching AWS Lambda function directly. Lambda absorbs the spike while new
  EC2 workers boot, and traffic returns to the cheaper EC2 workers once they are in service.

The reasoning behind each choice is in [`docs/DESIGN_DECISIONS.md`](docs/DESIGN_DECISIONS.md) and
[`docs/LB_AS_DESIGN.md`](docs/LB_AS_DESIGN.md). [`docs/CHECKPOINT_NOTES.md`](docs/CHECKPOINT_NOTES.md)
describes the earlier version based on AWS's own Classic ELB and CloudWatch alarms.

## Modules

| Module | Role |
|---|---|
| `javassist` | Instrumentation agent, per-thread instruction counter (`ICount`), metrics logger |
| `fractals`, `grayscott`, `dna` | Workloads, each with an HTTP handler and an AWS Lambda handler |
| `webserver` | Worker HTTP server and asynchronous DynamoDB metrics writer |
| `loadbalancer` | LPC load balancer, metrics-store client and auto scaler |
| `common` | Shared request-parameter parsing |

## Build

Requires Java 11 and Maven.

```bash
mvn clean package
```

Each module produces a self-contained JAR.

## Deploy

The scripts in `scripts/` use the AWS CLI to build the worker image, then create and tear down the
deployment. Copy the example configuration and fill in your own AWS values:

```bash
cp scripts/config.example.sh scripts/config.sh   # git-ignored, never commit it
cd scripts
./create-image.sh
./launch-deployment-template.sh
# ...
./terminate-deployment-template.sh
```

Running this creates billable AWS resources. Tear them down when you are done.
