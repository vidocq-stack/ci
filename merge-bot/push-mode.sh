#!/usr/bin/env bash
# push-mode.sh — sourced by merge.sh when MERGE_MODE=push. push_merge merges a pull request whose required
# checks are green by pushing it to the base branch itself, instead of having the forge fast-forward it.
#
# Why: the forge only fast-forwards, so a pull request validated while another one merged had to be rebased and
# validated again, and the race started over (three rebases for one pull request, Vidocq/vidocq, 2026-12-04).
# Here the bot rebases the validated head onto the base branch, re-signs it, and pushes it to the base branch
# WITHOUT validating it again, unless the commits the base branch received since the validation touch what the
# pull request builds. The base branch's own build checks the result.
#
#   checks red                 refused (exit 1).
#   checks running             the bot comments, with a queue mark naming the head (push.py: a mark, not a
#                              label, which would start a second pr-validate run); the base branch's pr.yml calls
#                              the bot again at the end of a run (TRIGGER_EVENT=pull_request), which merges the
#                              pull request when it is queued for its current head. A push after /merge is not
#                              merged: /merge again.
#   up to date with the base   the validated head is pushed to the base branch as it is: a fast-forward.
#   behind the base            rebased and re-signed. OVERLAP_CHECK, a script read from the BASE branch (never
#                              from the pull request, which could change it), says whether the base commits
#                              since the validation touch what the pull request builds:
#                                exit 0  no: the rebased head is pushed to the base branch;
#                                exit 1  yes (its output says what): the rebased head is pushed to the pull
#                                        request, queued, and validated again;
#                                other   the same as yes, naming the failure.
#                              Without OVERLAP_CHECK, any base commit counts as a yes.
#   conflict                   refused: rebase by hand.
# The pull request is then recorded as merged by the pushed commit (Forgejo's "manually-merged" merge style,
# which the repository must allow), its branch deleted when the repository deletes merged branches. A push to
# the base branch that loses a race with another push is tried again, twice.
#
# Every comment that ends the work (merged, or a refusal through the calling workflow's failure comment) carries
# the mark that ends the queue.
# Needs, from merge.sh: API, BOT_TOKEN, REPO, PR_NUMBER, base_ref, head_ref, pr_json, HERE, the signing set up,
# the checkout's origin able to push to the base branch (the bot account must be allowed to push there).
# TRIGGER_BOT_LOGIN: the bot account, whose comments alone hold queue marks (vidocq-ci-bot).

push_forge() {
  python3 "${HERE}/push.py" --api "$API" --token "$BOT_TOKEN" --repo "$REPO" \
    --bot-login "${TRIGGER_BOT_LOGIN:-vidocq-ci-bot}" "$@"
}

# push_overlap <validated base> <new base> <validated head> -> 0 independent, 1 overlap; the reason on stdout
push_overlap() {
  local script out rc
  if [[ -z "${OVERLAP_CHECK:-}" ]]; then
    echo "no overlap check is configured, so any commit on ${base_ref} counts"
    return 1
  fi
  script=$(mktemp)
  if ! git show "origin/${base_ref}:${OVERLAP_CHECK}" > "$script" 2>/dev/null; then
    rm -f "$script"
    echo "the overlap check ${OVERLAP_CHECK} is not on ${base_ref}"
    return 1
  fi
  chmod 700 "$script"
  out=$("$script" "$1" "$2" "$3" 2>&1); rc=$?
  rm -f "$script"
  case "$rc" in
    0) echo "$out"; return 0 ;;
    1) echo "${out:-the overlap check says so}"; return 1 ;;
    *) echo "the overlap check failed (exit ${rc}): $(tail -n 3 <<<"$out" | tr '\n' ' ')"; return 1 ;;
  esac
}

push_merge() {
  local head_sha verdict tries validated_base new_head reason queued_head
  local pushed=false rebased=false
  head_sha=$(python3 -c 'import sys,json; print(json.load(sys.stdin)["head"]["sha"])' <<<"$pr_json")

  # Called at the end of a pr-validate run: only a pull request someone asked to merge, at the head it was asked for.
  if [[ "${TRIGGER_EVENT:-}" == "pull_request" ]]; then
    queued_head=$(push_forge queued --pr "$PR_NUMBER") || die "the merge queue of PR #${PR_NUMBER} cannot be read: ${queued_head}"
    if [[ "$queued_head" == "none" ]]; then
      ok "PR #${PR_NUMBER} is not queued for a merge: nothing to do"
      exit 0
    fi
    [[ "$queued_head" == "$head_sha" ]] \
      || die "PR #${PR_NUMBER} was queued at ${queued_head:0:10}, and its head is now ${head_sha:0:10}: a push after /merge is not merged, /merge again"
  fi

  # The aggregator's status may land a moment after the job that calls the bot starts.
  tries=1
  [[ "${TRIGGER_EVENT:-}" == "pull_request" ]] && tries="${PUSH_STATUS_TRIES:-6}"
  while :; do
    verdict=$(push_forge verdict --head "$head_sha" --branch "$base_ref") \
      || die "the checks of ${head_sha:0:10} cannot be read: ${verdict}"
    [[ "$verdict" == pending* && $((--tries)) -gt 0 ]] || break
    sleep "${PUSH_STATUS_PAUSE:-10}"
  done
  case "$verdict" in
    failure*)
      die "PR #${PR_NUMBER} is not merged: a required check failed on ${head_sha:0:10} (${verdict#failure: }): fix it, then /merge again." ;;
    pending*)
      push_forge queue --pr "$PR_NUMBER" --head "$head_sha" --text "⏳ merge-bot: pr-validate is still running on \`${head_sha:0:10}\`. This pull request is merged into \`${base_ref}\` when that run is green. A push after this comment is not merged: /merge again then." >/dev/null \
        || die "PR #${PR_NUMBER} could not be queued for a merge"
      ok "PR #${PR_NUMBER} queued: merged when pr-validate is green on ${head_sha:0:10}"
      exit 0 ;;
  esac

  for attempt in 1 2 3; do
    timeout 300 git fetch -q origin "$base_ref" "$head_ref"
    [[ "$(git rev-parse "origin/${head_ref}")" == "$head_sha" ]] \
      || die "the head of PR #${PR_NUMBER} moved since its checks were read: /merge again"
    git checkout -q -B "$head_ref" "origin/${head_ref}"
    validated_base=$(git merge-base "origin/${base_ref}" HEAD)
    if git merge-base --is-ancestor "origin/${base_ref}" HEAD; then
      rebased=false
      reason="it was up to date with ${base_ref}"
    else
      rebased=true
      info "Rebasing ${head_ref} onto origin/${base_ref} (re-signing every replayed commit)"
      if ! GIT_SEQUENCE_EDITOR=true git rebase -q --exec 'git commit -q --amend --no-edit -S' "origin/${base_ref}"; then
        git rebase --abort 2>/dev/null || true
        die "PR #${PR_NUMBER} conflicts with ${base_ref}: rebase it by hand, push, then /merge again"
      fi
      for sha in $(git rev-list "origin/${base_ref}..HEAD"); do
        git verify-commit "$sha" >/dev/null 2>&1 || die "commit ${sha} failed signature verification"
      done
      if ! reason=$(push_overlap "$validated_base" "origin/${base_ref}" "$head_sha"); then
        new_head=$(git rev-parse HEAD)
        timeout 300 git push -q --force-with-lease="${head_ref}:${head_sha}" origin "HEAD:refs/heads/${head_ref}" \
          || die "the rebased head could not be pushed to ${head_ref}: /merge again"
        push_forge queue --pr "$PR_NUMBER" --head "$new_head" --text "🔁 merge-bot: \`${base_ref}\` moved since pr-validate ran, and it may change what this pull request builds: ${reason}. Rebased onto \`${base_ref}\` and re-signed (\`${new_head:0:10}\`): pr-validate runs again, and the pull request is merged when it is green." >/dev/null \
          || die "PR #${PR_NUMBER} was rebased but could not be queued: /merge again when pr-validate is green"
        ok "PR #${PR_NUMBER} rebased and queued: ${reason}"
        exit 0
      fi
    fi
    new_head=$(git rev-parse HEAD)
    if timeout 300 git push -q origin "HEAD:refs/heads/${base_ref}"; then
      pushed=true
      break
    fi
    info "${base_ref} moved during the merge (attempt ${attempt}): trying again"
  done
  if [[ "$pushed" != "true" ]]; then
    die "PR #${PR_NUMBER} is not merged: ${base_ref} kept moving during the merge: /merge again"
  fi

  push_forge merged --pr "$PR_NUMBER" --commit "$new_head" --delete-branch "$head_ref" \
    || die "${new_head:0:10} is on ${base_ref}, but PR #${PR_NUMBER} could not be recorded as merged: close it by hand"
  if [[ "$rebased" == "true" ]]; then
    push_forge comment --done --pr "$PR_NUMBER" --text "✅ merge-bot: merged into \`${base_ref}\` as \`${new_head:0:10}\`, rebased onto \`${base_ref}\` and re-signed, without running pr-validate again (${reason}). The build of \`${base_ref}\` checks it." >/dev/null || true
  else
    push_forge comment --done --pr "$PR_NUMBER" --text "✅ merge-bot: merged into \`${base_ref}\` as \`${new_head:0:10}\`, the head pr-validate validated (${reason})." >/dev/null || true
  fi
  ok "PR #${PR_NUMBER} merged: ${new_head} pushed to ${base_ref}"
  exit 0
}
