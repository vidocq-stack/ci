#!/usr/bin/env python3
"""Tests of patch-versions.py, on a small reactor written in a temporary folder.

    python3 -I release-maven/patch-versions-test.py
"""
import os
import re
import pathlib
import subprocess
import sys
import tempfile
import textwrap
import unittest

HERE = pathlib.Path(__file__).resolve().parent
SCRIPT = HERE / "patch-versions.py"


def project(body, parent=None):
    head = ""
    if parent:
        head = "<parent><groupId>io.x</groupId><artifactId>%s</artifactId><version>%s</version></parent>" % parent
    return textwrap.dedent("""\
        <?xml version="1.0" encoding="UTF-8"?>
        <project xmlns="http://maven.apache.org/POM/4.0.0">
            <modelVersion>4.0.0</modelVersion>
            %s
            %s
        </project>
        """) % (head, body)


class PatchVersionsTest(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        self.write(".", project("""<groupId>io.x</groupId><artifactId>build</artifactId><version>1.2.0</version>
            <packaging>pom</packaging>
            <modules><module>parent</module><module>bom</module></modules>"""))
        self.write("parent", project("""<artifactId>x-parent</artifactId><packaging>pom</packaging>
            <properties><x.version>${project.version}</x.version><jakarta.version>4.1.0</jakarta.version></properties>
            <modules><module>api</module><module>core</module><module>ext</module></modules>
            <dependencyManagement><dependencies>
              <dependency><groupId>io.x</groupId><artifactId>x-api</artifactId><version>${project.version}</version></dependency>
              <dependency><groupId>io.x</groupId><artifactId>x-core</artifactId><version>${x.version}</version></dependency>
              <dependency><groupId>jakarta</groupId><artifactId>cdi</artifactId><version>${jakarta.version}</version></dependency>
            </dependencies></dependencyManagement>""", ("build", "1.2.0")))
        self.write("parent/api", project("<artifactId>x-api</artifactId>", ("x-parent", "1.2.0")))
        self.write("parent/core", project("""<artifactId>x-core</artifactId>
            <dependencies>
              <dependency><groupId>io.x</groupId><artifactId>x-api</artifactId></dependency>
            </dependencies>""", ("x-parent", "1.2.0")))
        self.write("parent/ext", project("""<artifactId>x-ext</artifactId>
            <!-- <version>9.9.9</version> in a comment is not the module's -->
            <dependencies>
              <dependency><groupId>io.x</groupId><artifactId>x-core</artifactId><version>${project.version}</version>
                <exclusions><exclusion><groupId>io.x</groupId><artifactId>x-api</artifactId></exclusion></exclusions>
              </dependency>
            </dependencies>
            <build><plugins>
              <plugin><groupId>io.x</groupId><artifactId>x-core</artifactId><version>${project.version}</version>
                <dependencies><dependency><groupId>io.x</groupId><artifactId>x-api</artifactId><version>${project.version}</version></dependency></dependencies>
              </plugin>
            </plugins></build>""", ("x-parent", "1.2.0")))
        self.write("bom", project("""<groupId>io.x</groupId><artifactId>x-bom</artifactId><version>1.2.0</version>
            <packaging>pom</packaging>
            <dependencyManagement><dependencies>
              <dependency><groupId>io.x</groupId><artifactId>x-api</artifactId><version>1.2.0</version></dependency>
              <dependency><groupId>io.x</groupId><artifactId>x-core</artifactId><version>1.2.0</version></dependency>
              <dependency><groupId>io.x</groupId><artifactId>x-ext</artifactId><version>1.2.0</version></dependency>
            </dependencies></dependencyManagement>"""))

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, folder, text):
        path = self.root / folder / "pom.xml"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def read(self, folder):
        return (self.root / folder / "pom.xml").read_text()

    def assertNamed(self, artifact, version, text):
        self.assertRegex(text, r"<artifactId>%s</artifactId>\s*<version>%s</version>" % (artifact, re.escape(version)))

    def run_script(self, *args):
        return subprocess.run([sys.executable, "-I", "-B", str(SCRIPT), *args], cwd=self.root,
                              capture_output=True, text=True)

    def patch(self, version, *folders):
        result = self.run_script(version, *folders)
        self.assertEqual(0, result.returncode, result.stderr)
        return result.stdout

    def test_a_named_module_gets_the_patch_version_and_the_others_keep_theirs(self):
        self.patch("1.2.1", "parent/core", "bom")

        self.assertNamed("x-core", "1.2.1", self.read("parent/core"))
        self.assertNotIn("<version>1.2.1</version>", self.read("parent/api").split("</parent>")[1])
        self.assertIn("<artifactId>x-bom</artifactId><version>1.2.1</version>", self.read("bom"))

    def test_references_follow_the_version_of_the_module_they_name(self):
        self.patch("1.2.1", "parent/core", "bom")

        parent = self.read("parent")
        self.assertIn("<artifactId>x-api</artifactId><version>1.2.0</version>", parent)
        self.assertIn("<artifactId>x-core</artifactId><version>1.2.1</version>", parent)
        self.assertIn("<artifactId>cdi</artifactId><version>${jakarta.version}</version>", parent,
                      "a property of its own stays")
        bom = self.read("bom")
        self.assertIn("<artifactId>x-core</artifactId><version>1.2.1</version>", bom)
        self.assertIn("<artifactId>x-api</artifactId><version>1.2.0</version>", bom)

    def test_a_property_holding_the_project_version_becomes_the_line_version(self):
        self.patch("1.2.1", "parent/core")

        self.assertIn("<x.version>1.2.0</x.version>", self.read("parent"))

    def test_a_plugin_with_nested_dependencies_and_exclusions_keeps_each_version_apart(self):
        self.patch("1.2.1", "parent/core")

        ext = self.read("parent/ext")
        self.assertIn("<artifactId>x-core</artifactId><version>1.2.1</version>\n                <exclusions>", ext)
        self.assertIn("<artifactId>x-core</artifactId><version>1.2.1</version>\n                <dependencies>", ext)
        self.assertIn("<artifactId>x-api</artifactId><version>1.2.0</version></dependency></dependencies>", ext)
        self.assertIn("<version>9.9.9</version> in a comment", ext)
        self.assertNotRegex(ext, r"<artifactId>x-ext</artifactId>\s*<version>")

    def test_a_second_patch_moves_what_it_names_and_keeps_the_first_one(self):
        self.patch("1.2.1", "parent/core", "bom")
        self.patch("1.2.2", "parent/api", "bom")

        self.assertNamed("x-core", "1.2.1", self.read("parent/core"))
        self.assertNamed("x-api", "1.2.2", self.read("parent/api"))
        bom = self.read("bom")
        self.assertIn("<artifactId>x-api</artifactId><version>1.2.2</version>", bom)
        self.assertIn("<artifactId>x-core</artifactId><version>1.2.1</version>", bom)
        self.assertIn("<artifactId>x-ext</artifactId><version>1.2.0</version>", bom)
        self.assertIn("<artifactId>x-bom</artifactId><version>1.2.2</version>", bom)

    def test_the_build_root_moves_alone_and_its_children_keep_their_version(self):
        self.patch("1.2.1", ".", "parent/core")

        root, parent = self.read("."), self.read("parent")
        self.assertNamed("build", "1.2.1", root)
        self.assertIn("<artifactId>build</artifactId><version>1.2.1</version></parent>", parent,
                      "a child names the root at the version it now has")
        self.assertRegex(parent, r"</parent>\s*<artifactId>x-parent</artifactId>\n\s*<version>1\.2\.0</version>",
                         "a child that inherited the root's version keeps it, written as its own")
        self.assertIn("<artifactId>x-parent</artifactId><version>1.2.0</version></parent>", self.read("parent/api"))
        self.assertIn("<x.version>1.2.0</x.version>", parent, "the line's version is not the root's new one")
        self.assertNamed("x-core", "1.2.1", self.read("parent/core"))
        self.assertNotRegex(self.read("parent/api"), r"<artifactId>x-api</artifactId>\s*<version>")

    def test_the_build_root_in_a_second_patch_keeps_the_version_of_the_line(self):
        self.patch("1.2.1", ".", "bom")
        self.write("parent", self.read("parent").replace(
            "<jakarta.version>", "<y.version>${project.version}</y.version><jakarta.version>"))
        self.patch("1.2.2", ".", "bom")

        parent = self.read("parent")
        self.assertNamed("build", "1.2.2", self.read("."))
        self.assertIn("<artifactId>build</artifactId><version>1.2.2</version></parent>", parent)
        self.assertEqual(1, len(re.findall(r"</parent>\s*<artifactId>x-parent</artifactId>\n\s*<version>1\.2\.0</version>",
                                           parent)), "the child's own version is written once")
        self.assertIn("<y.version>1.2.0</y.version>", parent)

    def test_a_parent_or_an_unknown_folder_stops_before_anything_is_written(self):
        before = {f: self.read(f) for f in (".", "parent", "parent/core", "bom")}
        for folders in (["parent"], ["nowhere"], []):
            with self.subTest(folders=folders):
                result = self.run_script("1.2.1", "parent/core", *folders) if folders else self.run_script("1.2.1", "")
                self.assertNotEqual(0, result.returncode)
                self.assertEqual(before, {f: self.read(f) for f in before})


if __name__ == "__main__":
    os.environ.pop("PYTHONPATH", None)
    unittest.main()
