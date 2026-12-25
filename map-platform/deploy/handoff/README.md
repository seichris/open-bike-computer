# Map API availability during a Coolify Compose deployment

Coolify stops a Compose stack before starting its replacement. A short-lived
copy of the current API serves HTTPS while the new API starts. This covers
the usual replacement gap on the same host. Workers and maintenance still
restart. Jobs may wait, and an in-flight request or long download can still
be interrupted. This does not cover host failures or a cold start.

## Before enabling

Use only with backward-compatible changes. Old and new processes can share
the data volume. For incompatible schema, credential, policy or artifact
changes, schedule maintenance and disable the hook before deployment. Check
for active jobs. Confirm enough memory for another API and, in production,
another routing process using the same read-only graph. Do not copy secrets
into Git or attach the Docker socket to an app container.

The installation expects systemd, Docker, Python 3 with PyYAML, curl,
Coolify's Laravel CLI, its local named volumes and a Traefik proxy using
Docker health. Verify the pinned API image, network, volume, proxy labels,
public hosts and systemd service after Coolify or proxy changes. The host
must be able to reach both URLs and validate their certificates.

Copy this directory to a root-only location on the host. Set `PROJECT` to
the selected Coolify application UUID and `CHANNEL` to `development` or
`production`. Run as root when no deployments are in progress.

```sh
bash install.sh "$CHANNEL" "$PROJECT"
bash configure.sh "$CHANNEL" "$PROJECT" enable
systemctl status "bicino-handoff@$CHANNEL.path"
```

Install on development first. The Python program and hook are installed
per channel. The unit template is shared. The configuration script verifies
the main branch and manifest, refuses to replace a different hook and does
not enqueue a deployment. Disable the previous hook with its matching copy
before changing the hook text.

## What to verify on a deployment

Coolify runs the single-line pre-deploy hook in the old API. It writes a
fixed request marker. A systemd path unit starts a host process which only
accepts the configured app and storage. It starts the existing local image
using its running configuration and passes environment values via stdin.
It never starts a second worker. The production standby also runs a copy
of Valhalla and a forwarding sidecar that preserves the client IP checks.
The Cloudflare router reuses the active path rule and file middlewares.

The command waits up to 120 seconds for acknowledgement. The helper must
first see both URLs return the correct channel and the temporary
`X-Bicino-Handoff: active` header. Failure before acknowledgement should
abort the deployment with the original API still running. Once a different
API is healthy and stable, along with Valhalla in production, the helper
withdraws the temporary routes, checks both regular responses and drains
the owned containers. Health sampling runs separately from these decisions.

```sh
journalctl -u "bicino-handoff@$CHANNEL.service" --since '30 minutes ago'
docker ps -a --filter "label=vc.8o.bicino.handoff=$PROJECT"
```

Look for both handoff and return messages, a nonzero sample count and
`failed=0` for each hostname, then successful service exit with no temporary
containers. Sampling targets the local HTTPS ingress for the direct host and
the public Cloudflare endpoint for the alias. Check from an external client
as well. Verify the new container IDs, worker and maintenance health separately.
A finished Coolify job can precede healthy routing.

## Recovery

If a deployment fails after acknowledgement, keep the temporary API running.
Inspect the queue, health, proxy rules and journal. The helper waits for a new
healthy primary and reports an overdue replacement after 15 minutes. If
the normal route check fails during withdrawal it reopens the temporary gate
and exits for operator intervention. Inspect availability immediately.

To prevent further handoffs, clear only the matching hook first. Stopping
the path watcher does not remove a serving standby.

```sh
bash configure.sh "$CHANNEL" "$PROJECT" disable
systemctl disable --now "bicino-handoff@$CHANNEL.path"
```

Restore the last known good deployment through Coolify with the hook
disabled if necessary. A waiting helper will switch back automatically.
If the helper has exited with temporary containers still present, first
verify the regular API and routing graph are healthy. Check the owner
label against the selected project and record the full temporary container
IDs. Withdraw the temporary route with
`docker exec "$TEMP_API_ID" rm -f /tmp/bicino-serving`. Check both HTTPS
health responses for the correct channel and absence of the temporary
header. On failure immediately run
`docker exec "$TEMP_API_ID" touch /tmp/bicino-serving` and investigate.
On success stop each verified standby by ID with `docker stop --time 90`
and remove it with `docker rm` in forwarder, API, graph order. Never remove
the shared data volume or graph. Re-enable the path and hook only after the
failure has been resolved. With the hook disabled, expect the original gap
on future replacements.
