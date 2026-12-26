#!/usr/bin/env bash
#
# Rebase patches/ onto a new upstream commit when `make source` stops applying.
#
#   scripts/rebase-patches.sh <sha>          # check out <sha> into build/rebase,
#                                            # apply patches/ with fuzz as one
#                                            # commit per patch, list rejects
#   scripts/rebase-patches.sh <sha> --write  # rewrite patches/ from the commit
#                                            # stack in build/rebase, then prove
#                                            # they apply cleanly
#
# Loop: run once; if a patch rejects, fix its *.rej by hand inside build/rebase,
# delete the .rej files, commit that patch (`git add -A && git commit -m <name>`),
# and apply any remaining patches; then rerun with --write. Then move the pin
# (scripts/follow-upstream.sh or `make bump-upstream REF=<sha>` +
# scripts/apply-version.sh), `make check`, `make debs`.
#
# Each patch is recorded as its own commit on top of <sha> so patches that touch
# the same upstream file (e.g. src/exec.rs, src/fork_exec/spawn.rs) stay split
# cleanly when rewritten.

set -Eeuo pipefail

ref="${1:-}"
mode="${2:-apply}"
[[ "$ref" =~ ^[0-9a-f]{40}$ ]] || {
    echo "usage: $0 <full-sha> [--write]" >&2
    exit 64
}
case "$mode" in
apply | --write) ;;
*)
    echo "usage: $0 <full-sha> [--write]" >&2
    exit 64
    ;;
esac

repository_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=../configuration/upstream.env
source "$repository_root/configuration/upstream.env"
: "${UPSTREAM_REPO:?}"

work_dir="$repository_root/build/rebase"
# Context lines patch(1) may ignore per hunk; follow-upstream.sh lowers it.
fuzz="${FUZZ:-3}"
[[ "$fuzz" =~ ^[0-3]$ ]] || { echo "error: FUZZ must be 0-3" >&2; exit 64; }
patches=("$repository_root"/patches/*.patch)
[[ -f "${patches[0]}" ]] || { echo "no patches/ to rebase" >&2; exit 65; }

if [[ "$mode" == "apply" ]]; then
    if [[ ! -d "$work_dir/.git" ]]; then
        mkdir -p "$work_dir"
        git -C "$work_dir" init --quiet
        git -C "$work_dir" remote add origin "$UPSTREAM_REPO"
    fi
    git -C "$work_dir" remote set-url origin "$UPSTREAM_REPO"
    git -C "$work_dir" cat-file -e "$ref^{commit}" 2>/dev/null ||
        git -C "$work_dir" fetch --quiet --depth 1 --force origin "$ref"
    git -C "$work_dir" checkout --quiet --force --detach "$ref"
    git -C "$work_dir" reset --quiet --hard "$ref"
    git -C "$work_dir" clean -qfdx
    echo "checked out $ref into build/rebase"

    for patch_file in "${patches[@]}"; do
        name="$(basename "$patch_file")"
        if output="$(patch --batch -N -d "$work_dir" -p1 -F"$fuzz" --no-backup-if-mismatch -i "$patch_file" </dev/null 2>&1)"; then
            git -C "$work_dir" add -A
            git -C "$work_dir" \
                -c user.name=rebase \
                -c user.email=rebase@local \
                -c commit.gpgsign=false \
                commit --quiet -m "$name"
            if grep -qE 'offset|fuzz' <<<"$output"; then
                echo "$name: applied with offsets"
            else
                echo "$name: clean"
            fi
        else
            echo "$name: REJECTS"
            grep -iE 'hunk|saving rejects|failed' <<<"$output" | sed 's/^/    /' || true
            echo
            echo "stopped at $name; fix these by hand in build/rebase, delete the .rej files,"
            echo "commit with \`git -C build/rebase add -A && git -C build/rebase commit -m $name\`,"
            echo "apply any remaining patches as individual commits, then rerun with --write:"
            find "$work_dir" -name '*.rej' -not -path '*/.git/*' | sed "s|^$work_dir/|    |"
            exit 65
        fi
    done

    echo
    echo "every patch applied; review build/rebase, then rerun with --write"
    exit 0
fi

# --write
git -C "$work_dir" merge-base --is-ancestor "$ref" HEAD 2>/dev/null || {
    echo "error: build/rebase is not based on $ref; run without --write first" >&2
    exit 65
}
if find "$work_dir" -name '*.rej' -not -path '*/.git/*' | grep -q .; then
    echo "error: unresolved *.rej files remain in build/rebase" >&2
    exit 65
fi
if [[ -n "$(git -C "$work_dir" status --porcelain)" ]]; then
    echo "error: uncommitted changes remain in build/rebase; commit each patch before --write" >&2
    exit 65
fi

commits=()
while IFS= read -r commit; do
    [[ -n "$commit" ]] && commits+=("$commit")
done < <(git -C "$work_dir" rev-list --reverse "$ref..HEAD")

if (( ${#commits[@]} != ${#patches[@]} )); then
    echo "error: build/rebase has ${#commits[@]} commit(s) above $ref, expected ${#patches[@]}" >&2
    exit 65
fi

for i in "${!patches[@]}"; do
    patch_file="${patches[$i]}"
    expected_name="$(basename "$patch_file")"
    commit="${commits[$i]}"
    commit_name="$(git -C "$work_dir" show -s --format=%s "$commit")"
    if [[ "$commit_name" != "$expected_name" ]]; then
        echo "error: commit $((i + 1)) is '$commit_name', expected '$expected_name'" >&2
        exit 65
    fi
    git -C "$work_dir" diff "$commit~1" "$commit" | grep -v '^index ' >"$patch_file" || true
    if [[ ! -s "$patch_file" ]]; then
        echo "error: $expected_name came out empty; its changes are gone from build/rebase" >&2
        exit 65
    fi
    echo "rewrote $expected_name ($(grep -c '^diff --git' "$patch_file") file(s))"
done

git -C "$work_dir" reset --quiet --hard "$ref"
git -C "$work_dir" clean -qfdx
for patch_file in "${patches[@]}"; do
    git -C "$work_dir" apply --whitespace=nowarn "$patch_file" || {
        echo "error: rewritten $(basename "$patch_file") does not apply cleanly" >&2
        exit 65
    }
done
echo "patches/ rebased onto $ref and verified; now move the pin and run make check"
