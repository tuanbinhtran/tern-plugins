#!/bin/sh
# Prints the last provider line of the newest omp session started in directory
# $1, else of the newest session anywhere: an assistant message's
# "provider":"…" or a later model switch's "model":"<provider>/…".
want="$1"
newest=""
pick=""
for f in $(ls -t "$HOME"/.omp/agent/sessions/*/*.jsonl 2>/dev/null | head -n 40); do
	[ -n "$newest" ] || newest="$f"
	if [ -n "$want" ] && head -n 1 "$f" | grep -qF "\"cwd\":\"$want\""; then
		pick="$f"
		break
	fi
done
[ -n "$pick" ] || pick="$newest"
[ -n "$pick" ] || exit 0
tac "$pick" |
	grep -m 1 -E '^\{"type":"(model_change"|message".*"role":"assistant")' |
	grep -o -m 1 -E '"provider":"[^"]+"|^\{"type":"model_change".*"model":"[^"/]+/'
