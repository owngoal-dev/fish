#!/usr/bin/env bash
# Validate patch-set invariants that guard against upstream drift and iOS
# bootstrap regressions (especially rootless /var/jb POSIX shell and PATH).

set -Eeuo pipefail

repository_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
patch_dir="$repository_root/patches"

shopt -s nullglob
patches=("$patch_dir"/*.patch)
shopt -u nullglob

((${#patches[@]} > 0)) || {
    echo "error: patches/ holds no .patch files" >&2
    exit 66
}

# 1. No patch may edit top-of-file Rust `use` import blocks.
#    Fails closed: awk exits non-zero both on violation and on awk error.
for patch in "${patches[@]}"; do
    if ! awk '
        /^diff --git / {
            in_rs = ($0 ~ /\.rs$/)
            near_top = 0
            next
        }
        in_rs && /^@@ / {
            line = $2
            sub(/^-/, "", line)
            sub(/,.*/, "", line)
            near_top = (line + 0 <= 80)
            next
        }
        in_rs && near_top && /^[+-](pub(\([^)]*\))? )?use / {
            print FILENAME ":" NR ": " $0 > "/dev/stderr"
            found = 1
        }
        END { exit found ? 1 : 0 }
    ' "$patch"; then
        echo "error: $(basename "$patch") edits top-of-file Rust imports; keep iOS imports scoped inside functions" >&2
        exit 65
    fi
done

# 2. The patch set must keep iOS bootstrap POSIX shell and fallback PATH hooks
#    in sync across embedded fish scripts and Rust runtime paths.
require_patch_literal() {
    local target_file="$1"
    local needle="$2"
    local description="$3"
    if ! TARGET_FILE="$target_file" NEEDLE="$needle" awk '
        FNR == 1 { in_target = 0 }
        /^\+\+\+ / {
            in_target = ($0 == "+++ b/" ENVIRON["TARGET_FILE"])
            next
        }
        in_target && /^\+/ && $0 !~ /^\+\+\+/ && index($0, ENVIRON["NEEDLE"]) > 0 {
            matched = 1
            exit 0
        }
        END { exit matched ? 0 : 1 }
    ' "${patches[@]}"; then
        echo "error: patches/ missing $description in $target_file" >&2
        exit 65
    fi
}

require_patch_literal \
    "share/functions/__fish_posix_shell.fish" \
    "__fish_bin_dir" \
    "iOS bootstrap derivation in __fish_posix_shell"
require_patch_literal \
    "src/fork_exec/mod.rs" \
    'env!("PREFIX")' \
    "iOS bootstrap PREFIX derivation in PATH_BSHELL"
require_patch_literal \
    "src/env/environment.rs" \
    'strip_suffix("/usr")' \
    "iOS bootstrap PREFIX directories in FALLBACK_PATH"
require_patch_literal \
    "src/fork_exec/spawn.rs" \
    "Errno::EPERM | Errno::ENOENT" \
    "RootHide ENOENT shebang fallback in PosixSpawner::spawn"
require_patch_literal \
    "src/exec.rs" \
    "Errno::EPERM | Errno::ENOENT" \
    "RootHide ENOENT shebang fallback in signal_safe_launch_process"
