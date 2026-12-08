#!/bin/bash
# vor.32 Phase 4 benchmark — TCP vs OG Homa vs Fork Homa, Mix A-E workloads
#
# Runs on node0. Requires passwordless SSH from node0 to node1.
# Results saved to ~/bench_results/YYYY-MM-DD_HH-MM/ and uploaded to S3.
#
# REQUIRED: NODE1_IP env var must be set to the private IP of the server node.
# Usage:
#   NODE1_IP=172.31.x.x tmux new-session -s bench \
#     'bash ~/HomaModule/util/bench_phase4.sh 2>&1 | tee ~/bench.log'
#
# Pre-flight checks (automatic, non-skippable):
#   Phase 0a — git state: fork working tree must be clean; commit hashes logged
#   Phase 0b — smoke test: 10s run per protocol before any 300s run; aborts on failure

set -euo pipefail

# --- Require NODE1_IP ---
[[ -z "${NODE1_IP:-}" ]] && { echo "ERROR: NODE1_IP env var is required. Example:"; \
  echo "  NODE1_IP=172.31.x.x bash ~/HomaModule/util/bench_phase4.sh"; exit 1; }

RESULTS_DIR="$HOME/bench_results/$(date +%Y-%m-%d_%H-%M)"
FORK_MODULE="$HOME/HomaModule/homa.ko"
OG_MODULE="$HOME/HomaModule-og/homa.ko"
CP_NODE="$HOME/HomaModule/util/cp_node"
S3_BUCKET="homa-bench-results-156402562429"

PORTS=5
CLIENT_MAX=100
SERVER_PORTS=5
MIN_LINES=30    # minimum output lines for a valid run; ~4 lines/sec × 10s smoke = ~38

mkdir -p "$RESULTS_DIR"
LOG="$RESULTS_DIR/bench.log"

log()  { echo "[$(date '+%H:%M:%S')] $*" | tee -a "$LOG"; }
die()  { log "FATAL: $*"; exit 1; }

cleanup_cp_node() {
    sudo pkill -f '[c]p_node' 2>/dev/null || true
    ssh -o StrictHostKeyChecking=no "$NODE1_IP" "sudo pkill -f '[c]p_node' 2>/dev/null || true"
    sleep 0.5
}

load_module() {
    local mod="$1"
    local pace="${2:-0}"

    sudo rmmod homa 2>/dev/null || true
    ssh -o StrictHostKeyChecking=no "$NODE1_IP" 'sudo rmmod homa 2>/dev/null || true'

    if [[ "$pace" -gt 0 ]]; then
        sudo insmod "$mod" pace_max_backlog_ns="$pace"
    else
        sudo insmod "$mod"
    fi

    scp -o StrictHostKeyChecking=no "$mod" "${NODE1_IP}:/tmp/homa_load.ko"
    if [[ "$pace" -gt 0 ]]; then
        ssh -o StrictHostKeyChecking=no "$NODE1_IP" "sudo insmod /tmp/homa_load.ko pace_max_backlog_ns=$pace"
    else
        ssh -o StrictHostKeyChecking=no "$NODE1_IP" "sudo insmod /tmp/homa_load.ko"
    fi

    log "Module loaded: $(basename $mod) pace=${pace}ns"
    sleep 0.5
    lsmod | grep -q '^homa' || die "insmod failed on localhost: homa not in lsmod"
    ssh -o StrictHostKeyChecking=no "$NODE1_IP" "lsmod | grep -q '^homa'" || \
        die "insmod failed on $NODE1_IP: homa not in lsmod"
}

wait_server_ready() {
    local i
    for i in $(seq 1 15); do
        ssh -o StrictHostKeyChecking=no "$NODE1_IP" "pgrep -x cp_node" > /dev/null 2>&1 && return 0
        sleep 1
    done
    die "Server cp_node failed to start on $NODE1_IP within 15s"
}

tune_homa() {
    local link_mbps="${1:-50000}"
    for host in localhost "$NODE1_IP"; do
        [[ "$host" == "localhost" ]] && PREFIX="sudo" || PREFIX="ssh -o StrictHostKeyChecking=no $host sudo"
        $PREFIX sysctl -w net.homa.link_mbps="$link_mbps"  2>/dev/null || true
        $PREFIX sysctl -w net.homa.unsched_bytes=150000     2>/dev/null || true
        $PREFIX sysctl -w net.homa.max_incoming=2000000     2>/dev/null || true
        $PREFIX sysctl -w net.homa.max_overcommit=12        2>/dev/null || true
        $PREFIX sysctl -w net.homa.gro_policy=114           2>/dev/null || true
    done
    log "Homa tuned: link_mbps=$link_mbps"
}

check_output() {
    local label="$1"
    local outfile="$2"
    local lines
    lines=$(wc -l < "$outfile" 2>/dev/null || echo 0)
    log "DONE  $label ($lines lines)"
    if [[ $lines -lt $MIN_LINES ]]; then
        die "$label produced only $lines lines (minimum $MIN_LINES). First 5 lines of output:
$(head -5 "$outfile" 2>/dev/null || echo '(empty)')"
    fi
}

run_exp() {
    local label="$1"
    local proto="$2"
    local size="$3"
    local duration="$4"
    local cmax="${5:-$CLIENT_MAX}"

    local outfile="$RESULTS_DIR/${label}.txt"

    # Checkpoint: skip if output already exists and is complete
    if [[ -f "$outfile" ]]; then
        local existing_lines
        existing_lines=$(wc -l < "$outfile" 2>/dev/null || echo 0)
        if [[ $existing_lines -ge $MIN_LINES ]]; then
            log "SKIP  $label (already done: $existing_lines lines)"
            return 0
        fi
        log "REDO  $label (incomplete: $existing_lines lines)"
    fi

    log "START $label proto=$proto workload=$size duration=${duration}s client_max=$cmax"

    local bpages
    if [[ "$size" =~ ^[0-9]+$ ]]; then
        bpages=$(( (size / 65536) + 2 ))
        [[ $bpages -lt 100 ]] && bpages=100
    elif [[ "$size" == "mix_e" ]]; then
        bpages=1500   # 7 MB max messages
    else
        bpages=200    # mix_a/b/c: max ~512 KB
    fi

    cleanup_cp_node

    if [[ "$proto" == "tcp" ]]; then
        ssh -o StrictHostKeyChecking=no "$NODE1_IP" \
          "nohup sudo $CP_NODE server --protocol tcp --ports $SERVER_PORTS > /tmp/server.log 2>&1 &"
    else
        ssh -o StrictHostKeyChecking=no "$NODE1_IP" \
          "nohup sudo $CP_NODE server --protocol homa --ports $SERVER_PORTS --buf-bpages 2000 > /tmp/server.log 2>&1 &"
    fi
    wait_server_ready

    if [[ "$proto" == "tcp" ]]; then
        sudo timeout $((duration + 30)) "$CP_NODE" client \
            --protocol tcp --workload "$size" \
            --server-nodes 1 --servers 1 --ports $PORTS \
            --client-max "$cmax" --server-ports $SERVER_PORTS \
            --gbps 100 > "$outfile" 2>&1 &
    else
        sudo timeout $((duration + 30)) "$CP_NODE" client \
            --protocol homa --workload "$size" \
            --server-nodes 1 --servers 1 --ports $PORTS \
            --client-max "$cmax" --server-ports $SERVER_PORTS \
            --buf-bpages "$((bpages * PORTS + 100))" \
            --gbps 100 > "$outfile" 2>&1 &
    fi
    local cpid=$!

    sleep "$duration"

    sudo pkill -SIGINT -f '[c]p_node' 2>/dev/null || true
    wait $cpid 2>/dev/null || true
    ssh -o StrictHostKeyChecking=no "$NODE1_IP" "sudo pkill -f '[c]p_node' 2>/dev/null || true"

    check_output "$label" "$outfile"

    aws s3 cp "$outfile" "s3://${S3_BUCKET}/$(basename $RESULTS_DIR)/$(basename $outfile)" \
        >> "$LOG" 2>&1 && log "S3 upload: $(basename $outfile)" \
        || log "WARN: S3 upload failed for $outfile"

    sleep 2
}

run_mix_d() {
    local label="$1"
    local proto="$2"
    local duration="$3"

    local outfile_bg="$RESULTS_DIR/${label}_bg.txt"
    local outfile_burst="$RESULTS_DIR/${label}_burst.txt"

    # Checkpoint: skip if both outputs already exist and are complete
    local bg_lines burst_lines
    bg_lines=$(wc -l < "$outfile_bg" 2>/dev/null || echo 0)
    burst_lines=$(wc -l < "$outfile_burst" 2>/dev/null || echo 0)
    if [[ $bg_lines -ge $MIN_LINES && $burst_lines -ge $MIN_LINES ]]; then
        log "SKIP  $label (already done: bg=$bg_lines burst=$burst_lines lines)"
        return 0
    fi

    log "START $label (mix_d: 2 streams) proto=$proto duration=${duration}s"

    cleanup_cp_node

    if [[ "$proto" == "tcp" ]]; then
        ssh -o StrictHostKeyChecking=no "$NODE1_IP" \
          "nohup sudo $CP_NODE server --protocol tcp --ports $SERVER_PORTS > /tmp/server.log 2>&1 &"
        wait_server_ready
        sudo timeout $((duration + 30)) "$CP_NODE" client \
            --protocol tcp --workload mix_a --server-nodes 1 --servers 1 \
            --ports $PORTS --client-max $CLIENT_MAX --server-ports $SERVER_PORTS \
            --gbps 15 > "$outfile_bg" 2>&1 &
        local bg_pid=$!
        sudo timeout $((duration + 30)) "$CP_NODE" client \
            --protocol tcp --workload 4000000 --server-nodes 1 --servers 1 \
            --ports $PORTS --client-max 5 --server-ports $SERVER_PORTS \
            --gbps 1 > "$outfile_burst" 2>&1 &
        local burst_pid=$!
    else
        ssh -o StrictHostKeyChecking=no "$NODE1_IP" \
          "nohup sudo $CP_NODE server --protocol homa --ports $SERVER_PORTS --buf-bpages 2000 > /tmp/server.log 2>&1 &"
        wait_server_ready
        sudo timeout $((duration + 30)) "$CP_NODE" client \
            --protocol homa --workload mix_a --server-nodes 1 --servers 1 \
            --ports $PORTS --client-max $CLIENT_MAX --server-ports $SERVER_PORTS \
            --buf-bpages $((200 * PORTS + 100)) --gbps 15 > "$outfile_bg" 2>&1 &
        local bg_pid=$!
        sudo timeout $((duration + 30)) "$CP_NODE" client \
            --protocol homa --workload 4000000 --server-nodes 1 --servers 1 \
            --ports $PORTS --client-max 5 --server-ports $SERVER_PORTS \
            --buf-bpages 500 --gbps 1 > "$outfile_burst" 2>&1 &
        local burst_pid=$!
    fi

    sleep "$duration"

    sudo pkill -SIGINT -f '[c]p_node' 2>/dev/null || true
    wait $bg_pid 2>/dev/null || true
    wait $burst_pid 2>/dev/null || true
    ssh -o StrictHostKeyChecking=no "$NODE1_IP" "sudo pkill -f '[c]p_node' 2>/dev/null || true"

    check_output "${label}_bg"    "$outfile_bg"
    check_output "${label}_burst" "$outfile_burst"

    for f in "$outfile_bg" "$outfile_burst"; do
        aws s3 cp "$f" "s3://${S3_BUCKET}/$(basename $RESULTS_DIR)/$(basename $f)" \
            >> "$LOG" 2>&1 && log "S3 upload: $(basename $f)" \
            || log "WARN: S3 upload failed for $f"
    done
    sleep 2
}

# ============================================================
# Phase 0a: Git state verification
# Fail early if the fork has uncommitted changes — means the binary
# on this node does not match what is in version control.
# ============================================================

log "=== Homa EC2 benchmark: node0=$(hostname) node1=$NODE1_IP ==="
log "Results → $RESULTS_DIR"
log ""
log "=== Phase 0a: Git state verification ==="

FORK_STATUS=$(git -C "$HOME/HomaModule" status --porcelain 2>/dev/null || echo "GIT_ERROR")
[[ "$FORK_STATUS" == "GIT_ERROR" ]] && die "Cannot read git status of HomaModule"
if [[ -n "$FORK_STATUS" ]]; then
    die "HomaModule fork has uncommitted changes — Phase 0b will reset to origin/main
and these changes would be lost.
Dirty files:
$FORK_STATUS
Commit or stash on the Mac before running."
fi

FORK_COMMIT=$(git -C "$HOME/HomaModule" rev-parse HEAD)
OG_COMMIT=$(git -C "$HOME/HomaModule-og" rev-parse HEAD 2>/dev/null || echo "unknown")

log "Fork commit : $FORK_COMMIT"
log "OG commit   : $OG_COMMIT (patches: homa.h 8MB, BUILD_BUG_ON 520)"
log "kernel      : $(uname -r)"
log "instance    : $(curl -sf http://169.254.169.254/latest/meta-data/instance-type 2>/dev/null || echo unknown)"

cat > "$RESULTS_DIR/provenance.txt" <<PROV
fork_commit=$FORK_COMMIT
og_commit=$OG_COMMIT
node0=$(hostname)
node1=$NODE1_IP
date=$(date -u +%Y-%m-%dT%H:%M:%SZ)
instance_type=$(curl -sf http://169.254.169.254/latest/meta-data/instance-type 2>/dev/null || echo unknown)
kernel=$(uname -r)
PROV

aws s3 cp "$RESULTS_DIR/provenance.txt" \
    "s3://${S3_BUCKET}/$(basename $RESULTS_DIR)/provenance.txt" \
    >> "$LOG" 2>&1 || log "WARN: provenance S3 upload failed"

log "Provenance recorded."

# ============================================================
# Phase 0b: Fresh build from GitHub (both nodes)
# Always clones/resets from GitHub and builds from source — never trusts
# pre-built binaries.
#   node0: reset fork to origin/main + re-clone OG + apply patches + build
#          both .ko files + build cp_node
#   node1: reset fork to origin/main + build cp_node only
#          (OG .ko is not needed: load_module scp's it from node0)
# Both nodes build in parallel; failures abort with the build log path.
# ============================================================

log ""
log "=== Phase 0b: Fresh build from GitHub (both nodes) ==="

# --- node0: fork ---
log "node0: resetting fork to origin/main..."
git -C "$HOME/HomaModule" fetch --depth=1 origin main \
    || die "node0: git fetch failed for fork"
git -C "$HOME/HomaModule" reset --hard origin/main \
    || die "node0: git reset failed for fork"
log "node0: fork at $(git -C "$HOME/HomaModule" rev-parse --short HEAD)"

# --- node0: OG (re-clone fresh, then apply ABI patches) ---
log "node0: cloning OG Homa fresh from PlatformLab..."
rm -rf "$HOME/HomaModule-og"
git clone --depth=1 https://github.com/PlatformLab/HomaModule.git "$HOME/HomaModule-og" \
    || die "node0: git clone failed for OG Homa"

# Patch 1: raise message length cap to match fork (1 MB -> 8 MB)
sed -i 's/#define HOMA_MAX_MESSAGE_LENGTH 1000000/#define HOMA_MAX_MESSAGE_LENGTH 8000000/' \
    "$HOME/HomaModule-og/homa.h"
grep -q '8000000' "$HOME/HomaModule-og/homa.h" \
    || die "node0: OG patch failed — HOMA_MAX_MESSAGE_LENGTH not 8000000 in homa.h"

# Patch 2: update ABI size assert to match enlarged homa_rcvmsg_control (88 -> 520)
sed -i 's/!= 88)/!= 520)/' "$HOME/HomaModule-og/homa_plumbing.c"
grep -q '!= 520' "$HOME/HomaModule-og/homa_plumbing.c" \
    || die "node0: OG patch failed — BUILD_BUG_ON still not != 520 in homa_plumbing.c"
log "node0: OG patches applied"

# --- node1: fork (SSH) ---
log "node1: resetting fork to origin/main..."
ssh -o StrictHostKeyChecking=no "$NODE1_IP" "
    git -C \$HOME/HomaModule fetch --depth=1 origin main &&
    git -C \$HOME/HomaModule reset --hard origin/main
" || die "node1: fork reset failed"
log "node1: fork at $(ssh -o StrictHostKeyChecking=no "$NODE1_IP" \
    'git -C $HOME/HomaModule rev-parse --short HEAD' 2>/dev/null || echo unknown)"

# --- Build both nodes in parallel ---
log "Building on both nodes in parallel (allow ~3-5 min)..."
BUILD_LOG_NODE0="$RESULTS_DIR/build_node0.log"

{
    make -j$(nproc) -C "$HOME/HomaModule"     >> "$BUILD_LOG_NODE0" 2>&1
    make -j$(nproc) -C "$HOME/HomaModule-og" >> "$BUILD_LOG_NODE0" 2>&1
    make -C "$HOME/HomaModule/util" cp_node   >> "$BUILD_LOG_NODE0" 2>&1
} &
NODE0_BUILD_PID=$!

ssh -o StrictHostKeyChecking=no "$NODE1_IP" \
    "make -j\$(nproc) -C \$HOME/HomaModule     >  /tmp/build_node1.log 2>&1 &&
     make -C \$HOME/HomaModule/util cp_node    >> /tmp/build_node1.log 2>&1" &
NODE1_BUILD_PID=$!

wait $NODE0_BUILD_PID || die "node0 build failed — see $BUILD_LOG_NODE0"
log "node0: build complete"

BUILD_LOG_NODE1="$RESULTS_DIR/build_node1.log"
wait $NODE1_BUILD_PID \
    || { scp -o StrictHostKeyChecking=no \
             "$NODE1_IP:/tmp/build_node1.log" "$BUILD_LOG_NODE1" 2>/dev/null; \
         die "node1 build failed — see $BUILD_LOG_NODE1"; }
scp -o StrictHostKeyChecking=no "$NODE1_IP:/tmp/build_node1.log" \
    "$BUILD_LOG_NODE1" 2>/dev/null || true
log "node1: build complete"

# --- Verify binaries exist ---
[[ -f "$FORK_MODULE" ]] || die "fork .ko missing after build: $FORK_MODULE"
[[ -f "$OG_MODULE"   ]] || die "OG .ko missing after build: $OG_MODULE"
[[ -f "$CP_NODE"     ]] || die "cp_node missing after build: $CP_NODE"
log "Binaries verified: fork.ko  og.ko  cp_node"

# --- Update provenance with post-build commit hashes ---
FORK_COMMIT=$(git -C "$HOME/HomaModule" rev-parse HEAD)
OG_COMMIT=$(git -C "$HOME/HomaModule-og" rev-parse HEAD 2>/dev/null || echo "unknown")
log "Fork commit (built): $FORK_COMMIT"
log "OG commit   (built): $OG_COMMIT  (patches: homa.h 8MB, BUILD_BUG_ON 520)"
cat >> "$RESULTS_DIR/provenance.txt" <<PROV2
fork_commit_built=$FORK_COMMIT
og_commit_built=$OG_COMMIT
PROV2
aws s3 cp "$RESULTS_DIR/provenance.txt" \
    "s3://${S3_BUCKET}/$(basename $RESULTS_DIR)/provenance.txt" \
    >> "$LOG" 2>&1 || log "WARN: provenance S3 re-upload failed"
log "Phase 0b complete."

# ============================================================
# Phase 0c: Smoke tests — 10s per protocol with 4KB fixed workload.
# Verifies module loading, node connectivity, and cp_node workload parsing
# before committing to 300-second runs.
# ============================================================

log ""
log "=== Phase 0c: Smoke tests (10s × 3 protocols, 4KB workload) ==="
SMOKE_DUR=10

# TCP smoke
log "Smoke [1/3]: TCP"
cleanup_cp_node
ssh -o StrictHostKeyChecking=no "$NODE1_IP" \
  "nohup sudo $CP_NODE server --protocol tcp --ports $SERVER_PORTS > /tmp/server.log 2>&1 &"
sleep 1
sudo timeout 15 "$CP_NODE" client \
    --protocol tcp --workload 4000 \
    --server-nodes 1 --servers 1 --ports $PORTS \
    --client-max $CLIENT_MAX --server-ports $SERVER_PORTS \
    --gbps 100 > /tmp/smoke_tcp.txt 2>&1 &
SMOKE_PID=$!
sleep $SMOKE_DUR
sudo pkill -SIGINT -f '[c]p_node' 2>/dev/null || true
wait $SMOKE_PID 2>/dev/null || true
cleanup_cp_node
SMOKE_LINES=$(wc -l < /tmp/smoke_tcp.txt 2>/dev/null || echo 0)
[[ $SMOKE_LINES -lt $MIN_LINES ]] && \
    die "TCP smoke test failed ($SMOKE_LINES lines < $MIN_LINES). Output:
$(cat /tmp/smoke_tcp.txt)"
log "Smoke TCP: OK ($SMOKE_LINES lines)"

# OG Homa smoke
log "Smoke [2/3]: OG Homa"
load_module "$OG_MODULE" 0
tune_homa 50000
ssh -o StrictHostKeyChecking=no "$NODE1_IP" \
  "nohup sudo $CP_NODE server --protocol homa --ports $SERVER_PORTS --buf-bpages 2000 > /tmp/server.log 2>&1 &"
sleep 1
sudo timeout 15 "$CP_NODE" client \
    --protocol homa --workload 4000 \
    --server-nodes 1 --servers 1 --ports $PORTS \
    --client-max $CLIENT_MAX --server-ports $SERVER_PORTS \
    --buf-bpages 1100 --gbps 100 > /tmp/smoke_og.txt 2>&1 &
SMOKE_PID=$!
sleep $SMOKE_DUR
sudo pkill -SIGINT -f '[c]p_node' 2>/dev/null || true
wait $SMOKE_PID 2>/dev/null || true
cleanup_cp_node
sudo rmmod homa 2>/dev/null || true
ssh -o StrictHostKeyChecking=no "$NODE1_IP" "sudo rmmod homa 2>/dev/null || true"
SMOKE_LINES=$(wc -l < /tmp/smoke_og.txt 2>/dev/null || echo 0)
[[ $SMOKE_LINES -lt $MIN_LINES ]] && \
    die "OG Homa smoke test failed ($SMOKE_LINES lines < $MIN_LINES). Output:
$(cat /tmp/smoke_og.txt)"
log "Smoke OG Homa: OK ($SMOKE_LINES lines)"

# Fork Homa smoke
log "Smoke [3/3]: Fork Homa"
load_module "$FORK_MODULE" 5000
tune_homa 50000
ssh -o StrictHostKeyChecking=no "$NODE1_IP" \
  "nohup sudo $CP_NODE server --protocol homa --ports $SERVER_PORTS --buf-bpages 2000 > /tmp/server.log 2>&1 &"
sleep 1
sudo timeout 15 "$CP_NODE" client \
    --protocol homa --workload 4000 \
    --server-nodes 1 --servers 1 --ports $PORTS \
    --client-max $CLIENT_MAX --server-ports $SERVER_PORTS \
    --buf-bpages 1100 --gbps 100 > /tmp/smoke_fork.txt 2>&1 &
SMOKE_PID=$!
sleep $SMOKE_DUR
sudo pkill -SIGINT -f '[c]p_node' 2>/dev/null || true
wait $SMOKE_PID 2>/dev/null || true
cleanup_cp_node
sudo rmmod homa 2>/dev/null || true
ssh -o StrictHostKeyChecking=no "$NODE1_IP" "sudo rmmod homa 2>/dev/null || true"
SMOKE_LINES=$(wc -l < /tmp/smoke_fork.txt 2>/dev/null || echo 0)
[[ $SMOKE_LINES -lt $MIN_LINES ]] && \
    die "Fork Homa smoke test failed ($SMOKE_LINES lines < $MIN_LINES). Output:
$(cat /tmp/smoke_fork.txt)"
log "Smoke Fork Homa: OK ($SMOKE_LINES lines)"

log "=== Phase 0c complete: all smoke tests passed — proceeding to Phase 4 ==="

# ============================================================
# Phase 4: Realistic mixed workloads
# 5 mixes × 3 protocols × 5 min = 15 runs (~95 min including overhead)
# ============================================================

log ""
log "=== Phase 4: Custom workload mixes (mix_a/b/c/d/e × 3 protocols × 5 min) ==="
P4_DUR=300

for proto_label in "tcp:tcp:none" "homa_og:homa:og" "homa_fork:homa:fork"; do
    proto="${proto_label%%:*}"
    homa_proto="${proto_label#*:}"; homa_proto="${homa_proto%:*}"
    mod_key="${proto_label##*:}"

    if [[ "$mod_key" == "og" ]]; then
        load_module "$OG_MODULE" 0
        tune_homa 50000
    elif [[ "$mod_key" == "fork" ]]; then
        load_module "$FORK_MODULE" 5000
        tune_homa 50000
    fi

    # Per-mix client_max: scale down for large-message mixes so the grant
    # window isn't split across too many concurrent RPCs.
    # mix_a/c: all unscheduled (<=10KB), 100 concurrent fine
    # mix_b:   avg ~96KB, grants kick in for 60% of msgs — 50 concurrent
    # mix_e:   avg ~5MB, all scheduled — 20 concurrent
    run_exp "p4_${proto}_mix_a" "$homa_proto" "mix_a" "$P4_DUR" 100
    run_exp "p4_${proto}_mix_b" "$homa_proto" "mix_b" "$P4_DUR" 50
    run_exp "p4_${proto}_mix_c" "$homa_proto" "mix_c" "$P4_DUR" 100
    run_exp "p4_${proto}_mix_e" "$homa_proto" "mix_e" "$P4_DUR" 20

    run_mix_d "p4_${proto}_mix_d" "$homa_proto" "$P4_DUR"
done

# ============================================================
# Cleanup and final S3 sync
# ============================================================

log ""
log "=== Phase 4 complete. Final S3 sync... ==="
sudo rmmod homa 2>/dev/null || true
ssh -o StrictHostKeyChecking=no "$NODE1_IP" 'sudo rmmod homa 2>/dev/null || true'

aws s3 cp --recursive "$RESULTS_DIR" "s3://${S3_BUCKET}/$(basename $RESULTS_DIR)/" \
    2>&1 | tee -a "$LOG"

log "=== DONE. Results at s3://${S3_BUCKET}/$(basename $RESULTS_DIR)/ ==="
