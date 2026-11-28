package pt.ulisboa.tecnico.cnv.common;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Map;
import java.util.TreeMap;

/**
 * Shared utilities for building a stable, order-independent key from HTTP query params.
 * Used by MetricsLogger (workers) and MssClient (load balancer) so both sides always
 * produce the same inputHash for the same request.
 */
public final class ParamUtils {

    private ParamUtils() {}

    /**
     * Parses a raw query string and returns the params joined as {@code k=v&k=v}
     * with keys sorted alphabetically, so param order never affects the result.
     */
    public static String canonicalize(String rawQuery) {
        TreeMap<String, String> sorted = new TreeMap<>();
        if (rawQuery != null && !rawQuery.isBlank()) {
            for (String pair : rawQuery.split("&")) {
                String[] kv = pair.split("=", 2);
                sorted.put(kv[0], kv.length > 1 ? kv[1] : "");
            }
        }
        StringBuilder sb = new StringBuilder();
        sorted.forEach((k, v) -> {
            if (sb.length() > 0) sb.append('&');
            sb.append(k).append('=').append(v);
        });
        return sb.toString();
    }

    /** Builds a canonical string from an already-parsed params map. */
    public static String canonicalize(Map<String, String> params) {
        TreeMap<String, String> sorted = new TreeMap<>(params);
        StringBuilder sb = new StringBuilder();
        sorted.forEach((k, v) -> {
            if (sb.length() > 0) sb.append('&');
            sb.append(k).append('=').append(v);
        });
        return sb.toString();
    }

    /** SHA-256 hex digest of the given string. */
    public static String sha256(String input) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] hash = md.digest(input.getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder(64);
            for (byte b : hash) sb.append(String.format("%02x", b));
            return sb.toString();
        } catch (Exception e) {
            return Integer.toHexString(input.hashCode());
        }
    }

    /** Convenience: canonicalize a raw query string then hash it. */
    public static String inputHash(String rawQuery) {
        return sha256(canonicalize(rawQuery));
    }

    /** Convenience: canonicalize a params map then hash it. */
    public static String inputHash(Map<String, String> params) {
        return sha256(canonicalize(params));
    }
}