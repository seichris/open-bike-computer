#!/usr/bin/env python3
"""Keep one healthy API serving while Coolify replaces a map Compose project."""
from __future__ import annotations

import json
import re
import subprocess
import sys
import threading
import time
from pathlib import Path


PROXY = Path("/data/coolify/proxy")
IMAGE = r"ghcr\.io/seichris/open-bike-computer-map-platform@sha256:[0-9a-f]{64}"
GATE = "/tmp/bicino-serving"
ACK = "/tmp/bicino-handoff-ready"
REQUEST = "/data/.bicino-handoff-request"
OWNER = "vc.8o.bicino.handoff"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def docker(*args, stdin=None, timeout=30):
    # Don't pass environment values via arguments, disk or the system journal.
    result = subprocess.run(["docker", *args], input=stdin, text=True,
                            capture_output=True, timeout=timeout)
    require(result.returncode == 0, f"Docker {args[0]} failed ({result.returncode})")
    return result.stdout.strip()


def inspect(name):
    return json.loads(docker("inspect", "--type", "container", name))[0]


def healthy(container):
    return bool(container) and container["State"].get("Health", {}).get("Status") == "healthy"


def wait_for(check, seconds, message):
    end = time.monotonic() + seconds
    while True:
        value = check()
        if value:
            return value
        require(time.monotonic() < end, message)
        time.sleep(1)


def environment(api, production, graph):
    env = dict(item.split("=", 1) for item in api["Config"]["Env"])
    channel = "production" if production else "development"
    require(env["MAP_PLATFORM_DEPLOYMENT_CHANNEL"] == channel, "Channel mismatch")
    require(env["MAP_PLATFORM_INLINE_WORKER_ENABLED"] == "0", "Inline worker enabled")
    require(env["MAP_PLATFORM_DATA_ROOT"] == "/data", "Unexpected data root")
    if production:
        env["MAP_PLATFORM_BICYCLE_ROUTING_UPSTREAM_URL"] = f"http://{graph}:8002"
    for key, value in env.items():
        require(re.fullmatch(r"[a-zA-Z_][a-zA-Z0-9_]*", key) and
                "\n" not in value and "\r" not in value, "Invalid environment file record")
    return "".join(f"{key}={value}\n" for key, value in env.items())


def proxy_labels(name, network, host, channel_config, production):
    # Carry over the Cloudflare path exclusions, allowlist and no-store policy.
    routers = channel_config["http"]["routers"]
    (cloud,) = routers.values()
    alias = "api.bicino.com" if production else "api-dev.bicino.com"
    require(f"Host(`{alias}`)" in cloud["rule"] and cloud["entryPoints"] == ["https"],
            "Unexpected Cloudflare router")
    policies = cloud["middlewares"]
    require(any(m.endswith("-no-store") for m in policies), "Missing no-store policy")
    if production:
        require(any(m.endswith("-cloudflare-sources") for m in policies),
                "Missing production source restrictions")
    require(all(m in channel_config["http"]["middlewares"] for m in policies),
            "Unknown middleware")
    mark = name + "-marker"
    labels = {"traefik.enable": "true", "traefik.docker.network": network,
              f"traefik.http.middlewares.{mark}.headers.customresponseheaders.X-Bicino-Handoff": "active"}
    for suffix, rule, port, middleware in [
        ("direct", f"Host(`{host}`) && PathPrefix(`/`)", 8080, []),
        ("cloud", cloud["rule"], 8081 if production else 8080, [m + "@file" for m in policies]),
    ]:
        key = name + "-" + suffix
        router = f"traefik.http.routers.{key}"
        labels.update({
            router + ".entrypoints": "https", router + ".tls": "true",
            router + ".rule": rule, router + ".priority": str(len(rule) + 1),
            router + ".middlewares": ",".join([*middleware, mark]),
            router + ".service": key,
            f"traefik.http.services.{key}.loadbalancer.server.port": str(port),
        })
    return labels


def forwarder_config(source):
    # Same network namespace as the temporary API. Preserve all original
    # source checks, client-IP reconstruction, request limits and headers.
    for old, new in [("listen 8080;", "listen 8081;"),
                     ("set $map_api map-platform-api:8080;", "set $map_api 127.0.0.1:8080;")]:
        require(source.count(old) == 1, "Unexpected production forwarding configuration")
        source = source.replace(old, new)
    return source


class Handoff:
    def __init__(self, channel, network):
        require(channel in ("production", "development"), "Unknown channel")
        require(re.fullmatch("[a-z0-9]{24}", network), "Invalid project ID")
        self.production = channel == "production"
        self.channel = channel
        self.network = network
        self.name = "bicino-handoff-" + channel
        self.graph = self.name + "-graph"
        self.forwarder = self.name + "-forwarder"
        self.hosts = (["maps.8o.vc", "api.bicino.com"] if self.production else
                      ["maps-dev.8o.vc", "api-dev.bicino.com"])
        self.volume = network + "_map-platform-data"
        self.owned = []

    def primary(self, role="api"):
        service = "map-platform-" + role
        ids = docker("ps", "-q", "--no-trunc", "--filter", "label=coolify.applicationUuid=" + self.network,
                     "--filter", "label=com.docker.compose.service=" + service).splitlines()
        if len(ids) != 1:
            return None
        container = inspect(ids[0])
        require(container["HostConfig"]["NetworkMode"] == self.network,
                "Unexpected Coolify network")
        return container

    def start(self, name, args, stdin=None):
        require(not docker("ps", "-aq", "--filter", f"name=^/{name}$"),
                "Existing handoff container requires reconciliation")
        ident = docker("run", "-d", "--pull=never", "--name", name,
                       "--label", OWNER + "=" + self.network, "--log-opt", "max-size=5m",
                       "--log-opt", "max-file=2", "--security-opt", "no-new-privileges",
                       *args, stdin=stdin)
        self.owned.append(ident)
        return ident

    def start_graph(self):
        graph = self.primary("valhalla")
        require(graph and healthy(graph), "Routing graph is not healthy")
        (mount,) = graph["Mounts"]
        require(mount["Type"] == "bind" and mount["Destination"] == "/graph" and not mount["RW"]
                and re.fullmatch("/var/lib/bicino-valhalla-production/graphs/[a-f0-9]{64}", mount["Source"]),
                "Unexpected routing graph")
        require(re.fullmatch(r"ghcr\.io/valhalla/valhalla-scripted@sha256:[a-f0-9]{64}",
                             graph["Config"]["Image"]), "Unexpected routing image")
        self.start(self.graph, [
            "--network", self.network, "--memory", "2g", "--cpus", "2",
            "--read-only", "--tmpfs", "/tmp:size=64m",
            "--mount", "type=bind,src=" + mount["Source"] + ",dst=/graph,readonly",
            "--entrypoint", "/bin/bash", graph["Image"], "-ec",
            "valhalla_build_config --mjolnir-tile-extract /graph/valhalla_tiles.tar > /tmp/valhalla.json"
            " && exec valhalla_service /tmp/valhalla.json 2",
        ])
        docker("exec", self.graph, "curl", "--retry", "20", "--retry-connrefused",
               "--retry-delay", "1", "-fsS", "http://localhost:8002/status")

    def start_forwarder(self):
        forwarder = inspect("bicino-map-api-prod-forwarder")
        require(re.fullmatch(r"nginx@sha256:[a-f0-9]{64}", forwarder["Config"]["Image"]),
                "Unexpected forwarder image")
        source = (PROXY / "bicino-map-api-prod-forwarder/nginx.conf").read_text()
        config = Path("/run") / self.name / "nginx.conf"
        config.write_text(forwarder_config(source))
        self.start(self.forwarder, [
            "--network", "container:" + self.name, "--read-only", "--tmpfs", "/run",
            "--tmpfs", "/var/cache/nginx", "--mount",
            f"type=bind,src={config},dst=/etc/nginx/nginx.conf,readonly", "--entrypoint",
            "nginx", forwarder["Image"], "-g", "daemon off;",
        ])

    def prepare(self, old):
        import yaml

        config = old["Config"]
        require(healthy(old) and re.fullmatch(IMAGE, config["Image"]), "Expected a healthy pinned API")
        (mount,) = old["Mounts"]
        require(mount.get("Name") == self.volume and mount["Destination"] == "/data"
                and mount["RW"], "Unexpected API storage")
        host, _ = self.hosts
        channel = "prod" if self.production else "dev"
        policy = yaml.safe_load((PROXY / f"dynamic/bicino-map-api-{channel}-cloudflare.yaml").read_text())
        labels = proxy_labels(self.name, self.network, host, policy, self.production)
        env = environment(old, self.production, self.graph)
        if self.production:
            self.start_graph()
        self.start(self.name, [
            "--network", self.network, "--env-file", "/dev/stdin", "--init",
            "--mount", f"type=volume,src={self.volume},dst=/data",
            "--health-cmd", f"test -f {GATE} && curl -fsS http://localhost:8080/healthz >/dev/null",
            "--health-interval", "1s", "--health-timeout", "3s", "--health-retries", "1",
            *[s for k, v in labels.items() for s in ("--label", k + "=" + v)],
            "--entrypoint", "uvicorn", old["Image"], "--factory", "map_platform.api:create_app",
            "--host", "0.0.0.0", "--port", "8080", "--no-access-log",
        ], stdin=env)
        if self.production:
            self.start_forwarder()
        docker("exec", self.name, "curl", "--retry", "15", "--retry-connrefused",
               "--retry-delay", "1", "-fsS", "http://localhost:8080/healthz")

    def probe(self, host, active=None):
        args = ["curl", "-fsS", "-i", "--max-time", "5"]
        if host == self.hosts[0]:
            args += ["--resolve", host + ":443:127.0.0.1"]
        result = subprocess.run([*args, f"https://{host}/healthz"], capture_output=True)
        if result.returncode:
            return False
        headers, _, body = result.stdout.partition(b"\r\n\r\n")
        if active is not None and (b"x-bicino-handoff: active" in headers.lower()) != active:
            return False
        try:
            health = json.loads(body)
        except ValueError:
            return False
        return (isinstance(health, dict) and health.get("status") == "ok" and
                health.get("deploymentChannel") == self.channel)

    def routed(self, active):
        return all(self.probe(host, active) for host in self.hosts)

    def observe(self, host, stop):
        # Independent from readiness checks. Never delay or veto a switch here.
        total = failed = 0
        while not stop.is_set():
            start = time.monotonic()
            try:
                ok = self.probe(host)
            except (OSError, subprocess.SubprocessError):
                ok = False
            total += 1
            if not ok:
                failed += 1
                print(f"{host} health sample failed", flush=True)
            stop.wait(max(0, 1 - (time.monotonic() - start)))
        print(f"{host} health samples={total} failed={failed}", flush=True)

    def cleanup(self):
        for ident in reversed(self.owned):
            require(inspect(ident)["Config"]["Labels"][OWNER] == self.network, "Ownership mismatch")
            docker("stop", "--time", "90", ident, timeout=105)
            docker("rm", ident)

    def activate(self):
        docker("exec", self.name, "touch", GATE)
        wait_for(lambda: self.routed(True), 35, "Handoff routes not ready")
        print("Serving both hostnames via the previous API image", flush=True)

    def await_replacement(self, old):
        deadline = time.monotonic() + 900
        while True:
            time.sleep(2)
            try:
                current = self.primary()
                if healthy(current) and current["Id"] != old["Id"]:
                    if not self.production or healthy(self.primary("valhalla")):
                        # Allow for Traefik events and the production forwarder’s 10s DNS cache.
                        time.sleep(12 if self.production else 5)
                        ready = self.primary()
                        if (healthy(ready) and ready["Id"] == current["Id"] and
                                (not self.production or healthy(self.primary("valhalla")))):
                            return
            except (RuntimeError, subprocess.SubprocessError):
                # Container removal can race inspection. Never withdraw on that race.
                continue
            if time.monotonic() > deadline:
                print("Replacement overdue. Keeping the last working API online.", flush=True)
                deadline = time.monotonic() + 300

    def drain(self):
        docker("exec", self.name, "rm", "-f", GATE)
        try:
            wait_for(lambda: self.routed(False), 20, "Regular routes not ready")
        except Exception:
            docker("exec", self.name, "touch", GATE)
            raise
        print("Normal routes verified. Draining temporary API.", flush=True)
        self.cleanup()

    def run(self):
        old = self.primary()
        require(old is not None, "Primary unavailable")
        docker("exec", old["Id"], "test", "-f", REQUEST)
        stop = threading.Event()
        observers = [threading.Thread(target=self.observe, args=(host, stop), daemon=True)
                     for host in self.hosts]
        for observer in observers:
            observer.start()
        try:
            self.replace(old)
        finally:
            stop.set()
            for observer in observers:
                observer.join(timeout=6)

    def replace(self, old):
        try:
            self.arm(old)
        except Exception:
            # Avoid repeatedly triggering the path unit on a rejected deployment.
            docker("exec", old["Id"], "rm", "-f", REQUEST)
            raise
        self.await_replacement(old)
        self.drain()

    def arm(self, old):
        try:
            self.prepare(old)
        except Exception:
            self.cleanup()
            raise
        try:
            self.activate()
            docker("exec", old["Id"], "test", "-f", REQUEST)
            docker("exec", old["Id"], "touch", ACK)
        except Exception:
            self.drain()
            raise


if __name__ == "__main__":
    Handoff(*sys.argv[1:]).run()
