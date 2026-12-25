import hashlib
import hmac
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "notify_coolify.py"
spec = importlib.util.spec_from_file_location("notify_coolify", SCRIPT)
webhook = importlib.util.module_from_spec(spec)
spec.loader.exec_module(webhook)


class PushTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        self.prod, self.dev = (self.root / p for p in webhook.LOCKS.values())
        self.prod.parent.mkdir(parents=True)
        self.prod.write_text("prod")
        self.dev.write_text("dev")
        self.base = self.commit("base")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, text=True)

    def commit(self, msg):
        self.git("add", ".")
        self.git("commit", "-qm", msg)
        return self.git("rev-parse", "HEAD").strip()

    def test_updating_dev_with_production_then_merging_only_triggers_dev(self):
        self.git("checkout", "-qb", "dev")
        self.dev.write_text("new dev")
        self.commit("promote Dev")
        self.git("checkout", "-q", "main")
        self.prod.write_text("new prod")
        prod = self.commit("promote production")
        self.git("checkout", "-q", "dev")
        self.git("merge", "-q", "--no-edit", "main")
        # This intermediate commit caused the false production trigger on #1155.
        self.assertIn(webhook.LOCKS["production"], self.git("diff", "--name-only", "HEAD^", "HEAD"))
        self.git("checkout", "-q", "main")
        self.git("merge", "-q", "--no-ff", "--no-edit", "dev")
        end = self.git("rev-parse", "HEAD").strip()
        with patch.object(webhook, "git", self.git):
            self.assertEqual(webhook.changed_channels(self.base, prod), ["production"])
            self.assertEqual(webhook.changed_channels(prod, end), ["development"])
            self.assertEqual(webhook.changed_channels(self.base, end), ["production", "development"])

    def test_reverted_and_unrelated_paths_do_not_trigger(self):
        self.prod.write_text("temporary")
        self.commit("temporary")
        self.prod.write_text("prod")
        (self.root / "unrelated").write_text("new")
        end = self.commit("restore")
        with patch.object(webhook, "git", self.git):
            self.assertEqual(webhook.deployment_channels(self.base, end), [])
            for invalid in ("", "0" * 40, "main", "--help"):
                with self.assertRaises(ValueError):
                    webhook.deployment_channels(invalid, end)

    def test_skip_and_delayed_delivery(self):
        self.prod.write_text("new prod")
        prod = self.commit("[skip CD] do not deploy")
        self.dev.write_text("new dev")
        both = self.commit("both")
        self.prod.write_text("even newer prod")
        tip = self.commit("later")
        def repo(*args):
            if args[0] == "ls-remote":
                return tip + "\trefs/heads/main"
            if args[0] == "fetch":
                return ""
            return self.git(*args)
        with patch.object(webhook, "git", repo):
            self.assertEqual(webhook.deployment_channels(self.base, prod), [])
            self.assertEqual(webhook.deployment_channels(self.base, both), ["development"])


class DeliveryTests(unittest.TestCase):
    def test_main_push_forwards_only_net_changes_or_nothing(self):
        sha = "a" * 40
        env = dict(GITHUB_REPOSITORY=webhook.REPOSITORY, GITHUB_REF=webhook.MAIN,
                   GITHUB_EVENT_NAME="push", MAP_WEBHOOK_SECRET="test", BEFORE="b" * 40,
                   GITHUB_SHA=sha, PRODUCTION_APP="p", DEVELOPMENT_APP="d")
        for selected in ([], ["development"], ["production"], list(webhook.LOCKS)):
            with self.subTest(selected=selected), patch.dict(os.environ, env), \
                    patch.object(webhook, "git", return_value=sha), \
                    patch.object(webhook, "deployment_channels", return_value=selected) as compare, \
                    patch.object(webhook, "notify") as send, patch.object(webhook, "check_response"):
                webhook.main()
                compare.assert_called_once_with(env["BEFORE"], sha)
                if selected:
                    send.assert_called_once_with(webhook.payload(sha, selected, probe=False), "test")
                else:
                    send.assert_not_called()

    def test_only_selected_paths_signed_and_posted(self):
        body = webhook.payload("a" * 40, ["development"], probe=False)
        self.assertEqual(json.loads(body)["commits"][0]["modified"], [webhook.LOCKS["development"]])
        with patch.object(webhook.http.client, "HTTPSConnection") as https:
            response = https.return_value.getresponse.return_value
            response.status = 200
            response.read.return_value = b"[]"
            webhook.notify(body, "test")
            method, path, sent, headers = https.return_value.request.call_args.args
            self.assertEqual((method, path, sent), ("POST", "/webhooks/source/github/events/manual", body))
            self.assertEqual(headers["X-Hub-Signature-256"],
                             "sha256=" + hmac.new(b"test", body, hashlib.sha256).hexdigest())
            response.status = 302
            with self.assertRaises(RuntimeError):
                webhook.notify(body, "test")
        with self.assertRaises(ValueError):
            webhook.payload("a" * 40, [], probe=False)

    def test_response_must_confirm_intended_target_and_exclude_other(self):
        apps = {"production": "p", "development": "d"}
        excluded = {"application_uuid": "p", "status": "failed",
                    "details": {"watch_paths": [webhook.LOCKS["production"]]}}
        queued = {"application_uuid": "d", "status": "success", "deployment_uuid": "deployment"}
        webhook.check_response([queued, excluded], apps, ["development"], probe=False)
        for bad in ([queued], [queued, queued, excluded], [queued, dict(queued, application_uuid="p")],
                    [excluded, dict(queued, status="failed")]):
            with self.assertRaises(RuntimeError):
                webhook.check_response(bad, apps, ["development"], probe=False)

    def test_dispatch_only_probes_and_wrong_ref_cannot_notify(self):
        sha = "a" * 40
        env = dict(GITHUB_REPOSITORY=webhook.REPOSITORY, GITHUB_REF=webhook.MAIN,
                   GITHUB_EVENT_NAME="workflow_dispatch", MAP_WEBHOOK_SECRET="test",
                   GITHUB_SHA=sha, PRODUCTION_APP="p", DEVELOPMENT_APP="d")
        with patch.dict(os.environ, env), patch.object(webhook, "git", return_value=sha), \
                patch.object(webhook, "notify") as send, patch.object(webhook, "check_response"):
            webhook.main()
            self.assertEqual(send.call_count, 2)
            for call in send.call_args_list:
                self.assertIn("[skip cd]", json.loads(call.args[0])["commits"][0]["message"])
            os.environ["GITHUB_REF"] = "refs/heads/dev"
            with self.assertRaises(RuntimeError):
                webhook.main()
            self.assertEqual(send.call_count, 2)
