#!/usr/bin/env bash

# Exact C# navigation from the terminal: csharp-ls (Roslyn) resolves a name to
# its declaration, references and implementations. Use it when rg cannot tell
# two same-named symbols apart; for plain text, rg is faster. Symbols that
# exist only in a compiled DLL (NuGet, framework) are decompiled and written
# under ~/.cache/csharp-ls-decompiled/.
#
#   ./command.h.cs.navigate.sh symbol  GameService
#   ./command.h.cs.navigate.sh callers GameService          declaration + refs
#   ./command.h.cs.navigate.sh def   <file> <line> <col>
#   ./command.h.cs.navigate.sh refs  <file> <line> <col>
#   ./command.h.cs.navigate.sh impl  <file> <line> <col>    interface -> impls
#
#   --sln <name|path>   solution to load. Bare names are looked up in the repo.
#   --list-sln          print the solutions that would be loaded and exit.
#
# Which repo is decided by command.h.context.txt next to the link that was run;
# `solutions` there names the solutions, and without it every .sln in the repo
# root is loaded in turn.
#
# One csharp-ls process per solution per question, ~11 s to load, no daemon left
# behind. The solution does NOT have to build: Roslyn reads the project files.
set -uo pipefail

tools_dir="$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=command.v.context.lib.sh
. "$tools_dir/command.v.context.lib.sh"
context_load "${BASH_SOURCE[0]}" || true
target_root="$(context_project_root)"
[ -n "$target_root" ] || { echo "cannot work out the project folder" >&2; exit 1; }

# Every solution in the repo root; nested solutions are only used when the root
# has none.
discover_solutions() {
    local found=()
    while IFS= read -r solution; do
        [ -n "$solution" ] && found+=("$solution")
    done < <(find "$target_root" -maxdepth 1 -name '*.sln' -type f | sort)
    if [ "${#found[@]}" -eq 0 ]; then
        while IFS= read -r solution; do
            [ -n "$solution" ] && found+=("$solution")
        done < <(find "$target_root" -mindepth 2 -name '*.sln' -type f \
            -not -path '*/bin/*' -not -path '*/obj/*' | sort)
    fi
    printf '%s\n' ${found[@]+"${found[@]}"}
}

# A bare name is resolved against the repo root first, then anywhere in the tree.
resolve_solution() {
    local wanted="$1"
    case "$wanted" in
        /*) printf '%s\n' "$wanted"; return 0 ;;
    esac
    case "$wanted" in
        *.sln) ;;
        *) wanted="$wanted.sln" ;;
    esac
    if [ -f "$target_root/$wanted" ]; then
        printf '%s\n' "$target_root/$wanted"
        return 0
    fi
    local hit
    hit="$(find "$target_root" -name "$wanted" -type f \
        -not -path '*/bin/*' -not -path '*/obj/*' | head -1)"
    [ -n "$hit" ] || return 1
    printf '%s\n' "$hit"
}

solutions=()
list_solutions_only=0
args=()
while [ $# -gt 0 ]; do
    case "$1" in
        --sln)
            [ $# -ge 2 ] || { echo "--sln needs a value" >&2; exit 1; }
            resolved="$(resolve_solution "$2")" || {
                echo "no such solution in $target_root: $2" >&2
                exit 1
            }
            solutions+=("$resolved")
            shift 2
            ;;
        --list-sln) list_solutions_only=1; shift ;;
        *) args+=("$1"); shift ;;
    esac
done

if [ "${#solutions[@]}" -eq 0 ]; then
    while IFS= read -r solution; do
        [ -n "$solution" ] && solutions+=("$solution")
    done < <(context_paths solutions "$target_root")
fi
if [ "${#solutions[@]}" -eq 0 ]; then
    while IFS= read -r solution; do
        [ -n "$solution" ] && solutions+=("$solution")
    done < <(discover_solutions)
fi

for solution in ${solutions[@]+"${solutions[@]}"}; do
    [ -f "$solution" ] || { echo "no such solution: $solution" >&2; exit 1; }
done

if [ "$list_solutions_only" = 1 ]; then
    echo "== repo"
    echo "   $target_root"
    context_describe
    printf '%s\n' ${solutions[@]+"${solutions[@]}"}
    exit 0
fi

[ "${#args[@]}" -ge 2 ] || {
    sed -n '3,23p' "$(readlink -f -- "${BASH_SOURCE[0]}")" | sed 's/^# \?//'
    echo
    echo "repo: $target_root"
    context_describe
    exit 1
}
[ "${#solutions[@]}" -gt 0 ] || { echo "no .sln found under $target_root" >&2; exit 1; }
command -v dotnet >/dev/null || { echo "dotnet is not on PATH" >&2; exit 1; }
[ -x "$HOME/.dotnet/tools/csharp-ls" ] || {
    echo "csharp-ls is not installed: dotnet tool install --global csharp-ls" >&2
    exit 1
}

# Several solutions of one repo usually share their projects, so the same
# declaration comes back more than once; the answers are printed per solution
# and --sln narrows it to one load when that matters.
overall_status=1
for solution in "${solutions[@]}"; do
    echo "== solution"
    echo "   $solution"
    if python3 "$tools_dir/command.v.cs.navigate.lsp.py" "$solution" "${args[@]}"; then
        overall_status=0
    fi
    [ "${#solutions[@]}" -gt 1 ] && echo
done
exit "$overall_status"
