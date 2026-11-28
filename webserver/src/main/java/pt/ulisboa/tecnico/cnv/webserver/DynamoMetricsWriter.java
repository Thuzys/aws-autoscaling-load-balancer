package pt.ulisboa.tecnico.cnv.webserver;

import com.amazonaws.services.dynamodbv2.AmazonDynamoDB;
import com.amazonaws.services.dynamodbv2.AmazonDynamoDBClientBuilder;
import com.amazonaws.services.dynamodbv2.model.AttributeValue;
import com.amazonaws.services.dynamodbv2.model.ConditionalCheckFailedException;
import com.amazonaws.services.dynamodbv2.model.PutItemRequest;

import pt.ulisboa.tecnico.cnv.common.ParamUtils;

import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.LinkedBlockingQueue;

/**
 * Application-classpath DynamoDB writer for per-request instrumentation metrics.
 *
 * <p>Why this lives here and not in {@code MetricsLogger}: MetricsLogger is loaded
 * on the JVM bootstrap classpath (the webserver runs with
 * {@code -Xbootclasspath/a:javassist.jar} so instrumented handler bytecode can
 * reach it). Classes loaded by the bootstrap loader have a {@code null}
 * classloader, and the AWS SDK v1's {@code PartitionsLoader} dereferences that
 * classloader to read {@code endpoints.json} — which NPEs. The SDK therefore
 * cannot initialise from the boot classpath at all.
 *
 * <p>This class lives in {@code webserver.jar} (the application classpath) and is
 * invoked from MetricsLogger by reflection through the system classloader, so the
 * AWS SDK resolves via the application classloader (non-null) and initialises
 * correctly. The AWS SDK must NOT be bundled into javassist.jar, otherwise
 * parent-first delegation would still resolve the SDK to the bootstrap copy.
 */
public final class DynamoMetricsWriter {

    private static final Map<String, String> TABLES = new HashMap<>();
    static {
        String f = System.getenv("DYNAMODB_TABLE_FRACTALS");
        String g = System.getenv("DYNAMODB_TABLE_GRAYSCOTT");
        String d = System.getenv("DYNAMODB_TABLE_DNA");
        if (f != null && !f.isBlank()) TABLES.put("fractals",  f);
        if (g != null && !g.isBlank()) TABLES.put("grayscott", g);
        if (d != null && !d.isBlank()) TABLES.put("dna",       d);
    }

    private static final LinkedBlockingQueue<Object[]> QUEUE;
    static {
        LinkedBlockingQueue<Object[]> q = null;
        if (!TABLES.isEmpty()) {
            q = new LinkedBlockingQueue<>(1000);
            final LinkedBlockingQueue<Object[]> queue = q;
            Thread writer = new Thread(() -> writerLoop(queue), "metrics-dynamo-writer");
            writer.setDaemon(true);
            writer.start();
        } else {
            System.err.println("[DynamoMetricsWriter] no DYNAMODB_TABLE_* configured — file-only mode");
        }
        QUEUE = q;
    }

    private DynamoMetricsWriter() {}

    /**
     * Queue one completed request for asynchronous persistence. Invoked
     * reflectively by {@code MetricsLogger.record}. No-op when DynamoDB is not
     * configured.
     */
    public static void enqueue(String type, String params, long ninsts, long nblocks, long nmethods) {
        if (QUEUE != null) {
            QUEUE.offer(new Object[]{type, params, ninsts, nblocks, nmethods});
        }
    }

    private static void writerLoop(LinkedBlockingQueue<Object[]> queue) {
        AmazonDynamoDB db;
        try {
            db = AmazonDynamoDBClientBuilder.defaultClient();
        } catch (Throwable ex) {
            System.err.println("[DynamoMetricsWriter] DynamoDB client init failed: " + ex);
            return;
        }
        while (!Thread.currentThread().isInterrupted()) {
            try {
                Object[] row = queue.take();
                String type   = (String) row[0];
                String params = (String) row[1];
                long ninsts   = (Long)   row[2];
                long nblocks  = (Long)   row[3];
                long nmethods = (Long)   row[4];
                long score    = (long)(ninsts * 0.7 + nblocks * 0.2 + nmethods * 0.1);

                String table = TABLES.get(type);
                if (table == null) continue;

                Map<String, AttributeValue> item = new HashMap<>();
                item.put("inputHash",       new AttributeValue().withS(ParamUtils.inputHash(params)));
                item.put("params",          new AttributeValue().withS(params));
                item.put("ninsts",          new AttributeValue().withN(String.valueOf(ninsts)));
                item.put("nblocks",         new AttributeValue().withN(String.valueOf(nblocks)));
                item.put("nmethods",        new AttributeValue().withN(String.valueOf(nmethods)));
                item.put("complexityScore", new AttributeValue().withN(String.valueOf(score)));
                item.put("timestamp",       new AttributeValue().withN(String.valueOf(System.currentTimeMillis())));

                try {
                    db.putItem(new PutItemRequest(table, item)
                        .withConditionExpression("attribute_not_exists(inputHash)"));
                } catch (ConditionalCheckFailedException ignored) {
                    // item already exists for this input — keep the existing measurement
                }
            } catch (InterruptedException ie) {
                Thread.currentThread().interrupt();
            } catch (Exception ex) {
                System.err.println("[DynamoMetricsWriter] DynamoDB write failed: " + ex.getMessage());
            }
        }
    }
}
