# idrac-fan-control

Temperature-based fan control for Dell PowerEdge servers with **iDRAC 7 or 8** (R720, R720XD, R630 and similar), talking to the iDRAC over IPMI-over-LAN. It is a small bash script in a small container, meant to run unattended in Docker or Kubernetes.

Below a low temperature the fans are held at a fixed, quiet speed. At a high temperature, control goes back to Dell's own automatic profile. In between, the current mode is kept (hysteresis), so the fans do not flap.

It triggers on an **inlet, exhaust or other temperature sensor of your choice** (default: exhaust, sensor ID `01h` on the R720XD), not on CPU temperature. Exhaust air reflects everything in the chassis, including drives, which matters on storage-heavy servers where the CPUs sit idle while the drives heat the box. Other projects that read only the CPU sensors are a better fit for compute-heavy machines.

## Safety behaviour

This tool turns off the server's own fan control while it is running, so what it does when things go wrong matters.

* **Starts in automatic mode** and never assumes manual mode is already active.
* **Restores Dell automatic control on SIGTERM and SIGINT, immediately.** The waits between cycles are interruptible, so a container stop does not have to wait out the interval (a plain `sleep` would delay the signal handler and Kubernetes' 30 second grace period could expire first).
* **Tolerates a missed read, then falls back.** An iDRAC can stall for a minute or more, so one failed read does not hand control back (that would cause an audible burst of fan noise). After `FAILURES_BEFORE_AUTOMATIC` consecutive failed cycles (default 3) it restores Dell automatic control.
* **Exits non-zero after `MAX_CONSECUTIVE_FAILURES` failed cycles (default 5)** (after trying to restore automatic control), so Docker or Kubernetes restarts it.
* **Fast reads:** the iDRAC's sensor list is downloaded once and cached locally (`-S`), which makes each read several times faster than re-reading it every time. If the cache cannot be built, reads still work, only slower. A missing sensor ID rebuilds the cache.
* **Liveness check:** `idrac-fan-control --healthcheck` succeeds only if the control loop completed a cycle recently.
* **The iDRAC password never appears on a command line.** It is passed to `ipmitool` through the environment (`-E`).
* **`MONITORING_ONLY=true`** logs what would happen and sends no fan commands. Use it first, to prove the login, network path and sensor reading.

Be aware of what it cannot do: if the container is killed hard (SIGKILL) or the host running it loses power while the iDRAC is in manual mode, the fans stay at the manual speed until something else takes over. Alert on server temperatures independently of this tool.

## Requirements

* iDRAC 7 or 8, or iDRAC 9 on firmware **3.30.30.30 or older**. Newer iDRAC 9 firmware removed the raw fan commands this uses.
* **IPMI over LAN** enabled in the iDRAC.
* An iDRAC account with **Administrator** privilege (raw fan commands need it).
* Network access from the container to the iDRAC on UDP port 623.

## Configuration

All settings are environment variables.

| Variable | Default | Meaning |
|----------|---------|---------|
| `IDRAC_HOST` | (required) | iDRAC address |
| `IDRAC_USER` | (required) | iDRAC account |
| `IDRAC_PASSWORD` | (required) | iDRAC password |
| `TEMP_SENSOR_ID` | `01h` | IPMI sensor ID to watch (see below) |
| `TEMP_HIGH` | `50` | At or above this (°C), switch to Dell automatic control |
| `TEMP_LOW` | `45` | At or below this (°C), switch to manual control. Must be lower than `TEMP_HIGH` |
| `FAN_PERCENT` | `20` | Manual fan speed, 10 to 100 |
| `INTERVAL_SEC` | `60` | Seconds between checks |
| `INITIAL_DELAY_SEC` | `5` | Seconds to wait after the first automatic-mode command |
| `IPMI_TIMEOUT_SEC` | `30` | Timeout for each IPMI command. iDRAC 7 reads often take 3 to 15 seconds |
| `SDR_DUMP_TIMEOUT_SEC` | `120` | Timeout for downloading the sensor list (once, at start) |
| `FAILURES_BEFORE_AUTOMATIC` | `3` | Consecutive failed cycles before restoring Dell automatic control |
| `MAX_CONSECUTIVE_FAILURES` | `5` | Consecutive failed cycles before restoring automatic control and exiting. Must be at least `FAILURES_BEFORE_AUTOMATIC` |
| `MODE_REASSERT_LOOPS` | `10` | While in manual mode, re-send the manual-mode command every this many cycles, in case the iDRAC took control back. A mode switch that times out is also retried on the next cycle |
| `MONITORING_ONLY` | `false` | `true` to log without changing fans |
| `HEARTBEAT_LOOPS` | `10` | Log a status line every this many cycles |
| `HEALTH_FILE` | `/tmp/idrac-fan-control.healthy` | File touched each cycle, used by `--healthcheck` |
| `HEALTH_MAX_AGE_SEC` | `3 x INTERVAL_SEC + 40` | How old `HEALTH_FILE` may be before `--healthcheck` fails |

Find your sensor IDs with:

```bash
ipmitool -I lanplus -H <idrac> -U <user> -E sdr type temperature
```

The ID is the second column (for example `01h` for "Exhaust Temp" on an R720XD). Sensor IDs differ between server models, so check them rather than assuming.

## Run it

Start with monitoring-only mode:

```bash
docker run --rm \
  -e IDRAC_HOST=192.0.2.10 -e IDRAC_USER=root -e IDRAC_PASSWORD='...' \
  -e MONITORING_ONLY=true \
  ghcr.io/dskaggs/idrac-fan-control:<version>
```

Then drop `MONITORING_ONLY` to take control. Use `--restart unless-stopped` so it comes back after a failure.

## Kubernetes

One Deployment per iDRAC. Keep the password in a Secret.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: idrac-fan-control-server1
spec:
  replicas: 1
  strategy:
    type: Recreate # never two controllers for one server
  selector:
    matchLabels:
      app: idrac-fan-control-server1
  template:
    metadata:
      labels:
        app: idrac-fan-control-server1
    spec:
      terminationGracePeriodSeconds: 30
      containers:
        - name: idrac-fan-control
          image: ghcr.io/dskaggs/idrac-fan-control:<version>
          env:
            - name: IDRAC_HOST
              value: 192.0.2.10
            - name: MONITORING_ONLY
              value: "true" # remove once the logs look right
            - name: IDRAC_USER
              valueFrom:
                secretKeyRef: { name: idrac-credentials, key: username }
            - name: IDRAC_PASSWORD
              valueFrom:
                secretKeyRef: { name: idrac-credentials, key: password }
          livenessProbe:
            exec:
              command: ["/usr/local/bin/idrac-fan-control", "--healthcheck"]
            initialDelaySeconds: 60
            periodSeconds: 60
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            runAsNonRoot: true
            capabilities: { drop: ["ALL"] }
          volumeMounts:
            - { name: tmp, mountPath: /tmp }
      volumes:
        - name: tmp
          emptyDir: { medium: Memory }
```

## Development

```bash
bash tests/run.sh   # uses a fake ipmitool, no hardware needed
shellcheck idrac-fan-control.sh tests/run.sh tests/fake-ipmitool
```

CI runs ShellCheck and the tests on every push and pull request, and builds and pushes the image on pushes to `main` and on `v*` tags. Image tags are `X.Y.Z`, `X.Y` (for tagged releases) and `sha-<commit>`. Releases are not tagged `latest`; pin a version. (`v0.1.0` was published with a stray `latest` tag by mistake. Use `0.1.1` or later.)

## Disclaimer

Overriding a server's thermal management can damage hardware if it is misconfigured. Test with `MONITORING_ONLY=true`, watch temperatures after enabling it, and keep independent temperature alerting. No warranty; see [LICENSE](LICENSE).

## License

MIT
