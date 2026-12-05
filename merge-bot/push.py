#!/usr/bin/env python3
"""The forge calls of the merge-bot's push mode (push-mode.sh): checks, the merge queue, the merge record.

Usage: push.py --api URL --token T --repo OWNER/NAME <command> [options]

  verdict  --head SHA --branch BASE        the checks BASE requires, on SHA: "success", "pending: ..." or
                                           "failure: ..." (merge-bot/required-checks.py)
  queued   --pr N                          the head the pull request is queued to merge, or "none": the
                                           latest queue mark of the bot's comments
  queue    --pr N --head SHA --text T      comments T with a queue mark for SHA
  comment  --pr N --text T [--done]        comments T; --done adds the mark that ends the queue

The queue is a mark in the bot's own comments, <!-- merge-bot-queue: <sha> --> (<sha> "none" ends it), not a
label: a label is a pull request event, which starts a second pr-validate run beside the one being waited for.
Only the comments of the bot account (--bot-login, vidocq-ci-bot) count: anyone can write the mark.
  merged   --pr N --commit SHA [--delete-branch REF]
                                           records the pull request as merged by SHA, a commit the bot pushed to
                                           the base branch itself (Forgejo's merge style "manually-merged",
                                           which the repository must allow), then deletes REF when the
                                           repository deletes a branch after its merge

Exits 0, or prints why and exits 1.
"""
import argparse
import importlib.util
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("required_checks", os.path.join(HERE, "required-checks.py"))
required_checks = importlib.util.module_from_spec(spec)
spec.loader.exec_module(required_checks)

MARK = re.compile(r"<!-- merge-bot-queue: ([0-9a-f]{40}|none) -->")


class Failed(Exception):
    pass


class Forge:
    def __init__(self, api, token, repo):
        self.base = f"{api.rstrip('/')}/repos/{repo}"
        self.token = token

    def call(self, method, path, payload=None):
        data = json.dumps(payload).encode() if payload is not None else None
        headers = {"Accept": "application/json", "Authorization": "token " + self.token}
        if data is not None:
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(self.base + path, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                status, body = resp.status, resp.read().decode()
        except urllib.error.HTTPError as err:
            status, body = err.code, err.read().decode(errors="replace")
        except (urllib.error.URLError, OSError) as err:
            raise Failed(f"{method} {path}: {err}")
        try:
            doc = json.loads(body) if body.strip() else {}
        except ValueError:
            doc = {"raw": body[:200]}
        return status, doc

    def get(self, path):
        status, doc = self.call("GET", path)
        if status != 200:
            raise Failed(f"GET {path}: HTTP {status}")
        return doc

    def write(self, method, path, payload=None):
        status, doc = self.call(method, path, payload)
        if status not in (200, 201, 204):
            raise Failed(f"{method} {path}: HTTP {status} {json.dumps(doc)[:200]}")
        return doc


def mark(head):
    return f"\n\n<!-- merge-bot-queue: {head} -->"


def queued(forge, pr, bot):
    """The head the latest queue mark of the bot's comments names, or "none"."""
    head, page = "none", 1
    while True:
        comments = forge.get(f"/issues/{pr}/comments?limit=50&page={page}")
        for c in comments:
            if str((c.get("user") or {}).get("login", "")) != bot:
                continue
            for m in MARK.finditer(str(c.get("body") or "")):
                head = m.group(1)
        if len(comments) < 50:
            return head
        page += 1


def cmd_verdict(forge, a):
    branch = forge.get(f"/branches/{urllib.parse.quote(a.branch, safe='')}")
    if not branch.get("enable_status_check", True):
        return "success"
    return required_checks.verdict(branch, forge.get(f"/commits/{a.head}/status"))


def cmd_merged(forge, a):
    status, doc = forge.call("POST", f"/pulls/{a.pr}/merge", {"Do": "manually-merged", "MergeCommitID": a.commit})
    if status not in (200, 201, 204):
        # The forge may have seen the push already (autodetect_manual_merge): merged by that commit is the goal.
        pr = forge.get(f"/pulls/{a.pr}")
        if not pr.get("merged"):
            raise Failed(f"the pull request could not be recorded as merged by {a.commit[:10]}: HTTP {status} "
                         f"{json.dumps(doc)[:200]} (the repository must allow the merge style manually-merged)")
    if a.delete_branch and forge.get("").get("default_delete_branch_after_merge"):
        forge.call("DELETE", f"/branches/{urllib.parse.quote(a.delete_branch, safe='')}")
    return "merged"


def main(argv):
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    for name in ("--api", "--token", "--repo"):
        p.add_argument(name, required=True)
    p.add_argument("--bot-login", default="vidocq-ci-bot")
    sub = p.add_subparsers(dest="command", required=True)
    v = sub.add_parser("verdict")
    v.add_argument("--head", required=True)
    v.add_argument("--branch", required=True)
    q = sub.add_parser("queued")
    q.add_argument("--pr", required=True)
    q = sub.add_parser("queue")
    q.add_argument("--pr", required=True)
    q.add_argument("--head", required=True)
    q.add_argument("--text", required=True)
    c = sub.add_parser("comment")
    c.add_argument("--pr", required=True)
    c.add_argument("--text", required=True)
    c.add_argument("--done", action="store_true")
    m = sub.add_parser("merged")
    m.add_argument("--pr", required=True)
    m.add_argument("--commit", required=True)
    m.add_argument("--delete-branch", default="")
    a = p.parse_args(argv)
    forge = Forge(a.api, a.token, a.repo)
    try:
        if a.command == "verdict":
            print(cmd_verdict(forge, a))
        elif a.command == "queued":
            print(queued(forge, a.pr, a.bot_login))
        elif a.command == "queue":
            forge.write("POST", f"/issues/{a.pr}/comments", {"body": a.text + mark(a.head)})
        elif a.command == "comment":
            forge.write("POST", f"/issues/{a.pr}/comments", {"body": a.text + (mark("none") if a.done else "")})
        elif a.command == "merged":
            print(cmd_merged(forge, a))
    except Failed as err:
        print(str(err))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
