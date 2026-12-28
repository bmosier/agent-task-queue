# Render a Claude Code `--output-format stream-json` transcript into something
# a human reads at 8am having forgotten what they queued at midnight.
#
# Applied by agent-runner with `jq -r -f`. The raw .jsonl is kept alongside the
# rendered .log precisely so this file is allowed to be lossy: it drops token
# accounting, uuids and parent_tool_use_id, and truncates tool arguments. When
# the rendered form is not enough, the raw stream is right there.
#
# Every field access is `?`-guarded or `//`-defaulted. A renderer that dies on
# an unfamiliar event would take the only readable record of the run with it,
# and the stream schema is Anthropic's to change, not ours.

def clip($n): tostring | gsub("\\s+"; " ") | if (length > $n) then .[0:$n] + " …" else . end;

# tool_result content arrives either as a plain string or as an array of
# content blocks, depending on the tool. Normalise both to one line.
def flat:
  if type == "array" then (map(.text? // "") | join(" "))
  elif type == "string" then .
  else tostring end;

if .type == "system" and .subtype == "init" then
  "── session \(.session_id // "?")   model=\(.model // "?")   cwd=\(.cwd // "?")",
  "── tools=\((.tools // []) | length)   permission-mode=\(.permissionMode // "?")",
  ""

elif .type == "assistant" then
  ( .message.content[]? |
    if .type == "text" then
      (.text // "") | select(length > 0) | "\n\(.)"
    elif .type == "tool_use" then
      "  ▸ \(.name // "tool")  \((.input // {}) | clip(200))"
    else empty end )

elif .type == "user" then
  ( .message.content[]? | select(.type? == "tool_result") |
    "      ↳ \((.content // "") | flat | clip(240))" )

elif .type == "result" then
  "",
  "──────────────────────────────────────────────────────────────",
  ( if (.is_error // false) then "  RESULT: ERROR" else "  RESULT: ok" end ),
  "  turns=\(.num_turns // "?")   duration=\(((.duration_ms // 0) / 1000 * 10 | floor) / 10)s   cost=$\(.total_cost_usd // 0)",
  ( if ((.permission_denials // []) | length) > 0
    then "  permission denials: \((.permission_denials | length))" else empty end ),
  "──────────────────────────────────────────────────────────────",
  "",
  (.result // "")

else empty end
