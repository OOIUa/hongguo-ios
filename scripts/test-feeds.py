#!/usr/bin/env python3
"""Offline feed/IPA validation tests. Synthetic Mach-O fixtures never bypass CLI validation."""
from __future__ import annotations

import base64
import importlib.util
import json
import plistlib
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile
from pathlib import Path

spec = importlib.util.spec_from_file_location("generate_feeds", Path(__file__).with_name("generate-feeds.py"))
feeds = importlib.util.module_from_spec(spec)
spec.loader.exec_module(feeds)
release_spec = importlib.util.spec_from_file_location("release_common", Path(__file__).with_name("release-common.py"))
release = importlib.util.module_from_spec(release_spec)
release_spec.loader.exec_module(release)


class FeedTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="hongguo-feed-tests-")
        self.root = Path(self.temporary.name)
        self.config = {"version": "0.1.1", "build": 2, "repository": "OOIUa/hongguo-ios", "minimumOSVersion": "17.0", "releaseNotes": ["合成发布测试"]}
        self.config_path = self.root / "Release.json"
        self.config_path.write_text(json.dumps(self.config), encoding="utf-8")
        self.output = self.root / "distribution"
        self.output.mkdir()
        self.output.joinpath("icon.png").write_bytes(base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l9sAAAAASUVORK5CYII="))
        self.ipa = self.root / "Hongguo-iOS-0.1.1-unsigned.ipa"

    def tearDown(self):
        self.temporary.cleanup()

    def package(self, changes=None, *, signature=False, profile=False, signature_directory=False, platform=2, deployment=17 << 16, corrupt_path=False):
        info = {"CFBundleIdentifier": feeds.BUNDLE_ID, "CFBundleShortVersionString": "0.1.1", "CFBundleVersion": "2",
                "MinimumOSVersion": "17.0", "CFBundleSupportedPlatforms": ["iPhoneOS"], "CFBundleExecutable": "Hongguo"}
        info.update(changes or {})
        command = struct.pack("<6I", 0x32, 24, platform, deployment, 0, 0)
        if signature:
            command += struct.pack("<4I", 0x1D, 16, 0, 0)
        binary = struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 2 if signature else 1, len(command), 0, 0) + command
        with zipfile.ZipFile(self.ipa, "w") as archive:
            prefix = "Payload/Hongguo.app/"
            archive.writestr(prefix + "Info.plist", plistlib.dumps(info))
            archive.writestr(prefix + "Hongguo", binary)
            for resource in ("PureSign.js", "BufferRuntime.js", "Assets.car"):
                archive.writestr(prefix + resource, b"synthetic test resource")
            if profile:
                archive.writestr(prefix + "embedded.mobileprovision", b"synthetic")
            if signature_directory:
                archive.writestr(prefix + "_CodeSignature/CodeResources", b"synthetic")
            if corrupt_path:
                archive.writestr("../../escape", b"synthetic")

    def generate(self, **options):
        return feeds.generate(self.config_path, self.ipa, self.output, tag="v0.1.1", published_at="2026-10-28T12:00:00Z", use_codesign=False, **options)

    def test_consistent_actual_metadata_and_urls(self):
        self.package()
        report = self.generate()
        update = json.loads((self.output / "update.json").read_text())
        self.assertEqual(update["sha256"], feeds.file_sha256(self.ipa))
        self.assertEqual(update["size"], self.ipa.stat().st_size)
        self.assertEqual(update["build"], 2)
        self.assertNotIn("channel", update)
        self.assertTrue(report["unsigned"])
        direct = "https://github.com/OOIUa/hongguo-ios/releases/download/v0.1.1/Hongguo-iOS-0.1.1-unsigned.ipa"
        self.assertEqual({file.name for file in self.output.glob("*.json")}, {"source.json", "update.json"})
        source = json.loads((self.output / "source.json").read_text())
        self.assertEqual(source["name"], "红果独立版")
        self.assertEqual(source["message"], "软件开源地址：https://github.com/OOIUa/hongguo-ios，如在使用中遇到问题/建议需求，请提交issue，本仓库不提供签名功能，请自行使用签名安装")
        app = source["apps"][0]
        self.assertEqual(app["downloadURL"], direct)
        self.assertEqual(source["sourceURL"], "https://raw.githubusercontent.com/OOIUa/hongguo-ios/main/distribution/source.json")
        self.assertEqual(app["iconURL"], "https://raw.githubusercontent.com/OOIUa/hongguo-ios/v0.1.1/distribution/icon.png")
        for key in ("version", "build", "minimumOSVersion", "sha256"):
            self.assertEqual(app[key], update[key])
        self.assertEqual(int(app["size"]), update["size"])
        self.assertEqual(app["versionDate"], update["publishedAt"])
        self.generate(check=True)

    def test_beta_release_attachments_and_mirrors(self):
        self.package()
        self.generate()
        stable_bytes = {name: (self.output / name).read_bytes() for name in feeds.GENERATED}
        tag = "v0.1.1-beta.2"
        staging = self.root / "beta-attachments"
        assets = f"https://github.com/OOIUa/hongguo-ios/releases/download/{tag}/"
        icon = f"https://raw.githubusercontent.com/OOIUa/hongguo-ios/{tag}/distribution/icon.png"
        with mock.patch.object(feeds, "ROOT", self.root):
            options = {"tag": tag, "use_codesign": False}
            with self.assertRaisesRegex(feeds.ValidationError, "filename"):
                feeds.generate(self.config_path, self.ipa, staging, **options)
            self.ipa = self.ipa.rename(self.root / "Hongguo-iOS-0.1.1-beta.2-unsigned.ipa")
            feeds.generate(self.config_path, self.ipa, staging, **options)
            feeds.generate(self.config_path, self.ipa, staging, check=True, **options)
            self.assertEqual(set(feeds.GENERATED), {path.name for path in staging.iterdir()})
            update = json.loads((staging / "update.json").read_text())
            self.assertEqual(update["channel"], "beta")
            self.assertEqual(update["version"], self.config["version"])
            self.assertEqual(update["build"], self.config["build"])
            self.assertEqual(update["sha256"], feeds.file_sha256(self.ipa))
            self.assertEqual(update["size"], self.ipa.stat().st_size)
            self.assertEqual(update["downloadURL"], assets + self.ipa.name)
            self.assertEqual(update["mirrors"], {key: prefix + update["downloadURL"] for key, prefix in feeds.MIRRORS.items()})
            source = json.loads((staging / "source.json").read_text())
            app, = source["apps"]
            self.assertEqual(source["name"], "红果独立版")
            self.assertEqual(source["message"], feeds.announcement(self.config["repository"]))
            self.assertNotEqual(source["identifier"], json.loads(stable_bytes["source.json"])["identifier"])
            self.assertIn(tag, app["name"])
            self.assertIn(tag, app["versionDescription"])
            self.assertEqual(source["sourceURL"], assets + "source.json")
            self.assertEqual(app["downloadURL"], update["downloadURL"])
            self.assertEqual(source["sourceicon"], icon)
            self.assertEqual(app["iconURL"], icon)
            self.assertEqual(app["bundleIdentifier"], feeds.BUNDLE_ID)
            self.assertEqual(app["size"], str(update["size"]))
            self.assertEqual(app["version"], "0.1.1-beta.2")
            for key in ("build", "minimumOSVersion", "sha256"):
                self.assertEqual(app[key], update[key])
            (staging / "source.json").write_bytes(stable_bytes["source.json"])
            with self.assertRaises(feeds.ValidationError):
                feeds.generate(self.config_path, self.ipa, staging, check=True, **options)
            self.assertEqual(stable_bytes, {name: (self.output / name).read_bytes() for name in feeds.GENERATED})

    def test_keep_all_public_betas_until_their_stable_version(self):
        releases = [{"tag_name": tag, "draft": False, "prerelease": True}
                    for tag in ("v0.1.1-beta.3", "v0.1.2-beta.2", "v0.1.2-beta.10",
                                "v0.1.2-beta.2", "v0.1.3-beta.1", "v0.1.2-rc.1", "v0.1.2-beta.0")]
        releases.extend([{"tag_name": "v0.1.4-beta.1", "draft": True, "prerelease": True},
                         {"tag_name": "v0.1.4-beta.2", "draft": False, "prerelease": False}])
        self.assertEqual(feeds.subscription_tags("v0.1.1", releases),
                         ["v0.1.1", "v0.1.3-beta.1", "v0.1.2-beta.10", "v0.1.2-beta.2"])
        self.assertEqual(feeds.subscription_tags("v0.1.2", releases), ["v0.1.2", "v0.1.3-beta.1"])
        self.assertEqual(feeds.subscription_tags("v0.1.3", releases), ["v0.1.3"])

    def test_public_subscription_preserves_stable_and_verifies_all_builds(self):
        self.package()
        self.generate()
        repository = self.config["repository"]
        stable_file = self.output / "update.json"
        stable_bytes = stable_file.read_bytes()
        source = self.output / "source.json"
        stable = {name: json.loads((self.output / name).read_text()) for name in feeds.GENERATED}
        tags = ["v0.1.2-beta.1", "v0.1.2-beta.2", "v0.1.3-beta.1"]
        docs = {"v0.1.1": stable}
        # The stable build falls between betas. Lexicographic and tag ordering both give the wrong result.
        for number, (tag, build) in enumerate(zip(tags, (10, 9, 1)), start=1):
            config = dict(self.config, version=tag[1:].split("-")[0], build=build)
            docs[tag] = feeds.make_documents(config, {"sha256": str(number)*64, "size": number*1024},
                                              stable["update.json"]["publishedAt"], tag)
        latest = json.dumps({"tag_name": "v0.1.1"})
        pages = json.dumps([[{"tag_name": tag, "draft": False, "prerelease": True}] for tag in tags])

        def sync(expected=tags[1], check=False):
            with mock.patch.object(feeds.subprocess, "check_output", side_effect=[latest, pages]), \
                 mock.patch.object(feeds, "published_documents", side_effect=lambda repo, tag: json.loads(json.dumps(docs[tag]))):
                feeds.subscriptions(repository, expected, self.output, check=check)

        sync()
        sync(check=True)
        apps = json.loads(source.read_text())["apps"]
        self.assertEqual([app["build"] for app in apps], [10, 9, 2, 1])
        self.assertEqual([app["version"] for app in apps], ["0.1.2-beta.1", "0.1.2-beta.2", "0.1.1", "0.1.3-beta.1"])
        self.assertEqual(json.loads(source.read_text())["sourceURL"], stable["source.json"]["sourceURL"])
        for app, tag in zip(apps, [tags[0], tags[1], "v0.1.1", tags[2]]):
            for key in ("downloadURL", "sha256"):
                self.assertEqual(app[key], docs[tag]["update.json"][key])
        self.assertEqual(stable_file.read_bytes(), stable_bytes)
        out_of_order = json.loads(source.read_text())
        out_of_order["apps"].reverse()
        source.write_text(json.dumps(out_of_order))
        with self.assertRaisesRegex(feeds.ValidationError, "source.json"):
            sync(check=True)
        self.assertEqual(json.loads(source.read_text()), out_of_order)
        sync()
        before = source.read_bytes()
        with self.assertRaises(feeds.ValidationError):
            sync("v0.1.2-beta.3")
        docs["v0.1.1"]["update.json"]["build"] += 1
        with self.assertRaises(feeds.ValidationError):
            sync()
        self.assertEqual(source.read_bytes(), before)

    def test_stable_promotion_excludes_its_betas_and_keeps_a_newer_beta(self):
        self.package()
        self.generate()
        stable = {name: json.loads((self.output / name).read_text()) for name in feeds.GENERATED}
        pending_tag = "v0.1.2-beta.1"
        pending = feeds.make_documents(dict(self.config, version="0.1.2", build=3),
                                       {"sha256": "a" * 64, "size": 123}, "2026-10-29T12:00:00Z", pending_tag)
        releases = [{"tag_name": tag, "draft": False, "prerelease": True}
                    for tag in ("v0.1.1-beta.1", "v0.1.1-beta.2", pending_tag)]
        with mock.patch.object(feeds.subprocess, "check_output",
                               side_effect=[json.dumps({"tag_name": "v0.1.1"}), json.dumps([releases])]), \
             mock.patch.object(feeds, "published_documents",
                               side_effect=lambda repo, tag: {"v0.1.1": stable, pending_tag: pending}[tag]):
            feeds.subscriptions(self.config["repository"], "v0.1.1", self.output)
        apps = json.loads((self.output / "source.json").read_text())["apps"]
        self.assertEqual([app["version"] for app in apps], ["0.1.2-beta.1", "0.1.1"])
        self.assertEqual(json.loads((self.output / "update.json").read_text()), stable["update.json"])

    def test_beta_requires_exact_tag_and_separate_staging(self):
        for tag in ("v0.1.1-beta.0", "v0.1.1-beta.01", "v0.1.1-beta", "v0.1.2-beta.1", "v0.1.1-beta.1\n", "v0.1.1-rc.1"):
            with self.subTest(tag=tag), self.assertRaises(feeds.ValidationError):
                feeds.read_config(self.config_path, tag)
        tag = "v0.1.1-beta.1"
        alias = self.root / "distribution-alias"
        alias.symlink_to(self.output, target_is_directory=True)
        with mock.patch.object(feeds, "ROOT", self.root):
            for output in (self.output, alias, alias / "extra"):
                for check in (False, True):
                    with self.subTest(output=output, check=check), self.assertRaisesRegex(feeds.ValidationError, "separate --output"):
                        feeds.generate(self.config_path, self.ipa, output, tag=tag, check=check, use_codesign=False)
        for extra in ([], ["--check"]):
            result = subprocess.run([sys.executable, feeds.__file__, "--config", str(self.config_path), "--tag", tag, *extra],
                                    capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("explicit --output", result.stderr)
        self.assertEqual({path.name for path in self.output.iterdir()}, {"icon.png"})

    def test_metadata_drift_is_rejected(self):
        for changes in [{"CFBundleShortVersionString": "0.1.0"}, {"CFBundleVersion": "1"}, {"MinimumOSVersion": "16.0"},
                        {"CFBundleIdentifier": "invalid.bundle"}, {"CFBundleSupportedPlatforms": ["iPhoneSimulator"]}]:
            with self.subTest(changes=changes):
                self.package(changes)
                with self.assertRaises(feeds.ValidationError):
                    self.generate()
                self.assertFalse((self.output / "update.json").exists())

    def test_signed_and_provisioned_packages_are_rejected(self):
        for options in [{"signature": True}, {"profile": True}, {"signature_directory": True}]:
            with self.subTest(options=options):
                self.package(**options)
                with self.assertRaises(feeds.ValidationError):
                    self.generate()

    def test_bad_archive_traversal_and_binary_target_are_rejected(self):
        for options in [{"corrupt_path": True}, {"platform": 7}, {"deployment": 16 << 16}]:
            with self.subTest(options=options):
                self.package(**options)
                with self.assertRaises(feeds.ValidationError):
                    self.generate()
        self.ipa.write_bytes(b"not a zip")
        with self.assertRaises(feeds.ValidationError):
            self.generate()

    def test_source_tampering_fails_check_without_changing_files(self):
        self.package(); self.generate()
        path = self.output / "source.json"
        tampered = json.loads(path.read_text())
        tampered["apps"][0]["sha256"] = "0" * 64
        path.write_text(json.dumps(tampered))
        original = path.read_bytes()
        with self.assertRaises(feeds.ValidationError):
            self.generate(check=True)
        self.assertEqual(path.read_bytes(), original)

    def test_tag_config_filename_and_timestamp_are_validated(self):
        self.package()
        with self.assertRaises(feeds.ValidationError):
            feeds.read_config(self.config_path, "v0.1.2")
        with self.assertRaises(feeds.ValidationError):
            feeds.timestamp("2026-10-28T12:00:00")
        renamed = self.ipa.with_name("wrong.ipa")
        self.ipa.rename(renamed)
        with self.assertRaises(feeds.ValidationError):
            feeds.validate_ipa(renamed, self.config, use_codesign=False)
        self.assertEqual(feeds.timestamp("2026-10-28T08:00:00-04:00"), "2026-10-28T12:00:00Z")

    def test_failed_ipa_validation_does_not_overwrite_published_metadata(self):
        self.package(); self.generate()
        before = {name: (self.output / name).read_bytes() for name in feeds.GENERATED}
        self.package({"CFBundleVersion": "99"})
        with self.assertRaises(feeds.ValidationError):
            self.generate()
        self.assertEqual(before, {name: (self.output / name).read_bytes() for name in feeds.GENERATED})

    def test_rest_only_a_real_404_means_release_absent(self):
        def response(status, body, code):
            return mock.Mock(stdout=f"HTTP/2.0 {status} Test\r\nContent-Type: application/json\r\n\r\n{body}", returncode=code)
        with mock.patch.object(release.subprocess, "run", return_value=response(404, '{"message":"Not Found"}', 1)):
            self.assertIsNone(release.api_json("repos/example/test/releases/latest", missing_ok=True))
        for reply in [response(401, '{}', 1), response(500, '{}', 1), mock.Mock(stdout="", returncode=1)]:
            with mock.patch.object(release.subprocess, "run", return_value=reply):
                with self.assertRaises(RuntimeError):
                    release.api_json("repos/example/test/releases/latest", missing_ok=True)
        with mock.patch.object(release.subprocess, "run", return_value=response(200, '{"tag_name":"v0.1.1"}', 0)):
            self.assertEqual(release.latest("example/test")["tag_name"], "v0.1.1")

    def test_version_comparison_is_numeric(self):
        self.assertGreater(release.version("v0.1.10"), release.version("v0.1.9"))
        self.assertGreater(release.version("v1.0.0"), release.version("v0.99.99"))
        for bad in ["v0.1", "v0.1.1-beta", "../v0.1.1", "v0.1.1\n"]:
            with self.assertRaises(ValueError):
                release.version(bad)

    def test_stable_sync_rejects_draft_and_prerelease_assets(self):
        for draft, prerelease in [(True, False), (False, True), (True, True)]:
            with mock.patch.object(release, "api_json", return_value={"draft": draft, "prerelease": prerelease, "tag_name": "v0.1.1"}):
                with self.assertRaises(RuntimeError):
                    release.published_release("example/test", "v0.1.1")
        with mock.patch.object(release, "api_json", return_value={"draft": False, "prerelease": False, "tag_name": "v0.1.1"}):
            self.assertEqual(release.published_release("example/test", "v0.1.1")["tag_name"], "v0.1.1")


if __name__ == "__main__":
    unittest.main(verbosity=2)
