# Agent Task Queue — Headless Autonomous Coding Agent Runner

[![CI](https://github.com/bmosier/agent-task-queue/actions/workflows/ci.yml/badge.svg)](https://github.com/bmosier/agent-task-queue/actions/workflows/ci.yml)
[![systemd + Linux](https://img.shields.io/badge/systemd-path%20%2B%20service-292D3E?logo=linux&logoColor=white)](systemd/)
[![Python 3.11+ Stdlib](https://img.shields.io/badge/python-stdlib%20only-3776AB?logo=python&logoColor=white)](agent-submit.py)
[![License: MIT](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)

A lightweight, **systemd-supervised headless task queue and execution harness** for running long-horizon coding agents (Claude Code) off-laptop in an isolated unprivileged Linux environment — with **rate-limit detection & reset tracking**, **session resume**, **git dirty/unpushed state reporting**, **loopback-only mobile submission**, and **read-only job observability**.

---

## Why This Exists

Running long autonomous coding tasks on a laptop ties execution to lid-open Wi-Fi. Moving the agent onto a dedicated unprivileged host with a filesystem-backed `systemd` queue means you submit a task from a terminal or phone and close the lid — `systemd` owns execution, transcript rendering, git status auditing, rate-limit classification, and push notifications from there.

---

## Architecture

```mermaid
flowchart TB
    subgraph Submit["1. Task Submission Surfaces"]
        direction LR
        CLI["lab-task CLI (Local or SSH stdin-pipe)"]
        WebForm["agent-submit.py (Loopback-Only Form via Tailscale Serve)"]
    end

    subgraph Queue["2. Filesystem Queue & systemd Supervision"]
        direction LR
        Inbox["queue/inbox/*.job"]
        PathUnit["agent-queue.path -> agent-queue.service"]
        Runner["agent-runner (Unprivileged agent User + GNU timeout)"]
        Inbox --> PathUnit --> Runner
    end

    subgraph Execution["3. Verdict, Transcript & Git State Engine"]
        direction LR
        Render["render.jq (Stream-JSON -> Readable .log)"]
        Verdict["Rate-Limit & Auth Classifier (completed | limited | failed)"]
        GitAudit["Git Dirty & Unpushed Commit Inspector"]
        Runner --> Render
        Runner --> Verdict
        Runner --> GitAudit
    end

    subgraph Observe["4. Observability & Notifications"]
        direction LR
        Done["queue/done/{id}.{job,jsonl,log,status} + limit.json"]
        JobsUI["rc/jobs-page.py (Read-Only Dashboard, Zero POST Routes)"]
        Notify["Optional Event Spine & Push Notifications"]
    end

    CLI --> Inbox
    WebForm --> Inbox
    Verdict --> Done
    GitAudit --> Done
    Done --> JobsUI
    Done --> Notify
```

### Key Engineering Highlights

- **Honest Rate-Limit Classification (`agent-runner` + 26-Assertion Test Suite):** Parses real `stream-json` CLI transcripts to distinguish a **usage limit** (`status: "limited"` with exact `resets_at` timestamp and `limit.json` queue marker) from an **output-token error**, an **expired login**, or an **answer that merely discusses rate limits** (`status: "completed"`).
- **Zero-Escaping SSH Dispatch (`lab-task`):** Sends scripts over `stdin` and passes arguments via `printf '%q '` instead of fragile nested SSH string interpolation — so prompts containing quotes, backticks, or newlines never break.
- **Strict Trust Boundaries:**
  - Runs as an unprivileged `agent` OS user (never `root`).
  - `agent-submit.py` binds **strictly to loopback** (`127.0.0.1:8099`) behind private Tailscale Serve, never exposed to LAN.
  - `rc/jobs-page.py` is **read-only by construction** (zero `POST` handlers) with a single background asyncio loop for safe NATS KV polling and `503` on backend read failure.
- **Full Audit Artifacts:** Every job writes `{id}.job`, raw `{id}.jsonl`, rendered `{id}.log`, and structured `{id}.status` (including `session_id` for `lab-task resume <id>` plus `unpushed` and `uncommitted` git counts).

---

## Quickstart & Testing

Run the full 26-assertion integration test suite against real recorded `stream-json` fixtures (zero API keys or Claude login required):

```bash
git clone https://github.com/bmosier/agent-task-queue.git
cd agent-task-queue

bash tests/test-agent-runner.sh
```

### CLI Usage

```bash
lab-task "audit docs against live config and open a PR"
lab-task -f "run the test suite and fix failing cases"   # submit and stream live
lab-task list                                            # queued, running, recent
lab-task log <job-id>                                    # rendered transcript
lab-task resume <job-id> "now add regression tests"      # continue prior session
```

---

## License

MIT — see [LICENSE](LICENSE).
