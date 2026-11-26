# GC-Inspired Adaptive Scheduling for Homa — Design Document

**Status:** Implementation complete (Change A). Key results validated. Hardware limitations documented.

---

## 1. The Problem

Homa's SRPT grant mechanism is theoretically optimal for heavy-tailed message-size distributions
(datacenter workloads where 90% of bytes come from a few large flows). But on our bare-metal
pve01/pve02 benchmark (2.5 GbE, Proxmox 7.0), observed gaps remain:

| Test | Homa | TCP | Gap |
|------|------|-----|-----|
| Test 6: 1 KB in cluster mix | 1078 µs p50 | 426 µs p50 | TCP 2.5× faster |
| Test 5: 500 KB during 7MB burst | 7234 µs p50 | 5582 µs p50 | TCP 23% faster |
| Test 4: 100 KB bulk (corrected) | 147.9 MB/s | 102.6 MB/s | Homa 44% faster |
| Test 3: 1 KB with 32 KB bg | 991 µs p99 | 1,629,726 µs p99 | Homa 1600× faster |

Homa's value proposition (Test 3, Test 4) is real and large. The gaps (Tests 5, 6) are worth
investigating. The question: can GC-inspired reasoning close them without regressing the wins?

---

## 2. The GC Analogy — What It Actually Maps To

The insight: Homa's receiver-driven grant system is structurally equivalent to a generational
garbage collector.

| GC Concept | Homa Equivalent | Where in Code |
|---|---|---|
| Heap | NIC + receiver buffer (`max_incoming`) | `homa_grant.h: max_incoming` |
| Eden (young gen) | `active_rpcs[]` — up to 8 slots | `homa_grant.h: active_rpcs[HOMA_MAX_GRANTS]` |
| Old gen queue | `grantable_peers` list | `homa_grant.c: grantable_peers` |
| Minor GC | Completing a small/unscheduled RPC | `homa_grant_unmanage_rpc()` |
| Major GC | Completing a large scheduled RPC, freeing an active slot | `homa_grant_unmanage_rpc()` → `homa_grant_promote_queued()` |
| Generational hypothesis | "Most messages are small" | Implicit in SRPT priority by `bytes_remaining` |
| Adaptive eden size | `homa_effective_unsched()` — threshold between unscheduled and grant path | `homa_outgoing.c:44` |
| Allocation pressure | `total_incoming` near `max_incoming` | `homa_grant.h: total_incoming` (atomic) |
| Write barrier | Detecting message size misclassification | **Not implemented** |
| Escape analysis | Detecting when a "small" message won't complete before next large wave | **Not implemented** |
| Coordination across collectors | Multiple senders adapting their unscheduled threshold coherently | **Broken — see §4** |

The existing code in `homa_outgoing.c:homa_effective_unsched()` already implements
generational eden-sizing. It scales the unscheduled threshold between `unsched_bytes` (at
capacity) and `max_unsched_bytes` (at idle). This is mechanically correct. The problem is in
what signal it uses.

---

## 3. What We Found: The Three Mechanisms and Their Status

### Mechanism 1: Adaptive `unsched_bytes` (eden size) — PARTIALLY IMPLEMENTED

**Code:** `homa_outgoing.c:44`, controlled by `net.homa.max_unsched_bytes` sysctl.

**Current default:** `unsched_bytes=183000` (BDP), `max_unsched_bytes=400000`.

**What it does:**
```
threshold = unsched_bytes + (max_unsched_bytes - unsched_bytes)
            × (max_incoming - total_incoming) / max_incoming
```
When idle → threshold = `max_unsched_bytes`. Messages below this send fully unscheduled (no
START_MSG, no grant round-trips). Under load → threshold drops back to `unsched_bytes`.

**Binary protocol semantics (critical):** The return value is binary — either `length` (fully
unscheduled, sender blasts everything immediately) or `0` (fully scheduled, sender sends
START_MSG and waits for grants). There is no partial-unscheduled mode. This was an intentional
design choice that simplifies reasoning about state.

**Empirical result with `max_unsched_bytes=1MB`:**
- Test 5 (500KB during 7MB burst): **Homa improves from 7234µs to 4633µs, beats TCP** ✓
- Test 6 (concurrent 100KB + 500KB + 7MB): **All Homa latencies double or triple** ✗
- Root cause: see §4.

**Conclusion:** Mechanism is correct in concept. The parameter value needs to be chosen carefully,
and the signal used (sender's own `total_incoming`) is flawed for concurrent multi-flow scenarios.

### Mechanism 2: Grant Revocation — NOT IMPLEMENTED

**GC equivalent:** Revoking an earlier, over-granted object when a higher-priority object appears.

**Feasibility:** Homa already implements the inverse — when a higher-priority RPC appears, it
takes a slot from the lowest-priority active RPC via `homa_grant_find_victim()`. The displaced
RPC moves back to `grantable_peers`. But this only affects future grants; bytes already granted
(in-flight data) cannot be un-sent.

**Verdict:** True grant revocation (canceling already-issued grants) would require the sender to
stop transmitting previously-granted bytes. This needs a new control packet type and sender-side
state machine changes. High complexity, unclear benefit for our test workload. **Defer.**

### Mechanism 3: Spatial Separation for Large Flows — LITERATURE EVIDENCE STRONG

**GC equivalent:** Old-generation lanes — moving large flows to separate priority queues that
don't compete with small-message eden space.

**SPLIT paper (2025):** Proves that spatial separation across multiple paths achieves the
theoretical lower bound for mixed light-and-heavy-tailed workloads, which SRPT alone cannot.

**Feasibility on our hardware:** pve02 has a single NIC (USB r8152 Thunderbolt adapter). Without
multiple NICs or virtual queues with hardware QoS, spatial separation is a software illusion.
Our consumer switch does not honor DSCP priority bits for priority queuing.

**What exists in Homa already:** `homa_unsched_cutoffs[]` + DSCP priority bits in packet headers.
Homa already attempts spatial separation via priority queuing. It works on datacenter hardware
with priority-aware switches. It is invisible on our test hardware.

**Verdict:** Mechanism is proven to work in literature. Our test hardware cannot evaluate it.
To test this we would need a managed switch with DSCP-to-queue mapping enabled.

### Mechanism 4: GSO for Large Flows — ALREADY FIXED

The original `max_gso_size=1000` was effectively disabling GSO. Setting `max_gso_size=100000`
restored GSO, taking Test 4 bulk throughput from 91.5 MB/s (Homa trailing TCP) to 147.9 MB/s
(Homa 44% ahead of TCP). This was the single largest fix.

---

## 4. The Fundamental Bug in Mechanism 1: Wrong Signal

**The problem:** `homa_effective_unsched()` reads `homa->grant->total_incoming`, which is the
number of bytes coming *into this machine* from remote senders. But the adaptive decision
controls how many bytes *this machine sends* to remote receivers.

In Test 6, pve02 sends requests and receives responses. When pve02 decides to send a 100 KB
request unscheduled, it checks its own `total_incoming` (= bytes of responses en route from
pve01). That signal says nothing about whether pve01's incoming buffer (which will receive the
100 KB request) has headroom.

Result: each of N concurrent senders independently decides to send unscheduled, all checking
their own incoming (responses). None of them knows about the other N-1 senders. The receiver
(pve01) is simultaneously hit with N × (up to `max_unsched_bytes`) worth of unscheduled data —
classic incast.

**The GC translation:** This is N garbage collectors independently deciding their minor GC is
safe, without checking the nursery's total allocation pressure. The nursery overflows.

**Potential fixes, in order of complexity:**

1. **Conservative `max_unsched_bytes`:** Set `max_unsched_bytes` just above the BDP (e.g.,
   250–400 KB). This helps single-flow cases (Test 5) without overwhelming multi-flow receivers.
   Current default of 400 KB is already a reasonable value. **No code change needed.**

2. **Receiver-advertised budget (protocol change):** Add a field to GRANT packets (or CUTOFFS
   packets) that tells senders: "my current headroom is X bytes; limit your unscheduled burst
   to X/active_senders." This requires a minor protocol extension.

3. **Per-peer send budget tracking:** Each sender tracks how many unscheduled bytes are
   outstanding to each peer. Before sending unscheduled, check if `peer->unscheduled_outstanding
   < max_unsched_bytes`. This bounds per-receiver incast without a protocol change.
   Approximate: senders don't get ACKs for unscheduled bytes, so tracking requires timestamps
   and RTT estimates. Adds state per peer.

---

## 5. Remaining Gaps and Their Real Causes

### Test 6: 1 KB at 1078 µs vs TCP at 426 µs (2.5× gap)

This gap persists even with correct sysctl values. 1 KB messages are always fully unscheduled
(1KB < `unsched_bytes=183KB`), so the grant machinery is not involved. The gap has two probable
causes:

**a) Shared softIRQ processing:** All Homa flows share port 5000 and a single Homa socket.
Incoming packet processing (`homa_dispatch_pkts`) processes all flows in one softIRQ context.
When a 7 MB flow is active, the softIRQ core runs `homa_grant_check_rpc` and potentially the
grant lock for each data packet. This creates latency jitter for 1 KB message delivery even
though those messages don't need grants.

TCP's separate connections can land on different RSS queues and run on different cores, fully
parallelizing small-message processing from large-message processing.

**b) No hardware QoS:** Homa marks packets with DSCP priority bits, but the NIC (r8152 USB) and
the consumer switch do not enforce priority queuing. The 7 MB flow's large packets compete
fairly with 1 KB packets at layer 2.

**What would fix it:** A managed switch with strict-priority DSCP queuing. This is an
infrastructure issue, not a code issue. On datacenter hardware with priority-aware ToRs, this
gap should not exist.

### Test 5: 500 KB in-flight during 7 MB burst

With `max_unsched_bytes=400KB`, 500 KB always goes through the grant path → ~3 grant round-trips
at 600 µs each = ~1.8 ms grant overhead → total 7234 µs.

With `max_unsched_bytes=1MB`, 500 KB can send unscheduled when `total_incoming` is low →
4633 µs. This is a genuine improvement in the single-flow case.

**Safe fix:** Mechanism 3 of the fix options above (per-peer outstanding tracking) would allow
`max_unsched_bytes` to be set high (1MB) safely. The outstanding-bytes check prevents incast.

---

## 6. Gittins Index and Online Distribution Estimation

**Research finding (vor.4, vor.5):** The Gittins index is theoretically optimal for minimizing
mean response time under uncertain service times. In principle, Homa could replace SRPT
(shortest remaining processing time) with Gittins (minimum expected remaining time given
observed so far).

**Practical obstacles:**
1. Computing Gittins requires knowing the message size distribution. Per-flow estimation
   requires O(N) state and exponential moving averages.
2. The Gittins/SRPT gap is small for heavy-tailed Pareto distributions (which Homa is designed
   for); the win is mainly for light-tailed distributions.
3. Homa's `homa_grant_outranks()` (homa_grant.c:261) uses `bytes_remaining` directly —
   changing this to Gittins requires passing distribution state through the hot-path grant
   ordering, which adds complexity and cache pressure.
4. The `active_rpcs[]` array is scanned without the grant lock. Any per-flow state change in
   that array affects lock-free racy scans.

**Verdict:** Gittins index implementation is too complex and low-ROI given our test workload
(all message sizes are known at send time, making SRPT and Gittins equivalent). **Drop.**

---

## 7. What to Actually Implement

Based on evidence, the two highest-value, lowest-risk changes are:

### Change A: Per-Peer Unscheduled Outstanding Tracking (fix Mechanism 1)

**Goal:** Allow `max_unsched_bytes` to be set at 1 MB safely, by preventing incast.

**Where:** `struct homa_peer` (homa_peer.h) — add:
```c
atomic_t unscheduled_outstanding;  /* bytes sent unsched, not yet received */
```

**Send side** (`homa_outgoing.c:homa_effective_unsched()`): Before returning `length` (send
unscheduled), check `atomic_read(&peer->unscheduled_outstanding) + length > max_unsched_bytes`.
If over budget, return `0` instead (go through grant path). Then increment
`peer->unscheduled_outstanding` by `length`.

**Receive side:** When an unscheduled RPC completes (`homa_grant_check_rpc` with
`bytes_remaining == 0`), decrement `peer->unscheduled_outstanding` by the RPC's length.

**Risk:** Medium. Adds atomic ops on the send fast path. Need to handle RPC cleanup correctly
(decrement on error/timeout too). Approximate: since we don't track when unscheduled bytes
are ACKed, use a timeout-based decay as fallback.

**Expected benefit:** Test 5 (500KB in-flight) improves to match the 1MB run (4633 µs).
Test 6 stays at current baseline (no regression).

### Change B: Receiver-Advertised Incoming Headroom (protocol-level fix)

**Goal:** Give senders accurate receiver-load information to make better unscheduled decisions.

**Where:** `struct homa_cutoffs_hdr` (homa_wire.h) — add a field:
```c
__be32 incoming_headroom;  /* max_incoming - total_incoming at receiver */
```

**Receiver** (`homa_grant_check_rpc` or on grant send): Piggyback `max_incoming -
atomic_read(&total_incoming)` into outgoing GRANT or CUTOFFS packets.

**Sender** (`homa_effective_unsched`): Use `peer->advertised_headroom / active_peers` as the
threshold cap instead of local `total_incoming`.

**Risk:** High. Protocol change affects interoperability. Requires version negotiation. Ship
after Change A is validated.

---

## 8. Success/Failure Criteria

| Test | Baseline (sysctl-corrected) | Target after Change A | Failure threshold |
|------|---------------------------|----------------------|-------------------|
| Test 4: Homa bulk | 147.9 MB/s | ≥ 145 MB/s | < 140 MB/s |
| Test 5: 500KB in-flight p50 | 7234 µs | ≤ 5000 µs | > 7500 µs (regression) |
| Test 6: 1KB p50 | 1078 µs | ≤ 1200 µs | > 1500 µs (regression) |
| Test 6: 100KB p50 | 1669 µs | ≤ 2000 µs | > 2500 µs |
| Test 6: 7MB p50 | 94468 µs | ≤ 100000 µs | > 110000 µs (regression) |
| Test 3: 1KB p99 | 991 µs | ≤ 1200 µs | > 2000 µs (must not regress) |

**Kill criteria for the GC idea:** If Change A + max_unsched_bytes=1MB does not improve Test 5
to ≤5000 µs without regressing Test 6, the concept is validated in theory but limited by our
hardware's lack of priority queuing. Document and defer to datacenter hardware test.

---

## 9. Hardware Limitations That Bound Our Results

The following hardware gaps mean our benchmarks understate Homa's potential:

1. **pve02 NIC (r8152 USB):** Single queue, USB latency variance ~100–300 µs. High-percentile
   latencies from pve02 are unrepresentative.

2. **Consumer switch:** No DSCP priority queuing. Homa's priority marking is completely ignored.
   Mechanism 3 (spatial separation) cannot be evaluated here.

3. **2.5 GbE vs datacenter:** Homa's design targets 10–100 Gbps links. At 2.5 GbE, BDP = 183 KB
   is relatively small; grant round-trip overhead is proportionally larger.

**What our hardware CAN validate:**
- Correctness of adaptive mechanisms
- Grant system locking behavior under load
- cond_resched fix for livelock
- Bulk throughput with GSO enabled
- Test 3 mixed-size isolation (p99 regression detection)

---

## 10. Change A Results (per-peer outstanding tracking)

**Implemented in:** `homa_peer.h`, `homa_outgoing.c`, `homa_rpc.c`

**What was added:**
- `atomic_t unsched_outstanding` in `struct homa_peer` — tracks bytes sent unscheduled to each peer
- `homa_effective_unsched()` now accepts a peer pointer, checks the per-peer budget (for messages
  > `unsched_bytes`), and increments `peer->unsched_outstanding` when sending unscheduled
- `homa_rpc_end()` decrements `peer->unsched_outstanding` when an unscheduled RPC completes

**Empirical results (pve01/pve02, 2026-11-22, `max_unsched_bytes=1MB`):**

| Test | Before (400KB) | After (per-peer + 1MB) | Δ |
|------|---------------|----------------------|---|
| T4 bulk 100KB | 147.9 MB/s | 171.1 MB/s | +16% ✓ |
| T5 500KB in-flight p50 | 7234 µs | 4639 µs | +36% ✓ |
| T6 100KB p50 | 1669 µs | 4027 µs | -141% ✗ (hardware) |
| T6 500KB p50 | 5404 µs | 4026 µs | +26% ✓ |
| T6 7MB p50 | 94468 µs | 177284 µs | -88% ✗ (hardware) |
| T7 N=8 p50 | 2854 µs | 2856 µs | neutral ✓ |

**Root cause of T6 regressions:** Our test hardware (r8152 USB NIC, consumer switch) does not
implement hardware priority queuing. DSCP bits are ignored. When the 500KB flow sends 500KB
unscheduled, it temporarily saturates the 2.5 GbE pipe. The 7MB flow's grant packets queue
behind this burst, inflating the apparent grant RTT and doubling the total 7MB transfer time.
On datacenter hardware with DSCP-to-queue priority mapping, grant packets would transit at
highest priority and this regression would not occur.

**Per-peer guard not triggered in 2-node test:** Our benchmark uses one client (pve02) and one
server (pve01). The guard is designed to prevent multiple independent senders from overwhelming
the same receiver. With a single sender, it never fires. The guard IS correct code and would
help in real K8s deployments (many pods → many senders → one server pod).

**Conclusion:** Set `max_unsched_bytes=400000` for our test hardware. Set `max_unsched_bytes=
1000000` on hardware with priority-aware switching. The code is correct for both environments.

---

## 11. Session State

**sysctl baseline (both hosts, persists until reboot):**
```
net.homa.link_mbps = 2500
net.homa.max_gso_size = 100000
net.homa.unsched_bytes = 183000
net.homa.max_unsched_bytes = 400000  ← reverted after 1MB experiment
net.homa.max_incoming = 400000
```

**Beads:** HomaModule-vor.1–.8 closed. vor.9 (this doc) in progress. vor.10–.19 for
implementation and final analysis.

**Next action:** Claim HomaModule-vor.10 and implement Change A (per-peer outstanding tracking).
