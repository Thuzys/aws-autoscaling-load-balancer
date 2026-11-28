package pt.ulisboa.tecnico.cnv.loadbalancer;

import com.amazonaws.services.lambda.AWSLambda;
import com.amazonaws.services.lambda.AWSLambdaClientBuilder;
import com.amazonaws.services.lambda.model.InvokeRequest;
import com.amazonaws.services.lambda.model.InvokeResult;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpHandler;
import com.sun.net.httpserver.HttpServer;

import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.Executors;
import java.util.logging.Logger;

/**
 * Least-Pending-Complexity (LPC) load balancer.
 *
 * Routes each incoming request to the worker with the lowest total estimated
 * remaining work (sum of complexity scores of in-flight requests). Falls back
 * to AWS Lambda when all workers are saturated or no workers are available.
 */
public class LoadBalancer {

    private static final Logger LOG = Logger.getLogger(LoadBalancer.class.getName());

    static final int LB_PORT     = Integer.parseInt(System.getenv().getOrDefault("LB_PORT",     "8080"));
    static final int WORKER_PORT = Integer.parseInt(System.getenv().getOrDefault("WORKER_PORT", "8000"));

    /**
     * Route to Lambda when the least-loaded worker's pending complexity would
     * exceed this. Calibrated from measured DynamoDB scores: a t3.micro sustains
     * ~500M complexity/sec, so 1B ≈ 2s of queued work — a worker absorbs that,
     * and heavier bursts (e.g. a 9.5B grayscott) overflow to Lambda's elastic
     * capacity instead of stacking latency on one worker.
     */
    private static final long LAMBDA_OVERFLOW_THRESHOLD = 1_000_000_000L;

    /**
     * Per-request hard cap: a request whose estimated complexity exceeds this is
     * sent straight to Lambda even if a worker is idle, so a single enormous job
     * can't monopolise a t3.micro (~500M complexity/sec → 15B ≈ 30s). Set above
     * the heaviest observed workload (~9.58B grayscott) so normal heavy requests
     * still run on an idle/under-loaded worker.
     */
    private static final long SINGLE_REQUEST_LAMBDA_CAP = 15_000_000_000L;

    private final List<WorkerInfo> workers    = new CopyOnWriteArrayList<>();
    private final HttpClient       httpClient = HttpClient.newHttpClient();
    private final MssClient        mssClient  = new MssClient();
    private final ObjectMapper     mapper     = new ObjectMapper();
    private final AWSLambda        lambdaClient;

    private HttpServer server;

    // Lambda function names per workload type, read from environment
    private static final Map<String, String> LAMBDA_FUNCTIONS = new HashMap<>();
    static {
        String f = System.getenv("LAMBDA_FRACTALS_FUNCTION");
        String g = System.getenv("LAMBDA_GRAYSCOTT_FUNCTION");
        String d = System.getenv("LAMBDA_DNA_FUNCTION");
        if (f != null && !f.isBlank()) LAMBDA_FUNCTIONS.put("fractals",  f);
        if (g != null && !g.isBlank()) LAMBDA_FUNCTIONS.put("grayscott", g);
        if (d != null && !d.isBlank()) LAMBDA_FUNCTIONS.put("dna",       d);
    }

    public LoadBalancer() {
        AWSLambda lc = null;
        if (!LAMBDA_FUNCTIONS.isEmpty()) {
            try {
                lc = AWSLambdaClientBuilder.defaultClient();
                LOG.info("Lambda client ready, functions: " + LAMBDA_FUNCTIONS);
            } catch (Exception e) {
                LOG.warning("Lambda client unavailable: " + e.getMessage());
            }
        }
        this.lambdaClient = lc;
    }

    // ---- Worker registry ----

    public void addWorker(WorkerInfo w) {
        workers.add(w);
        LOG.info("Worker added: " + w);
    }

    public void removeWorker(String instanceId) {
        workers.removeIf(w -> w.getInstanceId().equals(instanceId));
        LOG.info("Worker removed: " + instanceId);
    }

    public List<WorkerInfo> getWorkers() {
        return workers;
    }

    // ---- LPC worker selection ----

    /**
     * Pick the worker with the lowest pending complexity.
     * Returns null (→ route to Lambda) when there are no workers, when the
     * least-loaded worker is already saturated (its existing pending exceeds
     * LAMBDA_OVERFLOW_THRESHOLD), or when this single request is so large it
     * exceeds SINGLE_REQUEST_LAMBDA_CAP. An idle/under-loaded worker otherwise
     * handles the request even if it is large.
     */
    WorkerInfo selectWorkerLPC(long estimatedComplexity) {
        List<WorkerInfo> snapshot = workers;
        if (snapshot.isEmpty()) return null;

        WorkerInfo best       = null;
        long       bestPending = Long.MAX_VALUE;
        for (WorkerInfo w : snapshot) {
            long p = w.getPendingComplexity();
            if (p < bestPending) {
                bestPending = p;
                best = w;
            }
        }

        if (best == null) return null;
        // Worker saturated: its existing backlog already exceeds the threshold.
        if (bestPending > LAMBDA_OVERFLOW_THRESHOLD) return null;
        // One enormous request: offload so it can't tie up a worker, even idle.
        if (estimatedComplexity > SINGLE_REQUEST_LAMBDA_CAP) return null;
        return best;
    }

    /** Human-readable explanation of why a request was sent to Lambda instead of a worker. */
    private String lambdaReason(long estimatedComplexity) {
        if (workers.isEmpty()) return "no workers available";
        long minPending = Long.MAX_VALUE;
        for (WorkerInfo w : workers) minPending = Math.min(minPending, w.getPendingComplexity());
        if (estimatedComplexity > SINGLE_REQUEST_LAMBDA_CAP)
            return String.format("single request over cap (%,d > %,d)", estimatedComplexity, SINGLE_REQUEST_LAMBDA_CAP);
        if (minPending > LAMBDA_OVERFLOW_THRESHOLD)
            return String.format("all workers saturated (minPending %,d > %,d)", minPending, LAMBDA_OVERFLOW_THRESHOLD);
        return "pool unavailable";
    }

    /** Compact snapshot of each worker's pending complexity, used to show the LPC decision in the logs. */
    private String poolSummary() {
        StringBuilder sb = new StringBuilder("{");
        boolean first = true;
        for (WorkerInfo w : workers) {
            if (!first) sb.append(", ");
            sb.append(w.getInstanceId()).append("=").append(String.format("%,d", w.getPendingComplexity()));
            first = false;
        }
        return sb.append("}").toString();
    }

    // ---- Lambda fallback ----

    /**
     * Invoke the appropriate Lambda function and write the response to the
     * exchange. Returns true on success, false if Lambda is not configured or
     * the invocation fails.
     */
    private boolean invokeLambda(HttpExchange exchange, String workloadType,
                                 Map<String, String> params) throws IOException {
        String functionName = LAMBDA_FUNCTIONS.get(workloadType);
        if (functionName == null || lambdaClient == null) return false;

        try {
            String payload = mapper.writeValueAsString(params);
            InvokeResult result = lambdaClient.invoke(new InvokeRequest()
                .withFunctionName(functionName)
                .withPayload(payload));

            if (result.getFunctionError() != null) {
                LOG.warning("Lambda error for " + workloadType + ": " + result.getFunctionError());
                return false;
            }

            ByteBuffer buf     = result.getPayload();
            String     raw     = StandardCharsets.UTF_8.decode(buf).toString();
            String     content = mapper.readValue(raw, String.class);
            byte[]     body    = content.getBytes(StandardCharsets.UTF_8);

            exchange.getResponseHeaders().add("Access-Control-Allow-Origin", "*");
            exchange.sendResponseHeaders(200, body.length);
            try (OutputStream os = exchange.getResponseBody()) {
                os.write(body);
            }
            LOG.info(String.format(
                "[LAMBDA] handled %s request via function '%s' (%d bytes returned)",
                workloadType, functionName, body.length));
            return true;
        } catch (Exception e) {
            LOG.warning("Lambda invocation failed for " + workloadType + ": " + e.getMessage());
            return false;
        }
    }

    // ---- HTTP forwarding ----

    private void forwardRequest(HttpExchange exchange) throws IOException {
        forwardRequest(exchange, 1);
    }

    private void forwardRequest(HttpExchange exchange, int retriesLeft) throws IOException {
        String path         = exchange.getRequestURI().getRawPath();
        String query        = exchange.getRequestURI().getRawQuery();
        String workloadType = extractWorkloadType(path);
        Map<String, String> params = parseQuery(query);

        long       estimatedComplexity = mssClient.estimateComplexity(workloadType, params);
        WorkerInfo worker              = selectWorkerLPC(estimatedComplexity);

        if (worker == null) {
            // Pool saturated or empty — try Lambda
            LOG.info(String.format(
                "[ROUTE] %s complexity=%,d -> LAMBDA  (reason: %s | pool=%s)",
                workloadType, estimatedComplexity, lambdaReason(estimatedComplexity), poolSummary()));
            if (invokeLambda(exchange, workloadType, params)) return;
            // Lambda not configured either
            LOG.warning(String.format(
                "[ROUTE] %s complexity=%,d -> 503  (no workers and Lambda unavailable)",
                workloadType, estimatedComplexity));
            String body = "Service temporarily unavailable — no workers available";
            exchange.sendResponseHeaders(503, body.getBytes().length);
            try (OutputStream os = exchange.getResponseBody()) {
                os.write(body.getBytes());
            }
            return;
        }

        // LPC decision: this worker had the lowest pending complexity in the pool.
        LOG.info(String.format(
            "[ROUTE] %s complexity=%,d -> WORKER %s @ %s  (pendingBefore=%,d active=%d | pool=%s)",
            workloadType, estimatedComplexity, worker.getInstanceId(), worker.getIp(),
            worker.getPendingComplexity(), worker.getActiveRequests(), poolSummary()));

        String target = worker.getBaseUrl() + path + (query != null ? "?" + query : "");
        worker.incrementRequests();
        worker.addPendingComplexity(estimatedComplexity);
        boolean workerCleaned = false;
        try {
            HttpRequest req = HttpRequest.newBuilder()
                .uri(URI.create(target))
                .GET()
                .build();

            HttpResponse<byte[]> resp = httpClient.send(req, HttpResponse.BodyHandlers.ofByteArray());

            exchange.getResponseHeaders().add("Access-Control-Allow-Origin", "*");
            exchange.sendResponseHeaders(resp.statusCode(), resp.body().length);
            try (OutputStream os = exchange.getResponseBody()) {
                os.write(resp.body());
            }
            LOG.info(String.format(
                "[DONE]  %s complexity=%,d <- WORKER %s  (HTTP %d | pendingAfterRelease=%,d)",
                workloadType, estimatedComplexity, worker.getInstanceId(),
                resp.statusCode(), worker.getPendingComplexity() - estimatedComplexity));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            String body = "Request interrupted";
            exchange.sendResponseHeaders(500, body.length());
            try (OutputStream os = exchange.getResponseBody()) {
                os.write(body.getBytes());
            }
        } catch (Exception e) {
            // Fault detection: the worker died / is unreachable mid-request.
            LOG.warning(String.format(
                "[FAULT] %s complexity=%,d on WORKER %s @ %s FAILED (%s) — evicting worker and rescheduling",
                workloadType, estimatedComplexity, worker.getInstanceId(), worker.getIp(), e.getMessage()));
            workerCleaned = true;
            worker.removePendingComplexity(estimatedComplexity);
            worker.decrementRequests();
            removeWorker(worker.getInstanceId());
            if (retriesLeft > 0) {
                LOG.info(String.format(
                    "[RETRY] %s complexity=%,d — re-load-balancing onto a surviving worker (retriesLeft=%d)",
                    workloadType, estimatedComplexity, retriesLeft - 1));
                forwardRequest(exchange, retriesLeft - 1);
            } else {
                LOG.info(String.format(
                    "[RETRY] %s complexity=%,d — no workers left, falling back to LAMBDA", workloadType, estimatedComplexity));
                if (invokeLambda(exchange, workloadType, params)) return;
                String body = "All workers failed";
                exchange.sendResponseHeaders(503, body.length());
                try (OutputStream os = exchange.getResponseBody()) {
                    os.write(body.getBytes());
                }
            }
        } finally {
            if (!workerCleaned) {
                worker.removePendingComplexity(estimatedComplexity);
                worker.decrementRequests();
            }
        }
    }

    private String extractWorkloadType(String path) {
        if (path == null) return "unknown";
        if (path.startsWith("/fractals"))  return "fractals";
        if (path.startsWith("/grayscott")) return "grayscott";
        if (path.startsWith("/dna"))       return "dna";
        return "unknown";
    }

    private Map<String, String> parseQuery(String query) {
        Map<String, String> result = new HashMap<>();
        if (query == null || query.isBlank()) return result;
        for (String param : query.split("&")) {
            String[] kv = param.split("=", 2);
            result.put(kv[0], kv.length > 1 ? kv[1] : "");
        }
        return result;
    }

    // ---- Server lifecycle ----

    public void start() throws IOException {
        server = HttpServer.create(new InetSocketAddress(LB_PORT), 0);
        server.setExecutor(Executors.newCachedThreadPool());

        HttpHandler handler = this::forwardRequest;
        for (String ctx : new String[]{"/fractals", "/grayscott", "/dna"}) {
            server.createContext(ctx, handler);
        }
        server.createContext("/", exchange -> {
            String body = "Nature@Cloud Load Balancer — workers: " + workers.size();
            exchange.sendResponseHeaders(200, body.length());
            try (OutputStream os = exchange.getResponseBody()) {
                os.write(body.getBytes());
            }
        });

        server.start();
        LOG.info("LoadBalancer started on port " + LB_PORT + " with " + workers.size() + " initial workers.");
    }

    public void stop() {
        if (server != null) server.stop(0);
    }

    // ---- Entry point ----

    public static void main(String[] args) throws Exception {
        LoadBalancer lb = new LoadBalancer();

        // Optional static worker seed from WORKERS env: "ip1[:port1],ip2[:port2],..."
        String workersEnv = System.getenv("WORKERS");
        if (workersEnv != null && !workersEnv.isBlank()) {
            for (String entry : workersEnv.split(",")) {
                String[] parts = entry.trim().split(":");
                String ip   = parts[0];
                int    port = parts.length > 1 ? Integer.parseInt(parts[1]) : WORKER_PORT;
                lb.addWorker(new WorkerInfo("static-" + ip, ip, port));
            }
        }

        // AutoScaler (requires ASG_NAME)
        String asgName = System.getenv("ASG_NAME");
        if (asgName != null && !asgName.isBlank()) {
            AutoScaler as       = new AutoScaler(lb, asgName);
            Thread     asThread = new Thread(as, "auto-scaler");
            asThread.setDaemon(true);
            asThread.start();
        } else {
            LOG.warning("ASG_NAME not set — AutoScaler disabled.");
        }

        lb.start();
    }
}
