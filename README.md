<p align="center">
  <img src="readme-assets/icon.png" alt="" width="128" height="128">
</p>

<h1 align="center">NanoTeams</h1>

<p align="center">
  <b>Free, open-source AI coding agent &amp; multi-agent teams for macOS<br>— 100% local via Ollama, LM Studio, or Splash, with an autonomous supervisor</b>
</p>

<p align="center">
  <a href="https://github.com/jmstajim/NanoTeams/releases/latest"><img src="https://img.shields.io/github/v/release/jmstajim/NanoTeams?label=version" alt="Latest version"></a>
  <a href="https://github.com/jmstajim/NanoTeams/releases"><img src="https://img.shields.io/github/downloads/jmstajim/NanoTeams/total?label=downloads" alt="Total downloads"></a>
  <img src="https://img.shields.io/badge/macOS-15%2B-black?logo=apple" alt="macOS 15 or later">
  <a href="https://github.com/jmstajim/NanoTeams/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT license"></a>
</p>

<p align="center">
  <a href="https://github.com/jmstajim/NanoTeams/releases/latest/download/NanoTeams.app.zip"><img src="https://img.shields.io/badge/Download_for_macOS-0A84FF?style=for-the-badge&logo=apple&logoColor=white" alt="Download for macOS"></a>
</p>

<p align="center">
  <img src="https://github.com/user-attachments/assets/124d259d-3e5b-4fbd-b4b2-39dd8458a5ba" alt="NanoTeams: AI coding assistant and multi-agent AI teams for macOS" width="760">
</p>

**NanoTeams is a free, open-source, local-first AI coding agent and multi-agent AI team app for macOS.** It runs 100% on-device through [Ollama](https://ollama.com), [LM Studio](https://lmstudio.ai), or [Splash](https://github.com/incoai/splash) — no cloud, no API keys, no subscription, no telemetry — so the local models you already run can read and edit your files, run git and Xcode, control the screen, and coordinate specialized AI roles inside a sandboxed work folder.

Chat with the **Coding Assistant** to read and edit your files, or let the **Coding Agent** make small changes itself and hand bigger work to a full team of AI roles. The same engine drafts documents, plans projects, or runs research, and the **Autovisor** can run the whole folder on its own. Your code and ideas stay on your machine unless you connect an MCP tool server or an outside agent yourself ([what each one gets](#privacy--security)).

*Built for Mac developers who run local models in Ollama, LM Studio, or Splash and anyone whose code can't leave the machine — privacy-first, NDA, or air-gapped work.*

**[Download for macOS](https://github.com/jmstajim/NanoTeams/releases/latest/download/NanoTeams.app.zip)** · free & open-source (MIT) · [Get started](#getting-started) · [All releases](https://github.com/jmstajim/NanoTeams/releases)

## Why NanoTeams?

The goal is to make local LLMs work as fast and efficiently as possible on real tasks, so NanoTeams treats smaller models as the design constraint. Every request is shaped so your server can reuse the prompt it already processed, which keeps responses fast, and every part of the program compensates for something local models don't do well. It's a native Mac app in pure Swift/SwiftUI with zero third-party dependencies.

## Getting Started

> Requires **macOS 15.0+** (Apple Silicon recommended) and **[Ollama 0.9+](https://ollama.com)**, **[LM Studio 0.4.0+](https://lmstudio.ai)**, or **[Splash 1.7.4+](https://github.com/incoai/splash)**

1. **[Download NanoTeams.app.zip](https://github.com/jmstajim/NanoTeams/releases/latest/download/NanoTeams.app.zip)**, extract it, and drag `NanoTeams.app` into Applications.
2. **First launch:** macOS warns that it "can't verify" the app, because it isn't notarized yet. Open **System Settings → Privacy & Security → Open Anyway**.
3. Start **Ollama** or **LM Studio** with a model that fits your Mac ([what I run](#my-current-stack)), or start a [Splash](#running-on-splash) server.
4. Launch **NanoTeams**, pick your provider in **Settings → LLM**, and select a work folder (where AI roles read and write files).
5. Pick a team (**Coding Assistant** is the default), create a task, and describe what you need.

<img width="1280" height="1143" alt="NanoTeams: create a new task and select a team" src="https://github.com/user-attachments/assets/2ec90b85-d8ce-43f6-bc0f-57635761dd94" />

## Running on Splash

[Splash](https://github.com/incoai/splash) is Inco AI's open-source inference engine for Apple silicon. It needs an M3 or newer Mac on macOS 26.4 or later with at least 36 GB of unified memory (Inco recommends 48 GB or more). There are two ways to use it:

- **As LM Studio's backend:** install **Splash (Metal)** under LM Studio's **Settings → Runtime → Experimental backends**. LM Studio's [setup guide](https://lmstudio.ai/blog/splash-engine) is written for its separate Bionic app; the regular LM Studio app that NanoTeams connects to offers the same backend.
- **Directly:** start Splash 1.7.4 or later with `splash serve` (by default at `http://127.0.0.1:8000`) and pick **Splash** in **Settings → LLM**.

A Splash server serves the one model it was started with; restart it to change models. When a setting names another model, NanoTeams tells you which one the server serves and offers **Use this model** under that setting; it never switches on its own, and a role doesn't start on a model the server isn't serving. If you started the server with `--api-key`, add that key as the API token in **Settings → LLM**.

Exploratory Search still needs LM Studio for its embeddings, and the Downloaded Models card can't list or delete Splash's models. Tested live on Splash 1.7.4 with a chat team in both tool-calling modes, plus one benchmark run; a server started with an API key and a restart with another model while a role runs haven't been tested live yet.

## How does NanoTeams work?

You are the **Supervisor**: you create a task, and a team of AI roles executes it step by step based on artifact dependencies. Take the **FAANG Team**: PM writes requirements → UX researches and designs → Tech Lead plans → Engineer implements → Code Reviewer checks the code → SRE verifies production readiness → TPM writes release notes → you review and accept. Each role can read and write files, use git, build with Xcode, consult other roles, request team meetings, and delegate a sub-task to another team, all inside your work folder's sandbox.

<img width="1280" height="1047" alt="NanoTeams: team graph showing roles and artifact dependencies" src="https://github.com/user-attachments/assets/fd0da67e-212b-4713-b408-579916919ca1" />

## Features

### Autovisor: Automated Supervisor
Give the **Autovisor** a goal and a local model runs the folder while you do something else: it creates and schedules tasks, answers the questions roles would ask you, reviews finished work, and closes it, remembering what it learned. A sleep timer (3 hours by default) stops it so it can't run all night. Set its driver to **External Agent (MCP)** and your own coding agent supervises the tasks it creates instead.

### External Agents: Claude Code, Codex, or Cursor as the Supervisor (Beta)
The coding agent you already use writes the brief and supervises, and your local models do the work. Turn on NanoTeams's own MCP server in **Settings → External Agents** (it listens on this Mac only), add an agent, connect it through the local server or the `--mcp-stdio` bridge, and set the Autovisor's driver to **External Agent (MCP)**. The agent creates tasks on the teams you allow, answers their questions, reviews and closes them, and changes only the tasks it created (plus the Work Folder Context, if you allow it).

Tested live with Claude Code using a hand-written configuration. The setup prompt and connection facts on the agent's sheet, Codex, Cursor, VS Code, Gemini CLI, and Claude Desktop haven't been tested yet, and no client has replaced the Work Folder Context live yet.

### MCP Tool Servers (Beta)
Give your roles tools, read-only resources, and prompts from Streamable HTTP MCP servers you add in **Settings → MCP Servers** (OAuth and local stdio servers aren't supported, and a work folder's `.mcp.json` is never read). Every item waits for your approval, and one the server later rewrites is withheld until you approve it again. Calls are **manual by default**; Semi-automatic runs the tools you mark Always allow and, on a server you trust, the tools it marks read-only, and Auto hands the rest to an LLM judge that never sees the conversation.

### Shell Commands (Bash)
Code-writing roles and every Ultra Team role can run terminal commands, including long-running ones, in a macOS sandbox that keeps changes inside your work folder. It's **manual by default**: each command waits for your **Allow** or **Deny**, with **Ask AI** to explain it, unless you let trusted commands run on their own or hand approval to an LLM judge.

### Computer Use (Screen Control)
A role can take a screenshot, then click, type, and scroll in other Mac apps, never in NanoTeams itself; an optional allowlist limits which apps it may control. It's **manual by default**: you approve every click, keystroke, and key press with a preview of its target, plus a run's first screenshot (scrolling and later screenshots run on their own), unless you hand approval to an LLM judge.

### Model Benchmark
**Settings → Support → Benchmark** measures generation speed, time to first token, and prompt prefill as medians over several samples, for one model or every model on every provider (a sweep that includes Splash hasn't been run live yet). Results build a leaderboard with full run history; a sweep **unloads your models** and takes several minutes per model.

### More features

| Feature | What it does |
|---------|--------------|
| **51 Built-in Tools** | Files, terminal, git, Xcode build/test, collaboration, delegation, team generation, artifacts, image analysis, screen control |
| **AI Team Generation** | A local LLM designs a custom team from a one-line task |
| **Team Delegation** | A role hands a self-contained job to another team and gets the finished work back |
| **Team Meetings & Change Requests** | Roles consult each other, hold meetings with voting, and request changes |
| **Supervisor Questionnaire** | A role asks several questions at once in a form, with the answers it thinks likely |
| **Supervisor Message Queue** | Nudge a working role without stopping it |
| **Scheduled & Recurring Tasks** | Run tasks on a schedule, with a timeout that auto-pauses an overrun |
| **Per-Role LLM Configuration** | Each role can use its own model, server, and provider |
| **Native Tool Calling** | On Auto, sends tools on the provider's own `tools` field when the model was trained for tool use, otherwise teaches the format in the prompt; Settings → LLM can force either |
| **Vision (Image Analysis)** | A separate image-capable model, or your main model if you leave it empty |
| **Automatic Context Compaction** | Near the context window, a role's conversation is summarized, keeping every Supervisor turn verbatim |
| **Global Context** | One instruction box every role in every team follows |
| **Agent Instructions (CLAUDE.md & co.)** | Reads `CLAUDE.md`, `AGENTS.md`, `GEMINI.md`, `.cursorrules`, Copilot and Windsurf rules |
| **Agent Skills ("/" Picker)** | Type `/` to pull in skills from Claude Code, Codex, Cursor, Gemini CLI, GitHub Copilot, Windsurf, and OpenCode, plus approved MCP prompts |
| **✦ Improve Prompt** | Rewrites a rough draft with your local model; undo brings the original back |
| **Documents In & Out** | Reads PDF, DOCX, RTF, XLSX, PPTX, and ODT; exports to PDF, Word, or RTF |
| **Universal Search** | Keyword search across documents, slides, HTML, source code, and plain text |
| **Exploratory Search (Semantic)** | On-device search by meaning; opt-in, with embeddings from LM Studio |
| **Quick Capture** | Global hotkeys create tasks, answer questions, or attach a selection from any app |
| **Private Voice Dictation** | On-device, multilingual, offline (macOS 26+) |
| **Custom Teams** | Build your own; import and export them as JSON |
| **Themes** | Multiple built-in color themes |

<img width="1280" height="1068" alt="NanoTeams: Themes" src="https://github.com/user-attachments/assets/7391d0d4-f482-4ae2-ac42-5952cda4010a" />

**[Download NanoTeams](https://github.com/jmstajim/NanoTeams/releases/latest/download/NanoTeams.app.zip)** — free, about two minutes to your first running team.

## Privacy & Security

NanoTeams never sends your code, files, or prompts off your Mac unless you connect an MCP tool server or turn on **External Agents**. By default, its only outbound call is a once-a-day check for a new version, which you can configure or turn off entirely. There is no telemetry and no account.

**An MCP tool server** gets a handshake, requests for its tool, resource, and prompt lists (with any token or headers you set), a request for each prompt you pick from the `/` picker, and only the calls that are approved.

**An external agent** holding one of the External Agents tokens can read:
- the tasks it creates, in full: deliverables and other artifacts, replies, transcripts (including what you type into them), and the list of files the team wrote, so whatever those roles read can reach it;
- through `task_changes`, complete diffs of every file changed in the work folder while one of its tasks ran, whoever changed it (the snapshots are kept until you delete the task);
- in the open folder, every top-level task's title, status, questions, errors, and schedule (yours included), the folder's path, the Autovisor's goal and memory, your Work Folder Context, your models, the teams it may use, and your approval settings, among others.

One you allow can also replace your Work Folder Context, which your own tasks' roles read too, and NanoTeams keeps no earlier version of it to restore. If the agent uses a cloud model, it may send any of this to its cloud provider. **Settings → External Agents** and **Settings → MCP Servers** each show their risks and an as-is disclaimer on your first visit.

**Sandbox.** File access is limited to your work folder, and the terminal, screen-control, and MCP tools ask before they act by default. A macOS Seatbelt sandbox keeps `bash` changes inside your folder and away from your credentials and agent tokens; `run_xcodebuild` and `run_xcodetests` run outside it, as the developer toolchain requires, and so do the git tools.

## Built-in Teams

NanoTeams ships with 9 built-in teams. Start with one, then customize it or generate your own.

| Team | Description |
|------|-------------|
| **Coding Assistant** *(default)* | Dialog-first coding companion with files, git, and Xcode tools |
| **Coding Agent** | Hybrid coding agent: edits files itself for small changes, delegates complex implementation to a chosen team |
| **Personal Assistant** | Conversational AI helper for any task |
| **FAANG Team** | Full product pipeline: PM → UX → Engineering → Code Review → SRE → Release |
| **Engineering Team** | Lean pipeline: Tech Lead → Engineer → Code Review → Release |
| **Ultra Team** | Change pipeline on any stack: a brief and its critique, two competing designs, two adversarial critiques, one writer, diff review, and a verified build |
| **Startup** | One engineer you direct, minimal process, fast iteration |
| **Quest Party** | Four specialists build a fantasy world, then the Quest Master runs an interactive adventure where you are the hero |
| **Discussion Club** | Five distinct personalities debate any topic in a lively multi-agent discussion |

## How do roles work?

Every role is one of three types:

- **Producing** roles create deliverables (artifacts) and finish once they've submitted them all, like every role in the FAANG, Engineering, Ultra, and Startup teams.
- **Chat** roles produce no artifacts and talk with you until you pause or close the task, like the Personal Assistant or the Quest Master running your adventure.
- **Observer** roles don't run on their own; they join team meetings when invited, like four of the Discussion Club's five personalities.

## My Current Stack

My favorite stack right now is **[LM Studio](https://lmstudio.ai)** with the **[Splash](#running-on-splash)** engine, running Inco AI's Splash builds of two Qwen models, each with its own draft model for speculative decoding:

| Model | Hugging Face | LM Studio shows |
|-------|--------------|-----------------|
| **qwen3.6-35b-a3b-splash** | [incoai/Qwen3.6-35B-A3B-Splash](https://huggingface.co/incoai/Qwen3.6-35B-A3B-Splash) | Vision · Tool use · Reasoning |
| **qwen3.8-27b-splash** | [incoai/Qwen3.8-27B-Splash](https://huggingface.co/incoai/Qwen3.8-27B-Splash) | Vision · Tool use · Reasoning |

NanoTeams works with any model you can run in Ollama, LM Studio, or Splash, so on a Mac that can't run Splash, pick what fits and let [Model Benchmark](#model-benchmark) tell you which is fastest. If you have a favorite local LLM, [open an issue](https://github.com/jmstajim/NanoTeams/issues) and I'd love to make **NanoTeams** work better with it.

## Build from Source

```bash
git clone https://github.com/jmstajim/NanoTeams.git
cd NanoTeams
xcodebuild -project NanoTeams.xcodeproj -scheme NanoTeams -configuration Release build
```

## FAQ

### Is NanoTeams a local, offline alternative to Cursor, Claude Code, Codex, or GitHub Copilot?
Yes. NanoTeams runs on a local model in Ollama, LM Studio, or Splash with no account, API key, or subscription, and keeps working offline after the first download. It can also work alongside them: through [External Agents](#external-agents-claude-code-codex-or-cursor-as-the-supervisor-beta) (beta), a coding agent such as Claude Code can hand tasks to your local team. It's a native Mac app, not a CLI or a VS Code extension.

### Is NanoTeams free?
Yes. It's open-source (MIT), with no subscriptions, no API keys, and no usage limits. You only pay for the hardware your local LLM runs on.

### Do I need an internet connection?
No, after the initial download of Ollama, LM Studio, or Splash and a model. An MCP tool server you reach over the network still needs that network.

### Why use NanoTeams instead of a hosted AI assistant?
Hosted assistants run massive frontier models in the cloud and are excellent at what they do. NanoTeams is for when your code or data can't leave the machine, when you don't want a subscription or per-token bill, or when you want specialized roles and artifact pipelines around whichever local model you prefer.

## Support

For questions, issues, or feature requests, [open an issue](https://github.com/jmstajim/NanoTeams/issues) or reach out via [email](mailto:gusachenkoalexius@gmail.com) · [LinkedIn](https://www.linkedin.com/in/jmstajim/).

---

**If NanoTeams is useful, [⭐ star the repo](https://github.com/jmstajim/NanoTeams)** — stars are how other local-LLM developers find it. For release notifications without the noise, use **Watch → Custom → Releases**.

**[Download for macOS](https://github.com/jmstajim/NanoTeams/releases/latest/download/NanoTeams.app.zip)** · [Get started](#getting-started) · [All releases](https://github.com/jmstajim/NanoTeams/releases)
