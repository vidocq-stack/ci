#!/usr/bin/env python3
"""The dependency gate of the security scans (Vidocq/vidocq#269).

    osv-gate.py tooling-bom <maven listing> <SBOM of the build> <output .cdx.json>
    osv-gate.py verdict --ships <OSV-Scanner JSON> [--tooling <OSV-Scanner JSON>]

tooling-bom: the build tooling as a CycloneDX SBOM, for OSV-Scanner, which reads no Maven listing and must not resolve
a pom itself (Maven Central rate-limited a runner when it did, security-scans.sh). The listing is what
maven-dependency-plugin writes with -DappendOutput=true, from its list goal (with -DincludeScope=test: every scope) and
its resolve-plugins goal: the test and provided dependencies, the dependencies of the modules that do not ship, and
every Maven plugin with its own dependencies. Left out: what the SBOM of the build holds (what ships, scanned under the
stricter rule) and SNAPSHOT versions (the reactor's own modules, unknown to OSV).

verdict: the policy, applied to the answers of OSV-Scanner (--format json) once the allowlist (osv-scanner.toml,
[[IgnoredVulns]]) has filtered them:
  - what ships (the SBOM of the build: compile and runtime scopes of the modules that publish): every known
    vulnerability fails, whatever its severity;
  - the build tooling: a vulnerability fails when it is HIGH or CRITICAL (CVSS base score 7.0 or more, or the label
    of its database) and a fixed version exists; the others are reported.
Prints a Markdown report, with an ::error:: line when the gate fails and a ::warning:: line when it only reports.
Exit 0: passes; 1: fails; 2: an answer cannot be read.
"""
import json
import sys

SHIPS, TOOLING = "what ships", "build tooling"
SERIOUS = ("CRITICAL", "HIGH")
LABELS = {"CRITICAL": "CRITICAL", "HIGH": "HIGH", "MODERATE": "MEDIUM", "MEDIUM": "MEDIUM", "LOW": "LOW"}


def maven_names(listing):
    """{(group, artifact, version): [what pulls it]} of every artifact a maven-dependency-plugin listing names, in
    order. What pulls it: "<scope> scope" for a dependency of a module (the listing does not name the module), the
    plugin (group:artifact:version) for a plugin's own dependency, "a Maven plugin" for a plugin itself."""
    names, section, plugin = {}, None, None
    for line in listing.splitlines():
        text = line.strip()
        if text.startswith("The following files have been resolved"):
            section = "list"
            continue
        if text.startswith("The following plugins have been resolved"):
            section = "plugins"
            continue
        if not section or not text or text == "none" or " " in text.split(" -- ")[0].strip():
            continue
        fields = text.split(" -- ")[0].strip().split(":")
        if section == "list":
            # group:artifact:type[:classifier]:version:scope
            if len(fields) not in (5, 6):
                continue
            version, origin = fields[-2], "%s scope" % fields[-1]
        else:
            # group:artifact:type[:classifier]:version; a plugin's dependencies are indented under it
            if len(fields) not in (4, 5):
                continue
            version = fields[-1]
            if line.startswith("      ") and plugin:
                origin = plugin
            else:
                plugin, origin = "%s:%s:%s" % (fields[0], fields[1], version), "a Maven plugin"
        origins = names.setdefault((fields[0], fields[1], version), [])
        if origin not in origins:
            origins.append(origin)
    return names


def pulled_by(origins, shown=3):
    return ", ".join(origins[:shown]) + (", and %d more" % (len(origins) - shown) if len(origins) > shown else "")


def sbom_names(document):
    return {(c.get("group", ""), c.get("name", ""), c.get("version", ""))
            for c in json.loads(document).get("components") or []}


def tooling_bom(listing, sbom):
    """The CycloneDX document of the build tooling."""
    shipped = sbom_names(sbom)
    components = [{"type": "library", "group": g, "name": a, "version": v, "purl": "pkg:maven/%s/%s@%s" % (g, a, v),
                   "properties": [{"name": "vidocq:pulled-by", "value": pulled_by(origins)}]}
                  for (g, a, v), origins in maven_names(listing).items()
                  if (g, a, v) not in shipped and not v.endswith("-SNAPSHOT")]
    return {"bomFormat": "CycloneDX", "specVersion": "1.5", "version": 1, "components": components}


def severity(vulnerability, score):
    """CRITICAL, HIGH, MEDIUM, LOW or UNKNOWN: the CVSS base score OSV-Scanner computed, else the database's label."""
    try:
        value = float(score)
    except (TypeError, ValueError):
        value = None
    if value is not None:
        return "CRITICAL" if value >= 9 else "HIGH" if value >= 7 else "MEDIUM" if value >= 4 else "LOW"
    label = str((vulnerability.get("database_specific") or {}).get("severity") or "").upper()
    return LABELS.get(label, "UNKNOWN")


def affected_by(vulnerability, package):
    """The affected entries of the vulnerability for that package. OSV-Scanner names a Maven package of a CycloneDX
    SBOM by its artifactId alone, the vulnerability by groupId:artifactId."""
    return [affected for affected in vulnerability.get("affected") or []
            if (affected.get("package") or {}).get("name", "").split(":")[-1] == package.split(":")[-1]]


def full_name(vulnerability, package):
    """groupId:artifactId of the package, from the vulnerability; the name OSV-Scanner gave otherwise."""
    names = sorted({affected["package"]["name"] for affected in affected_by(vulnerability, package)})
    return names[0] if len(names) == 1 else package


def fixed_in(vulnerability, package):
    """The versions that fix the vulnerability for that package, from its affected ranges."""
    versions = []
    for affected in affected_by(vulnerability, package):
        for range_ in affected.get("ranges") or []:
            versions += [event["fixed"] for event in range_.get("events") or [] if "fixed" in event]
    return sorted(set(versions))


def findings(answer, scope, origins=None):
    """[(verdict, scope, package, version, label, severity, fix, pulled by)] of one OSV-Scanner answer; origins:
    (artifactId, version) -> what pulls it in, from the tooling SBOM."""
    origins = origins or {}
    rows, seen = [], set()
    for source in answer.get("results") or []:
        for package in source.get("packages") or []:
            name, version = package["package"]["name"], package["package"].get("version", "")
            scores = {i: g.get("max_severity", "") for g in package.get("groups") or [] for i in g.get("ids", [])}
            for vulnerability in package.get("vulnerabilities") or []:
                if (name, version, vulnerability["id"]) in seen:
                    continue
                seen.add((name, version, vulnerability["id"]))
                cves = [a for a in vulnerability.get("aliases") or [] if a.startswith("CVE-")]
                label = vulnerability["id"] + (" (%s)" % ", ".join(cves) if cves else "")
                level = severity(vulnerability, scores.get(vulnerability["id"]))
                fixes = fixed_in(vulnerability, name)
                blocking = scope == SHIPS or (level in SERIOUS and bool(fixes))
                rows.append(("blocking" if blocking else "reported", scope, full_name(vulnerability, name), version,
                             label, level, ", ".join(fixes) if fixes else "no fix yet",
                             origins.get((name.split(":")[-1], version), "")))
    return rows


def tooling_origins(document):
    """(artifactId, version) -> what pulls it in, from the tooling SBOM tooling-bom wrote. OSV-Scanner names a Maven
    package by its artifactId alone: two packages of one artifactId and version have their origins joined."""
    origins = {}
    for component in document.get("components") or []:
        for prop in component.get("properties") or []:
            if prop.get("name") == "vidocq:pulled-by":
                key = (component.get("name", ""), component.get("version", ""))
                origins[key] = ", ".join(filter(None, [origins.get(key), prop.get("value", "")]))
    return origins


def error_line(row):
    """One log line per failing finding, so that a red job says what to upgrade or to allowlist."""
    _, _, package, version, label, level, fix, origin = row
    line = "::error title=Dependency gate::%s %s: %s, %s, fixed in %s" % (package, version, label, level, fix)
    return line + (", pulled by " + origin if origin else "")


def report(rows):
    lines = ["## Dependency gate (OSV-Scanner)", "",
             "What ships fails on any known vulnerability; the build tooling (test dependencies, Maven plugins) on a "
             "HIGH or CRITICAL one with a fixed version. An exception is written, with its reason, in the "
             "repository's `osv-scanner.toml` (Vidocq/vidocq#269).", ""]
    if not rows:
        return "\n".join(lines + ["No known vulnerability.", ""])
    lines += ["| Verdict | Scope | Package | Version | Vulnerability | Severity | Fixed in | Pulled by |",
              "|---|---|---|---|---|---|---|---|"]
    lines += ["| %s |" % " | ".join(row) for row in sorted(rows)]
    return "\n".join(lines + [""])


def verdict(arguments):
    answers, scope, origins = [], None, {}
    for argument in arguments:
        if argument in ("--ships", "--tooling", "--tooling-bom"):
            scope = argument
        elif scope == "--tooling-bom":
            try:
                with open(argument, encoding="utf-8") as fh:
                    origins = tooling_origins(json.load(fh))
            except (OSError, ValueError) as error:
                print("::warning title=Dependency gate::cannot read the tooling SBOM (%s)" % error)
            scope = None
        elif scope:
            answers.append((SHIPS if scope == "--ships" else TOOLING, argument))
            scope = None
    rows = []
    for scope, path in answers:
        try:
            with open(path, encoding="utf-8") as fh:
                rows += findings(json.load(fh), scope, origins if scope == TOOLING else None)
        except (OSError, ValueError, KeyError, TypeError) as error:
            print("::error title=Dependency gate::cannot read the OSV-Scanner answer for %s (%s)" % (scope, error))
            return 2
    print(report(rows))
    failing = sorted(row for row in rows if row[0] == "blocking")
    if failing:
        for row in failing:
            print(error_line(row))
        print("::error title=Dependency gate::%d known vulnerabilities fail the gate, listed above and in the job "
              "summary" % len(failing))
        return 1
    if rows:
        print("::warning title=Dependency gate::%d known vulnerabilities reported, none failing the gate" % len(rows))
    return 0


def main(argv):
    if len(argv) == 5 and argv[1] == "tooling-bom":
        with open(argv[2], encoding="utf-8") as fh:
            listing = fh.read()
        with open(argv[3], encoding="utf-8") as fh:
            sbom = fh.read()
        document = tooling_bom(listing, sbom)
        with open(argv[4], "w", encoding="utf-8") as fh:
            json.dump(document, fh)
        print("Build tooling: %d packages" % len(document["components"]))
        return 0
    if len(argv) >= 4 and argv[1] == "verdict":
        return verdict(argv[2:])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
