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
    """(group, artifact, version) of every artifact a maven-dependency-plugin listing names, in order, once each."""
    seen, names, section = set(), [], None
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
            version = fields[-2]
        else:
            # group:artifact:type[:classifier]:version
            if len(fields) not in (4, 5):
                continue
            version = fields[-1]
        name = (fields[0], fields[1], version)
        if name not in seen:
            seen.add(name)
            names.append(name)
    return names


def sbom_names(document):
    return {(c.get("group", ""), c.get("name", ""), c.get("version", ""))
            for c in json.loads(document).get("components") or []}


def tooling_bom(listing, sbom):
    """The CycloneDX document of the build tooling."""
    shipped = sbom_names(sbom)
    components = [{"type": "library", "group": g, "name": a, "version": v, "purl": "pkg:maven/%s/%s@%s" % (g, a, v)}
                  for g, a, v in maven_names(listing) if (g, a, v) not in shipped and not v.endswith("-SNAPSHOT")]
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


def findings(answer, scope):
    """[(verdict, scope, package, version, label, severity, fix)] of one OSV-Scanner answer."""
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
                             label, level,
                             ", ".join(fixes) if fixes else "no fix yet"))
    return rows


def report(rows):
    lines = ["## Dependency gate (OSV-Scanner)", "",
             "What ships fails on any known vulnerability; the build tooling (test dependencies, Maven plugins) on a "
             "HIGH or CRITICAL one with a fixed version. An exception is written, with its reason, in the "
             "repository's `osv-scanner.toml` (Vidocq/vidocq#269).", ""]
    if not rows:
        return "\n".join(lines + ["No known vulnerability.", ""])
    lines += ["| Verdict | Scope | Package | Version | Vulnerability | Severity | Fixed in |",
              "|---|---|---|---|---|---|---|"]
    lines += ["| %s |" % " | ".join(row) for row in sorted(rows)]
    return "\n".join(lines + [""])


def verdict(arguments):
    answers, scope = [], None
    for argument in arguments:
        if argument in ("--ships", "--tooling"):
            scope = SHIPS if argument == "--ships" else TOOLING
        elif scope:
            answers.append((scope, argument))
            scope = None
    rows = []
    for scope, path in answers:
        try:
            with open(path, encoding="utf-8") as fh:
                rows += findings(json.load(fh), scope)
        except (OSError, ValueError, KeyError, TypeError) as error:
            print("::error title=Dependency gate::cannot read the OSV-Scanner answer for %s (%s)" % (scope, error))
            return 2
    print(report(rows))
    blocking = sum(1 for row in rows if row[0] == "blocking")
    if blocking:
        print("::error title=Dependency gate::%d known vulnerabilities fail the gate, see the job summary" % blocking)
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
