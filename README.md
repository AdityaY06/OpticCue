# OpticCue — by SinOfGreed

![Downloads](https://img.shields.io/github/downloads/AdityaY06/OpticCue-Releases/total?style=for-the-badge&color=10b981)
![Latest Release](https://img.shields.io/github/v/release/AdityaY06/OpticCue-Releases?style=for-the-badge)
![Stars](https://img.shields.io/github/stars/AdityaY06/OpticCue?style=for-the-badge)
![macOS](https://img.shields.io/badge/macOS-14%2B%20Universal-black?style=for-the-badge&logo=apple)

Native macOS menu-bar vision overlay built with **Swift 6**, **ScreenCaptureKit**, **Apple Vision OCR**, and multi-provider LLM grounding (Gemini, Groq, OpenRouter, Mistral, Anthropic, any OpenAI-compatible endpoint, and on-device Gemma via Ollama).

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

1. Download `OpticCue-2.2.0.dmg` from [GitHub Releases](https://github.com/AdityaY06/OpticCue-Releases/releases/latest) and drag **OpticCue** into **Applications**.
2. Clear the macOS quarantine flag once in Terminal:

~~~bash
xattr -cr /Applications/OpticCue.app
~~~

3. Launch **OpticCue**, grant **Screen & System Audio Recording** permission, and connect a free provider in **Settings › Connections** (or install on-device Gemma in **Local AI**).

---
Built by **SinOfGreed** (`AdityaY06`).
