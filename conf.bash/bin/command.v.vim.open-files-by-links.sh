#!/usr/bin/env bash

#-- usage
# Picks file:line references out of any text and opens them in vim in a
# detached tmux session looking-<n>: one tab per file, cursor on the line.
# Attach when you want: tmux attach -t looking-1, C-b d leaves it running.
#
#   open-files-by-links Foo.cs:412 Bar.cs:33:8
#   rg -n --with-filename 'search term' | open-files-by-links
#   open-files-by-links --session review --save ./session.vim Foo.cs:412
#   open-files-by-links --session review --save ./session.vim
#   open-files-by-links --resume ./session.vim
#
# Shapes: f.cs:412  f.cs:412:8  f.cs:412-460  f.cs(412,8)  f.cs#L412  f.cs
# Paths are checked in the working directory and at the search root, then
# searched by suffix. The search root defaults to the Git worktree root, a
# nearby launcher's single target.* directory symlink, or the working directory.
# Paths in references cannot contain spaces.
# In vim: gt/gT tabs, :copen the full list (several lines per file too).
#
# Options:
#   --root <dir>     override the search root
#   --from <file>    read references from a file, "-" is stdin
#   --attach         attach at once instead of leaving the session detached
#   --session <name> name instead of the next looking-<n>
#   --save <file>    save Vim layout now and on exit; with --session, snapshot a live Vim
#   --resume <file>  restore saved files/layout in tmux, reusing its saved session name
#   --here           no tmux, vim in this terminal
#   --split          horizontal splits instead of tab pages
#   --quickfix       open the quickfix window on start
#   --list           print what would be opened, start nothing
#   --editor <bin>   Vim binary. Default: $OPEN_FILES_EDITOR, vim, nvim
#   --help
# Saved sessions keep tabs/splits, cursors, folds and quickfix. :SessionSave saves
# again; :qa closes normally. Save file edits separately; other tmux processes are not saved.
#-- end
set -uo pipefail

script_path="$(readlink -f -- "${BASH_SOURCE[0]}")"

print_usage() {
    awk '/^#-- usage/ { flag = 1; next } /^#-- end/ { flag = 0 } flag { sub(/^# ?/, ""); print }' "$script_path"
}

editor_bin="${OPEN_FILES_EDITOR:-}"
search_root=""
window_mode="tabs"
open_quickfix=0
list_only=0
attach_now=0
run_here=0
session_name=""
save_path=""
resume_path=""
save_status_path=""
raw_input=""
reference_arguments=()
input_files=()

while [ $# -gt 0 ]; do
    case "$1" in
        --root)
            [ $# -ge 2 ] && [ -n "$2" ] || { echo "--root needs a directory" >&2; exit 1; }
            search_root="$2"; shift 2 ;;
        --from)
            [ $# -ge 2 ] || { echo "--from needs a value" >&2; exit 1; }
            input_files+=("$2"); shift 2 ;;
        --editor)
            [ $# -ge 2 ] || { echo "--editor needs a value" >&2; exit 1; }
            editor_bin="$2"; shift 2 ;;
        --session)
            [ $# -ge 2 ] || { echo "--session needs a value" >&2; exit 1; }
            session_name="$2"; shift 2 ;;
        --save)
            [ $# -ge 2 ] || { echo "--save needs a file path" >&2; exit 1; }
            save_path="$2"; shift 2 ;;
        --resume)
            [ $# -ge 2 ] || { echo "--resume needs a file path" >&2; exit 1; }
            resume_path="$2"; shift 2 ;;
        --attach)   attach_now=1; shift ;;
        --here)     run_here=1; shift ;;
        --split)    window_mode="splits"; shift ;;
        --quickfix) open_quickfix=1; shift ;;
        --list)     list_only=1; shift ;;
        --help|-h)  print_usage; exit 0 ;;
        --) shift; while [ $# -gt 0 ]; do reference_arguments+=("$1"); shift; done ;;
        -*) echo "unknown option: $1" >&2; echo "--help for the list" >&2; exit 1 ;;
        *)  reference_arguments+=("$1"); shift ;;
    esac
done

vim_escape() { printf "%s" "${1//\'/\'\'}"; }

write_session_setup() {
    local setup_file="$1"
    {
        printf "let g:links_saved_session_path = '%s'\n" "$(vim_escape "$save_path")"
        printf "let g:links_saved_tmux_name = '%s'\n" "$(vim_escape "$session_name")"
        cat <<'VIM'
function! s:SaveSession() abort
  let l:snapshot = g:links_saved_session_path . '.tmp.' . getpid()
  let l:session_options = &sessionoptions
  let l:quickfix = getqflist({'idx': 0, 'title': 0})
  let l:quickfix.items = getqflist()
  for l:item in l:quickfix.items
    let l:item.filename = fnamemodify(bufname(l:item.bufnr), ':p')
    call remove(l:item, 'bufnr')
  endfor
  try
    set sessionoptions=blank,buffers,curdir,folds,help,tabpages,winsize,localoptions
    execute 'mksession! ' . fnameescape(l:snapshot)
    let l:lines = ['" tmux-session: ' . g:links_saved_tmux_name]
    call extend(l:lines, readfile(l:snapshot))
    call add(l:lines, 'call setqflist([], "r", ' . string(l:quickfix) . ')')
    call writefile(l:lines, l:snapshot)
    if rename(l:snapshot, g:links_saved_session_path) != 0
      throw 'Cannot replace saved session: ' . g:links_saved_session_path
    endif
    let v:this_session = g:links_saved_session_path
  finally
    let &sessionoptions = l:session_options
    call delete(l:snapshot)
  endtry
endfunction
command! SessionSave call <SID>SaveSession()
augroup LinksSavedSession
  autocmd!
  autocmd VimLeavePre * call <SID>SaveSession()
augroup END
try
  call <SID>SaveSession()
VIM
        printf "  call writefile(['ok'], '%s')\n" "$(vim_escape "$save_status_path")"
        echo 'catch'
        printf "  call writefile([v:exception], '%s')\n" "$(vim_escape "$save_status_path")"
        echo 'endtry'
    } >> "$setup_file"
}

wait_for_saved_session() {
    local attempt
    for ((attempt = 0; attempt < 400; attempt++)); do
        if [ -s "$save_status_path" ]; then
            local result
            result="$(cat -- "$save_status_path")"
            rm -f -- "$save_status_path"
            if [ "$result" = ok ]; then
                printf '== saved Vim session %s\n' "$save_path"
                return 0
            fi
            printf 'cannot save Vim session: %s\n' "$result" >&2
            return 1
        fi
        sleep 0.05
    done
    rm -f -- "$save_status_path"
    echo "Vim did not confirm saving the session within 20 seconds" >&2
    return 1
}

find_search_root() {
    local directory="$1"
    local git_root target_link
    local target_links
    if git_root="$(git -C "$directory" rev-parse --show-toplevel 2>/dev/null)"; then
        printf '%s\n' "$git_root"
        return
    fi

    while [ "$directory" != / ]; do
        target_links=()
        for target_link in "$directory"/target.*; do
            if [ -L "$target_link" ] && [ -d "$target_link" ]; then
                target_links+=("$target_link")
            fi
        done
        if [ "${#target_links[@]}" -eq 1 ]; then
            printf '%s\n' "${target_links[0]}"
            return
        fi
        [ "${#target_links[@]}" -eq 0 ] || break
        directory="$(dirname -- "$directory")"
    done
    printf '%s\n' "$1"
}

if [ -n "$resume_path" ]; then
    [ -z "$save_path" ] || { echo "use --save or --resume, not both" >&2; exit 1; }
    [ "${#reference_arguments[@]}" -eq 0 ] && [ "${#input_files[@]}" -eq 0 ] || {
        echo "--resume restores its own files; omit references and --from" >&2
        exit 1
    }
    [ -f "$resume_path" ] || { echo "no saved Vim session: $resume_path" >&2; exit 1; }
    resume_path="$(readlink -f -- "$resume_path")"
    save_path="$resume_path"
    if [ -z "$session_name" ]; then
        session_name="$(sed -n '1s/^" tmux-session: //p' -- "$resume_path")"
    fi
fi

if [ -n "$save_path" ]; then
    save_path="$(realpath -m -- "$save_path")"
    [ ! -d "$save_path" ] || { echo "session path is a directory: $save_path" >&2; exit 1; }
    if [ "$list_only" = 0 ]; then
        mkdir -p -- "$(dirname -- "$save_path")" || exit 1
    fi
fi

if [ -n "$save_path" ] && [ -z "$resume_path" ] && [ -n "$session_name" ] &&
   [ "${#reference_arguments[@]}" -eq 0 ] && [ "${#input_files[@]}" -eq 0 ] &&
   tmux has-session -t "=$session_name" 2>/dev/null; then
    [ "$run_here" = 0 ] || { echo "omit --here when saving a live tmux session" >&2; exit 1; }
    vim_panes=()
    while read -r pane_identifier pane_command; do
        case "$pane_command" in vim|nvim) vim_panes+=("$pane_identifier") ;; esac
    done < <(tmux list-panes -s -t "=$session_name" -F '#{pane_id} #{pane_current_command}')
    [ "${#vim_panes[@]}" -eq 1 ] || {
        echo "saving a live session requires exactly one Vim pane in $session_name" >&2
        exit 1
    }
    if [ "$list_only" = 1 ]; then
        printf 'save live Vim in %s to %s\n' "$session_name" "$save_path"
        exit 0
    fi
    plan_file="$(mktemp -t vim.save-session.XXXXXX.vim)"
    save_status_path="$plan_file.status"
    write_session_setup "$plan_file"
    tmux send-keys -t "${vim_panes[0]}" Escape
    tmux send-keys -t "${vim_panes[0]}" -l ":source $plan_file"
    tmux send-keys -t "${vim_panes[0]}" Enter
    wait_for_saved_session
    save_result=$?
    rm -f -- "$plan_file"
    exit "$save_result"
fi

if [ -n "$resume_path" ]; then
    printf '== resume Vim session %s\n' "$resume_path"
    [ "$list_only" = 0 ] || exit 0
else
working_directory="$(pwd -P)"
if [ -z "$search_root" ]; then
    search_root="$(find_search_root "$working_directory")"
fi
[ -d "$search_root" ] || { echo "no such folder: $search_root" >&2; exit 1; }
search_root="$(readlink -f -- "$search_root")"
search_roots=("$search_root")
[ "$working_directory" = "$search_root" ] || search_roots+=("$working_directory")

# Free text in, references out. Everything that is not a reference is dropped.
if [ "${#reference_arguments[@]}" -gt 0 ]; then
    raw_input+="$(printf '%s\n' "${reference_arguments[@]}")"$'\n'
fi
for input_file in ${input_files[@]+"${input_files[@]}"}; do
    if [ "$input_file" = "-" ]; then
        raw_input+="$(cat)"$'\n'
    else
        [ -f "$input_file" ] || { echo "no such file: $input_file" >&2; exit 1; }
        raw_input+="$(cat -- "$input_file")"$'\n'
    fi
done
if [ "${#reference_arguments[@]}" -eq 0 ] && [ "${#input_files[@]}" -eq 0 ]; then
    if [ -t 0 ]; then
        print_usage
        exit 1
    fi
    raw_input+="$(cat)"$'\n'
fi

path_pattern='[A-Za-z0-9_./~+-]*[A-Za-z0-9_]\.[A-Za-z][A-Za-z0-9_]*'
location_pattern='(:[0-9]+(:[0-9]+)?|\([0-9]+(,[0-9]+)?\)|#L[0-9]+)?'

references=()
while IFS= read -r reference; do
    [ -n "$reference" ] && references+=("$reference")
done < <(printf '%s' "$raw_input" | grep -oE "${path_pattern}${location_pattern}" || true)

[ "${#references[@]}" -gt 0 ] || {
    echo "no file:line references found in the input" >&2
    echo "--help shows the shapes that are recognised" >&2
    echo "rg over a single file prints no file name: add --with-filename" >&2
    exit 1
}

# Split one reference into path / line / column.
split_reference() {
    reference_path="$1"
    reference_line=0
    reference_column=0
    case "$reference_path" in
        *'#L'[0-9]*)
            reference_line="${reference_path##*#L}"
            reference_path="${reference_path%#L*}" ;;
        *'('[0-9]*')')
            local location="${reference_path##*\(}"
            location="${location%)}"
            reference_path="${reference_path%\(*}"
            reference_line="${location%%,*}"
            case "$location" in *,*) reference_column="${location##*,}" ;; esac ;;
        *:[0-9]*:[0-9]*)
            reference_column="${reference_path##*:}"
            reference_path="${reference_path%:*}"
            reference_line="${reference_path##*:}"
            reference_path="${reference_path%:*}" ;;
        *:[0-9]*)
            reference_line="${reference_path##*:}"
            reference_path="${reference_path%:*}" ;;
    esac
    case "$reference_path" in '~/'*) reference_path="$HOME/${reference_path#\~/}" ;; esac
}

# Absolute, then relative to here and the search root, then a suffix search.
# `resolved_alternatives` counts ambiguous hits.
resolve_path() {
    local candidate_path="$1"
    local search_root found_path
    resolved_path=""
    resolved_alternatives=0
    if [ -f "$candidate_path" ]; then
        resolved_path="$(readlink -f -- "$candidate_path")"
        return 0
    fi
    case "$candidate_path" in /*) return 1 ;; esac
    for search_root in "${search_roots[@]}"; do
        if [ -f "$search_root/$candidate_path" ]; then
            resolved_path="$(readlink -f -- "$search_root/$candidate_path")"
            return 0
        fi
    done
    for search_root in "${search_roots[@]}"; do
        while IFS= read -r found_path; do
            resolved_alternatives=$((resolved_alternatives + 1))
            [ -n "$resolved_path" ] || resolved_path="$(readlink -f -- "$found_path")"
        done < <(find "$search_root" \
            \( -path '*/.git' -o -path '*/bin' -o -path '*/obj' -o -path '*/node_modules' \) -prune -o \
            -type f -path "*/$candidate_path" -print 2>/dev/null | head -20)
        [ -n "$resolved_path" ] && return 0
    done
    return 1
}

tab_files=()
tab_lines=()
tab_columns=()
quickfix_lines=()
unresolved=()
extra_locations=0

for reference in "${references[@]}"; do
    split_reference "$reference"
    if ! resolve_path "$reference_path"; then
        unresolved+=("$reference")
        continue
    fi
    if [ "$resolved_alternatives" -gt 1 ]; then
        printf 'ambiguous, taking the first of %s: %s\n' "$resolved_alternatives" "$reference_path" >&2
    fi

    source_text=""
    if [ "$reference_line" -gt 0 ]; then
        source_text="$(sed -n "${reference_line}p" -- "$resolved_path" 2>/dev/null | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    fi
    quickfix_line="$reference_line"
    quickfix_column="$reference_column"
    [ "$quickfix_line" -gt 0 ] || quickfix_line=1
    [ "$quickfix_column" -gt 0 ] || quickfix_column=1
    quickfix_lines+=("{'filename': '$(vim_escape "$resolved_path")', 'lnum': $quickfix_line, 'col': $quickfix_column, 'text': '$(vim_escape "$source_text")'}")

    # One tab per file. A second line in the same file stays in the quickfix
    # list only, so the tab count matches the file count.
    already_open=""
    for opened_index in "${!tab_files[@]}"; do
        if [ "${tab_files[$opened_index]}" = "$resolved_path" ]; then
            already_open="$opened_index"
            break
        fi
    done
    if [ -n "$already_open" ]; then
        extra_locations=$((extra_locations + 1))
        continue
    fi
    tab_files+=("$resolved_path")
    tab_lines+=("$reference_line")
    tab_columns+=("$reference_column")
done

[ "${#tab_files[@]}" -gt 0 ] || {
    echo "nothing to open, no reference resolved to a file" >&2
    printf '   %s\n' ${unresolved[@]+"${unresolved[@]}"} >&2
    printf 'Searched %s. Pass --root <dir> to search another directory.\n' "${search_roots[*]}" >&2
    exit 1
}

echo "== opening ${#tab_files[@]} file(s), ${#quickfix_lines[@]} reference(s)"
for opened_index in "${!tab_files[@]}"; do
    printf '   %s. %s:%s\n' "$((opened_index + 1))" "${tab_files[$opened_index]}" "${tab_lines[$opened_index]}"
done
if [ "${#unresolved[@]}" -gt 0 ]; then
    echo "== not found under ${search_roots[*]}"
    printf '   %s\n' "${unresolved[@]}"
fi
[ "$extra_locations" -eq 0 ] || echo "   $extra_locations further line(s) in those files: :copen, :cnext"

if [ "$list_only" = 1 ]; then
    exit 0
fi
fi

if [ -z "$editor_bin" ]; then
    for candidate_editor in vim nvim; do
        if command -v "$candidate_editor" >/dev/null; then
            editor_bin="$candidate_editor"
            break
        fi
    done
fi
[ -n "$editor_bin" ] || { echo "no vim on PATH: install vim or pass --editor" >&2; exit 1; }
command -v "$editor_bin" >/dev/null || { echo "no such editor: $editor_bin" >&2; exit 1; }

if [ "$run_here" = 1 ]; then
    [ -e /dev/tty ] || { echo "no terminal to run vim in, drop --here or use --list" >&2; exit 1; }
else
    command -v tmux >/dev/null || { echo "no tmux on PATH: install tmux or pass --here" >&2; exit 1; }
    # looking-1, looking-2, ... one past the highest number already running.
    if [ -z "$session_name" ]; then
        highest_session_number=0
        while IFS= read -r running_session; do
            case "$running_session" in
                looking-[0-9]*)
                    running_number="${running_session#looking-}"
                    case "$running_number" in
                        ''|*[!0-9]*) ;;
                        *) [ "$running_number" -le "$highest_session_number" ] || highest_session_number="$running_number" ;;
                    esac ;;
            esac
        done < <(tmux list-sessions -F '#{session_name}' 2>/dev/null)
        session_name="looking-$((highest_session_number + 1))"
    elif tmux has-session -t "=$session_name" 2>/dev/null; then
        echo "tmux session already exists: $session_name" >&2
        exit 1
    fi
fi

plan_file="$(mktemp -t vim.open-files-by-links.XXXXXX.vim)"
save_status_path="$plan_file.status"
if [ "$run_here" = 1 ]; then
    trap 'rm -f -- "$plan_file" "$save_status_path"' EXIT
fi

{
    echo '" generated by open-files-by-links'
    if [ -n "$resume_path" ]; then
        echo 'let s:restore_autochdir = &autochdir'
        echo 'set noautochdir'
        echo 'try'
        printf "  silent noautocmd execute 'source ' . fnameescape('%s')\n" "$(vim_escape "$resume_path")"
        echo 'finally'
        echo '  let &autochdir = s:restore_autochdir'
        echo 'endtry'
        echo 'silent doautocmd <nomodeline> SessionLoadPost'
    else
    echo 'set switchbuf=usetab,newtab'
    echo 'function! s:Jump(window_index, line_number, column_number) abort'
    if [ "$window_mode" = "splits" ]; then
        echo '  execute a:window_index . "wincmd w"'
    else
        echo '  execute "tabnext" a:window_index'
    fi
    echo '  let l:last_line = line("$")'
    echo '  let l:line_number = a:line_number < 1 ? 1 : (a:line_number > l:last_line ? l:last_line : a:line_number)'
    echo '  call cursor(l:line_number, a:column_number < 1 ? 1 : a:column_number)'
    echo '  normal! zvzz'
    echo 'endfunction'
    printf 'call setqflist([%s], "r")\n' "$(IFS=,; echo "${quickfix_lines[*]}")"
    for opened_index in "${!tab_files[@]}"; do
        printf 'call s:Jump(%s, %s, %s)\n' \
            "$((opened_index + 1))" "${tab_lines[$opened_index]}" "${tab_columns[$opened_index]}"
    done
    if [ "$window_mode" = "splits" ]; then
        echo '1wincmd w'
    else
        echo 'tabnext 1'
    fi
    [ "$open_quickfix" = 1 ] && echo 'copen'
    printf 'echo "%s file(s), %s reference(s): gt/gT tabs, :copen list"\n' \
        "${#tab_files[@]}" "${#quickfix_lines[@]}"
    fi
} > "$plan_file"

if [ -n "$save_path" ]; then
    write_session_setup "$plan_file"
fi

{
    # The session outlives this script, so the plan clears itself once read.
    [ "$run_here" = 1 ] || printf "call delete('%s')\n" "$(vim_escape "$plan_file")"
} >> "$plan_file"

if [ "$window_mode" = "splits" ]; then
    window_flag="-o"
else
    window_flag="-p"
fi

if [ -n "$resume_path" ]; then
    editor_command=("$editor_bin" --cmd 'set tabpagemax=500' -S "$plan_file")
else
    editor_command=("$editor_bin" --cmd 'set tabpagemax=500' "$window_flag" -S "$plan_file" -- "${tab_files[@]}")
fi

if [ "$run_here" = 1 ]; then
    "${editor_command[@]}" < /dev/tty
    exit $?
fi

tmux new-session -d -s "$session_name" -c "$(pwd -P)" "$(printf '%q ' "${editor_command[@]}")" || {
    echo "tmux refused to start the session: $session_name" >&2
    rm -f -- "$plan_file"
    exit 1
}
tmux set-option -t "=$session_name" -q status-left "[$session_name] " 2>/dev/null

if [ -n "$save_path" ]; then
    wait_for_saved_session || exit 1
fi

echo "== tmux session $session_name"
if [ "$attach_now" = 1 ]; then
    if [ -n "${TMUX:-}" ]; then
        tmux switch-client -t "=$session_name"
    else
        tmux attach-session -t "=$session_name"
    fi
else
    echo "   tmux attach -t $session_name        C-b d to leave it running"
    echo "   tmux kill-session -t $session_name"
fi
