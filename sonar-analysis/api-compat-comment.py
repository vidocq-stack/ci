"""Reports the API compatibility that japicmp measured during the build.

Usage: api-compat-comment.py <repository-root>
Environment: BOT_TOKEN, SERVER_URL, REPOSITORY, PR_NUMBER, HEAD_SHA (pull requests only).

Reads every target/japicmp/*.xml of the repository, written by a module whose build runs japicmp (as
Chappe's quality profile does, Vidocq/vidocq#288): per module, the release it was compared with and the
types with a binary- or source-incompatible change, then the changes themselves. Also reads
target/api-inventory/compatibility.json of the repository root when the build wrote one (the comparison of the
configuration keys and Maven plugin parameters with the last release, .forgejo/scripts/api-inventory-compare.py of
Vidocq/vidocq), and adds its incompatible changes, those its exclusion file lets through, or why nothing was compared,
to the same comment. Prints the summary, and on a pull request with a bot token keeps one comment up to date with it.
Report mode: never fails.
"""
import json
import os
import sys
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET

root = os.path.realpath(sys.argv[1])
MARKER = "<!-- vidocq-japicmp -->"
MAX_LINES = 60
# The report of .forgejo/scripts/api-inventory-compare.py of Vidocq/vidocq, in the build root (Vidocq/vidocq#288).
INVENTORY_REPORT = os.path.join("target", "api-inventory", "compatibility.json")


def reports():
    for directory, subdirs, files in os.walk(root):
        subdirs[:] = [d for d in subdirs if not d.startswith(".") and d != "node_modules"]
        if os.path.basename(directory) == "japicmp" and os.path.basename(os.path.dirname(directory)) == "target":
            module = os.path.relpath(os.path.dirname(os.path.dirname(directory)), root)
            for name in sorted(files):
                if name.endswith(".xml"):
                    yield ("." if module == "." else module), os.path.join(directory, name)


def incompatible(element):
    return element.get("binaryCompatible") == "false" or element.get("sourceCompatible") == "false"


def short(type_name):
    return (type_name or "?").rsplit(".", 1)[-1].replace("$", ".")


def readable(type_name):
    return (type_name or "?").replace("$", ".")


def words(change_type):
    return change_type.lower().replace("_", " ")


def changes(cls):
    """The incompatible changes of a class, as text lines."""
    out = []
    source_only = lambda e: " (source only)" if e.get("binaryCompatible") != "false" else ""
    for cc in cls.findall("compatibilityChanges/compatibilityChange"):
        if incompatible(cc):
            out.append(words(cc.get("type", "?")) + source_only(cc))
    for kind, label in (("constructors/constructor", "constructor"), ("methods/method", "method"), ("fields/field", "field")):
        for member in cls.findall(kind):
            bad = [cc for cc in member.findall("compatibilityChanges/compatibilityChange") if incompatible(cc)]
            if not bad:
                continue
            name = member.get("name") or short(cls.get("fullyQualifiedName"))
            if label != "field":
                name += "(" + ", ".join(short(p.get("type")) for p in member.findall("parameters/parameter")) + ")"
            out.append("%s: `%s`" % (", ".join(words(cc.get("type", "?")) + source_only(cc) for cc in bad), name))
    if not out and cls.get("changeStatus") == "REMOVED":
        out.append("type removed")
    return out or ["incompatible"]


modules, details = [], []
for module, path in sorted(reports()):
    try:
        report = ET.parse(path).getroot()
    except (OSError, ET.ParseError) as err:
        print("::warning::Cannot read the japicmp report %s: %s" % (path, err))
        continue
    broken = [c for c in report.findall("classes/class") if incompatible(c)]
    binary = sum(1 for c in broken if c.get("binaryCompatible") == "false")
    modules.append((module, report.get("oldVersion", "?"), report.get("newVersion", "?"), binary, len(broken)))
    for cls in sorted(broken, key=lambda c: c.get("fullyQualifiedName", "")):
        for change in changes(cls):
            details.append("- `%s` (%s): %s" % (readable(cls.get("fullyQualifiedName")), module, change))

def inventory_report():
    """The report of the API inventory comparison, None when the build has none or it cannot be read."""
    path = os.path.join(root, INVENTORY_REPORT)
    if not os.path.isfile(path):
        return None
    try:
        with open(path, encoding="utf-8") as handle:
            report = json.load(handle)
        if not isinstance(report, dict) or not isinstance(report.get("status"), str):
            raise ValueError("no status")
        return report
    except (OSError, ValueError) as err:
        print("::warning::Cannot read the API inventory report %s: %s" % (path, err))
        return None


def plural(count, word):
    return "%d %s%s" % (count, word, "" if count == 1 else "s")


def fact(value):
    return "`%s`" % str(value).replace("`", "'").replace("\n", " ")


def inventory_change(change):
    before, after = change.get("before"), change.get("after")
    facts = []
    if before is not None:
        facts.append("was " + fact(before))
    if after is not None and before is not None:
        facts.append("now " + fact(after))
    return "- `%s`: %s%s" % (change.get("element", "?"), change.get("change", "?"),
                             " (%s)" % ", ".join(facts) if facts else "")


def inventory_section(report):
    """The lines of the API inventory section: configuration keys and Maven plugin goals and parameters."""
    title = "Configuration keys and plugin parameters (API inventory)"
    if report["status"] != "compared":
        sign = "⚠️ " if report["status"] == "unavailable" else ""
        return ["", "%s%s: %s" % (sign, title, report.get("message") or report["status"])]
    incompatible = report.get("incompatible") or []
    excluded = report.get("excluded") or []
    compatible = report.get("compatible") or []
    failing = report.get("failOnIncompatible") is True
    if not incompatible:
        verdict = "✅ no incompatible change"
    else:
        verdict = ("❌ " if failing else "⚠️ ") + plural(len(incompatible), "incompatible change")
    baseline = report.get("baseline") or "?"
    out = ["", "#### %s against %s: %s" % (title, baseline, verdict)]
    if incompatible:
        shown = [inventory_change(c) for c in incompatible[:MAX_LINES]]
        if len(incompatible) > MAX_LINES:
            shown.append("- … and %d more, in `%s`" % (len(incompatible) - MAX_LINES, INVENTORY_REPORT))
        out += [""] + shown
    if excluded:
        out += ["", "<details><summary>Let through by <code>api-inventory-excludes.txt</code> (%d)</summary>"
                % len(excluded), ""]
        out += ["- `%s`: %s: %s, %s" % (c.get("element", "?"), c.get("change", "?"), c.get("reason", "?"),
                                        c.get("date", "?")) for c in excluded[:MAX_LINES]]
        out += ["", "</details>"]
    if failing and incompatible:
        mode = ("Failing mode: the job fails; keep the key or the parameter, or list it with its reason in "
                "`api-inventory-excludes.txt`")
    elif failing:
        mode = "Failing mode"
    else:
        mode = "Report mode: nothing blocks before 1.0.0-RC1"
    out += ["", "%s since %s · %s (Vidocq/vidocq#288)" % (plural(len(compatible), "compatible change"), baseline,
                                                           mode)]
    return out


inventory = inventory_report()
if not modules and inventory is None:
    print("No japicmp report in the build: no API compatibility report.")
    sys.exit(0)

sha = os.environ.get("HEAD_SHA", "")[:8]
if modules:
    total = sum(m[4] for m in modules)
    verdict = ("✅ no incompatible change" if total == 0
               else "⚠️ %d type%s with incompatible changes" % (total, "" if total == 1 else "s"))
    lines = [MARKER, "### API compatibility with the last release (japicmp): " + verdict, "",
             "| Module | Compared with | Binary-incompatible types | Incompatible types (binary or source) |",
             "|---|---|---:|---:|"]
    lines += ["| `%s` | %s | %d | %d |" % (module, old, binary, count) for module, old, _, binary, count in modules]
    if details:
        shown = details[:MAX_LINES]
        if len(details) > MAX_LINES:
            shown.append("- … and %d more, in the module's `target/japicmp/` report" % (len(details) - MAX_LINES))
        lines += ["", "<details><summary>Incompatible changes</summary>", ""] + shown + ["", "</details>"]
    lines += ["", "Report mode: the packages each `module-info.java` exports, compared with the latest release; "
                  "nothing blocks before 1.0.0-RC1 (Vidocq/vidocq#288)" + (" · commit `%s`" % sha if sha else "")]
else:
    lines = [MARKER, "### API compatibility with the last release"]
if inventory is not None:
    lines += inventory_section(inventory)
    if not modules and sha:
        lines += ["", "commit `%s`" % sha]
body = "\n".join(lines)
print(body)

pr, token = os.environ.get("PR_NUMBER", ""), os.environ.get("BOT_TOKEN", "")
if not pr or not token:
    sys.exit(0)


def forge(method, path, payload=None):
    req = urllib.request.Request(
        os.environ["SERVER_URL"].rstrip("/") + "/api/v1" + path,
        data=None if payload is None else json.dumps(payload).encode(),
        method=method,
        headers={"Authorization": "token " + token, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read()
        return json.loads(raw) if raw else None


repo = os.environ["REPOSITORY"]
try:
    comments = forge("GET", "/repos/%s/issues/%s/comments" % (repo, pr)) or []
    mine = next((c for c in comments if MARKER in (c.get("body") or "")), None)
    if mine:
        forge("PATCH", "/repos/%s/issues/comments/%s" % (repo, mine["id"]), {"body": body})
    else:
        forge("POST", "/repos/%s/issues/%s/comments" % (repo, pr), {"body": body})
except urllib.error.URLError as err:
    print("::warning::Could not post the API compatibility comment: %s" % err)
