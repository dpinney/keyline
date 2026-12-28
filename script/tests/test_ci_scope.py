"""Check Linux-only and native build selection without starting a runner."""

from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ci_scope import native_build


class BuildScope(unittest.TestCase):
    main = "refs/heads/main"
    sha = "1" * 40

    def setUp(self):
        self.project = Mock()
        self.project.read_text.return_value = '"MARKETING_VERSION" = "0.9.1";\nMARKETING_VERSION = 0.9.1;'

    def test_pull_requests_do_not_allocate_macs(self):
        self.assertFalse(native_build("pull_request", "refs/pull/7/merge", self.sha, None))

    def test_explicit_runs_and_release_events_keep_their_existing_routes(self):
        for event, ref in [("workflow_dispatch", self.main), ("workflow_dispatch", "refs/heads/topic"),
                           ("push", "refs/tags/v0.9.1"), ("release", "refs/tags/v0.9.1")]:
            with self.subTest(event=event, ref=ref):
                self.assertTrue(native_build(event, ref, self.sha, None))

    def test_untagged_version_and_retry_of_tagged_commit_need_all_checks(self):
        for answers in [[""], ["v0.9.1", self.sha], ["0.9.1", self.sha]]:
            git = Mock(side_effect=answers)
            self.assertTrue(native_build("push", self.main, self.sha, self.project, git))

    def test_same_version_on_new_commit_gets_portable_checks(self):
        for tags in ["0.9.1", "v0.9.1", "0.9.1\nv0.9.1"]:
            git = Mock(side_effect=[tags, "2" * 40])
            self.assertFalse(native_build("push", self.main, self.sha, self.project, git))
            git.assert_called_with("git", "rev-list", "-n", "1", "refs/tags/" + tags.splitlines()[-1])

    def test_inconsistent_or_missing_settings_stop_before_spending(self):
        for text in ["", 'MARKETING_VERSION = 0.9.1;', 'MARKETING_VERSION = 0.9.1;\nMARKETING_VERSION = 0.9.2;',
                     'MARKETING_VERSION = invalid;\nMARKETING_VERSION = invalid;']:
            self.project.read_text.return_value = text
            git = Mock()
            with self.assertRaises(SystemExit):
                native_build("push", self.main, self.sha, self.project, git)
            git.assert_not_called()
