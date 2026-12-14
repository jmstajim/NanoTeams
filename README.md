<p align="center">
  <img src="readme-assets/icon.png" alt="" width="128" height="128">
</p>

<h1 align="center">NanoTeams</h1>

<p align="center">
  <b>Free, open-source AI coding agent &amp; multi-agent teams for macOS<br>— 100% local via Ollama, LM Studio, or Splash, with an autonomous supervisor</b>
</p>

<p align="center"><a href="https://github.com/jmstajim/NanoTeams/releases/latest" title="Latest version"><img src="https://img.shields.io/github/v/release/jmstajim/NanoTeams?label=version" alt="" height="20"></a>&nbsp;<a href="https://github.com/jmstajim/NanoTeams/releases" title="Total downloads"><img src="https://img.shields.io/github/downloads/jmstajim/NanoTeams/total?label=downloads" alt="" height="20"></a>&nbsp;<img src="https://img.shields.io/badge/macOS-15%2B-black?logo=apple" alt="" title="macOS 15 or later" height="20">&nbsp;<a href="https://github.com/jmstajim/NanoTeams/blob/main/LICENSE" title="MIT license"><img src="https://img.shields.io/badge/license-MIT-blue" alt="" height="20"></a></p>

<p align="center"><a href="https://github.com/jmstajim/NanoTeams/releases/latest/download/NanoTeams.app.zip" title="Download NanoTeams for macOS"><img src="https://img.shields.io/badge/Download_for_macOS-0A84FF?style=for-the-badge&logo=apple&logoColor=white" alt=""></a></p>

<p align="center">
  <img src="readme-assets/hero-team-board.png" alt="NanoTeams Team Board running Ultra Team with activity feed, dependency graph, and status bar" width="820">
</p>

**NanoTeams is a free, open-source, local-first AI coding agent and multi-agent team app for macOS.** It runs 100% on-device through [Ollama](https://ollama.com), [LM Studio](https://lmstudio.ai), or [Splash](https://github.com/incoai/splash) — no cloud, no API keys, no subscription, no telemetry — letting local models edit files, run git and Xcode, control the screen, and coordinate sandboxed AI roles.

Chat with the **Coding Assistant** to read and edit files, or let the **Coding Agent** handle small edits itself and delegate larger work to a full team. The same engine drafts documents, plans projects, or runs research, and the **Autovisor** can supervise your folder on its own — or act as an on-device personal assistant with opt-in macOS Calendar, Reminders, and Contacts. Your code and data stay on your Mac unless you connect an MCP server or an external agent ([what each one gets](#privacy--security)).

*Built for Mac developers running local models in Ollama, LM Studio, or Splash, and anyone whose code or personal data can't leave the machine — privacy-first, NDA, or air-gapped work.*

**[Download for macOS](https://github.com/jmstajim/NanoTeams/releases/latest/download/NanoTeams.app.zip)** · free & open-source (MIT) · [Get started](#getting-started) · [All releases](https://github.com/jmstajim/NanoTeams/releases)

## Why NanoTeams?

NanoTeams treats smaller local models as the design constraint. Every request is structured for prompt-cache reuse so turns stay fast, and the workflow compensates for where local models struggle. It's a native Mac app in pure Swift/SwiftUI with zero third-party dependencies and a compact, keyboard-first terminal UI.

## Getting Started

> Requires **macOS 15.0+** (Apple Silicon recommended) and **[Ollama 0.9+](https://ollama.com)**, **[LM Studio 0.4.0+](https://lmstudio.ai)**, or **[Splash 1.7.4+](https://github.com/incoai/splash)**

1. **[Download NanoTeams.app.zip](https://github.com/jmstajim/NanoTeams/releases/latest/download/NanoTeams.app.zip)**, extract it, and drag `NanoTeams.app` into Applications.
2. **First launch:** macOS warns that it "can't verify" the app, because it isn't notarized yet. Open **System Settings → Privacy & Security → Open Anyway**.
3. Start **Ollama** or **LM Studio** with a model that fits your Mac ([what I run](#my-current-stack)), or start a [Splash](#running-on-splash) server.
4. Launch **NanoTeams**, pick your provider in **Settings → LLM**, and select a work folder (where AI roles read and write files).
5. Pick a team (**Coding Assistant** is the default), create a task (`⌘N`, or `⌃⌥⌘0` from any app via Quick Capture), and describe what you need.

<p align="center">
  <img src="readme-assets/watchtower-quick-capture.png" alt="NanoTeams Watchtower dashboard with Needs You cards, recent activity, and floating Quick Capture" width="800">
</p>

## How does NanoTeams work?

You are the **Supervisor**: you create a task, and a team of AI roles executes it step by step via artifact dependencies. In **Ultra Team**: Change Planner clarifies the brief → Brief Critic challenges it → Solution Architect and Pragmatic Architect propose competing designs → Spec Critic and Regression Critic audit them → Change Engineer implements → Diff Reviewer reviews the diff → Change Verifier builds and tests → you review and accept. Roles read and write files, run git and Xcode, consult teammates, hold meetings, and delegate sub-tasks inside your work folder's sandbox, while **Graph | Inspector** tracks live progress, artifacts, and tools.

<p align="center">
  <img src="readme-assets/team-graph-pipeline.png" alt="NanoTeams Settings Teams view showing the Ultra Team artifact dependency graph and configuration" width="800">
</p>

## Features

### Autovisor: Automated Supervisor
Give the **Autovisor** a goal (including the built-in **Personal Assistant** goal preset, distinct from the **Personal Assistant** chat team) and a local model supervises the folder on its own. It creates and schedules tasks, answers role questions, reviews and closes finished work, and keeps standing notes in one unified memory (separate from durable Work Folder Context). It reads your local clock and timezone, wakes when a managed run times out (respecting manual pauses and validating timeout extensions), and stops after a sleep timer (3 hours by default).

During unattended background passes, interactive Supervisor question tools are stripped and `Ask`-mode macOS actions are withheld unless covered by a standing grant, so background runs never hang. In direct chat with the Autovisor, it can ask interactive multiple-choice forms and request live approvals. Switch its driver to **External Agent (MCP)** to let your own coding agent supervise instead.

**Native macOS Integrations (opt-in, Autovisor-only):** Off by default, the local built-in Autovisor can read and manage **Calendar** events, manage and complete **Reminders**, and read **Contacts** (read-only); worker roles and external agents never receive these tools. Enable them in **Autovisor Setup** (`Read` or `Read & Write` for Calendar and Reminders, with Privacy & Security deep-links; writes ask and deletions stay off by default), or tune the per-action matrix (`Off` / `Ask` / `Allow` / `Auto Judge`), container allowlists, standing grants, and **Auto Judge** (+ **Ask AI**) in **Settings → Autovisor**. Its judge is **fail-closed**: turning off **Enable LLM judge** falls `Auto Judge` actions back to human Supervisor approval (`Ask`), while **Ask AI** stays available on held cards using the global model.

Verified in unit tests; live end-to-end runs against macOS Calendar, Reminders, and Contacts haven't been tested yet.

<p align="center">
  <img src="readme-assets/autovisor-macos-integrations.png" alt="NanoTeams Autovisor Setup with Built-in Model, Personal Assistant goal, and macOS integrations" width="800">
</p>

### External Agents: Claude Code, Codex, or Cursor as the Supervisor (Beta)
Your existing coding agent writes the brief and supervises while local models do the work. Enable NanoTeams's local-only MCP server in **Settings → External Agents**, add an agent, connect via HTTP or `--mcp-stdio`, and set the Autovisor driver to **External Agent (MCP)**. The agent creates tasks on allowed teams, answers their questions, reviews and closes them, and edits only its own tasks (plus Work Folder Context, if allowed).

Tested live with Claude Code using a hand-written configuration. The setup prompt and connection facts on the agent's sheet, Codex, Cursor, VS Code, Gemini CLI, and Claude Desktop haven't been tested yet, and no client has replaced Work Folder Context live yet.

### MCP Tool Servers (Beta)
Add Streamable HTTP MCP servers in **Settings → MCP Servers** for extra tools, read-only resources, and prompts (OAuth and local stdio aren't supported, and `.mcp.json` is never read). SHA-256 pinning is always active: every item waits for your approval, and server-side rewrites are withheld until re-approved. Calls default to **Manual**; **Semi-automatic** runs Always-allow and trusted read-only tools, while **Auto** delegates the rest to an isolated LLM judge that never sees the conversation. Turning off **Enable LLM judge** keeps SHA-256 pinning active and leaves Manual and Semi-automatic asking you (with **Ask AI** still available on held calls using your global model), while pinned tools in Auto run without AI review.

### Shell Commands (Bash)
Code-writing roles and every Ultra Team role can run terminal commands, including long-running ones. **Settings → Bash** separates three independent layers: **Execution** (`Off`, `Manual` by default with **Allow** / **Deny** approval cards, `Semi-automatic` for trusted/read-only commands, and `Auto`), **LLM Judge** (**Enable LLM judge**, strictness, optional judge model override — powers Auto verdicts, and when enabled also applies strictness and the model override to **Ask AI** advice), and **Sandbox** (macOS Seatbelt confinement and folder-access rules). Turning off **Enable LLM judge** keeps Seatbelt confinement, deny rules, and Manual/Semi-automatic prompts active (with **Ask AI** still available using the active role's model), while in `Auto` mode every command not blocked by a deny rule runs without AI review.

### Computer Use (Screen Control)
Granted by default to **Coding Assistant**, **Personal Assistant**, and **Autovisor** (opt-in per role in Team Editor; requires macOS Screen Recording and Accessibility permissions), Computer Use lets a role take screenshots, click, type, and scroll in other Mac apps — never targeting NanoTeams itself. Modes are `Off`, `Manual` (default), `Semi-automatic`, and `Auto`. In `Manual`, you approve clicks, keystrokes, and key presses with a target preview plus a run's first screenshot (scrolling and later screenshots run automatically), and **Watchtower** surfaces pending approvals under `NEEDS YOU`. The **LLM Judge** card appears only in `Auto` mode (Computer Use approval cards have no `Ask AI` button). In `Auto` with **Enable LLM judge** off, every action not blocked by restrictions runs without AI review, while hard **Restrictions** — never targeting NanoTeams itself, screen bounds, app allowlist, and blocked typing/key patterns — stay enforced.

### Model Benchmark
**Settings → Benchmark** measures generation speed, time to first token, and prompt prefill as medians across samples for one model or every model on every provider (a sweep including Splash hasn't been run live yet). Results build a leaderboard with run history; a sweep **unloads your models** and takes several minutes per model.

### More features

| Feature | What it does |
|---------|--------------|
| **54 Built-in Tools** | Files, terminal, git, Xcode build/test, collaboration, delegation, team generation, artifacts, image analysis, screen control, Autovisor orchestration, native macOS integrations |
| **AI Team Generation** | Local LLM designs a custom team from a one-line task |
| **Team Delegation** | A role hands a self-contained job to another team and gets the finished work back |
| **Team Meetings & Change Requests** | Roles consult teammates, hold meetings with voting, and request changes |
| **Supervisor Questionnaire** | A role or Autovisor asks several questions at once in an interactive form with recommended options |
| **Supervisor Message Queue** | Nudge a working role without stopping it |
| **Scheduled & Recurring Tasks** | Run tasks on a schedule, with timeouts that auto-pause overruns and wake Autovisor |
| **Per-Role LLM Configuration** | Each role can use its own model, server, and provider |
| **Native Tool Calling** | On Auto, uses the provider's native `tools` field when supported, otherwise teaches the format in the prompt; **Settings → LLM** can force either |
| **Vision (Image Analysis)** | Vision-capable main or role models (including on Splash) inspect images and screenshots directly in chat; text-only models use a separate model if you enable one in **Settings → Vision** |
| **Automatic Context Compaction** | Near the context limit, summarizes a role's conversation while keeping Supervisor turns verbatim |
| **Global Context & Agent Instructions** | Shared instruction box for every role, plus auto-pickup of `CLAUDE.md`, `AGENTS.md`, `GEMINI.md`, `.cursorrules`, Copilot, and Windsurf rules |
| **Agent Skills ("/" Picker)** | Type `/` to pull in skills from Claude Code, Codex, Cursor, Gemini CLI, GitHub Copilot, Windsurf, and OpenCode, plus approved MCP prompts |
| **Improve Prompt** | Rewrites a rough draft with your local model; undo restores the original |
| **Documents In & Out** | Reads PDF, DOCX, RTF, XLSX, PPTX, and ODT; exports to PDF, Word, or RTF |
| **Universal & Exploratory Search** | Regex/glob and keyword search (case-insensitive by default, with case-sensitive, match-count, and filename regex options) across code, docs, slides, and HTML, plus opt-in on-device semantic search via LM Studio embeddings |
| **Quick Capture (`⌃⌥⌘0` / `⌃⌥⌘K`)** | Floating overlay with **Tasks \| Autovisor** tabs to create tasks, answer questions, or message Autovisor from any app, plus **Context Capture (`⌃⌥⌘K`)** for selected text or files |
| **Private Voice Dictation** | On-device, multilingual, offline (macOS 26+) |
| **Compact Terminal UI** | Collapsible sidebar (`⌃⌘S`), bottom status bar with model quick-picker and Command Palette (`⌘K`), `⌘1` Watchtower / `⌘2` Autovisor / `⌘3` Active Task, **Graph \| Inspector**, compact windows down to 440×360 |
| **Custom Teams** | Build your own teams; import and export them as JSON |
| **24 Built-in Themes** | 15 dark and 9 light palettes plus **System**, calibrated for WCAG AA text contrast (`≥ 4.5:1`) |

<p align="center">
  <img src="readme-assets/themes-showcase.png" alt="NanoTeams Team Board windows shown in Dark, OLED, Blush, and Forest built-in themes" width="800">
</p>

**[Download NanoTeams](https://github.com/jmstajim/NanoTeams/releases/latest/download/NanoTeams.app.zip)** — free & open-source (MIT) — works with the Ollama, LM Studio, or Splash models you already run.

## Privacy & Security

NanoTeams never sends your code, files, or prompts off your Mac unless you connect an MCP server or turn on **External Agents**. By default, its only outbound call is a daily version check, which you can disable. There is no telemetry and no account.

**MCP tool servers** receive a handshake, tool/resource/prompt list requests (with any token or headers you configure), prompts you pick from `/`, and only approved tool calls.

**External agents** holding an External Agents token can read:
- tasks they create in full (artifacts, replies, transcripts including your messages, and written file lists — so anything those roles read can reach the agent);
- via `task_changes`, complete diffs of every file changed in the work folder while one of their tasks ran (kept until you delete the task);
- in the open folder, every top-level task's title, status, questions, errors, and schedule, the folder path, Autovisor goal and memory, Work Folder Context, models, allowed teams, and approval settings.

An authorized agent can also replace your Work Folder Context (which your own tasks read too) with no prior version kept. If the agent uses a cloud model, any of this may reach its provider. **Settings → External Agents** and **Settings → MCP Servers** display their risks and an as-is disclaimer on first visit.

**Native macOS Integrations.** Calendar, Reminders, and Contacts access is opt-in, off by default, and gated by macOS Privacy & Security permissions. Only the local built-in Autovisor receives these tools (worker roles and external agents never do), and tool calls execute locally. However, anything the Autovisor writes into its standing memory or a managed task brief is readable wherever that memory or task is shared — including by worker roles on that task or an enabled external agent.

**Sandbox & Independent Controls.** File access is limited to your work folder, and terminal, screen-control, and MCP tools ask before acting by default. **LLM Judge** toggles are independent of OS confinement and hard restrictions: turning off an AI judge never turns off Seatbelt sandboxing, deny rules, SHA-256 MCP pinning, or Computer Use restrictions (and for macOS Integrations, turning the judge off fails closed back to `Ask`). A macOS Seatbelt sandbox confines `bash` writes to your work folder and away from credentials and agent tokens; `run_xcodebuild`, `run_xcodetests`, and git tools run outside it as the developer toolchain requires.

<p align="center">
  <img src="readme-assets/local-security-controls.png" alt="NanoTeams Bash settings showing Execution mode, LLM Judge toggle, and Seatbelt folder access" width="800">
</p>

## Built-in Teams

NanoTeams ships with 9 built-in teams. Start with one, then customize it or generate your own.

| Team | Description |
|------|-------------|
| **Coding Assistant** *(default)* | Dialog-first coding companion with files, git, and Xcode tools |
| **Coding Agent** | Hybrid coding agent: edits files itself for small changes, delegates complex implementation to a chosen team |
| **Personal Assistant** | Conversational AI helper for any task |
| **FAANG Team** | Full product pipeline: PM → UX → Engineering → Code Review → SRE → Release |
| **Engineering Team** | Lean pipeline: Tech Lead → Engineer → Code Review → Release |
| **Ultra Team** | Change pipeline on any stack: brief and critique, two competing designs, two adversarial critiques, one writer, diff review, and verified build |
| **Startup** | One engineer you direct, minimal process, fast iteration |
| **Quest Party** | Four specialists build a fantasy world, then the Quest Master runs an interactive adventure where you are the hero |
| **Discussion Club** | Five distinct personalities debate any topic in a multi-agent discussion |

## How do roles work?

Every role is one of three types:

- **Producing** roles deliver artifacts and finish once submitted (FAANG, Engineering, Ultra, Startup).
- **Chat** roles produce no artifacts and talk with you until paused or closed (Personal Assistant, Quest Master).
- **Observer** roles join team meetings when invited (four of Discussion Club's five personalities).

## Running on Splash

[Splash](https://github.com/incoai/splash) is Inco AI's open-source inference engine for Apple silicon (M3 or newer, macOS 26.4+, at least 36 GB unified memory; 48 GB+ recommended). Two ways to use it:

- **Inside LM Studio:** install **Splash (Metal)** under **Settings → Runtime → Experimental backends** (LM Studio's [setup guide](https://lmstudio.ai/blog/splash-engine) mentions Bionic, but regular LM Studio includes the same backend).
- **Directly:** run Splash 1.7.4+ via `splash serve` (default `http://127.0.0.1:8000`) and select **Splash** in **Settings → LLM**.

A Splash server serves one model until restarted. NanoTeams auto-selects the served model (keeping an explicit matching `--served-model-name` alias) across status checks, Test Connection, Refresh, role steps, one-shot calls, and a single transparent retry on mid-step restarts (`404 model_not_found`), while rejecting a different server on that address. Single benchmarks adopt the served model before starting; multi-model sweeps reject stale names so leaderboard rows stay accurate. Add `--api-key` as the API token in **Settings → LLM** if configured.

Exploratory Search still needs LM Studio for embeddings, and Downloaded Models can't list or delete Splash models. Tested live on Splash 1.7.4 with a chat team in both tool-calling modes plus one benchmark run; a server started with an API key and a restart with another model while a role runs haven't been tested live yet.

## My Current Stack

Right now I run **[LM Studio](https://lmstudio.ai)** with **[Splash](#running-on-splash)** using Inco AI's Splash builds of two Qwen models with draft models for speculative decoding:

| Model | Hugging Face | LM Studio shows |
|-------|--------------|-----------------|
| **qwen3.6-35b-a3b-splash** | [incoai/Qwen3.6-35B-A3B-Splash](https://huggingface.co/incoai/Qwen3.6-35B-A3B-Splash) | Vision · Tool use · Reasoning |
| **qwen3.8-27b-splash** | [incoai/Qwen3.8-27B-Splash](https://huggingface.co/incoai/Qwen3.8-27B-Splash) | Vision · Tool use · Reasoning |

NanoTeams works with any model in Ollama, LM Studio, or Splash; use [Model Benchmark](#model-benchmark) to compare speeds on your Mac, or [open an issue](https://github.com/jmstajim/NanoTeams/issues) if you'd like better support for a specific model.

## Build from Source

```bash
git clone https://github.com/jmstajim/NanoTeams.git
cd NanoTeams
xcodebuild -project NanoTeams.xcodeproj -scheme NanoTeams -configuration Release build
```

## FAQ

### Is NanoTeams a local, offline alternative to Cursor, Claude Code, Codex, or GitHub Copilot?
Yes. It runs on local models in Ollama, LM Studio, or Splash with no account, API key, or subscription, and works offline after the first download. It also pairs with them via [External Agents](#external-agents-claude-code-codex-or-cursor-as-the-supervisor-beta) (beta), where an external coding agent such as Claude Code can hand tasks to your local team. It's a native Mac app, not a CLI or VS Code extension.

### Can NanoTeams run autonomously?
Yes. Turn on the **Autovisor** with a goal and a local model creates, schedules, answers, reviews, and closes tasks across your work folder (with a 3-hour default sleep timer and opt-in macOS Calendar, Reminders, and Contacts), or switch its driver to **External Agent (MCP)** to let an external coding agent such as Claude Code (beta) supervise instead.

### Is NanoTeams free?
Yes — open-source (MIT) with no subscriptions, API keys, or usage limits. You only pay for your Mac hardware.

### Do I need an internet connection?
No, after downloading Ollama, LM Studio, or Splash and a model. An MCP tool server you reach over the network, or a cloud-backed external agent, still needs that network.

### Why use NanoTeams instead of a hosted AI assistant?
Hosted assistants run massive frontier models in the cloud and are excellent at what they do. NanoTeams is for when your code or data can't leave the machine, when you don't want a subscription or per-token bill, or when you want specialized roles and artifact pipelines around whichever local model you prefer.

## Support

For questions, issues, or feature requests, [open an issue](https://github.com/jmstajim/NanoTeams/issues) or reach out via [email](mailto:gusachenkoalexius@gmail.com) · [LinkedIn](https://www.linkedin.com/in/jmstajim/).

---

**If NanoTeams is useful, [⭐ star the repo](https://github.com/jmstajim/NanoTeams)** — stars help other local-LLM developers find it. For release notifications only, use **Watch → Custom → Releases**.

**[Download for macOS](https://github.com/jmstajim/NanoTeams/releases/latest/download/NanoTeams.app.zip)** · [Get started](#getting-started) · [All releases](https://github.com/jmstajim/NanoTeams/releases)
