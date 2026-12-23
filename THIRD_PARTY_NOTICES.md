# Coronagraph licenses and notices

Copyright (C) 2026 Terence.L

Coronagraph's original code is licensed under the GNU General Public License, version 3 only (SPDX `GPL-3.0-only`). The full terms are in `LICENSE`. Coronagraph comes without warranty to the extent permitted by law.

## Source and builds

[Coronagraph source](https://github.com/terencedotl/coronagraph) includes the app, XPC service, CLI, build scripts and tests. When distributing binaries, provide the complete corresponding source for that build, including any modifications and build instructions, alongside the download. Use the matching revision instead of assuming the default branch matches a particular binary.

## ChronoPicker

The macOS app uses [ChronoPicker 2.0.1](https://github.com/Kn3cht/ChronoPicker/tree/1936806e1f350d8124b4da12d1ada6acfc68aa0f) by Adam Veldhousen under the MIT License. The upstream notice and license are included verbatim in `Shared/ChronoPicker-LICENSE.txt` in the source and npm package, and in `ChronoPicker-LICENSE.txt` in the app's Resources directory.

## Provider identification

Coronagraph is an independent monitoring tool. Provider and product names identify the source of usage information or the service a user can configure. All third-party names, logos and trademarks belong to their respective owners. No affiliation, sponsorship or endorsement is implied. The software licenses below do not grant trademark rights or permission to reuse the marks for unrelated purposes.

### Provider artwork

The menu bar, quota cards and provider settings use locally bundled monochrome vector paths. They scale to fit the available space and follow the foreground color. Coronagraph does not download icons at runtime. Unknown providers use a system gauge symbol.

The table identifies the artwork sources reviewed on 2026-12-23. Links identify provenance only. The source owners retain their rights. Check the applicable brand terms before redistributing artwork or using it in marketing.

| Integration | Artwork source |
| --- | --- |
| OpenAI | [OpenAI](https://openai.com/favicon.svg) |
| Claude | [Claude](https://claude.ai/favicon.svg) |
| Antigravity | [Google Antigravity](https://antigravity.google/favicon.svg) |
| OpenCode | [OpenCode brand assets](https://opencode.ai/brand) |
| DeepSeek | [DeepSeek website](https://www.deepseek.com/) |
| Gemini | [Google Gemini artwork](https://www.gstatic.com/lamda/images/gemini_sparkle_aurora_33f86dc0c0257da337c63.svg) |
| xAI | [xAI site header](https://web.archive.org/web/20250724105706id_/https://x.ai/news/grok-3) |
| Mistral | [Mistral brand kit](https://mistral.ai/brand/) |
| Groq | [Groq](https://groq.com/favicon.svg) |
| OpenRouter | [OpenRouter glyph](https://openrouter.ai/brand/logos/transparent/glyph/svg/glyph-ink.svg) |
| Together AI | [Together AI website](https://www.together.ai/) |

The OpenAI and Groq marks omit the favicon background. Antigravity uses the silhouette without the surrounding circle and color layers. The OpenCode mark uses two foreground opacity levels. The Gemini path is normalized to cubic curves. The Mistral icon uses the black variant as its source, and the OpenRouter glyph uses the Ink variant.

### Corrections and removal requests

Please [open a branding issue](https://github.com/terencedotl/coronagraph/issues/new) with the product, asset, affected version or page, and a reference to the relevant policy. Include your relationship to the rights holder if you are writing on their behalf. Do not attach confidential correspondence or account data. For a private request, ask for a private contact channel.
