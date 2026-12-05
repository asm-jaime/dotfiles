#!/usr/bin/env bash

show_only=0
keep_vimspector_config=0

# Ends debug-N tmux sessions this repo started, kills the debuggers and test
# runs they left behind, and removes the generated .vimspector.json.
# Sessions of other projects stay up.
#
#   ./command.h.vim.test.unit.debug.stop.sh
#   show_only=1 above, then run it             only list what is running
#
# keep_vimspector_config=1 leaves the generated .vimspector.json in place.

set -uo pipefail

script_path="$(readlink -f -- "${BASH_SOURCE[0]}")"
tools_dir="$(cd -- "$(dirname -- "$script_path")" && pwd)"
# shellcheck source=command.v.context.lib.sh
. "$tools_dir/command.v.context.lib.sh"
context_load "${BASH_SOURCE[0]}" || true
target_root="$(context_project_root)"
[ -n "$target_root" ] || { echo "cannot work out the project folder" >&2; exit 1; }
project_slug="$(basename -- "$target_root")"
generator_marker="command.v.vim.test.unit.debug.sh"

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

run_root="${XDG_RUNTIME_DIR:-/tmp}/$project_slug.debug"

# A debug-N session belongs here when this repo recorded it, or its pane is
# inside this repo. Other projects' debug-N sessions are left alone.
list_sessions() {
    local name pane_path
    while IFS=$'\t' read -r name pane_path; do
        [[ "$name" =~ ^debug-[0-9]+$ ]] || continue
        if [[ -f "$run_root/$name/test.name" ]] || [[ "$pane_path" == "$target_root" || "$pane_path" == "$target_root"/* ]]; then
            printf '%s\n' "$name"
        fi
    done < <(tmux list-panes -a -F $'#{session_name}	#{pane_current_path}' 2>/dev/null | sort -u)
}

stray_processes() {
    local process_id parent_id command_line
    while read -r process_id parent_id command_line; do
        [[ -z "$process_id" ]] && continue
        [[ "$command_line" == *"$target_root"* ]] || continue
        if [[ "$command_line" != *netcoredbg* && "$command_line" != *"/bin/Debug/"* ]]; then
            continue
        fi
        if (( parent_id <= 1 )); then
            printf '%s\n' "$process_id"
        fi
    done < <(ps -eo pid=,ppid=,args=)
}

kill_process() {
    local process_id="$1"
    [[ "$process_id" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$process_id" 2>/dev/null || return 1
    kill "$process_id" 2>/dev/null
    sleep 0.3
    kill -9 "$process_id" 2>/dev/null
    return 0
}

generated_configs() {
    local config
    while IFS= read -r config; do
        if grep -q "\"_generator\": \"$generator_marker\"" "$config"; then
            printf '%s\n' "$config"
        fi
    done < <(find "$target_root" -name '.vimspector.json' -type f \
        -not -path '*/bin/*' -not -path '*/obj/*' 2>/dev/null | sort)
}

restore_config() {
    local config="$1"
    rm -f -- "$config"
    printf 'Removed generated config %s\n' "$config"
    if [[ -f "$config.before-debug" ]]; then
        mv -- "$config.before-debug" "$config"
        printf 'Restored the previous config of %s\n' "$(dirname -- "$config")"
    fi
}

mapfile -t sessions < <(list_sessions)
mapfile -t strays < <(stray_processes)
mapfile -t configs < <(generated_configs)

if (( show_only == 1 )); then
    printf 'Repo: %s\n' "$target_root"
    context_describe
    printf 'Debug sessions:\n'
    if (( ${#sessions[@]} == 0 )); then
        printf '  none\n'
    else
        for session in "${sessions[@]}"; do
            printf '  %s  windows: %s\n' \
                "$session" \
                "$(tmux list-windows -t "$session" -F '#{window_name}' 2>/dev/null | tr '\n' ' ')"
            if [[ -f "$run_root/$session/test.name" ]]; then
                printf '      test %s\n' "$(<"$run_root/$session/test.name")"
            fi
        done
    fi
    printf 'Generated configs in %s:\n' "$target_root"
    if (( ${#configs[@]} == 0 )); then
        printf '  none\n'
    else
        printf '  %s\n' "${configs[@]}"
    fi
    printf 'Stray debuggers and test runs of %s:\n' "$target_root"
    if (( ${#strays[@]} == 0 )); then
        printf '  none\n'
    else
        printf '  %s\n' "${strays[@]}"
    fi
    printf '\nNothing was stopped. Set show_only=0 at the top of this script to clean up.\n'
    exit 0
fi

ended=0
processes_killed=0
configs_removed=0

for session in ${sessions[@]+"${sessions[@]}"}; do
    if tmux kill-session -t "=$session" 2>/dev/null; then
        printf 'Ended tmux session %s\n' "$session"
    fi
    rm -rf -- "$run_root/$session"
    (( ended += 1 ))
done

if (( keep_vimspector_config == 0 )); then
    for config in ${configs[@]+"${configs[@]}"}; do
        restore_config "$config"
        (( configs_removed += 1 ))
    done
fi

mapfile -t strays < <(stray_processes)
for stray_pid in ${strays[@]+"${strays[@]}"}; do
    if kill_process "$stray_pid"; then
        printf 'Killed stray process %s\n' "$stray_pid"
        (( processes_killed += 1 ))
    fi
done

if [[ -d "$run_root" ]]; then
    rmdir --ignore-fail-on-non-empty -- "$run_root" 2>/dev/null || true
fi

printf '\n'
if (( ended == 0 && processes_killed == 0 && configs_removed == 0 )); then
    printf 'Nothing to clean up.\n'
else
    printf 'Sessions ended: %s, processes killed: %s, generated configs removed: %s\n' \
        "$ended" "$processes_killed" "$configs_removed"
fi
