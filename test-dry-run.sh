#!/usr/bin/env bash
set -euo pipefail

case "$(basename "$0")" in
  codex)
    printf '%s\n' "$@" > "$CODEX_ARGS_FILE"
    output_file=""
    while (($#)); do
      if [[ "$1" == "-o" ]]; then
        output_file="$2"
        break
      fi
      shift
    done
    [[ -n "$output_file" ]]
    if [[ -n "${CODEX_PROMPT_FILE:-}" ]]; then
      cat > "$CODEX_PROMPT_FILE"
    else
      cat > /dev/null
    fi
    printf '%s\n' "Generated dry-run notes." > "$output_file"
    exit
    ;;
  pi)
    cat > /dev/null
    printf '%s\n' "$@" > "$PI_ARGS_FILE"
    printf '{"type":"message_end","message":{"role":"assistant","stopReason":"%s",' "$PI_STOP_REASON"
    printf '%s\n' '"content":[{"type":"thinking","thinking":"hidden"},{"type":"text","text":"Generated pi notes."}]}}'
    printf '%s\n' '{"type":"agent_settled","aborted":false}'
    # An extension that keeps pi alive after the run must not hold up a release.
    exec sleep 300
    ;;
  gh)
    : > "$GH_CALLED_FILE"
    exit 99
    ;;
  pre-receive)
    : > "$REMOTE_CALLED_FILE"
    cat > /dev/null
    exit
    ;;
esac

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
test_root=$(mktemp -d)
trap 'rm -rf "$test_root"' EXIT

consumer="$test_root/consumer"
origin="$test_root/origin.git"
mock_bin="$test_root/bin"
pi_bin="$test_root/pi-bin"
mkdir -p "$consumer/tools" "$mock_bin" "$pi_bin"

# release.sh prefers pi over the codex CLI most of this harness mocks, so an
# installed pi would send the prompts to a real model. Hide it by standing in
# for every PATH directory that holds pi with links to everything else in it.
clean_path=""
IFS=: read -ra path_dirs <<< "$PATH"
for path_dir in "${path_dirs[@]}"; do
  if [[ -x "$path_dir/pi" ]]; then
    stand_in=$(mktemp -d "$test_root/path.XXXXXX")
    ln -s "$(cd "$path_dir" && pwd)"/* "$stand_in/"
    rm "$stand_in/pi"
    path_dir="$stand_in"
  fi
  clean_path+="${clean_path:+:}$path_dir"
done
PATH="$clean_path"

git init --bare --quiet "$origin"
git -C "$consumer" init --quiet
git -C "$consumer" config user.name "Dry Run Test"
git -C "$consumer" config user.email "dry-run@example.com"
printf '%s\n' "initial" > "$consumer/change.txt"
git -C "$consumer" add change.txt
git -C "$consumer" commit --quiet -m "initial"
git -C "$consumer" tag -a v1.0.0 -m "Existing notes"
git -C "$consumer" remote add origin "$origin"
git -C "$consumer" push --quiet origin HEAD:main v1.0.0

ln -s "$repo_root" "$consumer/tools/release-me"
ln -s "$repo_root/test-dry-run.sh" "$mock_bin/codex"
ln -s "$repo_root/test-dry-run.sh" "$mock_bin/gh"
ln -s "$repo_root/test-dry-run.sh" "$pi_bin/pi"
ln -s "$repo_root/test-dry-run.sh" "$origin/hooks/pre-receive"

printf '%s\n' "unreleased" >> "$consumer/change.txt"
git -C "$consumer" add change.txt
git -C "$consumer" commit --quiet -m "unreleased change"

export GH_CALLED_FILE="$test_root/gh-called"
export REMOTE_CALLED_FILE="$test_root/remote-called"
export CODEX_ARGS_FILE="$test_root/codex-args"
export CODEX_PROMPT_FILE="$test_root/codex-prompt"
export PI_ARGS_FILE="$test_root/pi-args"
tag_before=$(git -C "$consumer" rev-parse refs/tags/v1.0.0)

bump_output=$(cd "$consumer" && PATH="$mock_bin:$PATH" \
  ./tools/release-me/release.sh --ai codex bump --dry-run patch)
[[ "$bump_output" == *"Generated dry-run notes."* ]]
[[ "$bump_output" == *"No local tag was created or pushed."* ]]
grep -Fx -- "-C" "$CODEX_ARGS_FILE" > /dev/null
grep -Fx -- "$consumer" "$CODEX_ARGS_FILE" > /dev/null
if grep -Eq '^(-m|--model|-c|--config)$' "$CODEX_ARGS_FILE"; then
  exit 1
fi
if git -C "$consumer" rev-parse --verify refs/tags/v1.0.1 > /dev/null 2>&1; then
  exit 1
fi

# With pi installed the notes come from its event stream, and an answer cut off
# at the model's output limit stops the release instead of being published.
pi_output=$(cd "$consumer" && PI_STOP_REASON=stop PATH="$pi_bin:$mock_bin:$PATH" \
  timeout 60 ./tools/release-me/release.sh --ai codex bump --dry-run patch)
[[ "$pi_output" == *"Generated pi notes."* ]]
[[ "$pi_output" != *"hidden"* ]]
grep -Fx -- "gpt-5.6-sol" "$PI_ARGS_FILE" > /dev/null
if cut_output=$(cd "$consumer" && PI_STOP_REASON=length PATH="$pi_bin:$mock_bin:$PATH" \
  timeout 60 ./tools/release-me/release.sh --ai codex bump --dry-run patch 2>&1); then
  exit 1
fi
[[ "$cut_output" == *"pi did not finish its answer: length"* ]]

override_output=$(cd "$consumer" && PATH="$mock_bin:$PATH" \
  ./tools/release-me/release.sh --ai codex bump --dry-run --version v1.2.3)
[[ "$override_output" == *"New version:     v1.2.3 (override)"* ]]
if git -C "$consumer" rev-parse --verify refs/tags/v1.2.3 > /dev/null 2>&1; then
  exit 1
fi

retag_output=$(cd "$consumer" && PATH="$mock_bin:$PATH" \
  ./tools/release-me/release.sh --ai codex retag --dry-run)
[[ "$retag_output" == *"Generated dry-run notes."* ]]
[[ "$retag_output" == *"No GitHub release or local or remote tag was changed."* ]]
[[ "$(git -C "$consumer" rev-parse refs/tags/v1.0.0)" == "$tag_before" ]]
[[ ! -e "$GH_CALLED_FILE" ]]
[[ ! -e "$REMOTE_CALLED_FILE" ]]

# An unpushed HEAD goes up with the tag, and a rejected branch push stops the
# release without leaving a tag behind.
branch=$(git -C "$consumer" branch --show-current)
diverged=$(git -C "$consumer" commit-tree -m "diverged" 'HEAD^{tree}')
git -C "$consumer" push --quiet origin "+$diverged:refs/heads/$branch"
if printf '\n' | (cd "$consumer" && PATH="$mock_bin:$PATH" \
  ./tools/release-me/release.sh --ai codex bump patch > /dev/null 2>&1); then
  exit 1
fi
if git -C "$consumer" rev-parse --verify refs/tags/v1.0.1 > /dev/null 2>&1; then
  exit 1
fi
git -C "$consumer" push --quiet origin "+v1.0.0^{commit}:refs/heads/$branch"

printf '\n' | (cd "$consumer" && PATH="$mock_bin:$PATH" \
  ./tools/release-me/release.sh --ai codex bump patch > /dev/null)
[[ "$(git -C "$consumer" rev-parse HEAD)" == "$(git --git-dir="$origin" rev-parse "refs/heads/$branch")" ]]
[[ "$(git -C "$consumer" rev-parse 'v1.0.1^{commit}')" == "$(git --git-dir="$origin" rev-parse 'v1.0.1^{commit}')" ]]

mkdir -p "$consumer/packages/demo"
printf '%s\n' '{"name":"demo","version":"1.2.0"}' > "$consumer/packages/demo/package.json"
printf '%s\n' 'module.exports = "initial";' > "$consumer/packages/demo/index.js"
printf '%s\n' "sibling" > "$consumer/sibling.txt"
cat > "$consumer/.release-me.json" << EOF
{
  "type": "npm",
  "branch": "$branch",
  "packages": {
    "demo": "packages/demo/package.json"
  }
}
EOF
git -C "$consumer" add .release-me.json packages sibling.txt tools/release-me
git -C "$consumer" commit --quiet -m "add npm release package"
git -C "$consumer" tag -a demo-v1.2.0 -m "Demo 1.2.0"
git -C "$consumer" push --quiet origin "HEAD:$branch" demo-v1.2.0

printf '%s\n' "sibling-only" >> "$consumer/sibling.txt"
git -C "$consumer" add sibling.txt
git -C "$consumer" commit --quiet -m "change sibling only"
printf '%s\n' 'module.exports = "changed";' > "$consumer/packages/demo/index.js"
git -C "$consumer" add packages/demo/index.js
git -C "$consumer" commit --quiet -m "improve demo package"
rm -f "$REMOTE_CALLED_FILE" "$CODEX_PROMPT_FILE"

npm_dry_output=$(cd "$consumer" && PATH="$mock_bin:$PATH" \
  ./tools/release-me/release.sh --ai codex bump --dry-run patch demo)
[[ "$npm_dry_output" == *"New version:     demo-v1.2.1"* ]]
[[ "$npm_dry_output" == *"No package version, commit, or tag was changed."* ]]
[[ "$(node -p "require('$consumer/packages/demo/package.json').version")" == "1.2.0" ]]
[[ ! -e "$REMOTE_CALLED_FILE" ]]
grep -F "packages/demo/index.js" "$CODEX_PROMPT_FILE" > /dev/null
if grep -F "sibling.txt" "$CODEX_PROMPT_FILE" > /dev/null; then
  exit 1
fi

latest_output=$(cd "$consumer" && ./tools/release-me/release.sh latest demo)
[[ "$latest_output" == "demo-v1.2.0 (1.2.0)" ]]
if (cd "$consumer" && ./tools/release-me/release.sh latest unknown > /dev/null 2>&1); then
  exit 1
fi
if (cd "$consumer" && ./tools/release-me/release.sh retag demo > /dev/null 2>&1); then
  exit 1
fi

printf '\n' | (cd "$consumer" && PATH="$mock_bin:$PATH" \
  ./tools/release-me/release.sh --ai codex bump patch demo > /dev/null)
[[ "$(node -p "require('$consumer/packages/demo/package.json').version")" == "1.2.1" ]]
[[ "$(git -C "$consumer" log -1 --pretty=%s)" == "chore: release demo v1.2.1" ]]
[[ "$(git -C "$consumer" rev-parse HEAD)" == "$(git --git-dir="$origin" rev-parse "refs/heads/$branch")" ]]
[[ "$(git -C "$consumer" rev-parse 'demo-v1.2.1^{commit}')" == "$(git --git-dir="$origin" rev-parse 'demo-v1.2.1^{commit}')" ]]
[[ "$(git -C "$consumer" cat-file -t demo-v1.2.1)" == "tag" ]]
[[ -e "$REMOTE_CALLED_FILE" ]]
[[ ! -e "$GH_CALLED_FILE" ]]

# Interrupted-release recovery: a manifest bumped past the latest tag with
# no tag of its own must downrev and rerelease instead of hard-failing.
node -e "const f='$consumer/packages/demo/package.json',j=require(f);j.version='1.2.2';require('fs').writeFileSync(f,JSON.stringify(j,null,2)+'\n')"
git -C "$consumer" add packages/demo/package.json

# The recovery notice goes to stderr.
recover_dry=$(cd "$consumer" && PATH="$mock_bin:$PATH" \
  ./tools/release-me/release.sh --ai codex bump --dry-run patch demo 2>&1)
[[ "$recover_dry" == *"recovering the interrupted release from baseline demo-v1.2.1"* ]]
[[ "$recover_dry" == *"New version:     demo-v1.2.2"* ]]
[[ "$(node -p "require('$consumer/packages/demo/package.json').version")" == "1.2.2" ]]

printf '\n' | (cd "$consumer" && PATH="$mock_bin:$PATH" \
  ./tools/release-me/release.sh --ai codex bump patch demo > /dev/null)
[[ "$(node -p "require('$consumer/packages/demo/package.json').version")" == "1.2.2" ]]
[[ "$(git -C "$consumer" log -1 --pretty=%s)" == "chore: release demo v1.2.2" ]]
[[ "$(git -C "$consumer" rev-parse 'demo-v1.2.2^{commit}')" == "$(git --git-dir="$origin" rev-parse 'demo-v1.2.2^{commit}')" ]]

# Committed-ahead leftover: the stray version is already in HEAD, so the
# recovered release tags HEAD without an empty release commit.
node -e "const f='$consumer/packages/demo/package.json',j=require(f);j.version='1.2.3';require('fs').writeFileSync(f,JSON.stringify(j,null,2)+'\n')"
git -C "$consumer" add packages/demo/package.json
git -C "$consumer" commit --quiet -m "stray version bump"

recover_real=$(printf '\n' | (cd "$consumer" && PATH="$mock_bin:$PATH" \
  ./tools/release-me/release.sh --ai codex bump patch demo))
[[ "$recover_real" == *"tagging HEAD without a new release commit"* ]]
[[ "$(git -C "$consumer" log -1 --pretty=%s)" == "stray version bump" ]]
[[ "$(git -C "$consumer" cat-file -t demo-v1.2.3)" == "tag" ]]
[[ "$(git -C "$consumer" rev-parse 'demo-v1.2.3^{commit}')" == "$(git --git-dir="$origin" rev-parse 'demo-v1.2.3^{commit}')" ]]

# A manifest BEHIND the latest tag is not an interrupted release and must
# keep the hard mismatch error.
node -e "const f='$consumer/packages/demo/package.json',j=require(f);j.version='1.2.2';require('fs').writeFileSync(f,JSON.stringify(j,null,2)+'\n')"
git -C "$consumer" add packages/demo/package.json
git -C "$consumer" commit --quiet -m "downgrade manifest"
if behind_output=$(cd "$consumer" && PATH="$mock_bin:$PATH" \
  ./tools/release-me/release.sh --ai codex bump --dry-run patch demo 2>&1); then
  exit 1
else
  [[ "$behind_output" == *"does not match latest tag demo-v1.2.3"* ]]
fi

echo "dry-run and npm release checks passed"
