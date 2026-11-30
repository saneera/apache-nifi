# HFC2 – Circuit Manager: Retry & Dead Letter Design

**Sprint:** HFC2-Cycle2-Sprint 9 · **PI:** PI9
**Component:** Apache NiFi – BLACK · Circuit Manager
**Reviewers:** Jakob, Asif

---

## 1. Goal

Automatically retry transient TCP and downstream errors on the Fragment Manager (FM) calls with bounded back-off, and fail fast with a clear error to the caller – all within **60 seconds** – so short outages recover without manual intervention and longer outages are reported cleanly instead of timing out.

---

## 2. Design Overview

```
                 ┌──────────── success ───────────► Continue (response to Red)
                 │
Fragment Manager │──── transient error ──► Retry (10s → 20s → 20s)
   call (PUT/    │                              │
   POST)         │                              ├─ succeeds ──► Continue
                 │                              └─ retries exhausted (~50s) ─┐
                 │                                                           ▼
                 └──── permanent error ────────────────────────────► Error handling
                                                                             │
                                         ┌───────────────────┬───────────────┴──────────┐
                                         ▼                   ▼                          ▼
                                  Dead Letter Queue   503 response to Red      Error logs
                                                        (caller gets a       (NiFi log + OTel)
                                                         fast, clear error)
```

---

## 3. Error Classification

| Outcome | Example | Type | Action |
|---|---|---|---|
| Success | HTTP 2xx | – | Continue |
| Connection failure | FM down, connection refused, timeout | Transient (TCP) | Retry → error handling |
| Server error | HTTP 5xx | Transient (downstream) | Retry → error handling |
| Client error | HTTP 4xx | Permanent | Error handling immediately |

---

## 4. Retry & Timeout Configuration

Applied to both FM calls (PUT and POST).

### Retry policy

| Setting | Value |
|---|---|
| Retry attempts | 3 (4 calls in total) |
| First wait (penalty duration) | 10s |
| Back-off | Exponential: 10s → 20s → 20s (third wait capped) |
| Maximum back-off | 20s |
| Back-off scope | Per message (other messages keep flowing) |

### Per-call timeouts

| Setting | Previous (PUT / POST) | New |
|---|---|---|
| Connection timeout | 5s / 60s | **2s** |
| Read timeout | 15s / 60s | **2s** |
| Write timeout | 15s / 60s | **2s** |

Short per-call timeouts with retries replace long single-call timeouts: a stalled FM is detected quickly and retried, rather than one call blocking for up to a minute.

> **Constraint:** the 2s read timeout requires FM to respond normally in under ~1–2s. If FM is slower (e.g. large POST fragments), normal requests will time out and be retried – the read timeout must then be raised and the retry window reduced to stay within 60s.

### Timeline

```
Attempt:  1st call   Retry 1   Retry 2   Retry 3
Time:     0s         10s       30s       50s   → error handling
```

| Scenario | Total time |
|---|---|
| Short FM blip | Recovers within 10–50s |
| FM down (connection refused) | Fails at ~50s |
| FM hanging (worst case) | 4 × ~2s + 50s ≈ **58s** |

All scenarios complete within the **60-second** budget.

---

## 5. Error Handling

When retries are exhausted (or on a permanent error), the message is handled in three ways:

| Action | Purpose |
|---|---|
| **Dead Letter Queue** | Original request kept for inspection and manual replay, tagged with failure reason, error message and timestamp |
| **503 response to Red** | Caller (CC) receives a fast, clear error instead of waiting for its own timeout |
| **Error logs** | ERROR entry in the NiFi log and an ERROR record in the OpenTelemetry Collector (reason, status code, source) via the existing OTel logging path |

Safeguards:
- Failures when sending to OTel are not fed back into the error path (prevents a logging loop if the collector is down).
- Sensitive headers are excluded and log bodies are size-limited.

---

## 6. Finding: Caller Timeout vs NiFi Retry

The call is request/response – the caller (CC) waits on its own timeout. If NiFi is still retrying after CC gives up, the work is wasted and CC may re-send, causing duplicates.

**Observed during testing (before this change):** while FM was restarting, the caller timed out and returned **400**, while NiFi continued retrying and delivered the request to FM after FM recovered – i.e. the request completed after the caller had already given up.

**Worst-case NiFi time:**

| Call | Before (old timeouts, no retry budget) | After |
|---|---|---|
| PUT | ~2.5 min | ≤ ~58s |
| POST | ~12 min | ≤ ~58s |

**Budget rule:**
```
(attempt timeouts + back-offs + margin)  <  caller timeout (60s)
```

**Known values**

| Item | Value |
|---|---|
| Caller timeout budget | 60s |
| FM restart time | ~60s |
| Red request expiration | Must be ≥ 60s (default 1 min – to verify) |
| FM normal response time (PUT / POST) | TBC – must be under ~1–2s (read timeout is 2s) |

**Conclusions**
1. FM outages of up to ~50s are recovered transparently within the caller's timeout.
2. A full FM restart (~60s) **cannot** be hidden from a synchronous caller with a 60s timeout. NiFi now fails cleanly at ~50s with a 503 to the caller, records the request in the DLQ and logs the error – instead of the caller timing out with 400 while NiFi delivers late.
3. Old POST timeouts (60s) exceeded the caller timeout on a single attempt; reduced to 2s/2s/2s.
4. The ~58s worst case leaves very little margin under 60s; if FM's normal response time requires a longer read timeout, the retry window must be reduced (e.g. penalty 5s, max 15s, timeouts 2s/5s/5s → ~30s window, ~50s worst case).
5. Microservices cannot be changed, so NiFi cannot receive the caller's deadline; the budget is enforced by configuration.

**Options considered**

| Option | Description | Status |
|---|---|---|
| A. Bound retries to caller timeout | Tune timeouts/attempts to fit the 60s budget, fail fast with 503 | **Chosen** |
| B. Deadline-aware retry | NiFi records request arrival time and stops retrying when the caller's time is nearly up | Follow-up |
| C. Split by message type | Long durable retries for async traffic; bounded retries for request/response | Follow-up |

---

## 7. Demo

| Scenario | Expected |
|---|---|
| FM running | Success, nothing in DLQ |
| FM restarted within ~45s | Retries visible (10s, 20s gaps), then success |
| FM down / full restart | Caller receives 503 at ~50s; message in DLQ; NiFi log and OTel ERROR record |
| 4xx response | No retry → immediate error handling |
| OTel Collector down | DLQ, 503 response and NiFi log still work, no logging loop |

Evidence: Data Provenance on the FM InvokeHTTP (attempt timestamps), DLQ queue listing, caller response time and status, OTel log query.

---

## 8. Future Work

- Operator notifications via the HFC2 Notification Service (with duplicate suppression to avoid alert storms).
- Add jitter to retries to avoid all messages retrying at once when FM recovers.
- Persistent DLQ with a replay path.
- Alerting on OTel ERROR records and DLQ depth.
- Confirm FM calls are safe to repeat (idempotency).
- Options B/C above if full FM restarts must be survived transparently.
