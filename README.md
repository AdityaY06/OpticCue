# OpticCue — by SinOfGreed

![Downloads](https://img.shields.io/github/downloads/AdityaY06/OpticCue-Releases/total?style=for-the-badge&color=10b981)
![Latest Release](https://img.shields.io/github/v/release/AdityaY06/OpticCue-Releases?style=for-the-badge)
![Stars](https://img.shields.io/github/stars/AdityaY06/OpticCue?style=for-the-badge)
![macOS](https://img.shields.io/badge/macOS-14%2B%20Universal-black?style=for-the-badge&logo=apple)

Native macOS menu-bar vision overlay built with **Swift 6**, **ScreenCaptureKit**, **Apple Vision OCR**, and multi-provider LLM grounding (Gemini, Groq, OpenRouter, Mistral, Anthropic, any OpenAI-compatible endpoint, and on-device Gemma via Ollama).

## What's New in v2.5.0

- **No more skipped questions.** Before moving on, OpticCue records the question number and text on screen, then waits for exactly one page turn (a new question number, or clearly different question text). Retries happen only after a fresh look shows the page really did not change. If the page jumps two questions ahead, OpticCue steps back with the numbered question bar or pauses and tells you. The next question is always the number on screen + 1.
- **Answers land on the right option.** Clicks now go inside the matched option row below the question (matched by letter and text, tolerant of OCR typos), and OpticCue checks that the selection actually registered before continuing. "Skip completed questions" is now off by default and only reacts to an explicit "answer saved" message.
- **More accurate multiple-choice answers.** Harder questions (NOT / EXCEPT, choose-all, code output, maths, multi-step) always go to your strongest model instead of the on-device one. The model now analyses the question and every option before picking, receives a sharper screenshot plus the question and options as text, and gets a second opinion from a stronger model when it is unsure.
- **Coding exercises finish at 100%.** When an exercise has its own Submit / Check button, OpticCue submits, reads the whole results panel (scrolling through it), and only moves on at a 100% score. Otherwise it fixes exactly the failing checks — keeping the passing ones — re-enters only the files it changed, and re-submits (up to 4 times by default). If it still isn't 100%, or the same checks keep failing, it pauses on that exercise and lists what is still failing.
- **Safer editor typing.** Modifier keys are always released after a shortcut, the editor is focused on an empty spot, and any "References" / peek popup is closed (Esc×2) before code is replaced.
- **New: Copilot and "Ask OpticCue" (⌘⇧A).** Pick how much OpticCue does in AutoPilot: **Hint & Tutor** (progressive hints, never clicks or types), **Copilot Review** (proposes the answer or a code diff; you press *Select Option* / *Apply to Editor*), or **AutoPilot Agent** (does everything and narrates each step in the run HUD). The drawer's chat knows the exercise on screen, your current code, the last failing checks and your notes. When AutoPilot pauses, a card explains why with **Apply & Re-Submit**, **Try Stronger Model** and **Retry With Hint**.
- **Auto-Input understands code workspaces.** On a multi-file web editor or a coding exercise, Auto-Input now runs the full code workflow (shown in the HUD as `Auto-Input → Web IDE`) with the strongest available coding model, instead of pasting into a single field.
- **Never pastes into the wrong file.** After clicking a file tab, OpticCue checks that the editor really switched; it will not paste CSS over `<!DOCTYPE html>` (or the reverse). It reads every tab before writing, and adds Console errors to the failing checks it fixes. Top-bar End / Back / Finish / Exit / Reset / Clear / Sign out are never clicked.
- **Sturdier runs.** OpticCue waits for loading spinners and empty pages to settle, keeps clicks on a real display across multi-monitor and Retina setups, reads dark-themed and small text more reliably, repairs slightly broken JSON from a model, gives every request a time limit (15 s for short answers, 35 s for code) before moving to the next model, and stops after 3 identical screens or 3 failed steps in a row instead of looping.
- **Workspace Profiles.** Save the frame positions, mode, assistance level and repair limit for each layout (e.g. *Web Dev Split IDE*, *MCQ Quick Review*) and switch with one click from the popover.
- **Pre-flight check.** Before an automatic run, OpticCue checks permissions, that a working model is available and that the QuestionFrame shows readable content, and offers a one-click fix.
- **Progress you can review.** The HUD shows a green check at 100% and an amber `fix 1/4` badge while repairing. The Session log shows each item's score progression (`9/23 → 23/23 in 2 passes`), and **Study Notes** exports questions, solutions, mistakes fixed and explanations as a Markdown review sheet. The Copilot drawer adds **Copy Patch** and **Re-Submit**.

## What's New in v2.4.2

- **Permissions now survive upgrades.** Builds are signed with a fixed certificate, so macOS recognises each new version as the same app and keeps your Screen Recording and Accessibility grants. (After upgrading to 2.4.2 you grant them one last time.)
- **No more "granted but still asking" loop.** On launch, OpticCue removes its own stale permission entries left by older versions, so switching it on in System Settings works straight away. If it ever happens again, **Fix Permissions** in the menu-bar popover clears them, and **Reopen OpticCue** applies a new Screen Recording grant (macOS needs a restart for that one).
- OpticCue now notices a granted permission by itself and continues, without reopening the popover.

## What's New in v2.4.1

- **Always a working default model.** OpticCue now sends a tiny test request to your top models when you connect a key, at launch, and on **Test Models Now**, and uses the fastest one that actually answers. Models with no free quota, overloaded or removed for your key are skipped automatically (each one is re-tried later).
- **Fixed: free plan sent requests with no key.** After a fresh install, the free tier could pick an old empty “Gemini” slot instead of your connected key. It now always uses a slot that has a key.
- **Hide the frames any time.** New **Hide** button on the QuestionFrame header, **Hide Frames** in the menu-bar popover, and a **⌘⇧F** shortcut to show or hide them. Hiding also stops any run.
- Settings › Connections shows which model is in use and a Working / No free quota / Busy label on each ranked model.

## What's New in v2.4.0

- **Smart AutoPilot for coding:** detects web-dev IDEs (multi-file), algorithm IDEs (Python / C++ / Java / JS / TS), MCQs and text answers in mixed sessions, and follows the on-screen `X/N` counter across sections.
- **Reads the whole problem:** reopens the Description tab, scroll-stitches statements that overflow, copies the starter code exactly and keeps its function signatures.
- **Run → read results → self-heal:** clicks the question's own Run / Submit (opt-in, on by default), parses scores, wrong answers, tracebacks and missing selectors, and repairs the code up to 2 times. Finish, Exit, Reset, Clear, Leave and Sign out are never clicked.
- **Smart Fusion (new default):** your notes, the on-device model and the API run together — a local answer your notes confirm is used instantly; otherwise answers are weighed by confidence and note evidence.
- **Per-task model routing:** fast models for MCQs, Gemini 4 Hydrogen → 3.8 Flash → 3.5 Flash-Lite for code; Gemini 3.5+ requests no longer send deprecated temperature/topP/topK.
- Optional "Skip already completed questions" to save time and quota.

## What's New in v2.3.0

- **Redesigned app:** a colourful menu-bar popover with mode tiles, a one-tap action button, a live answer card (confidence ring, copy, sources) and session stats.
- **New Settings:** sidebar sections with an Overview setup checklist, one-click free-provider cards, and quick switches for Free Mode and notes.
- **New first-run tour:** connect a free Gemini key right inside onboarding, or jump to on-device AI.
- **Livelier overlay:** answer highlights ripple in, a shimmering "Thinking…" pill, a confidence % on the badge, and a Run HUD with a progress bar and animated question counter.
- **Notifications:** get a macOS notification when Auto-MCQ / Auto-Input finishes or pauses for you (toggle in Automation).

## What's New in v2.2.0

- **Free Mode (default):** connect free Gemini / Groq / OpenRouter / Mistral keys once; every model is discovered, ranked by accuracy, speed and vision, and arranged into a free-only failover waterfall.
- **On-device AI:** one-click install of the best Gemma model for your Mac's RAM and disk; run it alone, as a fallback, racing the API, or cross-checking answers.
- **Knowledge Base:** PDF, PowerPoint, Markdown and text notes (or whole folders) with local hybrid BM25 + vector search; answers cite the note they used.
- **Auto-MCQ / Auto-Input:** verified page turns with escalating retries, Input Pin + Accessibility text-field discovery, clipboard-preserving paste and Unicode typing.
- Retired Gemini 2.5 models are migrated automatically; changing a slot's model or key clears its cooldown.

## Quick Install (Recommended)

~~~bash
brew install --cask AdityaY06/tap/opticcue
~~~

## Manual `.dmg` Install

1. Download `OpticCue-2.4.2.dmg` from [GitHub Releases](https://github.com/AdityaY06/OpticCue-Releases/releases/latest) and drag **OpticCue** into **Applications**.
2. Clear the macOS quarantine flag once in Terminal:

~~~bash
xattr -cr /Applications/OpticCue.app
~~~

3. Launch **OpticCue**, grant **Screen & System Audio Recording** permission, and connect a free provider in **Settings › Connections** (or install on-device Gemma in **Local AI**).

---
Built by **SinOfGreed** (`AdityaY06`).
