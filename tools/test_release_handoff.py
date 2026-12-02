from __future__ import annotations

import copy
import hashlib
import json
import os
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

from tools import publish_release as publisher
from tools import release_handoff as handoff


def metadata() -> dict:
    return {
        "schema": handoff.SCHEMA,
        "repository": "blisspixel/quotabot",
        "tag": "v0.11.6",
        "source_digest": "a" * 40,
        "run_id": 123,
        "run_attempt": 1,
        "title": "v0.11.6",
        "body": "Claude and Codex quota reads remain metadata only.\n\nQuota fixes.\n",
        "previous_tag": None,
        "previous_digest": None,
        "initial_release": True,
    }


class HandoffTests(unittest.TestCase):
    def test_downloaded_archive_is_bound_to_the_run_and_exact_inventory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "handoff.zip"
            expected = handoff.ASSETS | {"release-handoff.json"}

            def write(names):
                with zipfile.ZipFile(archive, "w") as bundle:
                    for name in names:
                        bundle.writestr(name, b"fixture")
                return {
                    "name": "release-handoff",
                    "expired": False,
                    "workflow_run": {"id": 123},
                    "size_in_bytes": archive.stat().st_size,
                    "digest": "sha256:"
                    + hashlib.sha256(archive.read_bytes()).hexdigest(),
                }

            artifact = write(expected)
            out = root / "out"
            out.mkdir()
            with patch.object(
                publisher, "api", return_value={"artifacts": [artifact]}
            ) as get:
                publisher.extract_handoff("example/repo", 123, archive, out)
                self.assertEqual({p.name for p in out.iterdir()}, expected)
                self.assertTrue(
                    all(p.read_bytes() == b"fixture" for p in out.iterdir())
                )
                get.assert_called_once_with(
                    "repos/example/repo/actions/runs/123/artifacts?name=release-handoff&per_page=100"
                )
            for bad, error in [
                (artifact | {"digest": "sha256:" + "0" * 64}, "digest"),
                (artifact | {"workflow_run": {"id": 42}}, "one regular handoff"),
                (artifact | {"size_in_bytes": 0}, "size"),
                (artifact | {"expired": True}, "one regular handoff"),
            ]:
                with (
                    self.subTest(error=error),
                    patch.object(publisher, "api", return_value={"artifacts": [bad]}),
                    self.assertRaisesRegex(ValueError, error),
                ):
                    publisher.extract_handoff("example/repo", 123, archive, out)
            extra = write([*expected, "../outside"])
            with (
                patch.object(publisher, "api", return_value={"artifacts": [extra]}),
                self.assertRaisesRegex(ValueError, "inventory"),
            ):
                publisher.extract_handoff("example/repo", 123, archive, out)
            self.assertFalse((root / "outside").exists())

    def test_handoff_download_has_a_separate_transfer_deadline(self):
        with patch.object(handoff.subprocess, "run") as run:
            for arguments, seconds in (
                (("run", "download", "123", "--name", "release-handoff"), 1200),
                (("api", "user"), 300),
            ):
                handoff.gh(*arguments)
                self.assertEqual(run.call_args.args[0], ["gh", *arguments])
                self.assertEqual(run.call_args.kwargs["timeout"], seconds)
                self.assertTrue(run.call_args.kwargs["check"])

    def test_current_release_changelog_is_publishable(self):
        version = next(
            line.removeprefix("version:").strip()
            for line in (handoff.ROOT / "collector" / "pubspec.yaml")
            .read_text(encoding="utf-8")
            .splitlines()
            if line.startswith("version:")
        )
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            environment = {
                "GITHUB_REF_NAME": f"v{version}",
                "GITHUB_REPOSITORY": "blisspixel/quotabot",
                "GITHUB_SHA": "a" * 40,
                "GITHUB_RUN_ID": "123",
                "GITHUB_RUN_ATTEMPT": "1",
                "GITHUB_OUTPUT": str(root / "outputs"),
                "WINDOWS_SIGNING_BACKEND": "unsigned",
                "MACOS_SIGNING_MODE": "unsigned",
            }
            with (
                patch.object(
                    handoff,
                    "gh",
                    return_value='[[{"draft": false, "prerelease": false}]]',
                ),
                patch.object(handoff, "api", return_value={"tag_name": "v0.0.0"}),
                patch.object(handoff, "tag_commit", return_value="b" * 40),
                patch.object(handoff, "require_current_source"),
                patch.dict(os.environ, environment, clear=True),
            ):
                record = handoff.prepare(root / "metadata.json")
            self.assertEqual(record["tag"], f"v{version}")
            self.assertIn("Native signing status:", record["body"])

    def test_final_audit_binds_the_actual_rerun_attempt(self):
        environment = {
            "GITHUB_REPOSITORY": "blisspixel/quotabot",
            "GITHUB_REF_NAME": "v0.11.6",
            "GITHUB_SHA": "a" * 40,
            "GITHUB_RUN_ID": "123",
            "GITHUB_RUN_ATTEMPT": "2",
        }
        with (
            patch.dict(os.environ, environment),
            patch.object(handoff, "require_current_source"),
            patch.object(handoff, "asset_manifest", return_value={}),
        ):
            self.assertEqual(
                handoff.bind_manifest(metadata(), Path("unused"))["run_attempt"], 2
            )
            os.environ["GITHUB_RUN_ID"] = "124"
            with self.assertRaises(ValueError):
                handoff.bind_manifest(metadata(), Path("unused"))

    def test_product_references_are_allowed_but_credit_and_mentions_are_rejected(self):
        handoff.validate_metadata(metadata())
        for credit in (
            "Made by Claude",
            "Assisted by Codex",
            "Co-Authored-By: somebody",
            "Claude-Session: value",
            "Thanks to Copilot",
            "Changes by @dependabot[bot]",
        ):
            with self.subTest(credit=credit), self.assertRaises(ValueError):
                handoff.validate_metadata({**metadata(), "body": credit})

    def test_invalid_source_run_tag_and_previous_identity_fail_closed(self):
        for change in (
            {"schema": "unknown"},
            {"repository": "../owner/repo"},
            {"tag": "main"},
            {"source_digest": "short"},
            {"run_id": True},
            {"run_attempt": 0},
            {"title": "other"},
            {"body": ""},
            {"initial_release": False},
            {"previous_digest": "b" * 40},
            {
                "previous_tag": "v0.11.6",
                "previous_digest": "b" * 40,
                "initial_release": False,
            },
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                handoff.validate_metadata({**metadata(), **change})

    def test_real_previous_release_requires_its_original_digest(self):
        record = {
            **metadata(),
            "previous_tag": "v0.11.5",
            "previous_digest": "b" * 40,
            "initial_release": False,
        }
        handoff.validate_metadata(record)
        with self.assertRaises(ValueError):
            handoff.validate_metadata({**record, "previous_digest": None})

    def test_remote_tag_peeling_is_bounded_and_rejects_noncommits(self):
        with patch.object(
            handoff,
            "api",
            side_effect=[
                {"object": {"type": "tag", "sha": "b" * 40}},
                {"object": {"type": "commit", "sha": "a" * 40}},
            ],
        ):
            self.assertEqual(handoff.tag_commit("owner/repo", "v1.0.0"), "a" * 40)
        with patch.object(
            handoff, "api", return_value={"object": {"type": "tag", "sha": "b" * 40}}
        ) as request:
            with self.assertRaises(ValueError):
                handoff.tag_commit("owner/repo", "v1.0.0")
            self.assertLessEqual(request.call_count, 9)
        with (
            patch.object(
                handoff,
                "api",
                return_value={"object": {"type": "tree", "sha": "b" * 40}},
            ),
            self.assertRaises(ValueError),
        ):
            handoff.tag_commit("owner/repo", "v1.0.0")

    def test_main_or_remote_tag_movement_is_rejected(self):
        with (
            patch.object(handoff, "api", return_value={"sha": "b" * 40}),
            self.assertRaises(ValueError),
        ):
            handoff.require_current_source(metadata())
        with (
            patch.object(handoff, "api", return_value={"sha": "a" * 40}),
            patch.object(handoff, "tag_commit", return_value="b" * 40),
            self.assertRaises(ValueError),
        ):
            handoff.require_current_source(metadata())

    def test_prepare_requires_explicit_initial_release_and_keeps_the_real_notes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "CHANGELOG.md").write_text(
                "## 0.11.6 - 2026-09-13\n\nQuota fixes.\n\n## 0.11.5 - earlier\nOld notes.\n"
            )
            environment = {
                "GITHUB_REF_NAME": "v0.11.6",
                "GITHUB_REPOSITORY": "blisspixel/quotabot",
                "GITHUB_SHA": "a" * 40,
                "GITHUB_RUN_ID": "123",
                "GITHUB_RUN_ATTEMPT": "1",
                "GITHUB_OUTPUT": str(root / "outputs"),
                "WINDOWS_SIGNING_BACKEND": "unsigned",
                "MACOS_SIGNING_MODE": "unsigned",
            }
            with (
                patch.object(handoff, "ROOT", root),
                patch.object(handoff, "gh", return_value="[[]]"),
                patch.object(handoff, "require_current_source"),
                patch.dict(os.environ, environment, clear=True),
            ):
                with self.assertRaisesRegex(ValueError, "explicit initial"):
                    handoff.prepare(root / "metadata.json")
                os.environ["ALLOW_INITIAL_RELEASE"] = "true"
                record = handoff.prepare(root / "metadata.json")
                self.assertTrue(record["initial_release"])
                self.assertIn("Quota fixes.", record["body"])
                self.assertNotIn("Old notes", record["body"])
                self.assertIn("previous_tag=\n", (root / "outputs").read_text())

    def test_manifest_requires_exact_inventory_and_detects_replaced_bytes(self):
        with (
            tempfile.TemporaryDirectory() as temporary,
            patch.object(handoff, "verify_cli_archive"),
            patch.object(handoff, "verify_desktop_archive"),
        ):
            root = Path(temporary)
            for name in handoff.ASSETS:
                (root / name).write_bytes(name.encode())
            original = handoff.asset_manifest(root)
            (root / handoff.ARCHIVES[0]).write_bytes(b"changed")
            self.assertNotEqual(handoff.asset_manifest(root), original)
            (root / "unexpected.txt").write_text("extra")
            with self.assertRaises(ValueError):
                handoff.asset_manifest(root)
            (root / "unexpected.txt").unlink()
            (root / handoff.ARCHIVES[0]).unlink()
            with self.assertRaises(ValueError):
                handoff.asset_manifest(root)


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.record = metadata()
        self.contents = {name: name.encode() for name in handoff.ASSETS}
        import hashlib

        self.record["assets"] = {
            name: {"sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}
            for name, data in self.contents.items()
        }
        self.release = None
        self.created = 0
        self.assets = []
        self.published = False
        self.creation_response = None
        self.run = {
            "id": 123,
            "run_attempt": 1,
            "head_sha": "a" * 40,
            "head_branch": "v0.11.6",
            "event": "push",
            "path": handoff.WORKFLOW,
            "status": "completed",
            "conclusion": "success",
        }

    def api(self, endpoint, *, payload=None, method=None):
        if endpoint == "repos/blisspixel/quotabot/releases" and method == "POST":
            self.assertEqual(
                payload,
                {
                    "tag_name": self.record["tag"],
                    "target_commitish": self.record["source_digest"],
                    "name": self.record["title"],
                    "body": self.record["body"],
                    "draft": True,
                    "prerelease": "-" in self.record["tag"],
                    "make_latest": "false",
                },
            )
            self.gh("release", "create")
            self.release["target_commitish"] = payload["target_commitish"]
            return copy.deepcopy(
                self.release
                if self.creation_response is None
                else self.creation_response
            )
        if endpoint == "user":
            return {"type": "User", "login": "blisspixel"}
        if endpoint.endswith("/immutable-releases"):
            return {"enabled": True}
        if "/actions/runs/" in endpoint:
            return self.run
        if endpoint.endswith("/assets?per_page=100"):
            return copy.deepcopy(self.assets)
        if endpoint == "repos/blisspixel/quotabot/releases/tags/v0.11.6":
            if self.release is None or self.release["draft"]:
                raise subprocess.CalledProcessError(1, ["gh", "api", endpoint])
            return copy.deepcopy(self.release)
        if endpoint == "repos/blisspixel/quotabot/releases/latest":
            self.assertTrue(self.published)
            if self.release["prerelease"]:
                return {"id": 8}
            return copy.deepcopy(self.release)
        if endpoint == "repos/blisspixel/quotabot/releases/9":
            if payload:
                # Draft updates without a tag can acquire an untagged identity.
                self.release["tag_name"] = payload.get("tag_name", "untagged-draft")
                for key in ("name", "body", "draft", "prerelease", "target_commitish"):
                    if key in payload:
                        self.release[key] = payload[key]
                self.published = not self.release["draft"]
                self.release["immutable"] = self.published
            return copy.deepcopy(self.release)
        raise AssertionError(endpoint)

    def gh(self, *arguments, payload=None):
        if arguments[:2] == ("run", "download"):
            directory = Path(arguments[-1])
            for name, data in self.contents.items():
                (directory / name).write_bytes(data)
            (directory / "release-handoff.json").write_text(json.dumps(self.record))
        elif arguments[:2] == ("release", "create"):
            self.assertIsNone(self.release)
            self.created += 1
            notes = self.record["body"]
            if "--notes-file" in arguments:
                notes = (
                    Path(arguments[arguments.index("--notes-file") + 1])
                    .read_bytes()
                    .decode("utf-8")
                )
            self.release = {
                "id": 9,
                "tag_name": self.record["tag"],
                "name": self.record["title"],
                "body": notes,
                "draft": True,
                "prerelease": "-" in self.record["tag"],
                "author": {"login": "blisspixel"},
                "html_url": f"https://github.com/blisspixel/quotabot/releases/tag/{self.record['tag']}",
            }
        elif arguments[:3] == ("api", "--method", "POST"):
            name = Path(arguments[-1]).name
            self.assertEqual(
                arguments,
                (
                    "api",
                    "--method",
                    "POST",
                    f"https://uploads.github.com/repos/blisspixel/quotabot/releases/9/assets?name={name}",
                    "--header",
                    "Content-Type: application/octet-stream",
                    "--input",
                    arguments[-1],
                ),
            )
            self.gh("release", "upload", self.record["tag"], arguments[-1])
        elif arguments[:2] == ("release", "upload"):
            name = Path(arguments[3]).name
            expected = self.record["assets"][name]
            self.assets.append(
                {
                    "id": len(self.assets) + 1,
                    "name": name,
                    "size": expected["size"],
                    "digest": "sha256:" + expected["sha256"],
                    "state": "uploaded",
                    "uploader": {"login": "blisspixel"},
                    "updated_at": "fixed",
                }
            )
        elif arguments == (
            "api",
            "--paginate",
            "--slurp",
            "repos/blisspixel/quotabot/releases?per_page=100",
        ):
            return json.dumps([[] if self.release is None else [self.release]])
        else:
            raise AssertionError(arguments)
        return ""

    def run_process(self, arguments, **kwargs):
        if arguments[:3] == ["git", "rev-parse", "HEAD"]:
            return subprocess.CompletedProcess(arguments, 0, "a" * 40 + "\n")
        if arguments[:2] == ["git", "diff"]:
            return subprocess.CompletedProcess(arguments, 0)
        if arguments[:2] == ["gh", "api"]:
            self.assertIn("--allow-escape-sequences", arguments)
            identity = int(arguments[-1].rsplit("/", 1)[1])
            name = next(
                asset["name"] for asset in self.assets if asset["id"] == identity
            )
            kwargs["stdout"].write(self.contents[name])
            return subprocess.CompletedProcess(arguments, 0)
        raise AssertionError(arguments)

    def publish(self, directory, *, source_checks=None):
        with (
            patch.object(publisher, "api", side_effect=self.api),
            patch.object(publisher, "gh", side_effect=self.gh),
            patch.object(
                publisher, "require_current_source", side_effect=source_checks
            ),
            patch.object(publisher, "verify_provenance"),
            patch.object(publisher.subprocess, "run", side_effect=self.run_process),
            patch.object(handoff, "verify_cli_archive"),
            patch.object(handoff, "verify_desktop_archive"),
        ):
            return publisher.publish("blisspixel/quotabot", 123, directory)

    def test_complete_owner_handoff_redownloads_before_immutable_publication(self):
        with tempfile.TemporaryDirectory() as temporary:
            self.assertTrue(self.publish(Path(temporary)).endswith("/v0.11.6"))
        self.assertTrue(self.published)
        self.assertEqual(len(self.assets), 14)
        self.assertEqual(self.created, 1)
        self.assertEqual(self.release["tag_name"], self.record["tag"])
        self.assertEqual(self.release["body"], self.record["body"])
        self.assertEqual(self.release["target_commitish"], self.record["source_digest"])

    def test_existing_owner_draft_resumes_without_duplicate_creation_or_uploads(self):
        self.gh("release", "create")
        self.gh("release", "upload", "v0.11.6", handoff.ARCHIVES[0])
        original_asset = copy.deepcopy(self.assets[0])
        with tempfile.TemporaryDirectory() as temporary:
            self.publish(Path(temporary))
        self.assertTrue(self.published)
        self.assertEqual(self.created, 1)
        self.assertEqual(len(self.assets), 14)
        self.assertEqual(self.assets[0], original_asset)

    def test_release_lookup_finds_exact_tag_on_later_pages(self):
        self.gh("release", "create")
        other = {**self.release, "tag_name": "v0.11.60"}
        with patch.object(
            publisher, "gh", return_value=json.dumps([[other], [self.release]])
        ) as command:
            self.assertEqual(
                publisher.find_release("blisspixel/quotabot", "v0.11.6"),
                self.release,
            )
        command.assert_called_once_with(
            "api",
            "--paginate",
            "--slurp",
            "repos/blisspixel/quotabot/releases?per_page=100",
        )

    def test_duplicate_release_matches_across_pages_are_rejected(self):
        self.gh("release", "create")
        with (
            patch.object(
                publisher,
                "gh",
                return_value=json.dumps([[self.release], [{**self.release, "id": 10}]]),
            ),
            self.assertRaisesRegex(ValueError, "Multiple releases"),
        ):
            publisher.find_release("blisspixel/quotabot", "v0.11.6")

    def test_new_draft_uses_creation_response_when_listing_is_not_yet_updated(self):
        with (
            tempfile.TemporaryDirectory() as temporary,
            patch.object(publisher, "find_release", return_value=None) as lookup,
        ):
            self.publish(Path(temporary))
        lookup.assert_called_once_with("blisspixel/quotabot", self.record["tag"])
        self.assertEqual(self.created, 1)
        self.assertEqual(len(self.assets), 14)
        self.assertTrue(self.published)

    def test_prerelease_uses_known_draft_id_without_replacing_latest(self):
        self.record.update(
            tag="v0.11.7-rc.1",
            title="v0.11.7-rc.1",
            previous_tag="v0.11.6",
            previous_digest="b" * 40,
            initial_release=False,
        )
        self.run["head_branch"] = self.record["tag"]
        with tempfile.TemporaryDirectory() as temporary:
            self.assertTrue(self.publish(Path(temporary)).endswith("/v0.11.7-rc.1"))
        self.assertTrue(self.release["prerelease"])
        self.assertTrue(self.release["immutable"])
        self.assertEqual(len(self.assets), 14)

    def test_invalid_creation_response_stops_before_upload_or_publication(self):
        self.gh("release", "create")
        expected = copy.deepcopy(self.release)
        for response in (
            [],
            {**expected, "id": True},
            {**expected, "tag_name": "v0.11.60"},
            {**expected, "body": "changed"},
            {**expected, "draft": 1},
            {**expected, "prerelease": 0},
            {**expected, "author": {"login": "someone-else"}},
            {**expected, "author": "blisspixel"},
        ):
            with self.subTest(response=response):
                self.release = None
                self.creation_response = response
                with (
                    tempfile.TemporaryDirectory() as temporary,
                    self.assertRaises(ValueError),
                ):
                    self.publish(Path(temporary))
                self.assertEqual(self.assets, [])
                self.assertFalse(self.published)

    def test_wrong_workflow_attempt_never_creates_a_release(self):
        self.run["run_attempt"] = 2
        with tempfile.TemporaryDirectory() as temporary, self.assertRaises(ValueError):
            self.publish(Path(temporary))
        self.assertIsNone(self.release)

    def test_changed_source_stops_before_creation_or_publication(self):
        for checks, expected_created in (
            ([ValueError("main or tag moved")], 0),
            ([None, ValueError("main or tag moved")], 0),
            ([None, None, ValueError("main or tag moved")], 1),
        ):
            with self.subTest(expected_created=expected_created, checks=len(checks)):
                self.setUp()
                with (
                    tempfile.TemporaryDirectory() as temporary,
                    self.assertRaisesRegex(ValueError, "main or tag moved"),
                ):
                    self.publish(Path(temporary), source_checks=checks)
                self.assertEqual(self.created, expected_created)
                self.assertFalse(self.published)
                self.assertEqual(len(self.assets), 14 if expected_created else 0)

    def test_incomplete_failed_or_wrong_source_run_never_creates_a_release(self):
        for key, value in (
            ("status", "in_progress"),
            ("conclusion", "failure"),
            ("head_sha", "b" * 40),
            ("path", ".github/workflows/other.yml"),
            ("event", "workflow_dispatch"),
        ):
            with self.subTest(key=key):
                original = self.run[key]
                self.run[key] = value
                with (
                    tempfile.TemporaryDirectory() as temporary,
                    self.assertRaises(ValueError),
                ):
                    self.publish(Path(temporary))
                self.assertIsNone(self.release)
                self.run[key] = original

    def test_changed_handoff_bytes_never_create_a_release(self):
        self.contents[handoff.ARCHIVES[0]] = b"changed"
        with tempfile.TemporaryDirectory() as temporary, self.assertRaises(ValueError):
            self.publish(Path(temporary))
        self.assertIsNone(self.release)

    def test_bot_identity_or_disabled_immutability_is_rejected(self):
        for replies in (
            [{"type": "Bot", "login": "blisspixel"}],
            [{"type": "User", "login": "someone-else"}],
            [{"type": "User", "login": "blisspixel"}, {"enabled": False}],
        ):
            with (
                self.subTest(replies=replies),
                patch.object(publisher, "api", side_effect=replies),
                self.assertRaises(ValueError),
            ):
                publisher.require_owner("blisspixel/quotabot")

    def test_existing_published_or_other_authored_draft_is_rejected(self):
        self.gh("release", "create")
        for change in (
            {"draft": False},
            {"body": "changed"},
            {"author": {"login": "github-actions[bot]"}},
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                publisher.require_draft(
                    {**self.release, **change}, self.record, "blisspixel"
                )

    def test_changed_asset_uploader_digest_or_inventory_is_rejected(self):
        name = handoff.ARCHIVES[0]
        self.gh("release", "upload", "v0.11.6", name)
        for change in (
            {"uploader": {"login": "github-actions[bot]"}},
            {"digest": "sha256:" + "f" * 64},
            {"name": "unexpected.zip"},
            {"state": "new"},
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                publisher.require_assets(
                    [{**self.assets[0], **change}],
                    self.record,
                    "blisspixel",
                    complete=False,
                )
        with self.assertRaises(ValueError):
            publisher.require_assets(
                self.assets, self.record, "blisspixel", complete=True
            )

    def test_attestation_verification_pins_source_tag_workflow_and_hosted_runner(self):
        with patch.object(publisher, "gh") as command:
            publisher.verify_provenance(Path("archive.zip"), self.record)
        arguments = command.call_args.args
        self.assertIn("--deny-self-hosted-runners", arguments)
        for flag, expected in (
            ("--source-ref", "refs/tags/v0.11.6"),
            ("--source-digest", "a" * 40),
            ("--signer-workflow", "blisspixel/quotabot/.github/workflows/release.yml"),
        ):
            self.assertEqual(arguments[arguments.index(flag) + 1], expected)


if __name__ == "__main__":
    unittest.main()
