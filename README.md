# OpticCue — by SinOfGreed

![Downloads](https://img.shields.io/github/downloads/AdityaY06/OpticCue/total?style=for-the-badge&color=10b981)
![Latest Release](https://img.shields.io/github/v/release/AdityaY06/OpticCue?style=for-the-badge)
![Stars](https://img.shields.io/github/stars/AdityaY06/OpticCue?style=for-the-badge)
![macOS](https://img.shields.io/badge/macOS-14%2B%20Universal-black?style=for-the-badge&logo=apple)

Native macOS menu-bar vision overlay built with **Swift 6**, **ScreenCaptureKit**, **Apple Vision OCR**, and multi-provider LLM grounding (Gemini, OpenAI-compatible, OpenRouter, Groq, GLM).

## Quick Install (Recommended)

~~~bash
brew install --cask AdityaY06/tap/opticcue
~~~

## Manual `.dmg` Install

1. Download `OpticCue-1.0.0.dmg` from [GitHub Releases](https://github.com/AdityaY06/OpticCue/releases/latest) and drag **OpticCue** into **Applications**.
2. Clear the macOS quarantine flag once in Terminal:

~~~bash
xattr -cr /Applications/OpticCue.app
~~~

3. Launch **OpticCue**, grant **Screen & System Audio Recording** permission, and paste your API key in Settings.

---
Built by **SinOfGreed** (`AdityaY06`).
