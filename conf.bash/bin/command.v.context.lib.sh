# Per project settings for the command.h.* scripts. Sourced, never run.
#
# The scripts live once in this folder; every project holds a symlink to them
# and a command.h.context.txt next to that link. The link is what says which
# project the script is working on, so it is read unresolved: readlink -f on it
# would lead back here instead of to the project.
#
# command.h.context.txt is "key = value", one per line, # starts a comment.
# Every key is optional; an empty value means "work it out from the folder".
#
#   project_root    = .                  folder to work on, relative to the file
#   solutions       =                    .sln list for command.h.cs.navigate.sh
#   test_projects   =                    .csproj list for the debug script
#   test_unit_name  =                    test the debug script opens by default
#   state_scan_root = .                  subtree for command.h.state.scan.sh
#
# Paths are relative to project_root, several of them separated by spaces.

context_file=""
context_directory=""

# The folder holding the link that was run, then the working folder and its
# parents: clicking the link and running it from inside the project both work.
context_load() {
    local invoked_path="$1"
    local candidate_directory
    local search_directory

    context_file=""
    context_directory=""

    candidate_directory="$(cd -- "$(dirname -- "$invoked_path")" 2>/dev/null && pwd)"
    if [ -n "$candidate_directory" ] && [ -f "$candidate_directory/command.h.context.txt" ]; then
        context_file="$candidate_directory/command.h.context.txt"
        context_directory="$candidate_directory"
        return 0
    fi

    search_directory="$(pwd -P)"
    while [ -n "$search_directory" ] && [ "$search_directory" != "/" ]; do
        if [ -f "$search_directory/command.h.context.txt" ]; then
            context_file="$search_directory/command.h.context.txt"
            context_directory="$search_directory"
            return 0
        fi
        search_directory="$(dirname -- "$search_directory")"
    done

    # No context file: the folder the link sits in is the project.
    context_directory="$candidate_directory"
    return 1
}

# The last assignment of a key wins, so a value can be overridden further down.
context_value() {
    local key="$1"
    local fallback="${2-}"
    local value=""
    if [ -n "$context_file" ]; then
        value="$(sed -n "s/^[[:space:]]*$key[[:space:]]*=[[:space:]]*//p" "$context_file" \
            | sed 's/[[:space:]]*$//' | tail -1)"
    fi
    [ -n "$value" ] || value="$fallback"
    printf '%s\n' "$value"
}

context_project_root() {
    local configured
    configured="$(context_value project_root ".")"
    case "$configured" in
        /*) printf '%s\n' "${configured%/}" ;;
        *)  ( cd -- "$context_directory/$configured" 2>/dev/null && pwd ) ;;
    esac
}

# A space separated value turned into one absolute path per line. Missing paths
# are reported by the caller, not silently dropped.
context_paths() {
    local key="$1"
    local project_root="$2"
    local raw entry
    raw="$(context_value "$key" "")"
    [ -n "$raw" ] || return 0
    for entry in $raw; do
        case "$entry" in
            /*) printf '%s\n' "$entry" ;;
            *)  printf '%s\n' "$project_root/$entry" ;;
        esac
    done
}

context_describe() {
    if [ -n "$context_file" ]; then
        printf '   context %s\n' "$context_file"
    else
        printf '   context none (no command.h.context.txt found)\n'
    fi
}
