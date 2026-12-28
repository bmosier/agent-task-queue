#!/usr/bin/env bash
#
# agent-runner's verdict on a run, against transcripts recorded on the agent host.
#
#   bash lab/agent/tests/test-agent-runner.sh
#
# The real agent-runner, a fake `claude` that replays a stream-json file and
# exits with the code the real one did, and a throwaway queue, home and git
# tree. Nothing is published and nobody is paged: the notification legs read
# their credentials from AGENT_CONF, which is /dev/null here, and the three
# variables they would otherwise take from the environment are unset.
#
# Needs GNU date and timeout, so it runs on the agent host or on the CI runner and skips
# on a Mac. The fixtures are real transcripts from /var/lib/agent/queue/done on
# 119, cut down to the lines agent-runner reads (init, the rejected
# rate_limit_event, the result):
#   limit-2026-10-12.jsonl   20261012T044427Z-bdce, the job started into the limit
#   limit-2026-09-21.jsonl   20260921T011151Z-96yw, the same failure on an older CLI
#                            (api_error null, only the text and api_error_status 429)
# and four made by hand from those shapes: the text with no event, an answer
# that merely mentions the limit, a token limit that is not a usage limit, and
# the expired login of known-issues #30.
#
# Why a shell test when everything else is the replay harness: the replay
# harness drives the Python half and fakes the executor's status file. Whether
# the executor WRITES that file correctly -- `limited` and not `failed`, the
# reset time from the transcript, the limit marker the queue reads -- is bash,
# and the only honest test of bash is running it.

set -uo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
RUNNER="$HERE/../agent-runner"
FIX="$HERE/fixtures"

if ! date --version >/dev/null 2>&1 || ! command -v timeout >/dev/null; then
  echo "skip: agent-runner needs GNU date and timeout -- run this on the agent host or the CI runner"
  exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

unset PUSHOVER_APP_TOKEN PUSHOVER_USER_KEY INGRESS_TOKEN
export HOME="$tmp/home" AGENT_QUEUE="$tmp/queue" AGENT_CONF=/dev/null AGENT_LIB="$HERE/.."
mkdir -p "$HOME/.local/bin" "$AGENT_QUEUE/running"

# agent-runner puts $HOME/.local/bin first on its PATH, which is where the real
# claude lives on the agent host -- so this is the one it finds.
cat >"$HOME/.local/bin/claude" <<'EOF'
#!/usr/bin/env bash
cat "$FAKE_STREAM"
exit "${FAKE_RC:-0}"
EOF
chmod +x "$HOME/.local/bin/claude"

# A job's worktree after an afternoon's work: one commit that reached the
# remote, one that did not, and one file changed and not committed. That is
# the 2026-10-12 job's tree, give or take the file.
g() { git -c user.name=test -c user.email=test@lab -c init.defaultBranch=main "$@"; }
g init -q --bare "$tmp/origin.git"
g clone -q "$tmp/origin.git" "$tmp/tree" 2>/dev/null
echo one >"$tmp/tree/a"; g -C "$tmp/tree" add a; g -C "$tmp/tree" commit -qm one
g -C "$tmp/tree" push -q origin HEAD 2>/dev/null
echo two >"$tmp/tree/b"; g -C "$tmp/tree" add b; g -C "$tmp/tree" commit -qm two
echo three >"$tmp/tree/c"

fail=0
pass=0
check() {
  local name=$1 got=$2 want=$3
  if [[ "$got" == "$want" ]]; then
    pass=$((pass + 1))
  else
    printf 'FAIL  %s\n      got:  %s\n      want: %s\n' "$name" "$got" "$want"
    fail=1
  fi
}

run() {
  local id=$1 stream=$2 rc=$3
  jq -n --arg c "$tmp/tree" '{prompt:"p",cwd:$c,pull:false,timeout:60,submitted_by:"test"}' \
    >"$AGENT_QUEUE/running/$id.job"
  FAKE_STREAM="$FIX/$stream" FAKE_RC="$rc" "$RUNNER" "$id" >/dev/null 2>&1
}
st()    { jq -r "$2 // \"\"" "$AGENT_QUEUE/done/$1.status"; }
limit() { jq -r "$1 // \"\"" "$AGENT_QUEUE/limit.json" 2>/dev/null; }

# --- 2026-10-12, the job queued behind name-nexus's: started into the limit --
run t-1012 limit-2026-10-12.jsonl 1
check "10-12: a limit is limited, not failed"     "$(st t-1012 .status)" limited
check "10-12: reset from the rejected event"      "$(st t-1012 .resets_at)" 2026-10-12T09:30:00+00:00
check "10-12: which limit"                        "$(st t-1012 .limit_kind)" five_hour
check "10-12: exit code kept"                     "$(st t-1012 .exit_code)" 1
check "10-12: session kept for a resume"          "$(st t-1012 .session_id)" 6c3ba1b4-eef1-403a-b32c-205d6a7ba9c5
check "10-12: and where it ran"                   "$(st t-1012 .cwd)" "$tmp/tree"
check "10-12: a commit that never left the box"   "$(st t-1012 .unpushed)" 1
check "10-12: and a file nobody committed"        "$(st t-1012 .uncommitted)" 1
check "10-12: the marker the queue reads"         "$(limit .resets_at)" 2026-10-12T09:30:00+00:00
check "10-12: names the job that found it"        "$(limit .job_id)" t-1012
check "10-12: the job file is moved to done"      "$(test -f "$AGENT_QUEUE/done/t-1012.job" && echo yes)" yes

# --- 2026-09-21, an older CLI: api_error null, only the text and a 429 --------
run t-0921 limit-2026-09-21.jsonl 1
check "09-21: still limited without api_error"    "$(st t-0921 .status)" limited
check "09-21: 7:40pm PDT is 02:40Z next day"      "$(st t-0921 .resets_at)" 2026-09-21T02:40:00+00:00
check "09-21: the marker moves to the newest"     "$(limit .job_id)" t-0921

# --- no rate_limit_event at all: the reset comes from the text ----------------
before=$(date +%s)
run t-text limit-text-only.jsonl 1
check "text: limited from the words alone"        "$(st t-text .status)" limited
reset="$(st t-text .resets_at)"
epoch="$(date -d "$reset" +%s 2>/dev/null || echo 0)"
check "text: 7:40pm in the zone the text named"   "$(TZ=America/Los_Angeles date -d "@$epoch" +%H:%M)" 19:40
check "text: the next 7:40pm, not today's past one" \
      "$(( epoch > before && epoch <= before + 86400 + 120 ))" 1
check "text: no event, so no kind"                "$(st t-text .limit_kind)" ""

# --- the two things that must NOT read as a limit -----------------------------
run t-answer answer-mentions-the-limit.jsonl 0
check "an ANSWER about the limit is completed"    "$(st t-answer .status)" completed
check "  and carries no reset"                    "$(st t-answer .resets_at)" ""
check "  and leaves the marker alone"             "$(limit .job_id)" t-text

run t-other other-limit.jsonl 1
check "an output-token limit is an ordinary failure" "$(st t-other .status)" failed
check "  and leaves the marker alone"             "$(limit .job_id)" t-text

run t-login not-logged-in.jsonl 1
check "an expired login is still failed"          "$(st t-login .status)" failed
check "  and leaves the marker alone"             "$(limit .job_id)" t-text
check "  but still says what it left behind"      "$(st t-login .unpushed)" 1

printf '%d passed%s\n' "$pass" "$([[ $fail -eq 0 ]] && echo '' || echo ', FAILURES above')"
exit $fail
