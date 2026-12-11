# NiFi Grafana Dashboard – "NiFi 2.x - Flow Health"

This dashboard shows how NiFi is doing: whether it is up, how much data is moving, where queues are building up, and how much memory it is using. It reads from Prometheus, which collects NiFi's metrics every 30 seconds.

- File: `nifi-dashboard-v2.json`
- Refreshes every 30 seconds
- Opens on the last 6 hours (change it top right)

---

## Loading the dashboard

1. Grafana → **Dashboards** → **New** → **Import**.
2. Upload `nifi-dashboard-v2.json`, click **Load**, then **Import**.
   To update an older copy, import over it and choose **Overwrite**.
3. Set the filters at the top (see below) and click **Save** so they stick.

If Grafana has no Prometheus data source yet, add one. For sil-direct Red it is `http://172.27.3.23:30502/prometheus`. The `/prometheus` on the end is needed.

---

## Filters at the top

| Filter | What it does | Set it to |
| --- | --- | --- |
| **Prometheus (RED / BLACK)** | Which Prometheus to read from | The Prometheus that scrapes the NiFi you want |
| **NiFi job** | Which NiFi | `nifi-red` or `nifi-black` |
| **Process group** | Narrows the throughput, queues and processor panels to one or more groups | `All`, or the group you are looking at |
| **Key processor** | The processor(s) to watch closely, such as `ListenTCP` or `PutTCP` | The processors that should always have traffic |
| **Pod regex** | Which pod the CPU and memory panels show | `.*nifi-red.*` or `.*nifi-black.*` |

Which panels follow the **Process group** filter:

| Row | Follows Process group? |
| --- | --- |
| Overview | No, always the whole NiFi |
| Throughput | Yes (the two process group graphs) |
| Key processor | No, follows **Key processor** instead |
| Queues and back-pressure | Yes |
| JVM and pod | No, always the whole NiFi |
| Processors table | Yes |

A group only shows its **own** processors and queues. If a group has child groups inside it, pick those too (the filter allows more than one).

---

## Read this first: "5 min" numbers

NiFi does not count from when it started. Every in/out number is **how much passed in the last 5 minutes**, recalculated all the time. So:

- A steady flow shows as a fairly flat line, not a line that keeps climbing.
- A value of `0` means nothing went through in the last 5 minutes.
- After NiFi restarts, numbers start low and build up over 5 minutes.

---

## Row 1 – Overview

Six tiles that answer "is NiFi OK right now?". These always show the whole NiFi.

| Tile | What it shows | Colours |
| --- | --- | --- |
| **NiFi metrics endpoint** | Can Prometheus reach NiFi | Green UP / red DOWN |
| **FlowFiles in (5 min)** | FlowFiles NiFi received in the last 5 minutes | Red at 0, green above |
| **FlowFiles out (5 min)** | FlowFiles NiFi sent out in the last 5 minutes | Blue |
| **FlowFiles queued** | Everything waiting in all queues | Green, orange from 5,000, red from 20,000 |
| **Active threads** | How many processor threads are busy | Green |
| **JVM heap used** | Memory used by NiFi | Green, orange from 75%, red from 85% |

**DOWN** means NiFi is down, or Prometheus can't get in (certificate, user or network problem). Every other panel goes empty when this is DOWN.

---

## Row 2 – Throughput

| Panel | What it shows |
| --- | --- |
| **FlowFiles received / sent per process group** | A line per selected group, "in" and "out" |
| **Bytes received / sent per process group** | Same, in bytes |
| **Key processor activity** | In and out for the processor(s) picked in **Key processor** |
| **Selected processor(s) tile** | In + out for the key processors. Red at 0 |

How to read it:

- **In and out lines close together**: data is flowing through.
- **In above out for a while**: data is going in but not coming out, so check the queues row.
- **Key processor tile red**: nothing passed through that processor in 5 minutes. For `ListenTCP` this means nothing arrived. It is the same idea as the MonitorActivity processor in the flow, but it still works when NiFi itself is down.

---

## Row 3 – Queues and back-pressure

Follows the **Process group** filter. Each label shows `group: source → destination`.

| Panel | What it shows | Colours |
| --- | --- | --- |
| **Top 10 queues (FlowFiles)** | The 10 connections with the most waiting | Green, orange from 1,000, red from 8,000 |
| **Back-pressure used %** | How full each queue is against its back-pressure limit (count or size, whichever is worse) | Green, yellow 60%, orange 80%, red 90% |
| **Queued FlowFiles over time** | Every queue that has anything in it, over time | – |

What back-pressure means: when a queue reaches **100%**, NiFi stops the processor feeding it. Data then backs up further up the flow.

How to read it:

- A queue that keeps **growing** means the processor after it is slow, stopped or failing.
- A queue near **80–90%** needs looking at before it stops the flow.
- Look at the **destination** name, which is usually the processor with the problem.

---

## Row 4 – JVM and pod

Always the whole NiFi.

| Panel | What it shows | Watch for |
| --- | --- | --- |
| **JVM heap** | Memory used vs. the maximum | Used staying close to max |
| **JVM threads** | Total and daemon threads | A count that keeps climbing |
| **GC time** | Time spent cleaning up memory, per minute | Big spikes, often with high heap |
| **Pod CPU** | CPU used by the NiFi pod | Long periods at the pod's limit |
| **Pod memory** | Memory used by the pod | Close to the pod's memory limit (OOM kills) |
| **File descriptor usage** | Open files vs. the limit | Getting close to 100% |

If the pod panels are empty, the **Pod regex** doesn't match the pod name.

---

## Row 5 – Processors table

Follows the **Process group** filter. One row per processor.

| Column | Meaning |
| --- | --- |
| Process group | Which group the processor is in |
| Processor | Processor name |
| In (5 min) | FlowFiles it received in the last 5 minutes |
| Out (5 min) | FlowFiles it sent. **Red when 0** |
| Active threads | Threads it is using now |

The table is sorted so red rows (no output) come first. A red row is not always a problem:

| Red row because... | Problem? |
| --- | --- |
| The processor is stopped | Yes, unless stopped on purpose |
| Nothing arrived in the last 5 minutes | Normal for quiet flows |
| It receives data but sends nothing | **Yes**, check its bulletins in NiFi |
| It is an end-of-flow processor (e.g. LogMessage) | No, it has nothing to send on |

You can click a column header to sort, and use the filter on a column to find a processor.

---

## Quick health check

Look at these in order:

1. **Overview**: endpoint UP, heap under 75%, queued not climbing.
2. **Key processor tile**: not red.
3. **Back-pressure**: nothing above 80%.
4. **Processors table**: no unexpected red rows.

If all four look fine, NiFi is fine.

---

## When something looks wrong

| What you see | Where to look next |
| --- | --- |
| Whole dashboard empty | **NiFi job** filter is blank or wrong, or the data source is wrong |
| Endpoint DOWN | Prometheus → Status → Target health for the NiFi job. See `MONITORING.md` troubleshooting |
| One panel says "No data" | The metric name may differ in this NiFi version. In Grafana **Explore**, type `nifi_` to see real names, then fix the panel query |
| Queue and processor panels empty when a group is picked | Check the metrics have a `parent_id` label: run `nifi_amount_items_queued` in Explore |
| Pod CPU/memory empty | Fix **Pod regex** |
| Numbers look low after a restart | Normal. They fill up over 5 minutes |

---

## Changing the dashboard

- Small changes (colours, thresholds, titles): edit the panel in Grafana, then **Save**.
- To keep the change in git, use **Share → Export → Save to file** and commit the JSON back over `nifi-dashboard-v2.json`.
- If Grafana is deployed by Argo CD with provisioned dashboards, changes made only in the UI can be lost on restart. Commit the JSON.
