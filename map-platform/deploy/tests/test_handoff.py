import importlib.util
import subprocess
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch


SCRIPT = Path(__file__).resolve().parents[1] / "handoff" / "handoff.py"
spec = importlib.util.spec_from_file_location("handoff", SCRIPT)
handoff = importlib.util.module_from_spec(spec)
spec.loader.exec_module(handoff)


def container(identity):
    return {"Id": identity, "State": {"Health": {"Status": "healthy"}}}


class HandoffTests(unittest.TestCase):
    def setUp(self):
        self.api = handoff.Handoff("production", "a" * 24)
        self.old = container("old")

    def test_environment_is_channel_bound_and_never_runs_a_worker(self):
        env = ["MAP_PLATFORM_DEPLOYMENT_CHANNEL=production",
               "MAP_PLATFORM_INLINE_WORKER_ENABLED=0", "MAP_PLATFORM_DATA_ROOT=/data",
               "TOKEN=includes=equals"]
        api = {"Config": {"Env": env}}
        result = handoff.environment(api, True, "graph")
        self.assertIn("TOKEN=includes=equals\n", result)
        self.assertIn("UPSTREAM_URL=http://graph:8002\n", result)
        with self.assertRaises(RuntimeError):
            handoff.environment(api, False, "graph")
        for extra in ["MAP_PLATFORM_INLINE_WORKER_ENABLED=1", "VALUE=one\nOTHER=two"]:
            with self.assertRaises(RuntimeError):
                handoff.environment({"Config": {"Env": env + [extra]}}, True, "graph")

    def test_cloudflare_policy_is_required_and_preserved(self):
        rule = "Host(`api.bicino.com`) && Path(`/healthz`)"
        names = ["prod-no-store", "prod-cloudflare-sources"]
        router = {"entryPoints": ["https"], "rule": rule, "middlewares": names}
        config = {"http": {"routers": {"cloud": router}, "middlewares": dict.fromkeys(names)}}
        labels = handoff.proxy_labels("temp", self.api.network, self.api.hosts[0], config, True)
        self.assertEqual(labels["traefik.http.routers.temp-cloud.rule"], rule)
        self.assertEqual(labels["traefik.http.routers.temp-cloud.middlewares"],
                         "prod-no-store@file,prod-cloudflare-sources@file,temp-marker")
        self.assertEqual(labels["traefik.http.services.temp-cloud.loadbalancer.server.port"], "8081")
        names.pop()
        with self.assertRaises(RuntimeError):
            handoff.proxy_labels("temp", self.api.network, self.api.hosts[0], config, True)

    def test_forwarder_only_changes_listener_and_upstream(self):
        original = "listen 8080; return 403; set $map_api map-platform-api:8080;"
        self.assertEqual(handoff.forwarder_config(original),
                         "listen 8081; return 403; set $map_api 127.0.0.1:8080;")
        with self.assertRaises(RuntimeError):
            handoff.forwarder_config(original * 2)

    @patch.object(handoff, "docker")
    def test_ack_only_after_routes_and_rechecking_request(self, docker):
        self.api.prepare = Mock()
        self.api.routed = Mock(return_value=True)
        self.api.arm(self.old)
        self.api.routed.assert_called_once_with(True)
        self.assertEqual(docker.call_args_list, [
            call("exec", self.api.name, "touch", handoff.GATE),
            call("exec", "old", "test", "-f", handoff.REQUEST),
            call("exec", "old", "touch", handoff.ACK),
        ])

    @patch.object(handoff, "docker")
    def test_failed_activation_withholds_ack_and_withdraws_standby(self, docker):
        self.api.primary = Mock(return_value=self.old)
        self.api.prepare = Mock()
        self.api.activate = Mock(side_effect=RuntimeError("route failed"))
        self.api.drain = Mock()
        with self.assertRaisesRegex(RuntimeError, "route failed"):
            self.api.replace(self.old)
        self.api.drain.assert_called_once()
        self.assertNotIn(call("exec", "old", "touch", handoff.ACK), docker.call_args_list)
        docker.assert_called_with("exec", "old", "rm", "-f", handoff.REQUEST)

    @patch.object(handoff.time, "sleep")
    def test_waits_for_stable_new_api_and_graph_even_after_inspection_race(self, sleep):
        new, graph = container("new"), container("graph")
        self.api.primary = Mock(side_effect=[
            self.old, RuntimeError("removed"), None, new, None,
            new, graph, new, None, new, graph, new, graph,
        ])
        self.api.await_replacement(self.old)
        self.assertEqual(self.api.primary.call_count, 13)

    @patch.object(handoff, "docker")
    def test_failed_switch_back_restores_gate_without_cleanup(self, docker):
        self.api.cleanup = Mock()
        with patch.object(handoff, "wait_for", side_effect=RuntimeError("down")):
            with self.assertRaisesRegex(RuntimeError, "down"):
                self.api.drain()
        docker.assert_called_with("exec", self.api.name, "touch", handoff.GATE)
        self.api.cleanup.assert_not_called()

    @patch("builtins.print")
    def test_observer_counts_failures_without_blocking_cutover(self, output):
        self.api.probe = Mock(side_effect=[True, OSError(), False])
        stop = Mock()
        stop.is_set.side_effect = [False, False, False, True]
        self.api.observe("example.com", stop)
        output.assert_called_with("example.com health samples=3 failed=2", flush=True)

    @patch.object(subprocess, "run")
    def test_both_hosts_must_serve_the_expected_channel_and_marker(self, run):
        def response(channel, active):
            marker = "X-Bicino-Handoff: active\r\n" if active else ""
            body = '{"status":"ok","deploymentChannel":"' + channel + '"}'
            return Mock(returncode=0, stdout=("HTTP/2 200\r\n" + marker + "\r\n" + body).encode())

        ok = response("production", True)
        for other in [response("development", True), response("production", False), Mock(returncode=1)]:
            run.side_effect = [ok, other]
            self.assertFalse(self.api.routed(True))
        run.side_effect = [ok, ok]
        self.assertTrue(self.api.routed(True))
