#!/usr/bin/env bash

# Lists every piece of per-process mutable state in the C# of a repo.
#
#   ./command.h.state.scan.sh                     the whole repo
#   ./command.h.state.scan.sh <folder>            one subtree only
#   ./command.h.state.scan.sh --include-tests     count test projects too
#
# Column `kind` in the CSV:
#   static-mutable-field      static, not const, not readonly
#   static-readonly-mutable   static readonly of a mutable/collection/Lazy type
#   static-prop-setter        static property with a setter
#   static-event              static event; the handler list is per process
#   threadstatic              [ThreadStatic] / AsyncLocal / ThreadLocal
#   singleton-instance-state  mutable instance field of a DI singleton: one copy
#                             per replica, exactly like a static
#   instance-memo-field       private field a property getter fills on first
#                             read (`_x ??= Load()`)
#   local-cache-call          call into a process-local cache (CacheManager,
#                             MemoryCache, HttpRuntime.Cache), not a declaration
#
# Which repo is decided by command.h.context.txt next to the link that was run;
# `state_scan_root` there narrows the scan to a subtree of it. The CSV is
# written next to that context file, so each project keeps its own.
#
# Roslyn syntax trees only - no MSBuild, no solution load, no restore - so it
# also runs on a checkout that does not build.
set -uo pipefail

tools_dir="$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=command.v.context.lib.sh
. "$tools_dir/command.v.context.lib.sh"
context_load "${BASH_SOURCE[0]}" || true
target_root="$(context_project_root)"
[ -n "$target_root" ] || { echo "cannot work out the project folder" >&2; exit 1; }
tool_dir="$tools_dir/command.v.state.scan.csstate"

args=()
target=""
for a in "$@"; do
  case "$a" in
    --*) args+=("$a") ;;
    *)   target="$a" ;;
  esac
done
if [ -z "$target" ]; then
  target="$(context_value state_scan_root ".")"
fi
case "$target" in
  /*) ;;
  *)  target="$target_root/${target#./}" ;;
esac
target="$(cd -- "$target" 2>/dev/null && pwd)" || {
  echo "no such folder under $target_root" >&2
  exit 1
}

[ -f "$tool_dir/csstate.csproj" ] || { echo "missing helper: $tool_dir" >&2; exit 1; }
command -v dotnet >/dev/null || { echo "dotnet is not on PATH" >&2; exit 1; }

echo "== target"
echo "   $target"
context_describe

bin=""
for candidate in "$tool_dir"/bin/Release/net*/csstate.dll; do
  [ -f "$candidate" ] && bin="$candidate"
done
if [ -z "$bin" ] || [ "$tool_dir/Program.cs" -nt "$bin" ]; then
  echo "== building csstate (first run, ~40 s)"
  dotnet build "$tool_dir/csstate.csproj" -c Release -v quiet --nologo \
    | grep -Ei 'error|warning CS' | head -20
  bin=""
  for candidate in "$tool_dir"/bin/Release/net*/csstate.dll; do
    [ -f "$candidate" ] && bin="$candidate"
  done
  [ -n "$bin" ] || { echo "build failed" >&2; exit 1; }
fi

out="${context_directory:-$target_root}/state.scan.csv"
dotnet "$bin" "$target" --csv "$out" "${args[@]+"${args[@]}"}"

echo
echo "one row per site, sortable by kind/project:"
echo "   $out"
echo "the three kinds that hold one copy per process:"
echo "   grep -E 'singleton-instance-state|static-readonly-mutable|static-mutable-field' $out"
