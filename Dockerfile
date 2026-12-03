FROM alpine:3.22

# bash: the script uses bash features. ipmitool: IPMI-over-LAN client.
# Both are installed at build time so the container needs no network access
# to start and has a fixed, reviewable content.
RUN apk add --no-cache bash ipmitool

COPY idrac-fan-control.sh /usr/local/bin/idrac-fan-control

# Remote IPMI needs no privileges, so run as the unprivileged "nobody" user.
USER 65534:65534

# Exec form: bash is PID 1 and receives SIGTERM directly, so it can restore
# Dell automatic fan control before the container stops.
ENTRYPOINT ["/usr/local/bin/idrac-fan-control"]

# Exits 0 only if the control loop completed a cycle recently.
HEALTHCHECK --interval=60s --timeout=5s --start-period=30s --retries=3 \
  CMD ["/usr/local/bin/idrac-fan-control", "--healthcheck"]
