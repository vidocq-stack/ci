#!/usr/bin/env python3
"""Tests of sonar-analysis/api-compat-comment.py, offline: the script runs on a repository written in a temporary
folder, without a pull request nor a token, so it prints the comment and posts nothing.

    python3 -I sonar-analysis/api-compat-comment-test.py
"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent / "api-compat-comment.py"
MARKER = "<!-- vidocq-japicmp -->"

JAPICMP = """<japicmp oldVersion="0.5.0" newVersion="0.6.0-SNAPSHOT"><classes>
<class fullyQualifiedName="io.x.Gone" binaryCompatible="false" sourceCompatible="false" changeStatus="REMOVED"/>
<class fullyQualifiedName="io.x.Kept" binaryCompatible="true" sourceCompatible="true" changeStatus="UNCHANGED"/>
</classes></japicmp>"""


def report(**fields):
    base = {"format": 1, "status": "compared", "message": "", "version": "1.1.0-SNAPSHOT", "baseline": "1.0.0",
            "failOnIncompatible": False, "incompatible": [], "excluded": [], "compatible": [],
            "unusedExclusions": []}
    base.update(fields)
    return base


class ApiCompatCommentTest(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def japicmp(self):
        folder = self.root / "brick" / "target" / "japicmp"
        folder.mkdir(parents=True)
        (folder / "api-compatibility.xml").write_text(JAPICMP, encoding="utf-8")

    def inventory(self, content):
        folder = self.root / "target" / "api-inventory"
        folder.mkdir(parents=True)
        text = content if isinstance(content, str) else json.dumps(content)
        (folder / "compatibility.json").write_text(text, encoding="utf-8")

    def run_script(self):
        env = {k: v for k, v in os.environ.items() if k not in ("PR_NUMBER", "BOT_TOKEN")}
        env["HEAD_SHA"] = "0123456789abcdef"
        result = subprocess.run([sys.executable, "-I", "-B", str(SCRIPT), str(self.root)], capture_output=True,
                                text=True, env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        return result.stdout

    def test_no_report_no_comment(self):
        out = self.run_script()
        self.assertNotIn(MARKER, out)
        self.assertIn("no API compatibility report", out)

    def test_japicmp_alone_is_unchanged(self):
        self.japicmp()
        out = self.run_script()
        self.assertIn("### API compatibility with the last release (japicmp): ⚠️ 1 type with incompatible changes", out)
        self.assertIn("| `brick` | 0.5.0 | 1 | 1 |", out)
        self.assertIn("- `io.x.Gone` (brick): type removed", out)
        self.assertNotIn("inventory", out.lower())

    def test_the_inventory_joins_the_same_comment(self):
        self.japicmp()
        self.inventory(report(
            incompatible=[{"element": "key:vidocq.a", "change": "removed", "before": "type=int", "after": None},
                          {"element": "key:vidocq.b", "change": "default changed", "before": "1", "after": "2"}],
            excluded=[{"element": "goal:io.x:p:run#q", "change": "removed", "before": "type=int|required=false",
                       "after": None, "reason": "renamed r (#12)", "date": "2027-01-02"}],
            compatible=[{"element": "key:vidocq.c", "change": "added", "before": None, "after": "type=int"}]))
        out = self.run_script()
        self.assertEqual(1, out.count(MARKER))
        self.assertIn("(japicmp): ⚠️ 1 type with incompatible changes", out)
        self.assertIn("#### Configuration keys and plugin parameters (API inventory) against 1.0.0: "
                      "⚠️ 2 incompatible changes", out)
        self.assertIn("- `key:vidocq.a`: removed (was `type=int`)", out)
        self.assertIn("- `key:vidocq.b`: default changed (was `1`, now `2`)", out)
        self.assertIn("- `goal:io.x:p:run#q`: removed: renamed r (#12), 2027-01-02", out)
        self.assertIn("1 compatible change", out)
        self.assertIn("Report mode", out)

    def test_failing_mode_says_the_build_fails(self):
        self.inventory(report(failOnIncompatible=True, incompatible=[
            {"element": "key:vidocq.a", "change": "removed", "before": "type=int", "after": None}]))
        out = self.run_script()
        self.assertIn("❌ 1 incompatible change", out)
        self.assertIn("api-inventory-excludes.txt", out)

    def test_no_incompatible_change(self):
        self.inventory(report())
        self.assertIn("against 1.0.0: ✅ no incompatible change", self.run_script())

    def test_the_inventory_alone_gets_a_comment_with_its_notice(self):
        self.inventory(report(status="no-baseline-inventory", baseline="0.5.0",
                              message="no inventory in 0.5.0: nothing to compare"))
        out = self.run_script()
        self.assertIn(MARKER, out)
        self.assertIn("### API compatibility with the last release", out)
        self.assertIn("Configuration keys and plugin parameters (API inventory): no inventory in 0.5.0: "
                      "nothing to compare", out)
        self.assertNotIn("japicmp)", out)

    def test_an_unreadable_inventory_report_leaves_the_comment_as_it_was(self):
        self.japicmp()
        self.inventory("{not json")
        out = self.run_script()
        self.assertIn("::warning::Cannot read the API inventory report", out)
        self.assertIn("(japicmp): ⚠️ 1 type with incompatible changes", out)
        self.assertNotIn("Configuration keys", out)


if __name__ == "__main__":
    unittest.main()
