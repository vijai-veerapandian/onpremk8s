#!/usr/bin/env bash
# Claude Code statusline for onprem-k8s.
#
# The statusline payload has no field for the session's agent, so the mode comes
# from $CLAUDE_MODE, exported by the launcher. See the `teacher` shell function
# in ~/.zshrc — plain `claude` leaves it unset and shows "normal".

input=$(cat)

model=$(printf '%s' "$input" | jq -r '.model.display_name // empty')
dir=$(printf '%s' "$input" | jq -r '.workspace.current_dir // .cwd // empty')
dir=${dir##*/}
pct=$(printf '%s' "$input" | jq -r '
  (.context_window.current_usage.input_tokens // 0) as $u
  | (.context_window.context_window_size // 0) as $t
  | if $t > 0 then (($u / $t) * 100 | floor | tostring) else empty end')

if [ -n "$CLAUDE_MODE" ]; then
  printf '\033[1;33m▲ %s\033[0m' "$CLAUDE_MODE"
else
  printf '\033[1;32m● normal\033[0m'
fi

[ -n "$dir" ] && printf ' \033[2m|\033[0m \033[36m%s\033[0m' "$dir"
[ -n "$model" ] && printf ' \033[2m|\033[0m %s' "$model"
[ -n "$pct" ] && printf ' \033[2m|\033[0m ctx %s%%' "$pct"
printf '\n'
