"""Check trusted archive selection and download integrity without GitHub."""

import hashlib
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from testflight_archive import REPO_ID, archive_name, select, verify_download


class TestedArchive(unittest.TestCase):
    sha = "a" * 40
    digest = "1" * 64

    def setUp(self):
        self.run = {
            "id": 123, "head_sha": self.sha, "head_branch": "main", "event": "push",
            "path": ".github/workflows/build.yml", "run_attempt": 1, "status": "completed",
            "conclusion": "success", "repository": {"id": REPO_ID}, "head_repository": {"id": REPO_ID},
        }
        self.jobs = []
        for profile in ["compact-debug", "compact-release", "large", None]:
            steps = ["Test on an iPhone simulator"] if profile else ["Build, verify and launch the Mac installer for iPhone"]
            if profile == "large":
                steps += ["Verify the iPhone archive", "Prepare the Xcode archive for internal testing",
                          "Retain the unsigned Xcode archive with symbols"]
            self.jobs.append({
                "name": f"iPhone UI tests ({profile})" if profile else "iPhone installer for Mac",
                "run_id": 123, "head_sha": self.sha, "run_attempt": 1, "status": "completed", "conclusion": "success",
                "labels": ["xcode-27"] if profile else ["macos-26"],
                "steps": [{"name": step, "conclusion": "success"} for step in steps],
            })
        self.artifact = {
            "name": archive_name(""), "expired": False, "size_in_bytes": 1, "digest": "sha256:" + self.digest,
            "workflow_run": {"id": 123, "head_sha": self.sha, "head_branch": "main",
                             "repository_id": REPO_ID, "head_repository_id": REPO_ID},
        }
        self.runs = [self.run]
        self.artifacts = [{"name": "unrelated.zip"}, self.artifact]

    def read(self, path):
        if path == f"workflows/build.yml/runs?branch=main&event=push&head_sha={self.sha}&per_page=1":
            return {"workflow_runs": self.runs}
        if path == "runs/123/attempts/1/jobs?per_page=100":
            return {"jobs": self.jobs}
        if path == "runs/123/artifacts?per_page=100":
            return {"artifacts": self.artifacts}
        self.fail(f"Unexpected endpoint {path}")

    def reject_changes(self, record, changes):
        for key, value in changes.items():
            with self.subTest(key=key, value=value):
                before = record[key]
                record[key] = value
                with self.assertRaises(SystemExit):
                    select(self.sha, self.read)
                record[key] = before

    def test_exact_successful_push(self):
        self.assertEqual(select(self.sha, self.read), (123, self.digest))

    def test_mac_requires_its_own_passed_checks_and_archive(self):
        from testflight_archive import MAC_REQUIRED
        for name, steps in MAC_REQUIRED.items():
            job = dict(self.jobs[0], name=name,
                       steps=[{"name": step, "conclusion": "success"} for step in steps])
            self.jobs.append(job)
        self.assertIsNone(select(self.sha, self.read, mac=True))
        self.artifact["name"] = archive_name("", mac=True)
        self.assertIsNone(select(self.sha, self.read))
        self.assertEqual(select(self.sha, self.read, mac=True), (123, self.digest))
        self.jobs[-1]["steps"][0]["conclusion"] = "skipped"
        with self.assertRaises(SystemExit):
            select(self.sha, self.read, mac=True)

    def test_portable_only_push_forces_fresh_tests_and_never_reuses_an_archive(self):
        marker = {"name": "Run portable checks only", "conclusion": "skipped"}
        self.jobs.append({"name": "Check build options and iPhone fixtures", "steps": [marker]})
        self.assertEqual(select(self.sha, self.read), (123, self.digest))
        marker["conclusion"] = "success"
        self.assertIsNone(select(self.sha, self.read))
        self.jobs = self.jobs[-1:]
        self.assertIsNone(select(self.sha, self.read))

    def test_configuration_change_requires_a_fresh_build_even_on_the_same_commit(self):
        client = "10-abc.apps.googleusercontent.com"
        self.assertIsNone(select(self.sha, self.read, client_id=client))
        self.artifact["name"] = archive_name(client)
        self.assertNotIn(client, self.artifact["name"])
        self.assertEqual(select(self.sha, self.read, client_id=client), (123, self.digest))
        self.assertIsNone(select(self.sha, self.read, client_id="11-def.apps.googleusercontent.com"))
        self.assertIsNone(select(self.sha, self.read))
        self.artifact["name"] = "TestFlight-Keyline.xcarchive.zip"
        self.assertIsNone(select(self.sha, self.read))

    def test_wrong_repo_commit_branch_workflow_and_pending_or_failed_build(self):
        self.reject_changes(self.run, {
            "repository": {"id": 1}, "head_repository": {"id": 2}, "head_sha": "b" * 40,
            "head_branch": "other", "event": "pull_request", "path": ".github/workflows/other.yml",
            "status": "in_progress", "conclusion": "failure", "id": "1/../../other",
        })
        with self.assertRaises(SystemExit):
            select("HEAD", self.read)

    def test_missing_failed_or_skipped_checks_and_cross_run_results(self):
        for job in self.jobs:
            self.reject_changes(job, {"run_id": 124, "run_attempt": 2, "status": "waiting",
                                      "head_sha": "b" * 40, "conclusion": "failure"})
            for step in job["steps"]:
                self.reject_changes(step, {"conclusion": "skipped"})
        self.jobs.pop()
        with self.assertRaises(SystemExit):
            select(self.sha, self.read)

    def test_rebuild_when_unavailable_expired_older_sdk_or_ambiguous_attempt(self):
        self.run["run_attempt"] = 2
        self.assertIsNone(select(self.sha, self.read))
        self.run["run_attempt"] = 1
        self.jobs[0]["labels"] = ["macos-26"]
        self.assertIsNone(select(self.sha, self.read))
        self.jobs[0]["labels"] = ["xcode-27"]
        self.artifact["expired"] = True
        self.assertIsNone(select(self.sha, self.read))
        self.artifacts.pop()
        self.assertIsNone(select(self.sha, self.read))
        self.runs.clear()
        self.assertIsNone(select(self.sha, self.read))

    def test_wrong_origin_damage_or_duplicate_archive(self):
        self.reject_changes(self.artifact, {"size_in_bytes": 0, "digest": "sha256:abc", "expired": None})
        self.reject_changes(self.artifact["workflow_run"], {
            "id": 321, "repository_id": 0, "head_repository_id": 42, "head_branch": "fork", "head_sha": "b" * 40,
        })
        self.artifacts.append(self.artifact)
        with self.assertRaises(SystemExit):
            select(self.sha, self.read)

    def test_download_verified_before_extraction(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / archive_name("")
            payload = b"fixture" * 150_000
            path.write_bytes(payload)
            digest = hashlib.sha256(payload).hexdigest()
            self.assertEqual(verify_download(directory, "123", digest), path)
            self.assertEqual(verify_download(directory, "", ""), path)
            for run, expected in [("123", ""), ("", digest), ("123", self.digest)]:
                with self.assertRaises(SystemExit):
                    verify_download(directory, run, expected)
            path.write_bytes(payload[:-1])
            with self.assertRaises(SystemExit):
                verify_download(directory, "123", digest)
            (Path(directory) / "extra.zip").write_bytes(payload)
            with self.assertRaises(SystemExit):
                verify_download(directory, "", "")


if __name__ == "__main__":
    unittest.main()
