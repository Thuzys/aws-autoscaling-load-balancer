package pt.ulisboa.tecnico.cnv.javassist.tools;

import java.io.FileWriter;
import java.io.IOException;
import java.io.PrintWriter;
import java.lang.reflect.Method;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.time.Instant;

/**
 * Appends per-request instrumentation metrics to a CSV log file and
 * asynchronously pushes them to DynamoDB.
 *
 */
public class MetricsLogger {

    private static final String LOG_DIR  = System.getProperty("metrics.dir", "output");
    private static final String LOG_FILE = LOG_DIR + "/metrics.log";

    /** Reflective handle to DynamoMetricsWriter.enqueue, or null in file-only mode. */
    private static final Method DYNAMO_ENQUEUE;
    static {
        Method m = null;
        try {
            Class<?> c = Class.forName(
                "pt.ulisboa.tecnico.cnv.webserver.DynamoMetricsWriter",
                true, ClassLoader.getSystemClassLoader());
            m = c.getMethod("enqueue", String.class, String.class, long.class, long.class, long.class);
        } catch (Throwable t) {
            System.err.println("[MetricsLogger] DynamoDB writer unavailable, file-only mode: " + t);
        }
        DYNAMO_ENQUEUE = m;
    }

    static {
        try {
            Files.createDirectories(Paths.get(LOG_DIR));
            try (PrintWriter pw = new PrintWriter(new FileWriter(LOG_FILE, true))) {
                if (new java.io.File(LOG_FILE).length() == 0) {
                    pw.println("timestamp,requestType,params,ninsts,nblocks,nmethods");
                }
            }
        } catch (IOException e) {
            System.err.println("[MetricsLogger] Failed to initialise log file: " + e.getMessage());
        }
    }

    /**
     * Record one completed request.
     *
     * @param requestType  e.g. "fractals", "grayscott", "dna"
     * @param params       raw query string describing the request
     * @param ninsts       bytecode instructions executed (from ICount)
     * @param nblocks      basic blocks executed (from ICount)
     * @param nmethods     methods executed (from ICount)
     */
    public static synchronized void record(String requestType, String params, long ninsts, long nblocks, long nmethods) {
        String line = String.format("%s,%s,\"%s\",%d,%d,%d",
                Instant.now(), requestType, params.replace("\"", "'"), ninsts, nblocks, nmethods);
        try (PrintWriter pw = new PrintWriter(new FileWriter(LOG_FILE, true))) {
            pw.println(line);
        } catch (IOException e) {
            System.err.println("[MetricsLogger] Failed to write metrics: " + e.getMessage());
        }

        if (DYNAMO_ENQUEUE != null) {
            try {
                DYNAMO_ENQUEUE.invoke(null, requestType, params, ninsts, nblocks, nmethods);
            } catch (Throwable t) {
                System.err.println("[MetricsLogger] DynamoDB enqueue failed: " + t.getMessage());
            }
        }
    }
}
