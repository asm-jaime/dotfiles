#!/usr/bin/env bash

# Debugs one NUnit unit test of this repo: finds the [Test] method, builds its
# project, writes a .vimspector.json that launches that test alone under
# NetCoreDbg, and opens Vim on it in a detached tmux session.
# End it with ./command.h.vim.test.unit.debug.stop.sh. --help has the details.
#
#   ./command.h.vim.test.unit.debug.sh                the test from the context
#   ./command.h.vim.test.unit.debug.sh MyTestMethod   one run, any test project
#
# Which repo is decided by command.h.context.txt next to the link that was run.
# `test_unit_name` there is the test used when none is passed, `test_projects`
# names the test projects; without it they are found by reading the .csproj
# files of the repo.
#
# The test projects here run on Microsoft.Testing.Platform (OutputType Exe plus
# EnableNUnitRunner), so the test assembly is its own runner: the debugger
# launches it directly with --filter. There is no vstest test host to attach to.

set -uo pipefail

script_path="$(readlink -f -- "${BASH_SOURCE[0]}")"
script_name="$(basename -- "$script_path")"
tools_dir="$(cd -- "$(dirname -- "$script_path")" && pwd)"
# shellcheck source=command.v.context.lib.sh
. "$tools_dir/command.v.context.lib.sh"
context_load "${BASH_SOURCE[0]}" || true
target_root="$(context_project_root)"
[ -n "$target_root" ] || { echo "cannot work out the project folder" >&2; exit 1; }
project_slug="$(basename -- "$target_root")"
test_unit_name="$(context_value test_unit_name "")"

pause_before_exit() {
    local command_status=$?
    trap - EXIT
    if [[ "${DEBUG_NO_PAUSE:-0}" != 1 && -t 0 ]]; then
        printf '\nCommand finished with exit code %s. Press Enter to close...' "$command_status"
        IFS= read -r _ || true
        printf '\n'
    fi
    exit "$command_status"
}
trap pause_before_exit EXIT

usage() {
    printf 'Usage: %s [<test method name>] [options]\n' "$script_name"
    printf '\nNormally the test name is set once in the context file:\n'
    printf '  test_unit_name = ...   in %s\n' "${context_file:-command.h.context.txt}"
    printf 'A name on the command line wins over it.\n'
    printf 'The name is looked up across every test project of this repo.\n'
    printf '\nStarts a detached tmux debug session for one NUnit unit test:\n'
    printf '  1. finds the [Test] method in the test projects of this repo\n'
    printf '  2. builds its project\n'
    printf '  3. writes %s/.vimspector.json launching that test assembly with --filter\n' "$target_root"
    printf '  4. opens Vim on the test method in tmux and presses F2 for you\n'
    printf '\nThe session is left detached. Join it with:\n'
    printf '  tmux attach-session -t debug-N\n'
    printf '\nOptions:\n'
    printf '      --list                 List every [Test] method name and exit.\n'
    printf '      --list-projects        List the test projects that were found and exit.\n'
    printf '      --no-build             Skip the build step.\n'
    printf '      --no-f2                Open Vim on the test, but do not press F2.\n'
    printf '      --attach               Attach this terminal to the session instead of leaving it detached.\n'
    printf '      --session <name>       Session name. Default: first free debug-N.\n'
}

# test_unit_name in the context file is the default: set it there to debug the
# same test again without typing it. A command line argument wins over it.
test_name="$test_unit_name"
test_name_from_argument=0
list_only=0
list_projects_only=0
no_build=0
press_f2=1
attach_here=0
session_name=""

while (( $# > 0 )); do
    case "$1" in
        -h|--help)       usage; exit 0 ;;
        --list)          list_only=1; shift ;;
        --list-projects) list_projects_only=1; shift ;;
        --no-build)      no_build=1; shift ;;
        --no-f2)         press_f2=0; shift ;;
        --attach)        attach_here=1; shift ;;
        --session)
            (( $# >= 2 )) || { printf 'Option %s requires a value.\n' "$1" >&2; exit 1; }
            session_name="$2"; shift 2 ;;
        --session=*)     session_name="${1#*=}"; shift ;;
        -*)
            printf 'Unknown option: %s\n' "$1" >&2
            usage >&2
            exit 1 ;;
        *)
            if (( test_name_from_argument == 0 )); then
                test_name="$1"
                test_name_from_argument=1
            else
                printf 'Only one test name is accepted, got also: %s\n' "$1" >&2
                exit 1
            fi
            shift ;;
    esac
done

# A test project is one that references the test SDK or says so itself; the
# folder name is only the fallback, so a renamed project is still found.
find_test_projects() {
    local project_path
    while IFS= read -r project_path; do
        if grep -qE '<IsTestProject>[Tt]rue|Microsoft\.NET\.Test\.Sdk|EnableNUnitRunner' "$project_path"; then
            printf '%s\n' "$project_path"
        elif [[ "$(basename -- "$project_path")" == *[Tt]est*.csproj ]]; then
            printf '%s\n' "$project_path"
        fi
    done < <(find "$target_root" -name '*.csproj' -type f \
        -not -path '*/bin/*' -not -path '*/obj/*' -not -path '*/a.tools/*' | sort)
}

mapfile -t test_projects < <(context_paths test_projects "$target_root")
if (( ${#test_projects[@]} == 0 )); then
    mapfile -t test_projects < <(find_test_projects)
fi

for project_path in ${test_projects[@]+"${test_projects[@]}"}; do
    if [[ ! -f "$project_path" ]]; then
        printf 'Test project listed in %s does not exist: %s\n' "$context_file" "$project_path" >&2
        exit 1
    fi
done

if (( ${#test_projects[@]} == 0 )); then
    printf 'No test project found under %s.\n' "$target_root" >&2
    exit 1
fi

test_names=()
test_directories=()
for project_path in "${test_projects[@]}"; do
    test_names+=("$(basename -- "${project_path%.csproj}")")
    test_directories+=("$(dirname -- "$project_path")")
done

if (( list_projects_only == 1 )); then
    printf 'repo %s\n' "$target_root"
    context_describe
    printf '%s\n' "${test_projects[@]}"
    exit 0
fi

if (( list_only == 0 )) && [[ -z "$test_name" ]]; then
    printf 'No test name. Set test_unit_name in %s, or pass one.\n\n' \
        "${context_file:-command.h.context.txt}" >&2
    usage >&2
    exit 1
fi

for required_tool in tmux vim python3 dotnet; do
    if ! command -v "$required_tool" >/dev/null 2>&1; then
        printf 'Required tool not found in PATH: %s\n' "$required_tool" >&2
        exit 1
    fi
done

netcoredbg_bin="${NETCOREDBG:-$HOME/.local/bin/netcoredbg}"
if [[ ! -x "$netcoredbg_bin" ]]; then
    printf 'NetCoreDbg not found: %s\n' "$netcoredbg_bin" >&2
    printf 'See /home/jaime/dotfiles/docs/VIM_TERMINAL_DEBUGGING.txt\n' >&2
    exit 1
fi

# Prints one "project directory<TAB>file<TAB>line<TAB>test name" row per [Test] method.
# With a name it prints only the exact matches, or a "no match" report on stderr.
find_tests() {
    local wanted_name="$1"
    shift
    python3 - "$wanted_name" "$@" <<'PY'
import difflib
import re
import sys
from pathlib import Path

wanted = sys.argv[1]
directories = [Path(argument) for argument in sys.argv[2:]]

attribute = re.compile(r'^\s*\[\s*(Test|TestCase|TestCaseSource|Theory)\b')
method = re.compile(
    r'^\s*(?:(?:public|private|protected|internal|static|async|virtual|override|sealed|new|partial)\s+)*'
    r'[\w<>\[\],\.\?\s]+?\s+(?P<name>\w+)\s*\('
)
closing = re.compile(r'^\s*\]')

found = []

for directory in directories:
    for path in sorted(directory.rglob("*.cs")):
        parts = set(path.parts)
        if "bin" in parts or "obj" in parts:
            continue
        try:
            lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        pending = False
        for index, line in enumerate(lines):
            if attribute.match(line):
                pending = True
                continue
            if not pending:
                continue
            stripped = line.strip()
            if not stripped or stripped.startswith("//") or stripped.startswith("["):
                continue
            if closing.match(line):
                continue
            match = method.match(line)
            if match:
                found.append((directory, path, index + 1, match.group("name")))
            pending = False

if not wanted:
    for directory, path, line_number, name in found:
        print(f"{directory}\t{path}\t{line_number}\t{name}")
    sys.exit(0)

exact = [row for row in found if row[3] == wanted]
if exact:
    for directory, path, line_number, name in exact:
        print(f"{directory}\t{path}\t{line_number}\t{name}")
    sys.exit(0)

names = sorted({row[3] for row in found})
print(f'Unit test not found: {wanted}', file=sys.stderr)
insensitive = [name for name in names if name.lower() == wanted.lower()]
similar = difflib.get_close_matches(wanted, names, n=8, cutoff=0.6)
substring = [name for name in names if wanted.lower() in name.lower()][:8]
suggestions = list(dict.fromkeys(insensitive + similar + substring))
if suggestions:
    print('\nDid you mean:', file=sys.stderr)
    for name in suggestions:
        print(f'  {name}', file=sys.stderr)
else:
    print(f'\nNo similar name among {len(names)} [Test] methods of this repo.', file=sys.stderr)
    print('Use --list to print them all.', file=sys.stderr)
sys.exit(1)
PY
}

if (( list_only == 1 )); then
    find_tests "" "${test_directories[@]}" | awk -F'\t' '{ print $4 }' | sort -u
    exit 0
fi

matches_file="$(mktemp)"
if ! find_tests "$test_name" "${test_directories[@]}" > "$matches_file"; then
    rm -f -- "$matches_file"
    exit 1
fi
mapfile -t matches < "$matches_file"
rm -f -- "$matches_file"

if (( ${#matches[@]} == 0 )); then
    printf 'Unit test not found: %s\n' "$test_name" >&2
    exit 1
fi

if (( ${#matches[@]} > 1 )); then
    printf 'Test name "%s" is ambiguous, %s matches:\n' "$test_name" "${#matches[@]}" >&2
    for match in "${matches[@]}"; do
        IFS=$'\t' read -r match_directory match_file match_line _ <<<"$match"
        printf '  %s:%s\n' "$match_file" "$match_line" >&2
    done
    printf '\nRename one of them, or debug it by opening the file in Vim and pressing F2.\n' >&2
    exit 1
fi

IFS=$'\t' read -r test_directory test_file test_line _ <<<"${matches[0]}"

project_path=""
project_name=""
for project_index in "${!test_directories[@]}"; do
    if [[ "${test_directories[$project_index]}" == "$test_directory" ]]; then
        project_path="${test_projects[$project_index]}"
        project_name="${test_names[$project_index]}"
        break
    fi
done

if [[ -z "$project_path" ]]; then
    printf 'Could not map %s back to a test project.\n' "$test_file" >&2
    exit 1
fi

printf 'Test     : %s\n' "$test_name"
printf 'Project  : %s\n' "$project_name"
printf 'Source   : %s:%s\n' "$test_file" "$test_line"

if (( no_build == 0 )); then
    printf '\n=== Building %s ===\n' "$project_name"
    if ! dotnet build "$project_path" --configuration Debug; then
        printf 'Build failed: %s\n' "$project_name" >&2
        exit 1
    fi
fi

# A project that once targeted another framework leaves that output behind, so
# the framework is read from the .csproj; only when it does not say does the
# glob decide, and then the newest build wins.
target_framework="$(sed -n \
    -e 's/.*<TargetFramework>\([^<]*\)<\/TargetFramework>.*/\1/p' \
    -e 's/.*<TargetFrameworks>\([^<;]*\).*/\1/p' "$project_path" | head -1)"

test_assembly=""
if [[ -n "$target_framework" && -f "$test_directory/bin/Debug/$target_framework/$project_name.dll" ]]; then
    test_assembly="$test_directory/bin/Debug/$target_framework/$project_name.dll"
else
    shopt -s nullglob
    assembly_candidates=("$test_directory"/bin/Debug/*/"$project_name.dll")
    shopt -u nullglob
    for assembly_candidate in ${assembly_candidates[@]+"${assembly_candidates[@]}"}; do
        if [[ -z "$test_assembly" || "$assembly_candidate" -nt "$test_assembly" ]]; then
            test_assembly="$assembly_candidate"
        fi
    done
fi

if [[ -z "$test_assembly" ]]; then
    printf 'Test assembly not found: %s\n' \
        "$test_directory/bin/Debug/${target_framework:-<framework>}/$project_name.dll" >&2
    printf 'Build the project first, or drop --no-build.\n' >&2
    exit 1
fi

if [[ -z "$session_name" ]]; then
    session_number=1
    while tmux has-session -t "=debug-$session_number" 2>/dev/null; do
        (( session_number += 1 ))
    done
    session_name="debug-$session_number"
elif tmux has-session -t "=$session_name" 2>/dev/null; then
    printf 'tmux session already exists: %s\n' "$session_name" >&2
    exit 1
fi

run_directory="${XDG_RUNTIME_DIR:-/tmp}/$project_slug.debug/$session_name"
mkdir -p -- "$run_directory"

# Vimspector reads the .vimspector.json nearest above the file being edited, so
# it has to sit in the repo root: ${workspaceRoot} then resolves to this repo.
vimspector_file="$target_root/.vimspector.json"
vimspector_backup=""
if [[ -f "$vimspector_file" ]] && ! grep -q "\"_generator\": \"$script_name\"" "$vimspector_file"; then
    vimspector_backup="$vimspector_file.before-debug"
    cp -- "$vimspector_file" "$vimspector_backup"
    printf 'Existing .vimspector.json saved as %s\n' "$(basename -- "$vimspector_backup")"
fi

printf '%s\n' "$vimspector_file" > "$run_directory/vimspector.path"
printf '%s\n' "$test_name" > "$run_directory/test.name"

python3 - "$vimspector_file" "$target_root" "$test_assembly" "$test_name" "$project_name" "$script_name" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
workspace_root = Path(sys.argv[2])
test_assembly = Path(sys.argv[3])
test_name, project_name, generator = sys.argv[4], sys.argv[5], sys.argv[6]

relative_assembly = test_assembly.relative_to(workspace_root).as_posix()

document = {
    "_generator": generator,
    "_comment": (
        f"Generated for {project_name}.{test_name}. "
        "The test assembly is its own Microsoft.Testing.Platform runner, so the "
        "debugger launches it with --filter instead of attaching to a test host. "
        "${TestFilter} is filled in by the F2 mapping; F5 asks for it. "
        "Regenerated on every run of the debug script."
    ),
    "configurations": {
        f"Debug {project_name} test": {
            "adapter": "netcoredbg",
            "filetypes": ["cs"],
            "breakpoints": {
                "exception": {
                    "user-unhandled": "N",
                    "all": "N"
                }
            },
            "configuration": {
                "request": "launch",
                "program": "${workspaceRoot}/" + relative_assembly,
                "args": ["--filter", "${TestFilter}"],
                "cwd": "${workspaceRoot}",
                "stopAtEntry": False
            }
        }
    }
}

path.write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")
PY

printf 'Assembly : %s\n' "$test_assembly"
printf 'Vimspector config: %s\n' "$vimspector_file"

# Quitting Vim tears the session down, so nothing is left running in the
# background once the debugger window is closed.
vim_command="vim +$test_line -- $(printf '%q' "$test_file"); \
tmux kill-session -t $(printf '%q' "$session_name")"

tmux new-session -d -s "$session_name" -n vim -c "$target_root" \
    "bash -lc $(printf '%q' "$vim_command")" || {
    printf 'tmux refused to start the session: %s\n' "$session_name" >&2
    exit 1
}

tmux set-option -t "$session_name" status on
tmux set-option -t "$session_name" status-position bottom
tmux set-option -t "$session_name" status-style 'fg=colour252,bg=colour234'
tmux set-option -t "$session_name" status-left '#[bold,fg=colour81][#{session_name}]#[default] '
tmux set-option -t "$session_name" status-left-length 32
tmux set-option -t "$session_name" status-right ''
tmux set-option -t "$session_name" status-right-length 0
tmux set-option -t "$session_name" window-status-format '#I:#W'
tmux set-option -t "$session_name" window-status-current-format '#[bold]#I:#W*'
tmux set-option -t "$session_name" set-titles on
tmux set-option -t "$session_name" set-titles-string '[#S] #W'
tmux set-option -t "$session_name" remain-on-exit off

vim_ready=0
for _ in $(seq 1 40); do
    if tmux capture-pane -p -t "$session_name:vim" 2>/dev/null \
        | grep -q "$(basename -- "$test_file")\|$test_name"; then
        vim_ready=1
        break
    fi
    sleep 0.5
done

if (( vim_ready == 0 )); then
    printf 'Vim did not look ready within 20s; F2 not sent automatically.\n' >&2
    press_f2=0
fi

# F2 is the mapping that reads the [Test] method under the cursor, breakpoints
# its first line and launches it with TestFilter=Name=<test>.
if (( press_f2 == 1 )); then
    sleep 2
    tmux send-keys -t "$session_name:vim" F2
    printf 'F2 sent to Vim (NetCoreDbg launches %s with --filter Name=%s).\n' \
        "$(basename -- "$test_assembly")" "$test_name"
fi

printf '\n=== Debug session ready ===\n'
printf 'tmux session : %s\n' "$session_name"
printf '  window 0   : vim      (%s at line %s)\n' "$(basename -- "$test_file")" "$test_line"
printf 'Join it with : tmux attach-session -t %s\n' "$session_name"
if [[ -n "$vimspector_backup" ]]; then
    printf 'Old config   : %s\n' "$vimspector_backup"
fi
printf '\nKeys: F5 continue, F8 step over, F7 step into, F12 step out, F9 breakpoint, F3 stop.\n'
printf '\nLeaving and ending:\n'
printf '  Ctrl+B then D          detach, everything keeps running\n'
printf '  :qa inside Vim         ends the debugger, the test run and the whole session\n'
printf '  ./command.h.vim.test.unit.debug.stop.sh   ends every debug-N and restores the config\n'

if (( attach_here == 1 )); then
    if [[ -n "${TMUX:-}" ]]; then
        tmux switch-client -t "=$session_name"
    else
        DEBUG_NO_PAUSE=1 tmux attach-session -t "=$session_name"
    fi
fi
