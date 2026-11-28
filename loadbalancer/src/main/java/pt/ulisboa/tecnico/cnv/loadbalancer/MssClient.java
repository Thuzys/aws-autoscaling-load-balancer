package pt.ulisboa.tecnico.cnv.loadbalancer;

import com.amazonaws.services.dynamodbv2.AmazonDynamoDB;
import com.amazonaws.services.dynamodbv2.AmazonDynamoDBClientBuilder;
import com.amazonaws.services.dynamodbv2.model.AttributeValue;
import com.amazonaws.services.dynamodbv2.model.GetItemRequest;
import com.amazonaws.services.dynamodbv2.model.GetItemResult;
import pt.ulisboa.tecnico.cnv.common.ParamUtils;

import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.logging.Logger;

/**
 * Metrics Storage System client for the Load Balancer.
 *
 * Provides complexity estimates for incoming requests via:
 *   1. Local in-memory cache (5-min TTL) — fast path, keyed by workloadType + inputHash
 *   2. DynamoDB GetItem on the per-handler table — exact lookup by inputHash on cache miss
 *   3. Parameter heuristic — cold-start / no-data fallback
 *
 * Each handler has its own table: {DYNAMODB_TABLE_PREFIX}-fractals, etc.
 */
public class MssClient {

    private static final Logger LOG = Logger.getLogger(MssClient.class.getName());

    private static final long CACHE_TTL_MS = 5 * 60 * 1_000L;

    private static final Map<String, String> TABLES = new HashMap<>();

    static {
        String f = System.getenv("DYNAMODB_TABLE_FRACTALS");
        String g = System.getenv("DYNAMODB_TABLE_GRAYSCOTT");
        String d = System.getenv("DYNAMODB_TABLE_DNA");
        if (f != null && !f.isBlank()) TABLES.put("fractals", f);
        if (g != null && !g.isBlank()) TABLES.put("grayscott", g);
        if (d != null && !d.isBlank()) TABLES.put("dna", d);
    }

    // Heuristic coefficients — fitted to measured ICount complexity scores from
    // DynamoDB (used only on cold start, before an input has been measured):
    //   fractals : score ≈ 10–21 × (w·h·iter); 12 fits the heavier, load-dominant inputs
    //   grayscott: score ≈ 195 × (size²·maxIter) — extremely consistent across sizes
    //   dna      : score ≈ 18 × (len1·len2) for the one sample (12×12 → 2.6K); under-sampled
    private static final double FRACTAL_COEFF = 12.0;   // w * h * iter * FRACTAL_COEFF
    private static final double GS_COEFF      = 195.0;  // size² * maxIter * GS_COEFF
    private static final double DNA_COEFF     = 18.0;   // len1 * len2 * DNA_COEFF

    private static final long DEFAULT_COMPLEXITY = 30_000_000L;

    private final AmazonDynamoDB dynamoDB;
    private final boolean enabled;

    private static final class CacheEntry {
        final long score;
        private long ts;

        CacheEntry(long score) {
            this.score = score;
            this.ts = System.currentTimeMillis();
        }

        boolean expired() {
            return System.currentTimeMillis() - ts > CACHE_TTL_MS;
        }

        void updateTimestamp() {
            ts = System.currentTimeMillis();
        }
    }

    private final ConcurrentHashMap<String, CacheEntry> cache = new ConcurrentHashMap<>();

    public MssClient() {
        boolean ok = false;
        AmazonDynamoDB db = null;
        if (!TABLES.isEmpty()) {
            try {
                db = AmazonDynamoDBClientBuilder.defaultClient();
                ok = true;
                LOG.info("MssClient: DynamoDB enabled, tables=" + TABLES);
            } catch (Exception e) {
                LOG.warning("MssClient: DynamoDB unavailable — heuristic-only mode: " + e.getMessage());
            }
        } else {
            LOG.info("MssClient: no handler tables configured — heuristic-only mode");
        }
        this.dynamoDB = db;
        this.enabled  = ok;

        Thread evictor = new Thread(() -> {
            while (!Thread.currentThread().isInterrupted()) {
                try {
                    Thread.sleep(CACHE_TTL_MS);
                    cache.entrySet().removeIf(e -> e.getValue().expired());
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                }
            }
        }, "mss-cache-evictor");
        evictor.setDaemon(true);
        evictor.start();
    }

    /**
     * Estimate complexity for an incoming request.
     * Returns the cached/queried/heuristic score in units compatible with
     * SCALE_UP_COMPLEXITY_THRESHOLD and LAMBDA_OVERFLOW_THRESHOLD.
     */
    public long estimateComplexity(String workloadType, Map<String, String> params) {
        String inputHash = ParamUtils.inputHash(params);
        String cacheKey  = workloadType + ":" + inputHash;

        String hashShort = inputHash.substring(0, Math.min(12, inputHash.length()));

        // Fast path: local cache keyed by workload type + input hash
        CacheEntry entry = cache.get(cacheKey);
        if (entry != null) {
            entry.updateTimestamp();
            LOG.fine("estimateComplexity[" + workloadType + "] inputHash=" + hashShort
                    + " source=CACHE score=" + entry.score);
            return entry.score;
        }

        // Slow path: exact DynamoDB lookup for this specific input
        if (enabled) {
            try {
                long dynamo = queryExactComplexity(workloadType, inputHash);
                if (dynamo > 0) {
                    cache.put(cacheKey, new CacheEntry(dynamo));
                    LOG.info("estimateComplexity[" + workloadType + "] inputHash=" + hashShort
                            + " source=DYNAMODB score=" + dynamo);
                    return dynamo;
                }
                LOG.info("estimateComplexity[" + workloadType + "] inputHash=" + hashShort
                        + " source=DYNAMODB miss (no row) — using heuristic");
            } catch (Exception e) {
                LOG.warning("MssClient: DynamoDB query failed, falling back to heuristic: " + e.getMessage());
            }
        }

        // Cold-start / no-data fallback: parameter heuristic
        long h = heuristicComplexity(workloadType, params);
        if (!enabled)
            cache.put(cacheKey, new CacheEntry(h));
        LOG.info("estimateComplexity[" + workloadType + "] inputHash=" + hashShort
                + " source=HEURISTIC score=" + h);
        return h;
    }

    private long queryExactComplexity(String workloadType, String inputHash) {
        String table = TABLES.get(workloadType);
        if (table == null) return 0L;

        Map<String, AttributeValue> key = new HashMap<>();
        key.put("inputHash", new AttributeValue().withS(inputHash));

        GetItemResult result = dynamoDB.getItem(new GetItemRequest()
            .withTableName(table)
            .withKey(key)
            .withProjectionExpression("complexityScore"));

        Map<String, AttributeValue> item = result.getItem();
        if (item == null) return 0L;
        AttributeValue v = item.get("complexityScore");
        return (v != null && v.getN() != null) ? Long.parseLong(v.getN()) : 0L;
    }

    private long heuristicComplexity(String workloadType, Map<String, String> params) {
        try {
            switch (workloadType) {
                case "fractals": {
                    long w    = Long.parseLong(params.getOrDefault("w", "800"));
                    long h    = Long.parseLong(params.getOrDefault("h", "600"));
                    long iter = Long.parseLong(params.getOrDefault("iterations", "100"));
                    return (long)(w * h * iter * FRACTAL_COEFF);
                }
                case "grayscott": {
                    long size    = Long.parseLong(params.getOrDefault("size", "256"));
                    long maxIter = Long.parseLong(params.getOrDefault("maxIterations", "5000"));
                    return (long)(size * size * maxIter * GS_COEFF);
                }
                case "dna": {
                    String seq1 = params.getOrDefault("seq1", "");
                    String seq2 = params.getOrDefault("seq2", "");
                    long len1   = Math.max(seq1.length(), 4);
                    long len2   = Math.max(seq2.length(), 4);
                    // Pairwise alignment cost is ~O(len1·len2); minLength is a
                    // secondary pruning effect, omitted until we have more samples.
                    return (long)(len1 * len2 * DNA_COEFF);
                }
                default:
                    return DEFAULT_COMPLEXITY;
            }
        } catch (NumberFormatException e) {
            return DEFAULT_COMPLEXITY;
        }
    }
}
