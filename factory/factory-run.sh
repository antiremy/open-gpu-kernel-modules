#!/bin/bash
# Runs hourly in the p2p-factory container as user "factory".
# 1. Ports the P2P commits onto a new NVIDIA release when the GitHub job hit a conflict.
# 2. Stages PRs labeled needs-gpu-test for the host's nightly GPU test.
# 3. Posts GPU test results back to the PR.
# 4. Merges PRs whose modules passed the GPU test and makes the new release the default branch.
set -euo pipefail

REPO=antiremy/open-gpu-kernel-modules
NVIDIA_REPO=https://github.com/NVIDIA/open-gpu-kernel-modules.git
SRC=$HOME/ogkm
WORKTREES=$HOME/worktrees
STAGE=/srv/p2p-stage
LOGDIR=$HOME/logs
STRATA_URL=http://192.168.2.144:8080/v1
PI_MODEL=strata/qwen3.8-flash-next-unsloth-ud-q6_k_xl
TESTED=$LOGDIR/tested-modules
# --rehearse VERSION: run the port for VERSION with no GitHub writes.
REHEARSE=""
[ "${1:-}" = "--rehearse" ] && REHEARSE=${2:?usage: --rehearse VERSION}
export GH_REPO=$REPO

log() { echo "[$(date '+%F %T')] $*"; }

sync_repo() {
    # Token comes from the environment at push time; it is never written to disk.
    git config --global credential.https://github.com.helper \
        '!f() { [ -n "$GH_TOKEN" ] && echo username=x-access-token && echo "password=$GH_TOKEN"; }; f'
    [ -d "$SRC/.git" ] || git clone -q "https://github.com/$REPO.git" "$SRC"
    git -C "$SRC" remote set-url origin "https://github.com/$REPO.git"
    git -C "$SRC" fetch -q --prune origin
    git -C "$SRC" fetch -q --no-tags --force "$NVIDIA_REPO" "+refs/tags/*:refs/tags/*"
}

default_branch() {
    gh repo view "$REPO" --json defaultBranchRef -q .defaultBranchRef.name
}

build_and_check() {
    local dir=$1 version=$2 run lib skip
    make -C "$dir" modules -j"$(nproc)" > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; return 1; }
    run="$HOME/cache/NVIDIA-Linux-x86_64-$version.run"
    lib="libcuda.so.$version"
    mkdir -p "$HOME/cache"
    if [ ! -f "$run" ]; then
        curl -fsSL -o "$run.part" "https://download.nvidia.com/XFree86/Linux-x86_64/$version/$(basename "$run")"
        mv "$run.part" "$run"
    fi
    skip=$(head -n 20 "$run" | sed -n 's/^skip=//p')
    tail -n +"$skip" "$run" | zstd -dc | tar -xf - -C "$HOME/cache" "$lib"
    python3 -I "$dir/patch-libcuda-p2p.py" --check "$HOME/cache/$lib"
}

strata_up() {
    curl -fsS -m 10 "$STRATA_URL/models" > /dev/null
}

# Strata (local) does the work through Pi.
pi_run() {
    local dir=$1 prompt=$2
    (cd "$dir" && env -u GH_TOKEN timeout 3h pi -p --no-session \
        --model "$PI_MODEL" --thinking high \
        --tools read,bash,edit,write,grep,find,ls \
        --no-extensions --no-skills --no-mcp --no-prompt-templates \
        "$prompt")
}

pi_resolve() {
    local dir=$1 base=$2 new=$3
    pi_run "$dir" "$(cat <<EOF
You are in a git worktree of a fork of NVIDIA's open-gpu-kernel-modules that carries P2P patches.
A cherry-pick of the P2P commits ($base..origin default branch) onto NVIDIA's new release tag $new
stopped on a conflict. Finish the cherry-pick:

1. Run 'git status' and 'git diff' to see the conflict.
2. Study what NVIDIA changed with 'git diff $base $new -- <file>' and what the P2P commit
   intends with 'git show <commit>'. Resolve so NVIDIA's new code is kept and the P2P commit's
   intent is re-applied faithfully. Do not drop P2P behavior and do not revert NVIDIA changes.
3. 'git add' the files and 'GIT_EDITOR=true git cherry-pick --continue'. Repeat for any further
   conflicts until the cherry-pick is complete.
4. Run 'make modules -j$(nproc)' and fix any build error your resolution caused, amending the
   commit that introduced it.
5. Do not push, do not touch remotes, do not rewrite commits that were already applied cleanly.

When done, print a short summary: each conflict, what NVIDIA changed, and how you resolved it.
EOF
)"
}

pi_fix() {
    local dir=$1 base=$2 new=$3 feedback=$4
    pi_run "$dir" "$(cat <<EOF
You are in a git worktree where the P2P commits from $base were ported onto NVIDIA's $new tag.
A reviewer rejected the port. Fix every point below by editing files and folding each fix into the
P2P commit it belongs to (git commit --fixup=<sha>, then
GIT_SEQUENCE_EDITOR=true git rebase -i --autosquash $new). Keep the same number of commits.
Run 'make modules -j$(nproc)' at the end. Do not push or touch remotes.

Reviewer feedback:
$feedback

When done, print a short summary of what you changed.
EOF
)"
}

# Claude only reads: one short review of the finished port.
claude_review() {
    local dir=$1 base=$2 new=$3 patches=$4
    (cd "$dir" && env -u GH_TOKEN claude -p "$(cat <<EOF
Review a port of P2P patches onto NVIDIA's open-gpu-kernel-modules tag $new. Read-only.
- Original patches: $base..$patches (run 'git log --oneline $base..$patches').
- Ported commits: $new..HEAD.
- Compare each original commit with its port, and check NVIDIA's own changes with
  'git diff $base $new -- <file>' for the files that differ.
Look only for real problems: dropped or changed P2P behavior, reverted NVIDIA changes, wrong
conflict resolution, or code that would misbehave. The build and libcuda checks already passed.
Be brief. End with exactly one line: 'VERDICT: APPROVE' or 'VERDICT: REJECT', and if rejecting,
list each problem with file:line above that line.
EOF
)" --max-turns 25 --model sonnet \
        --allowedTools "Read,Glob,Grep,Bash(git log:*),Bash(git show:*),Bash(git diff:*),Bash(git range-diff:*)")
}

# Prints why a port is not ready, or nothing if it passes every hard check.
port_problems() {
    local dir=$1 base=$2 new=$3 patches=$4
    if [ -f "$(git -C "$dir" rev-parse --git-path CHERRY_PICK_HEAD)" ] \
        || [ -f "$(git -C "$dir" rev-parse --git-path rebase-merge)/done" ] \
        || [ -n "$(git -C "$dir" diff --name-only --diff-filter=U)" ] \
        || ! git -C "$dir" diff --quiet HEAD; then
        echo "The cherry-pick onto $new is unfinished or has uncommitted changes."
        return
    fi
    if [ "$(git -C "$dir" rev-list --count "$new..HEAD")" != "$(git -C "$SRC" rev-list --count "$base..$patches")" ]; then
        echo "The port has a different number of commits than $base..$patches."
        return
    fi
    if git -C "$dir" grep -qE '^(<<<<<<<|>>>>>>>) ' HEAD; then
        echo "Conflict markers are left in the tree."
        return
    fi
    if ! build_and_check "$dir" "$new" > "$LOGDIR/check-$new.log" 2>&1; then
        echo "The build or libcuda check failed:"
        echo '```'
        tail -40 "$LOGDIR/check-$new.log"
        echo '```'
    fi
}

# Called from "port_release || ...", so set -e is off in here: check every step.
block_issue() {
    if [ -n "$REHEARSE" ]; then
        log "rehearsal would block the issue: $2"
        return 1
    fi
    gh issue comment "$1" --body "$2

p2p-factory labeled this factory-blocked and will not retry. Remove the label to retry."
    gh issue edit "$1" --add-label factory-blocked
    return 1
}

port_release() {
    local issue title new base patches dir summary review problems branch round
    if [ -n "$REHEARSE" ]; then
        issue=none
        title="Driver $REHEARSE: rehearsal"
    else
        issue=$(gh issue list --state open --search 'in:title "automatic P2P update failed" -label:factory-blocked' \
            --json number,title -q '.[0] // empty | "\(.number) \(.title)"') || return 1
        [ -n "$issue" ] || { log "no failed-update issue"; return 0; }
        title=${issue#* }
        issue=${issue%% *}
    fi
    new=$(sed -n 's/^Driver \([0-9.]*\): .*/\1/p' <<< "$title")
    [ -n "$new" ] || { log "cannot parse version from '$title'"; return 0; }
    branch="$new-p2p-auto"
    [ -n "$REHEARSE" ] && branch="$new-p2p-rehearsal"
    if [ -z "$REHEARSE" ] && git -C "$SRC" ls-remote --exit-code --heads origin "$branch" > /dev/null; then
        log "$branch already exists; nothing to port"
        if [ -n "$(gh pr list --head "$branch" --state all --json number -q '.[].number')" ]; then
            gh issue close "$issue" --comment "A PR for $new exists now."
        fi
        return 0
    fi

    # Pi can run for up to 3h on Strata, and the 3am GPU test stops Strata.
    if [ -z "$REHEARSE" ] && [ "$(date +%-H)" -lt 5 ]; then
        log "not starting a port between 00:00 and 05:00"
        return 0
    fi
    strata_up || { log "Strata is not reachable; will retry"; return 0; }

    patches=$(git -C "$SRC" rev-parse "origin/$(default_branch)") || return 1
    base=$(git -C "$SRC" describe --tags --abbrev=0 --exclude '*-*' "$patches") || return 1
    dir="$WORKTREES/$new"
    log "porting $base..$patches onto $new in $dir"
    rm -rf "$dir"; git -C "$SRC" worktree prune
    git -C "$SRC" worktree add -q -B "$branch" "$dir" "$new" || return 1
    git -C "$dir" config user.name "p2p-factory"
    git -C "$dir" config user.email "antiremy@users.noreply.github.com"

    summary="Applied cleanly."
    review="Not needed: no conflicts."
    if ! git -C "$dir" cherry-pick "$base..$patches" > "$LOGDIR/cherry-pick-$new.log" 2>&1; then
        log "conflict; Pi (Strata) resolves, Claude reviews"
        summary=$(pi_resolve "$dir" "$base" "$new" 2>&1 | tee "$LOGDIR/pi-$new.log" | tail -60)
        for round in 1 2; do
            problems=$(port_problems "$dir" "$base" "$new" "$patches")
            if [ -z "$problems" ]; then
                review=$(claude_review "$dir" "$base" "$new" "$patches" 2>&1 | tee "$LOGDIR/review-$new-$round.log" | tail -40)
                [ "$(grep -o 'VERDICT: [A-Z]*' <<< "$review" | tail -1)" = "VERDICT: APPROVE" ] && break
                problems="$review"
            fi
            if [ "$round" = 2 ]; then
                block_issue "$issue" "p2p-factory could not port $new after a review round. Logs are in the factory container under $LOGDIR.

$problems"
                return 1
            fi
            log "round $round rejected; Pi fixes"
            pi_fix "$dir" "$base" "$new" "$problems" > "$LOGDIR/pi-fix-$new.log" 2>&1
        done
    else
        problems=$(port_problems "$dir" "$base" "$new" "$patches")
        if [ -n "$problems" ]; then
            block_issue "$issue" "p2p-factory: the clean cherry-pick onto $new failed a check.

$problems"
            return 1
        fi
    fi

    if [ -n "$REHEARSE" ]; then
        log "rehearsal passed every check. Pi summary:"
        echo "$summary"
        log "Claude review:"
        echo "$review"
        return 0
    fi
    git -C "$dir" push -q --atomic origin "$new^{commit}:refs/heads/$new-p2p" "$branch" || return 1
    gh pr create --base "$new-p2p" --head "$branch" --label needs-gpu-test \
        --title "P2P patches for $new" --body "$(cat <<EOF
\`$new-p2p\` is NVIDIA's $new tag. This adds the P2P commits from $base, ported by p2p-factory on ai-pve.
It builds against the host kernel and the libcuda patch found every signature.
The nightly GPU test on ai-pve will post its result here.

### Conflict resolution (Pi on Strata)
$summary

### Review (Claude)
$review

If the GPU test passes, p2p-factory updates the version in README.md and patch-libcuda-p2p.py,
merges with "Rebase and merge", makes \`$new-p2p\` the default branch and deletes \`$branch\`.
Add the \`hold\` label to review the conflict resolution first.

Closes #$issue
EOF
)" || return 1
    gh issue close "$issue" --comment "p2p-factory opened a PR for $new."
}

# Same key means the same modules and libcuda patch, so the same GPU test result.
test_key() {
    git -C "$SRC" rev-parse "$1:kernel-open" "$1:patch-libcuda-p2p.py" | sha1sum | cut -c1-40
}

stage_test() {
    local pr head sha version dir key prior verdict tested label
    if [ -f "$STAGE/REQUEST" ]; then
        if [ -z "$(find "$STAGE/REQUEST" -mmin +2880)" ]; then
            log "test already staged for $(cat "$STAGE/VERSION")"
            return 0
        fi
        log "staged test is over 48h old with no result; re-staging"
        rm -f "$STAGE"/*
    fi
    # Only PRs from this repo opened by the owner: the host loads these modules as root.
    pr=$(gh pr list --state open --label needs-gpu-test \
        --json number,headRefName,headRefOid,author,isCrossRepository \
        -q '[.[] | select(.author.login == "antiremy" and .isCrossRepository == false)]
            | sort_by(.number) | .[0] // empty | "\(.number) \(.headRefName) \(.headRefOid)"') || return 1
    [ -n "$pr" ] || { log "no PR needs a GPU test"; return 0; }
    read -r pr head sha <<< "$pr"
    version=${head%-p2p-auto}
    [[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || { log "PR #$pr head '$head' is not a release branch"; return 0; }
    # Only the modules and the libcuda patch decide the result, so reuse a result for the same ones.
    key=$(test_key "$sha") || return 1
    prior=$(awk -v k="$key" '$1 == k { v = $2; s = $3 } END { if (v) print v, s }' "$TESTED" 2>/dev/null)
    if [ -n "$prior" ]; then
        read -r verdict tested <<< "$prior"
        log "PR #$pr @ $sha has the same modules as $tested ($verdict); not re-testing"
        label=gpu-failed; [ "$verdict" = PASS ] && label=gpu-passed
        gh pr comment "$pr" --body "No GPU test needed for \`$sha\`: \`kernel-open/\` and \`patch-libcuda-p2p.py\` are the same as in \`$tested\`, which got **$verdict**." \
            || log "could not comment on PR #$pr"
        gh pr edit "$pr" --remove-label needs-gpu-test --add-label "$label" || log "could not relabel PR #$pr"
        return 0
    fi

    dir="$WORKTREES/test-$version"
    rm -rf "$dir"; git -C "$SRC" worktree prune
    git -C "$SRC" worktree add -q --detach "$dir" "$sha" || return 1
    log "building PR #$pr ($version @ $sha) for the GPU test"
    make -C "$dir" modules -j"$(nproc)" > "$LOGDIR/test-build-$version.log" 2>&1 || {
        gh pr comment "$pr" --body "p2p-factory could not build $sha against the ai-pve kernel; GPU test skipped."
        gh pr edit "$pr" --remove-label needs-gpu-test --add-label gpu-failed
        return 1
    }
    rm -f "$STAGE"/*
    cp "$dir"/kernel-open/nvidia.ko "$dir"/kernel-open/nvidia-uvm.ko "$dir/patch-libcuda-p2p.py" "$STAGE/" || return 1
    echo "$version" > "$STAGE/VERSION"
    echo "$sha" > "$STAGE/SHA"
    echo "$pr" > "$STAGE/PR"
    touch "$STAGE/REQUEST"
    gh pr comment "$pr" --body "p2p-factory staged $sha for the next nightly GPU test on ai-pve."
}

post_result() {
    local pr sha verdict result
    [ -f "$STAGE/RESULT" ] || return 0
    pr=$(cat "$STAGE/PR")
    sha=$(cat "$STAGE/SHA")
    verdict=$(sed -n 's/^VERDICT=//p' "$STAGE/RESULT")
    mkdir -p "$LOGDIR/results"
    result="$LOGDIR/results/$pr-$sha-$(date +%Y%m%d-%H%M%S).txt"
    mv "$STAGE/RESULT" "$result"
    rm -f "$STAGE"/*
    case "$verdict" in
        PASS|FAIL) echo "$(test_key "$sha") $verdict $sha" >> "$TESTED" || log "could not record $sha" ;;
    esac
    gh pr comment "$pr" --body "### GPU test on ai-pve: $verdict
Tested \`$sha\`.
\`\`\`
$(sed '1,/^---$/d' "$result" | tail -60)
\`\`\`" || log "could not comment on PR #$pr"
    case "$verdict" in
        PASS) gh pr edit "$pr" --remove-label needs-gpu-test --add-label gpu-passed ;;
        FAIL) gh pr edit "$pr" --remove-label needs-gpu-test --add-label gpu-failed ;;
        *) log "$verdict: leaving needs-gpu-test so it is retried" ;;
    esac || log "could not relabel PR #$pr"
    log "posted $verdict for PR #$pr"
}

version_newer() {
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]
}

# Replaces the old version with the new one in our docs. NVIDIA's half of the README already has it.
# The GPU test does not cover hugetlb, so that line keeps the version it was checked on.
bump_version() {
    local dir=$1 old=$2 new=$3 re end
    re=${old//./\\.}
    end=$(grep -n '^# NVIDIA Linux Open GPU Kernel Module Source' "$dir/README.md" | cut -d: -f1)
    [ -n "$end" ] || return 1
    sed -i "1,${end}{/hugetlb/!s/$re/$new/g}" "$dir/README.md"
    sed -i "s/$re/$new/g" "$dir/patch-libcuda-p2p.py"
}

merge_failed() {
    gh pr comment "$1" --body "p2p-factory could not merge this PR: $2

Remove the merge-failed label to retry." || log "could not comment on PR #$1"
    gh pr edit "$1" --add-label merge-failed || log "could not label PR #$1"
    return 1
}

# Prints the commit whose modules were tested: the head, or its parent if the head is our version bump.
tested_commit() {
    local sha=$1 version=$2
    if [ "$(git -C "$SRC" log -1 --format=%s "$sha")" = "Update README and libcuda patch for $version" ] \
        && [ -z "$(git -C "$SRC" diff --name-only "$sha~1" "$sha" | grep -vxE 'README\.md|patch-libcuda-p2p\.py')" ]; then
        echo "$sha~1"
        return
    fi
    echo "$sha"
}

# Add the "hold" label to a PR to stop this.
merge_ready() {
    local pr head base sha version key verdict current old dir bumped _
    pr=$(gh pr list --state open --label gpu-passed \
        --json number,headRefName,baseRefName,headRefOid,author,isCrossRepository,labels \
        -q '[.[] | select(.author.login == "antiremy" and .isCrossRepository == false)
            | select([.labels[].name] | index("hold") or index("merge-failed") | not)]
            | sort_by(.number) | .[0] // empty | "\(.number) \(.headRefName) \(.baseRefName) \(.headRefOid)"') || return 1
    [ -n "$pr" ] || { log "no PR ready to merge"; return 0; }
    read -r pr head base sha <<< "$pr"
    version=${head%-p2p-auto}
    [[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] && [ "$base" = "$version-p2p" ] \
        || { merge_failed "$pr" "\`$head\` into \`$base\` is not a release PR."; return 1; }
    git -C "$SRC" fetch -q origin "$sha" || return 1

    # The label can be stale if commits were pushed after the test, so check the modules themselves.
    key=$(test_key "$(tested_commit "$sha" "$version")") || return 1
    verdict=$(awk -v k="$key" '$1 == k { v = $2 } END { print v }' "$TESTED" 2>/dev/null)
    if [ "$verdict" != PASS ]; then
        log "PR #$pr @ $sha has no GPU PASS for its modules; asking for a test"
        gh pr edit "$pr" --remove-label gpu-passed --add-label needs-gpu-test || log "could not relabel PR #$pr"
        return 0
    fi

    current=$(default_branch) || return 1
    old=${current%-p2p}
    [[ "$current" =~ ^[0-9.]+-p2p$ ]] \
        || { merge_failed "$pr" "the default branch \`$current\` is not a release branch."; return 1; }
    version_newer "$version" "$old" \
        || { merge_failed "$pr" "$version is not newer than the default branch \`$current\`."; return 1; }

    dir="$WORKTREES/merge-$version"
    rm -rf "$dir"; git -C "$SRC" worktree prune
    git -C "$SRC" worktree add -q --detach "$dir" "$sha" || return 1
    git -C "$dir" config user.name "p2p-factory"
    git -C "$dir" config user.email "antiremy@users.noreply.github.com"
    if [ "$(tested_commit "$sha" "$version")" = "$sha" ]; then
        grep -q "${old//./\\.}" "$dir/patch-libcuda-p2p.py" \
            || { merge_failed "$pr" "patch-libcuda-p2p.py does not mention $old, so the version update would miss."; return 1; }
        bump_version "$dir" "$old" "$version" \
            || { merge_failed "$pr" "could not find the README section to update."; return 1; }
        git -C "$dir" commit -qam "Update README and libcuda patch for $version" || return 1
        git -C "$dir" push -q --force-with-lease="$head:$sha" origin "HEAD:refs/heads/$head" \
            || { merge_failed "$pr" "pushing the version update failed."; return 1; }
    fi
    bumped=$(git -C "$dir" rev-parse HEAD)
    rm -rf "$dir"; git -C "$SRC" worktree prune

    log "merging PR #$pr ($version @ $bumped)"
    # GitHub takes a moment to see a new push and work out if the PR can merge.
    for _ in 1 2 3 4 5 6; do
        gh pr merge "$pr" --rebase --match-head-commit "$bumped" && break
        [ "$(gh pr view "$pr" --json state -q .state)" = MERGED ] && break
        sleep 20
        false
    done || { merge_failed "$pr" "\`gh pr merge --rebase\` failed."; return 1; }
    gh pr comment "$pr" --body "p2p-factory merged this after the GPU test passed." \
        || log "could not comment on PR #$pr"
}

# Makes the newest merged release the default branch and deletes its -p2p-auto branch.
# Runs every hour, so a failure here is retried.
finish_merge() {
    local latest version current
    latest=$(gh pr list --state merged --label gpu-passed --json headRefName,baseRefName \
        -q '[.[] | select(.headRefName | endswith("-p2p-auto")) | select(.baseRefName == (.headRefName | rtrimstr("-auto")))]
            | map(.baseRefName | rtrimstr("-p2p")) | sort_by(split(".") | map(tonumber)) | .[-1] // empty') || return 1
    [ -n "$latest" ] || return 0
    current=$(default_branch) || return 1
    version_newer "$latest" "${current%-p2p}" || return 0
    log "making $latest-p2p the default branch"
    gh repo edit "$REPO" --default-branch "$latest-p2p" || return 1
    if git -C "$SRC" ls-remote --exit-code --heads origin "$latest-p2p-auto" > /dev/null; then
        gh api -X DELETE "repos/$REPO/git/refs/heads/$latest-p2p-auto" > /dev/null || log "could not delete $latest-p2p-auto"
    fi
}

main() {
    mkdir -p "$WORKTREES" "$LOGDIR"
    exec 9>"$HOME/.factory.lock"
    flock -n 9 || { log "already running"; exit 0; }
    [ -n "${GH_TOKEN:-}" ] || { log "GH_TOKEN not set"; exit 1; }
    sync_repo
    if [ -n "$REHEARSE" ]; then
        port_release
        return
    fi
    post_result || log "posting result failed"
    merge_ready || log "merge failed"
    finish_merge || log "setting the default branch failed"
    port_release || log "port failed"
    stage_test || log "staging failed"
}

main "$@"
