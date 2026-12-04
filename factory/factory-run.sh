#!/bin/bash
# Runs hourly in the p2p-factory container as user "factory".
# 1. Ports the P2P commits onto a new NVIDIA release when the GitHub job hit a conflict.
# 2. Stages PRs labeled needs-gpu-test for the host's nightly GPU test.
# 3. Posts GPU test results back to the PR.
set -euo pipefail

REPO=antiremy/open-gpu-kernel-modules
NVIDIA_REPO=https://github.com/NVIDIA/open-gpu-kernel-modules.git
SRC=$HOME/ogkm
WORKTREES=$HOME/worktrees
STAGE=/srv/p2p-stage
LOGDIR=$HOME/logs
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

claude_resolve() {
    local dir=$1 base=$2 new=$3
    local prompt
    prompt=$(cat <<EOF
You are in a git worktree of a fork of NVIDIA's open-gpu-kernel-modules that carries P2P patches.
A cherry-pick of the P2P commits ($base..origin default branch) onto NVIDIA's new release tag $new
stopped on a conflict. Finish the cherry-pick:

1. Run 'git status' and 'git diff' to see the conflict.
2. Study what NVIDIA changed with 'git diff $base $new -- <file>' and what the P2P commit
   intends with 'git show <commit>'. Resolve so NVIDIA's new code is kept and the P2P commit's
   intent is re-applied faithfully. Do not drop P2P behavior and do not revert NVIDIA changes.
3. 'git add' the files and 'GIT_EDITOR=true git cherry-pick --continue'. Repeat for any further
   conflicts until the cherry-pick is complete.
4. Run 'make modules -j$(nproc)' and fix any build error your resolution caused.
5. Do not push, do not touch remotes, do not rewrite commits that were already applied cleanly.

When done, print a short summary: each conflict, what NVIDIA changed, and how you resolved it.
EOF
)
    (cd "$dir" && env -u GH_TOKEN claude -p "$prompt" \
        --max-turns 120 \
        --allowedTools "Read,Edit,Write,Glob,Grep,Bash(git:*),Bash(make:*),Bash(grep:*),Bash(sed -n:*),Bash(diff:*),Bash(nproc)" \
        --disallowedTools "Bash(git push:*),Bash(git remote:*)")
}

# Called from "port_release || ...", so set -e is off in here: check every step.
block_issue() {
    gh issue comment "$1" --body "$2

p2p-factory labeled this factory-blocked and will not retry. Remove the label to retry."
    gh issue edit "$1" --add-label factory-blocked
    return 1
}

port_release() {
    local issue title new base patches dir summary branch
    issue=$(gh issue list --state open --search 'in:title "automatic P2P update failed" -label:factory-blocked' \
        --json number,title -q '.[0] // empty | "\(.number) \(.title)"') || return 1
    [ -n "$issue" ] || { log "no failed-update issue"; return 0; }
    title=${issue#* }
    issue=${issue%% *}
    new=$(sed -n 's/^Driver \([0-9.]*\): .*/\1/p' <<< "$title")
    [ -n "$new" ] || { log "cannot parse version from '$title'"; return 0; }
    branch="$new-p2p-auto"
    if git -C "$SRC" ls-remote --exit-code --heads origin "$branch" > /dev/null; then
        log "$branch already exists; nothing to port"
        if [ -n "$(gh pr list --head "$branch" --state all --json number -q '.[].number')" ]; then
            gh issue close "$issue" --comment "A PR for $new exists now."
        fi
        return 0
    fi

    patches=$(git -C "$SRC" rev-parse "origin/$(default_branch)") || return 1
    base=$(git -C "$SRC" describe --tags --abbrev=0 --exclude '*-*' "$patches") || return 1
    dir="$WORKTREES/$new"
    log "porting $base..$patches onto $new in $dir"
    rm -rf "$dir"; git -C "$SRC" worktree prune
    git -C "$SRC" worktree add -q -B "$branch" "$dir" "$new" || return 1
    git -C "$dir" config user.name "p2p-factory"
    git -C "$dir" config user.email "antiremy@users.noreply.github.com"

    summary="Applied cleanly."
    if ! git -C "$dir" cherry-pick "$base..$patches" > "$LOGDIR/cherry-pick-$new.log" 2>&1; then
        log "conflict; asking Claude to resolve"
        summary=$(claude_resolve "$dir" "$base" "$new" 2>&1 | tee "$LOGDIR/claude-$new.log" | tail -60)
    fi

    if [ -f "$(git -C "$dir" rev-parse --git-path CHERRY_PICK_HEAD)" ] \
        || [ -n "$(git -C "$dir" diff --name-only --diff-filter=U)" ] \
        || ! git -C "$dir" diff --quiet HEAD; then
        block_issue "$issue" "p2p-factory could not finish the cherry-pick onto $new. Log is in the factory container at $LOGDIR/claude-$new.log."
        return 1
    fi
    if [ "$(git -C "$dir" rev-list --count "$new..HEAD")" != "$(git -C "$SRC" rev-list --count "$base..$patches")" ]; then
        block_issue "$issue" "p2p-factory's port of $new has a different number of commits than $base..$patches; not pushing."
        return 1
    fi
    if git -C "$dir" grep -qE '^(<<<<<<<|>>>>>>>) ' HEAD; then
        block_issue "$issue" "p2p-factory left conflict markers in $new; not pushing."
        return 1
    fi
    if ! build_and_check "$dir" "$new" > "$LOGDIR/check-$new.log" 2>&1; then
        block_issue "$issue" "p2p-factory resolved $new but the build or libcuda check failed:
\`\`\`
$(tail -40 "$LOGDIR/check-$new.log")
\`\`\`"
        return 1
    fi

    git -C "$dir" push -q --atomic origin "$new^{commit}:refs/heads/$new-p2p" "$branch" || return 1
    gh pr create --base "$new-p2p" --head "$branch" --label needs-gpu-test \
        --title "P2P patches for $new" --body "$(cat <<EOF
\`$new-p2p\` is NVIDIA's $new tag. This adds the P2P commits from $base, ported by p2p-factory on ai-pve.
It builds against the host kernel and the libcuda patch found every signature.
The nightly GPU test on ai-pve will post its result here.

### Conflict resolution
$summary

Before merging:
- [ ] GPU test passed
- [ ] Review the conflict resolution above
- [ ] Update the version in README.md and patch-libcuda-p2p.py

After merging with "Rebase and merge", make \`$new-p2p\` the default branch and delete \`$branch\`.

Closes #$issue
EOF
)" || return 1
    gh issue close "$issue" --comment "p2p-factory opened a PR for $new."
}

stage_test() {
    local pr head sha version dir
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
    # GitHub's label filter can lag behind a relabel, so never re-test a finished commit.
    if compgen -G "$LOGDIR/results/$pr-$sha-*" > /dev/null \
        && ! grep -qx 'VERDICT=SKIP' "$(ls -t "$LOGDIR/results/$pr-$sha-"* | head -1)"; then
        log "PR #$pr @ $sha already has a result"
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

main() {
    mkdir -p "$WORKTREES" "$LOGDIR"
    exec 9>"$HOME/.factory.lock"
    flock -n 9 || { log "already running"; exit 0; }
    [ -n "${GH_TOKEN:-}" ] || { log "GH_TOKEN not set"; exit 1; }
    sync_repo
    post_result || log "posting result failed"
    port_release || log "port failed"
    stage_test || log "staging failed"
}

main "$@"
