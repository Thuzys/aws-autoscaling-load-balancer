#!/usr/bin/env bash
# Verify ICount per-thread isolation across all three workload types.
#
# Core idea: if ICount is correctly isolated by thread ID, N identical requests
# running in parallel must each log the same ninsts as a single sequential run.
# Cross-workload tests verify threads of different types don't contaminate each other.
# Parameter-variation tests verify each thread counts only its own instructions even
# when sibling threads run the same workload with different parameters.

set -euo pipefail

SERVER="${SERVER:-http://localhost:8000}"
METRICS_LOG="${METRICS_LOG:-output/metrics.log}"
TOLERANCE="${TOLERANCE:-0.02}"   # 2% relative deviation allowed

RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; NC=$'\033[0m'
pass() { printf "${GREEN}PASS${NC} %s\n" "$1"; }
fail() { printf "${RED}FAIL${NC} %s\n" "$1"; FAILURES=$((FAILURES+1)); }
info() { printf "${YELLOW}INFO${NC} %s\n" "$1"; }
FAILURES=0

# DNA test sequences
DNA_S1="human_HBB:ATGGTGCATCTGACTCCTGAGGAGAAGTCTGCCGTTACTGCCCTGTGGGGCAAGGTGAACGTGGATGAAGTTGGTGGTGAGGCCCTGGGCAGGCTGCTGGTGGTCTACCCTTGGACCCAGAGGTTCTTTGAGTCCTTTGGGGATCTGTCCACTCCTGATGCTGTTATGGGCAACCCTAAGGTGAAGGCTCATGGCAAGAAAGTGCTCGGTGCCTTTAGTGATGGCCTGGCTCACCTGGACAACCTCAAGGGCACCTTTGCCACACTGAGTGAGCTGCACTGTGACAAGCTGCACGTGGATCCTGAGAACTTCAGGCTCCTGGGCAACGTGCTGGTCTGTGTGCTGGCCCATCACTTTGGCAAAGAATTCACCCCACCAGTGCAGGCTGCCTATCAGAAAGTGGTGGCTGGTGTGGCTAATGCCCTGGCCCACAAGTATCACTAA"
DNA_S2="chimp_HBB:ATGGTGCACCTGACTCCTGAGGAGAAGTCTGCCGTTACTGCCCTGTGGGGCAAGGTGAACGTGGATGAAGTTGGTGGTGAGGCCCTGGGCAGGCTGCTGGTGGTCTACCCTTGGACCCAGAGGTTCTTTGAGTCCTTTGGGGATCTGTCCACTCCTGATGCTGTTATGGGCAACCCTAAGGTGAAGGCTCATGGCAAGAAAGTGCTCGGTGCCTTTAGTGATGGCCTGGCTCACCTGGACAACCTCAAGGGCACCTTTGCCACACTGAGTGAGCTGCACTGTGACAAGCTGCACGTGGATCCTGAGAACTTCAGGCTCCTGGGCAACGTGCTGGTCTGTGTGCTGGCCCATCACTTTGGCAAAGAATTCACCCCACCAGTGCAGGCTGCCTATCAGAAAGTGGTGGCTGGTGTGGCTAATGCCCTGGCCCACAAGTATCACTAA"
DNA_SHORT_S1="s1:ATCGATCGATCGATCGATCGATCG"
DNA_SHORT_S2="s2:ATCGATCGATCGATCGATCGATCG"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

check_server() {
    local host port
    host=$(echo "$SERVER" | sed 's|http://||' | cut -d: -f1)
    port=$(echo "$SERVER" | sed 's|http://||' | cut -d: -f2)
    port="${port:-8000}"
    if ! nc -z -w3 "$host" "$port" 2>/dev/null; then
        echo "ERROR: webserver not reachable at $SERVER" >&2
        echo "       Start it first, then re-run this script." >&2
        exit 1
    fi
}

log_line_count() { cat "$METRICS_LOG" 2>/dev/null | wc -l; }

wait_for_new_lines() {
    local baseline=$1 count=$2 timeout=${3:-120} elapsed=0
    while true; do
        local current; current=$(log_line_count)
        [[ $((current - baseline)) -ge $count ]] && return 0
        sleep 1; elapsed=$((elapsed+1))
        [[ $elapsed -ge $timeout ]] && { echo "Timeout waiting for $count log entries" >&2; return 1; }
    done
}

# Extract ninsts column from N new lines appearing after $baseline (any type).
# Format: timestamp,type,"params",ninsts,nblocks,nmethods
# ninsts = 3rd field from the right; Python csv handles quoted commas in params safely.
ninsts_after() {
    local baseline=$1 count=$2
    tail -n +$((baseline+1)) "$METRICS_LOG" | head -n "$count" \
        | python3 -c "
import sys, csv
for row in csv.reader(sys.stdin):
    if len(row) >= 4:
        print(row[-3])
"
}

# Extract ninsts for the first line of a specific request type after $baseline.
ninsts_for_type() {
    local baseline=$1 type=$2
    tail -n +$((baseline+1)) "$METRICS_LOG" \
        | python3 -c "
import sys, csv
for row in csv.reader(sys.stdin):
    if len(row) >= 4 and row[1] == '$type':
        print(row[-3])
        break
"
}

# Verify all stdin values are within TOLERANCE of the first value.
# Uses set -o lastpipe so FAILURES propagates correctly.
check_consistent() {
    local label=$1
    local -a vals=()
    while IFS= read -r line; do [[ -n "$line" ]] && vals+=("$line"); done

    if [[ ${#vals[@]} -eq 0 ]]; then fail "$label: no data collected"; return; fi

    local ref="${vals[0]}" ok=true
    for v in "${vals[@]}"; do
        local result
        result=$(python3 -c "
ref, v, tol = $ref, $v, $TOLERANCE
diff = abs(v - ref) / ref if ref else 0
print('ok' if diff <= tol else f'MISMATCH: {v} vs ref {ref} ({diff:.1%} > {tol:.0%})')
")
        if [[ "$result" != "ok" ]]; then fail "$label: $result"; ok=false; fi
    done
    $ok && pass "$label: all ${#vals[@]} values consistent (ref=$ref)"
}

# Verify that concurrent requests with different params each logged their own baseline.
# Reads new log entries of $type after $baseline, sorts logged ninsts, compares to
# sorted baselines. Prints individual comparisons and returns 1 on mismatch.
check_param_variants() {
    local type=$1 baseline=$2
    shift 2
    local -a bvals=("$@")   # expected baselines, one per variant

    python3 << PYEOF
import csv, sys

baselines = sorted([$(IFS=,; echo "${bvals[*]}")])
with open('$METRICS_LOG') as f:
    rows = list(csv.reader(f))

new_rows = [r for r in rows[$baseline:] if len(r) >= 4 and r[1] == '$type']
logged   = sorted([int(r[-3]) for r in new_rows[:${#bvals[@]}]])

if len(logged) != len(baselines):
    print(f'  ERROR: expected ${#bvals[@]} log entries, found {len(logged)}')
    sys.exit(1)

tol = $TOLERANCE
ok  = True
for b, l in zip(baselines, logged):
    diff = abs(l - b) / b if b else 0
    if diff > tol:
        print(f'  MISMATCH: logged={l}  baseline={b}  ({diff:.1%} > {tol:.0%})')
        ok = False
    else:
        print(f'  ok: logged={l}  ~  baseline={b}')
sys.exit(0 if ok else 1)
PYEOF
}

# ---------------------------------------------------------------------------
# Sequential request helpers — fire one, wait for its log entry, return ninsts
# ---------------------------------------------------------------------------

fractal_request() {   # w h iterations
    local before; before=$(log_line_count)
    curl -sf "$SERVER/fractals?w=$1&h=$2&iterations=$3" > /dev/null
    wait_for_new_lines "$before" 1 60
    ninsts_after "$before" 1
}

grayscott_request() {   # size maxIterations
    local before; before=$(log_line_count)
    curl -sf "$SERVER/grayscott?size=$1&maxIterations=$2&f=0.030&k=0.062&stopOnExtinction=false&seedMode=center" > /dev/null
    wait_for_new_lines "$before" 1 120
    ninsts_after "$before" 1
}

dna_request() {   # seq1 seq2 minLength
    local before; before=$(log_line_count)
    curl -sf "$SERVER/dna?seq1=$1&seq2=$2&minLength=$3&stopOnFirst=false" > /dev/null
    wait_for_new_lines "$before" 1 60
    ninsts_after "$before" 1
}

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

echo "=== ICount Multi-Thread Verification (fractals + grayscott + dna) ==="
printf "Server : %s\n" "$SERVER"
printf "Log    : %s\n\n" "$METRICS_LOG"

check_server

# ══════════════════════════════════════════════════════════════════
# FRACTALS
# ══════════════════════════════════════════════════════════════════
echo "── Fractals ─────────────────────────────────────────────────"

info "Test F1: Sequential stability (3 sequential identical requests)"
F1=$(fractal_request 400 300 50); F2=$(fractal_request 400 300 50); F3=$(fractal_request 400 300 50)
FRACTAL_BASE=${F1//$'\n'/}
printf "  counts: %s  %s  %s\n" "$F1" "$F2" "$F3"
check_consistent "F1 sequential stability" < <(printf '%s\n' "$F1" "$F2" "$F3")
echo

info "Test F2: Parallel isolation (6 concurrent identical requests)"
BEFORE=$(log_line_count)
for _ in $(seq 1 6); do curl -sf "$SERVER/fractals?w=400&h=300&iterations=50" > /dev/null & done
wait; wait_for_new_lines "$BEFORE" 6
PAR=$(ninsts_after "$BEFORE" 6)
echo "$PAR" | while IFS= read -r line; do printf '    %s\n' "$line"; done
check_consistent "F2 parallel isolation" < <(printf '%s\n' "$FRACTAL_BASE"; echo "$PAR")
echo

info "Test F3: Same workload, different parameters, concurrent"
FB_SMALL=$(fractal_request 100 100 10)
FB_LARGE=$(fractal_request 800 600 200)
printf "  baselines: small=%s  medium=%s  large=%s\n" "$FB_SMALL" "$FRACTAL_BASE" "$FB_LARGE"
BEFORE=$(log_line_count)
curl -sf "$SERVER/fractals?w=100&h=100&iterations=10"   > /dev/null &
curl -sf "$SERVER/fractals?w=400&h=300&iterations=50"   > /dev/null &
curl -sf "$SERVER/fractals?w=800&h=600&iterations=200"  > /dev/null &
wait; wait_for_new_lines "$BEFORE" 3
if check_param_variants "fractals" "$BEFORE" "$FB_SMALL" "$FRACTAL_BASE" "$FB_LARGE"; then
    pass "F3 different params: each concurrent thread logged its own count"
else
    fail "F3 different params: counts were contaminated across threads"
fi
echo

# ══════════════════════════════════════════════════════════════════
# GRAYSCOTT
# ══════════════════════════════════════════════════════════════════
echo "── GrayScott ────────────────────────────────────────────────"

info "Test G1: Sequential stability (3 sequential identical requests)"
G1=$(grayscott_request 32 200); G2=$(grayscott_request 32 200); G3=$(grayscott_request 32 200)
GRAYSCOTT_BASE=${G1//$'\n'/}
printf "  counts: %s  %s  %s\n" "$G1" "$G2" "$G3"
check_consistent "G1 sequential stability" < <(printf '%s\n' "$G1" "$G2" "$G3")
echo

info "Test G2: Parallel isolation (6 concurrent identical requests)"
BEFORE=$(log_line_count)
for _ in $(seq 1 6); do
    curl -sf "$SERVER/grayscott?size=32&maxIterations=200&f=0.030&k=0.062&stopOnExtinction=false&seedMode=center" > /dev/null &
done
wait; wait_for_new_lines "$BEFORE" 6 180
PAR=$(ninsts_after "$BEFORE" 6)
echo "$PAR" | while IFS= read -r line; do printf '    %s\n' "$line"; done
check_consistent "G2 parallel isolation" < <(printf '%s\n' "$GRAYSCOTT_BASE"; echo "$PAR")
echo

info "Test G3: Same workload, different parameters, concurrent"
GB_SMALL=$(grayscott_request 16 50)
GB_LARGE=$(grayscott_request 64 500)
printf "  baselines: small=%s  medium=%s  large=%s\n" "$GB_SMALL" "$GRAYSCOTT_BASE" "$GB_LARGE"
BEFORE=$(log_line_count)
curl -sf "$SERVER/grayscott?size=16&maxIterations=50&f=0.030&k=0.062&stopOnExtinction=false&seedMode=center"  > /dev/null &
curl -sf "$SERVER/grayscott?size=32&maxIterations=200&f=0.030&k=0.062&stopOnExtinction=false&seedMode=center" > /dev/null &
curl -sf "$SERVER/grayscott?size=64&maxIterations=500&f=0.030&k=0.062&stopOnExtinction=false&seedMode=center" > /dev/null &
wait; wait_for_new_lines "$BEFORE" 3 180
if check_param_variants "grayscott" "$BEFORE" "$GB_SMALL" "$GRAYSCOTT_BASE" "$GB_LARGE"; then
    pass "G3 different params: each concurrent thread logged its own count"
else
    fail "G3 different params: counts were contaminated across threads"
fi
echo

# ══════════════════════════════════════════════════════════════════
# DNA
# ══════════════════════════════════════════════════════════════════
echo "── DNA ──────────────────────────────────────────────────────"

info "Test D1: Sequential stability (3 sequential identical requests)"
D1=$(dna_request "$DNA_S1" "$DNA_S2" 5); D2=$(dna_request "$DNA_S1" "$DNA_S2" 5); D3=$(dna_request "$DNA_S1" "$DNA_S2" 5)
DNA_BASE=${D1//$'\n'/}
printf "  counts: %s  %s  %s\n" "$D1" "$D2" "$D3"
check_consistent "D1 sequential stability" < <(printf '%s\n' "$D1" "$D2" "$D3")
echo

info "Test D2: Parallel isolation (6 concurrent identical requests)"
BEFORE=$(log_line_count)
for _ in $(seq 1 6); do
    curl -sf "$SERVER/dna?seq1=${DNA_S1}&seq2=${DNA_S2}&minLength=5&stopOnFirst=false" > /dev/null &
done
wait; wait_for_new_lines "$BEFORE" 6
PAR=$(ninsts_after "$BEFORE" 6)
echo "$PAR" | while IFS= read -r line; do printf '    %s\n' "$line"; done
check_consistent "D2 parallel isolation" < <(printf '%s\n' "$DNA_BASE"; echo "$PAR")
echo

info "Test D3: Same workload, different parameters, concurrent"
# short sequences with minLength=3 (small), HBB with minLength=5 (medium), HBB with minLength=2 (large — more matches)
DB_SMALL=$(dna_request "$DNA_SHORT_S1" "$DNA_SHORT_S2" 3)
DB_LARGE=$(dna_request "$DNA_S1" "$DNA_S2" 2)
printf "  baselines: small=%s  medium=%s  large=%s\n" "$DB_SMALL" "$DNA_BASE" "$DB_LARGE"
BEFORE=$(log_line_count)
curl -sf "$SERVER/dna?seq1=${DNA_SHORT_S1}&seq2=${DNA_SHORT_S2}&minLength=3&stopOnFirst=false" > /dev/null &
curl -sf "$SERVER/dna?seq1=${DNA_S1}&seq2=${DNA_S2}&minLength=5&stopOnFirst=false"             > /dev/null &
curl -sf "$SERVER/dna?seq1=${DNA_S1}&seq2=${DNA_S2}&minLength=2&stopOnFirst=false"             > /dev/null &
wait; wait_for_new_lines "$BEFORE" 3
if check_param_variants "dna" "$BEFORE" "$DB_SMALL" "$DNA_BASE" "$DB_LARGE"; then
    pass "D3 different params: each concurrent thread logged its own count"
else
    fail "D3 different params: counts were contaminated across threads"
fi
echo

# ══════════════════════════════════════════════════════════════════
# CROSS-WORKLOAD: all three types running concurrently
# ══════════════════════════════════════════════════════════════════
echo "── Cross-workload ───────────────────────────────────────────"

info "Test X1: All 3 workload types running concurrently — each logs its own count"
BEFORE=$(log_line_count)
curl -sf "$SERVER/fractals?w=400&h=300&iterations=50" > /dev/null &
curl -sf "$SERVER/grayscott?size=32&maxIterations=200&f=0.030&k=0.062&stopOnExtinction=false&seedMode=center" > /dev/null &
curl -sf "$SERVER/dna?seq1=${DNA_S1}&seq2=${DNA_S2}&minLength=5&stopOnFirst=false" > /dev/null &
wait; wait_for_new_lines "$BEFORE" 3 180

F_X=$(ninsts_for_type "$BEFORE" "fractals")
G_X=$(ninsts_for_type "$BEFORE" "grayscott")
D_X=$(ninsts_for_type "$BEFORE" "dna")
printf "  fractals  : %s (baseline %s)\n" "$F_X" "$FRACTAL_BASE"
printf "  grayscott : %s (baseline %s)\n" "$G_X" "$GRAYSCOTT_BASE"
printf "  dna       : %s (baseline %s)\n" "$D_X" "$DNA_BASE"

check_consistent "X1 fractals matches baseline"  < <(printf '%s\n' "$FRACTAL_BASE"   "$F_X")
check_consistent "X1 grayscott matches baseline" < <(printf '%s\n' "$GRAYSCOTT_BASE" "$G_X")
check_consistent "X1 dna matches baseline"       < <(printf '%s\n' "$DNA_BASE"       "$D_X")
echo

info "Test X2: Mixed distinct workloads — larger workload must log more instructions"
BEFORE=$(log_line_count)
curl -sf "$SERVER/fractals?w=100&h=100&iterations=10"  > /dev/null &
curl -sf "$SERVER/fractals?w=800&h=600&iterations=200" > /dev/null &
curl -sf "$SERVER/dna?seq1=${DNA_SHORT_S1}&seq2=${DNA_SHORT_S2}&minLength=3&stopOnFirst=false" > /dev/null &
curl -sf "$SERVER/dna?seq1=${DNA_S1}&seq2=${DNA_S2}&minLength=5&stopOnFirst=false"             > /dev/null &
curl -sf "$SERVER/grayscott?size=16&maxIterations=50&f=0.030&k=0.062&stopOnExtinction=false&seedMode=center"  > /dev/null &
curl -sf "$SERVER/grayscott?size=64&maxIterations=500&f=0.030&k=0.062&stopOnExtinction=false&seedMode=center" > /dev/null &
wait; wait_for_new_lines "$BEFORE" 6 180

if python3 << PYEOF
import csv, sys
with open('$METRICS_LOG') as f:
    rows = list(csv.reader(f))
new_rows = [r for r in rows[$BEFORE:] if len(r) >= 4]

by_type = {}
for row in new_rows:
    by_type.setdefault(row[1], []).append(int(row[-3]))

ok = True
for t, vals in sorted(by_type.items()):
    if len(vals) == 2:
        lo, hi = sorted(vals)
        if hi > lo:
            print(f'  {t}: small={lo}  large={hi}  ok')
        else:
            print(f'  {t}: {vals} — expected large > small  FAIL')
            ok = False
sys.exit(0 if ok else 1)
PYEOF
then
    pass "X2 all workloads: larger variant logged more instructions than smaller"
else
    fail "X2 distinct workloads: ordering wrong — see above"
fi
echo

# ══════════════════════════════════════════════════════════════════
# STRESS: 20 concurrent fractals
# ══════════════════════════════════════════════════════════════════
echo "── Stress ───────────────────────────────────────────────────"

N_STRESS=20
info "Test S1: $N_STRESS concurrent fractals requests"
BEFORE=$(log_line_count)
for _ in $(seq 1 $N_STRESS); do curl -sf "$SERVER/fractals?w=200&h=150&iterations=30" > /dev/null & done
wait; wait_for_new_lines "$BEFORE" "$N_STRESS" 120
STRESS=$(ninsts_after "$BEFORE" "$N_STRESS")
STRESS_MIN=$(echo "$STRESS" | python3 -c "import sys; v=[int(l) for l in sys.stdin if l.strip()]; print(min(v))")
STRESS_MAX=$(echo "$STRESS" | python3 -c "import sys; v=[int(l) for l in sys.stdin if l.strip()]; print(max(v))")
printf "  %d counts: min=%s  max=%s\n" "$N_STRESS" "$STRESS_MIN" "$STRESS_MAX"
check_consistent "S1 high-concurrency stress" < <(echo "$STRESS")
echo

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo "=== Summary ==="
if [[ $FAILURES -eq 0 ]]; then
    printf '%sAll tests passed.%s ICount thread isolation is correct across all workload types.\n' "$GREEN" "$NC"
else
    printf '%s%d test(s) failed.%s ICount may have thread-isolation issues.\n' "$RED" "$FAILURES" "$NC"
    exit 1
fi
