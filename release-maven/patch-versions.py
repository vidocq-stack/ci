#!/usr/bin/env python3
"""The versions of a patch release (x.y.Z): only the modules named move to the new version, the others keep theirs.

    patch-versions.py <version> <folder>...        run from the reactor root; prints what it changed

A patch release publishes only the modules that changed since the previous release of its line, and the reactor
of a maintenance branch holds modules at different versions. Every pom.xml of the tree is rewritten:
  - each named module gets its own <version> (it may inherit the line's version from its parent until now);
  - a <version> of a reactor artifact in a dependency, a plugin or an annotation processor path becomes the new
    version for a named module, and the module's current version for the others. ${project.version}, or a property
    whose value is ${project.version}, would otherwise give a module of the patch the new version of every sibling;
  - such a property (<cassini.version>${project.version}</cassini.version>) becomes the line's version, the root's;
  - a <parent> is left alone: a parent is never part of a patch release.
The modules of the patch are published with a flattened pom, so no published pom refers to a parent of the line.
A named folder that is not a module, or that aggregates modules, stops the script before it writes anything.

One aggregator may be named: the build root ("."), for what it carries itself (a release-wide file such as the
aggregate SBOM of the monorepo), never as a parent. It moves to the new version alone: each pom whose <parent> is the
root names it at the new version, and keeps the version it had, written as its own when it inherited the root's. So
nothing below the root moves with it, and the line's version (above) is the one the root's children carry.
"""
import pathlib
import re
import sys

SKIPPED_PARTS = {"target", "target-ide", "node_modules", "src"}
ARTIFACT = re.compile(r"<artifactId>\s*([^<\s]+)\s*</artifactId>")
VERSION = re.compile(r"<version>\s*([^<\s]+)\s*</version>")
PROPERTY_DEF = re.compile(r"<([A-Za-z0-9_.\-]+)>\s*\$\{project\.version\}\s*</\1>")
PROPERTY_REF = re.compile(r"^\$\{([^}]+)\}$")
# Elements whose <artifactId> and <version> name another artifact: their version follows that artifact.
REFERENCES = ("dependency", "plugin", "path", "annotationProcessorPath", "extension", "artifactItem")


def poms(root):
    for pom in sorted(root.rglob("pom.xml")):
        relative = pom.parent.relative_to(root)
        if SKIPPED_PARTS.intersection(relative.parts) or any(p.startswith(".") for p in relative.parts):
            continue
        yield pom


def strip_comments(text):
    return re.sub(r"<!--.*?-->", lambda m: " " * len(m.group(0)), text, flags=re.S)


def own(text):
    """(artifactId, version or None, end offset of the artifactId element) of the project itself."""
    clean = strip_comments(text)
    start = 0
    parent = re.search(r"<parent>.*?</parent>", clean, re.S)
    parent_version = None
    if parent:
        start = parent.end()
        v = VERSION.search(parent.group(0))
        parent_version = v.group(1) if v else None
    head = clean[start:]
    # The project's own elements come before its first block (properties, dependencies, build, ...).
    first_block = re.search(r"<(properties|dependencyManagement|dependencies|build|profiles|modules|name)\b", head)
    scope = head[:first_block.start()] if first_block else head
    a = ARTIFACT.search(scope)
    if not a:
        return None, None, None, None
    v = VERSION.search(scope)
    return a.group(1), (v.group(1) if v else None), start + a.end(), parent_version


def parent_artifact(text):
    """The artifactId of the <parent> of text, or None."""
    parent = re.search(r"<parent>.*?</parent>", strip_comments(text), re.S)
    a = ARTIFACT.search(parent.group(0)) if parent else None
    return a.group(1) if a else None


def aggregates(text):
    return re.search(r"<modules>\s*<module>", strip_comments(text)) is not None


def plan(root, version, folders):
    """artifactId -> (folder, current version), the set of artifactIds of the patch, the line's version."""
    current, by_folder, parents = {}, {}, {}
    for pom in poms(root):
        text = pom.read_text(encoding="utf-8")
        artifact, own_version, _, parent_version = own(text)
        if artifact is None:
            continue
        folder = pom.parent.relative_to(root).as_posix() or "."
        current[artifact] = (folder, own_version or parent_version)
        by_folder[folder] = (artifact, text)
        parents[artifact] = parent_artifact(text)
    patch = set()
    for folder in folders:
        folder = folder.strip().rstrip("/")
        if not folder:
            continue
        if folder not in by_folder:
            sys.exit("patch-versions: %s is not a module of this reactor" % folder)
        artifact, text = by_folder[folder]
        if aggregates(text) and folder != ".":
            sys.exit("patch-versions: %s aggregates modules; a patch release publishes no parent" % folder)
        patch.add(artifact)
    if not patch:
        sys.exit("patch-versions: no module named")
    build_root = by_folder.get(".", (None, None))[0]
    children = sorted(a for a, p in parents.items() if p is not None and p == build_root)
    # The root's children carry the line's version, the root's own until a patch moved the root alone.
    line = current[children[0]][1] if children else current.get(build_root, (None, None))[1]
    return current, patch, line, build_root


OPENING = re.compile(r"<(%s)>" % "|".join(REFERENCES))
# Where the coordinates of a reference end: a nested element that names other artifacts, or its end.
HEADER_END = re.compile(r"</?(?:%s)>|<(?:dependencies|configuration|executions|exclusions)>" % "|".join(REFERENCES))


def target_version(artifact, raw, version, current, patch):
    """The version a reference to artifact must carry, or None to leave raw as it is."""
    if artifact not in current:
        return None
    if artifact in patch:
        return version
    m = PROPERTY_REF.match(raw)
    if m and (m.group(1) == "project.version" or m.group(1) in GLOBAL_PROPERTIES):
        return current[artifact][1]
    return None  # a literal, or a property of its own (${jakarta.version}, ...): not a reactor version


def follow_root(out, version, current, build_root):
    """out with its <parent>, the build root, at version, and its own version written when it inherited the root's."""
    clean = strip_comments(out)
    parent = re.search(r"<parent>.*?</parent>", clean, re.S)
    v = VERSION.search(parent.group(0))
    if v is None or v.group(1) == version:
        return out, 0
    artifact, own_version, end, _ = own(out)
    if own_version is None:
        line_start = out.rfind("\n", 0, end) + 1
        indent = re.match(r"\s*", out[line_start:]).group(0)
        out = out[:end] + "\n%s<version>%s</version>" % (indent, current[artifact][1]) + out[end:]
    start = parent.start() + v.start(1)
    return out[:start] + version + out[parent.start() + v.end(1):], 1


def rewrite(text, version, current, patch, line, is_patch_module, build_root=None):
    changes = 0
    clean = strip_comments(text)
    edits = []
    for opening in OPENING.finditer(clean):
        end = HEADER_END.search(clean, opening.end())
        header_end = end.start() if end else len(clean)
        header = clean[opening.end():header_end]
        a, v = ARTIFACT.search(header), VERSION.search(header)
        if not a or not v:
            continue
        target = target_version(a.group(1), v.group(1), version, current, patch)
        if target is not None and target != v.group(1):
            edits.append((opening.end() + v.start(1), opening.end() + v.end(1), target))
    out = text
    for start, stop, target in reversed(edits):
        out = out[:start] + target + out[stop:]
        changes += 1
    if line:
        out, n = PROPERTY_DEF.subn(lambda m: "<%s>%s</%s>" % (m.group(1), line, m.group(1))
                                   if m.group(1) != "project.version" else m.group(0), out)
        changes += n
    if is_patch_module:
        artifact, own_version, end, _ = own(out)
        if own_version is not None:
            scope_end = end + out[end:].find("</version>") + len("</version>")
            segment = out[end:scope_end]
            out = out[:end] + VERSION.sub("<version>%s</version>" % version, segment, count=1) + out[scope_end:]
        else:
            line_start = out.rfind("\n", 0, end) + 1
            indent = re.match(r"\s*", out[line_start:]).group(0)
            out = out[:end] + "\n%s<version>%s</version>" % (indent, version) + out[end:]
        changes += 1
    if build_root in patch and parent_artifact(out) == build_root:
        out, n = follow_root(out, version, current, build_root)
        changes += n
    return out, changes


GLOBAL_PROPERTIES = set()


def main(argv):
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    version, folders = argv[1], argv[2:]
    root = pathlib.Path(".")
    current, patch, line, build_root = plan(root, version, folders)
    for pom in poms(root):
        GLOBAL_PROPERTIES.update(PROPERTY_DEF.findall(pom.read_text(encoding="utf-8")))
    GLOBAL_PROPERTIES.discard("project.version")
    total = 0
    for pom in poms(root):
        text = pom.read_text(encoding="utf-8")
        artifact = own(text)[0]
        out, changes = rewrite(text, version, current, patch, line, artifact in patch, build_root)
        if out != text:
            pom.write_text(out, encoding="utf-8")
            total += changes
    print("patch %s: %d modules, %d versions written" % (version, len(patch), total))
    for artifact in sorted(patch):
        print("  %s (%s, was %s)" % (artifact, current[artifact][0], current[artifact][1]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
