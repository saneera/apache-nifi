# RPG health check (CronJob)

`rpg-check.sh` runs every 5 minutes as a CronJob next to the deployer Job and checks every Remote Process Group
on that side's NiFi. It is separate from deployments: it never uploads or changes flows.

## What it checks

For every RPG with connected ports (RPGs with nothing connected are skipped):

| Check | Problem name in the log | Fixed automatically? |
|---|---|---|
| Transmission is on | `NOT_TRANSMITTING` | Yes (`AUTO_FIX=true`): turns it back on, then checks again |
| NiFi reports no authorization issue (site-to-site policy, certificate) | `AUTHORIZATION` | No |
| RPG is valid | `INVALID` | No |
| The remote input/output port still exists on the other NiFi | `REMOTE_PORT_MISSING` | No |
| The remote port is running on the other NiFi | `REMOTE_PORT_STOPPED` | No: start it on the other NiFi |
| Each connected port is transmitting | `PORT_NOT_TRANSMITTING` | No |
| Data isn't stuck: FlowFiles waiting in front of the RPG and nothing sent in the last 5 minutes, still true on a second look 60 s later | `STUCK` | Only with `RESTART_STUCK=true` (stop + start transmission) |

When there's a problem, the RPG's latest warning/error bulletins are printed under it, which usually names the
cause (e.g. `Unable to communicate with remote instance`, `403 Forbidden`).

Example log:

```
[INFO]  OK       to-red -> https://172.27.3.23:30084 (sent last 5 min: 42, queued: 0)
[WARN]  FIXING   to-otel -> https://172.27.3.23:30084: NOT_TRANSMITTING: transmission is off
[INFO]  FIXED    to-otel -> https://172.27.3.23:30084: transmission turned on
[ERROR] PROBLEM  to-cds -> https://172.27.3.23:30084
[ERROR]            - REMOTE_PORT_STOPPED: port "cds-in" is stopped on the remote NiFi
[SECTION] Result: OK=1  FIXED=1  PROBLEMS=1
```

**Exit code:** 0 when everything is OK or was fixed. 1 when a problem is left: the run shows as **Failed** in
`kubectl get jobs` and in Argo CD, so it can be noticed (and alerted on, e.g. `kube_job_status_failed` from
kube-state-metrics).

## Add it (base-manifests)

Put `rpg-check.sh` and `rpg-check-cronjob.yaml` in `base-manifests/`, next to `deployer.sh` and `deployer-job.yaml`,
then add them to `base-manifests/kustomization.yaml`:

```yaml
resources:
  - deployer-job.yaml
  - rpg-check-cronjob.yaml        # new

configMapGenerator:
  - name: flow-deploy-script      # (your existing entry for deployer.sh)
    files:
      - deployer.sh
  - name: rpg-check-script        # new
    files:
      - rpg-check.sh
```

In `rpg-check-cronjob.yaml`, make **`envFrom`** and **`image`** the same as in your `deployer-job.yaml`. The check only
needs `NIFI_URL` and the NiFi login from the same properties. Your overlays' `namePrefix` and namespace apply to it
automatically (`nifi-red-rpg-check`, `nifi-black-rpg-check`).

Commit and sync the flow-deployer app for each side. Argo CD creates the CronJob; Kubernetes runs it from then on.

## Settings (optional, in env-deploy.properties)

| Variable | Default | Meaning |
|---|---|---|
| `AUTO_FIX` | `true` | Turn transmission back on for RPGs that are off |
| `RESTART_STUCK` | `false` | Stop + start transmission on a stuck RPG |
| `STUCK_QUEUE_THRESHOLD` | `1` | FlowFiles waiting in front of an RPG that count as stuck (when nothing was sent) |
| `STUCK_RECHECK_SECONDS` | `60` | Wait before the second look, so data that just arrived isn't called stuck |
| `FIX_WAIT_SECONDS` | `30` | Wait after a fix before checking again |
| `RPG_CHECK_PG` | `root` | Only check RPGs under this process group id |

Change how often it runs with `schedule` in `rpg-check-cronjob.yaml`.

## Use it

```bash
# latest runs and their result
kubectl -n inspire-silrelease get jobs -l app.kubernetes.io/name=rpg-check
# log of the latest run
kubectl -n inspire-silrelease logs job/$(kubectl -n inspire-silrelease get jobs -l app.kubernetes.io/name=rpg-check \
  --sort-by=.metadata.creationTimestamp -o name | tail -1 | cut -d/ -f2)
# run a check now (e.g. right after a deployment)
kubectl -n inspire-silrelease create job --from=cronjob/nifi-red-rpg-check rpg-check-now
# pause / resume the checks
kubectl -n inspire-silrelease patch cronjob nifi-red-rpg-check -p '{"spec":{"suspend":true}}'
```

What it can't see: it checks this side's RPGs (sending/pulling). Whether the other NiFi then processes the data is
that side's own flow. Run the same CronJob on both sides (it is in the base, so both overlays get it).
