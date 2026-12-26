#!/usr/bin/env python3
"""The TCK runner projects a repository's root pom declares.

Usage: tck-projects.py [pom.xml]

Prints the root-pom property `ci.tck.projects` (Maven project paths of the reactor, comma-separated,
each run with -Ptck), whitespace folded to single spaces; nothing when it is not set. The property
was named `ci.tck.modules` before Vidocq/vidocq#764 (in identifiers, "module" means a Java module):
the old name is still read when the new one is missing, and a warning goes to stderr whenever the
old name is there. The caller turns that warning into an annotation.

Exit 1 when the pom cannot be read.
"""
import sys
import xml.etree.ElementTree as ET

NEW = 'ci.tck.projects'
OLD = 'ci.tck.modules'


def root_properties(pom):
    root = ET.parse(pom).getroot()
    found = {}
    for el in root:
        if el.tag.split('}')[-1] == 'properties':
            for p in el:
                if isinstance(p.tag, str):
                    found[p.tag.split('}')[-1]] = ' '.join((p.text or '').split())
    return found


def main(argv):
    pom = argv[1] if len(argv) > 1 else 'pom.xml'
    try:
        props = root_properties(pom)
    except (OSError, ET.ParseError) as e:
        print(f'{pom}: cannot be read ({e})', file=sys.stderr)
        return 1
    if NEW in props:
        if OLD in props:
            print(f'{pom} declares both {NEW} and {OLD}: {OLD} is ignored, remove it', file=sys.stderr)
        print(props[NEW])
    elif OLD in props:
        print(f'{pom} declares {OLD}, renamed {NEW} (Vidocq/vidocq#764): rename the property, '
              f'the old name will stop being read', file=sys.stderr)
        print(props[OLD])
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
