# Console TTS

Optional text-to-speech for hub→operator console replies.

## Switch

- **Where:** Topbar auth controls — `TTS` toggle button (next to Library / Company).
- **Default:** **ON** — a fresh browser profile (no stored preference) starts with TTS on; an explicit choice always wins.
- **Persistence:** `localStorage` key `bizagent.tts.enabled` — `"1"` = explicit ON, `"0"` = explicit OFF (stored, not removed, so OFF survives reload), absent = default ON.
- **Scope:** Browser-local only (no registry/server setting for the toggle).

## Engine

Preferred path (when the local service is up):

1. Browser → control plane `POST /api/tts/synthesize` (auth cookie).
2. Control plane → **oddbeaker-tts** HTTP service (`POST <BIZAGENT_TTS_URL>/synthesize`; the installer writes the host's LAN IP, e.g. `http://192.168.1.10:9201` — on WSL it defaults to `http://127.0.0.1:9201` because the WSL NAT IP is ephemeral).
3. Browser plays the returned WAV via `GET /api/tts/audio/<file>.wav` (proxied from oddbeaker-tts cache).

Fallback (service down / synthesize error):

- Browser `speechSynthesis` (same preprocess + interrupt rules).

Package: **oddbeaker-tts** (Oddbeaker Framework, Kokoro). Import `oddbeaker_tts`; CLI `oddbeaker-tts` / `ob-tts`. BizAgent does **not** embed the model in Node — HTTP client only.

## Install / run oddbeaker-tts

**Preferred:** the BizAgent installer and `scripts/upgrade.sh` call
`scripts/install-oddbeaker-tts.sh`, which clones/installs the package (venv +
`[runtime]` extras), starts a user systemd unit or nohup daemon on port 9201
(binds `0.0.0.0` by default so other devices on the LAN can reach it;
`BIZAGENT_TTS_BIND=127.0.0.1` keeps it loopback-only), prompts for a voice, and
writes `BIZAGENT_TTS_VOICE` + `BIZAGENT_TTS_URL` (default
`http://<LAN-IP>:9201`; on WSL `http://127.0.0.1:9201`) into hub
`.bizagent/env` (never clobbers an existing
voice unless `--force-voice`).

```bash
# Fresh install (automatic during install.sh after clone)
# Non-interactive:
#   BIZAGENT_TTS_VOICE=af_heart BIZAGENT_NONINTERACTIVE=1 bash install.sh
# Skip TTS:
#   BIZAGENT_SKIP_TTS=1 bash install.sh

# Manual / repair on an existing hub:
scripts/install-oddbeaker-tts.sh --hub /path/to/hub --prompt-voice
# Upgrade path (offers install when :9201 unhealthy):
scripts/upgrade.sh --hub /path/to/hub --with-tts
```

Source resolution order: `BIZAGENT_TTS_SOURCE` → existing
`~/.bizagent/oddbeaker-tts` → sibling `../oddbeaker-tts` checkouts → SSH
`OddbeakerLLC/oddbeaker-tts` (HTTPS may 404 while the repo is private).

**One daemon per host on port 9201.** If Jobe (or another product) already owns
port 9201, the helper detects `/health` and does **not** start a second
process — BizAgent shares it.

```bash
# Manual start only if nothing is listening on 9201:
~/.bizagent/oddbeaker-tts/.venv/bin/oddbeaker-tts --host 0.0.0.0 --port 9201
# or: systemctl --user enable --now oddbeaker-tts.service
```

### Cache

| Environment | `ODDBEAKER_TTS_CACHE_DIR` |
|-------------|---------------------------|
| Appliance   | `/var/cache/oddbeaker-tts` |
| Dev default | `~/.cache/oddbeaker-tts` |

### BizAgent env knobs (hub `.bizagent/env` or process env)

| Variable | Default | Purpose |
|----------|---------|---------|
| `BIZAGENT_TTS_URL` | `http://<LAN-IP>:9201` (installer-detected; `127.0.0.1` on WSL) | oddbeaker-tts base URL |
| `BIZAGENT_TTS_HOST` | detected LAN IPv4 (unused on WSL — loopback default) | Advertised host for the URL |
| `BIZAGENT_TTS_BIND` | `0.0.0.0` | Address the daemon binds (`127.0.0.1` = loopback-only) |
| `BIZAGENT_TTS_VOICE` | _(service default, usually `af_heart`)_ | Optional voice id override |
| `BIZAGENT_TTS_TIMEOUT_MS` | `20000` | Upstream synthesize timeout |

oddbeaker-tts itself also honors `ODDBEAKER_TTS_HOST`, `ODDBEAKER_TTS_PORT`, `ODDBEAKER_TTS_CONFIG`, `ODDBEAKER_TTS_CACHE_DIR`.

## Control-plane API (authenticated)

| Method | Path | Notes |
|--------|------|--------|
| `GET` | `/api/tts/health` | `{ available, url, engine_loaded, ... }` — never 5xx solely because upstream is down |
| `POST` | `/api/tts/synthesize` | Body `{ text, voice?, speed?, raw? }` → `{ audio_url, duration_ms, text_spoken, ... }` |
| `POST` | `/api/tts/normalize` | Body `{ text, provider?, model? }` → `{ text }` — AI spoken-form rewrite (Library Listen); LLM-backed, 20 s timeout, FIFO cache; a plausibility guard rejects empty, runaway-length (cap `input×2+120`, floor 400), or markdown-structure-growing rewrites (2026-12-27); failure → caller falls back to raw text |
| `POST` | `/api/tts/summarize` | Body `{ text }` → `{ summary }` — tts-summarizer sidecar proxy (35 s timeout); any failure → `{ summary: null }`. Retired from the console reply path (2026-11-30); kept for the standalone sidecar |
| `GET` | `/api/tts/audio/<file>.wav` | Proxied WAV from oddbeaker-tts cache |

`audio_url` is rewritten to the control-plane path so the browser never talks to :9201 directly.

## What is spoken

- New **hub** replies only (`role === 'hub'`), after the conversation view is primed.
- Skips user messages, status/launch-ack/thinking, and empty bodies.
- Initial conversation load and conversation switches **do not** read history aloud.
- **Full hub reply always renders in the console UI** (markdown). TTS markers are unwrapped, not hidden as a separate spoken-only block.
- **TTS prefers a markdown ` ```tts ` fence** when present in the hub reply body:
  - Speaks **only** the fence body — up to **two complete sentences**.
  - Renderer **drops the fence markers** and keeps the inner prose so it flows with the rest of the reply (not rendered as a code block).
  - Body after the fence is never spoken.
- **Legacy HTML `<tts-summary>…</tts-summary>`** still accepted: unwrap tags, keep inner text on screen, speak ≤2 sentences from the body.
- **Else a leading labeled TLDR** when the hub reply opens with `**TLDR:**` / `TLDR:` / `**TL;DR:**` / `TL;DR:` (case-insensitive):
  - Speaks **only** that labeled block — up to **two complete sentences**; the label word itself is not spoken.
  - Body after the TLDR block is never spoken.
- **No fence/tag/TLDR → up to two complete lead sentences** — never a mid-sentence word/char clip, never the full multi-paragraph body:
  - Light scrub of markdown/noise (fences, tables, filenames, SHAs, backticks) **inside** those sentences is OK; paths are spoken, not dropped; each grammatical sentence stays whole.
  - Sentence boundary = real `.` `!` `?` end (no em-dash / word-count / char-budget cuts for the spoken unit).
- No usable summary → minimal fallback *“Reply ready — see the console.”* (never dumps full text, never a partial sentence). Toggle confirmation still uses `raw: true` (“Text to speech on.”).
- **TTS summary lock (2026-12-25, `c702d54`).** The hub runtime prompt now requires a two-sentence spoken TL;DR in a ` ```tts ` fence at the top of EVERY operator reply — short replies may be just the bubble, never skipped — so the fence path above is the norm and the TLDR/lead-sentence/fallback paths below remain only for legacy replies or non-hub callers.
- **AI spoken-form normalization (2026-11-30).** Summary-bubble text (fence body, TLDR block, or inline lead sentences) goes through the same normalization layer as Library Listen (`POST /api/tts/normalize`) before synthesis — decimals, numbers-with-units, slash pairs, paths, clock times are read as spoken form. Plain prose with no digits/symbols skips the LLM (zero added latency); any failure speaks the un-normalized summary — normalization never blocks or degrades speech. **Hallucination guard (2026-12-27, `e610304`):** a rewrite is discarded when it is far longer than the summary it was asked to translate (server cap `input×2+120`, floor 400; client mirror guard `>input×2+80`) or grows markdown structure the prose input lacks (``` fences, `**` bold) — the un-normalized summary is spoken instead, which always matches the on-screen bubble. The tts-summarizer sidecar is no longer called from this path (its proxy route remains for the standalone sidecar).
- Client helpers: `extractTtsSummaryTag` (```tts fence + legacy tag) + `extractLabeledTldr` + `buildSpokenSummary` + `ensureSpokenSentence` (hub replies) + retained `buildSpokenText` / `cleanLineForSpeech` (lighter Jobe-style path kept for non-summary callers). `clipSpokenHeadline` removed.
- **Tilde approximations (speak string only):** `~280` / `~ 280` → “about 280”; `10~20` → “10 to 20”. Applied in `scrubDenseSpeechTokens` (before path/punct wipe) and again in `pronounceForSpeech`. Home paths still require `~/…`. On-screen markdown still shows `~`.
- **Slash-separated alternatives (speak string only):** `keep/delete` → “keep or delete” (also `and/or` → “and or”). Applied in `scrubDenseSpeechTokens` (before path/punct wipe) and again in `pronounceForSpeech`. Guarded so multi-segment paths (`/a/b`, `a/b/c`, `~/x`) still hit the path wipe. On-screen markdown still shows the slash.
- **Slash/colon tokens (speak string only, 2026-11-19):** shared `pronounceSlashColonTokens` runs in both scrubbers before the path wipes (and is idempotent). numeric/numeric slash → fraction/ratio “of” (`3/5` → “3 of 5”, `3.5/10` → “3 point 5 of 10”); 3+ numeric segments (dates like `11/19/2026`) → “slash” join; 3+ word chains comma-join (`this/that/other` → “this, that, other”); clock times → words (`12:34:56` → “twelve hours, thirty four minutes, fifty six seconds”, `12:34` → hours/minutes); ratio-shaped colons → “by” (`16:9`, `9:16`, `16:10`, `1920:1080` — known aspect-ratio whitelist plus single-digit tails); unit slashes expand (`km/h`, `m/s`, `MB/s` vs `Mb/s` bits/bytes by case); `w/` → “with”, `c/o` → “care of”; idioms `24/7`, `24/7/365`, `50/50`, `9/11`. Guards keep absolute paths, `dir/file.ext` filenames and hyphenated paths on the `pathToSpeech` route. Version chains now read fully: `3.2.1` → “3 point 2 point 1”. On-screen markdown unchanged.
- **Filesystem paths (speak string only):** paths are spoken instead of dropped — `/workspace/viewlog.sh` → “workspace viewlog dot sh”; `~/a/b` → “home a b”; `C:\x\y.txt` → “C drive x y dot txt”. Handled in `scrubDenseSpeechTokens` via `pathToSpeech` (replaces the old path wipe). On-screen markdown still shows the raw path.
- **Dotted tokens (speak string only):** `pronounceForSpeech` after summary/build — numeric `3.14` / `v2.0` → “point”; no-space hostnames/`file.tar.gz` → “dot” (`beakerboard.net` → “beakerboard dot net”). Sentence-ending `. ` unchanged. `splitSpeechSentences` protects no-space dots so domains are not false sentence breaks, and (2026-11-26) abbreviation periods followed by a space: known abbreviations (`vs.` `etc.` `e.g.` `i.e.` `cf.` `approx.` `Dr.` `Mr.` `Mrs.` `Ms.` `St.` `No.` `Jr.` `Sr.` + more) never end a sentence, and a period followed by a space + lowercase continuation word (“vs. that”, “etc. however”) stays in-sentence; a capitalized word after an unlisted period still splits. Optional: strip `https://` and path from leftover URLs. On-screen markdown unchanged.
- Server path sends **preprocessed** text with `raw: true` so oddbeaker-tts does not double-process. (Upstream can still preprocess if `raw` is false.)
- Jobe is unchanged; BizAgent TLDR/first-sentence summary mode is console-only (`speakTtsText(..., { summary: true })`).

## Library Listen (document reader)

The Library tab's document viewer has a **Listen/Stop** toggle (`library.html` +
`control-plane/public/library.js`) that reads the open document aloud.

- **Server TTS only.** Speech is synthesized through the control-plane `/api/tts`
  proxy (oddbeaker-tts/Kokoro) with the install-time voice (`BIZAGENT_TTS_VOICE`).
  Browser `speechSynthesis` is **not** used and is **not** a fallback — if the
  service is down or the voice is missing, the viewer shows a visible
  `Listen unavailable: …` status message. (This differs from console chat TTS,
  which keeps a browser-voice fallback.)
- **Markdown noise stripped before speaking** (`libraryMarkdownToSpeechText`):
  fenced code blocks are dropped; links/images keep their text and drop URLs;
  heading/quote/list markers are removed; emphasis/inline-code markers are
  unwrapped; tables, raw HTML and bare URLs are cleaned up.
- **Starts at the first visible word.** At click time the viewer walks the
  preview's visible text nodes (`libraryVisibleTextNodes`) and maps them onto the
  cleaned speech text with a whitespace-insensitive loose match
  (`libraryLooseFind`), so reading resumes from the scrolled position — never
  from the top. Offset 0 is used only when nothing visible matches (e.g. the
  viewport is inside a code fence).
- **Seamless streaming playback.** The first two sentences of the start-offset
  text are synthesized as **one** request (`librarySplitLeadIn`) and played as a
  single seamless clip; the remainder is chunked into ≤220-char sentence-sized
  pieces (`libraryChunkSpeechText`) played from a rolling one-ahead queue —
  the next clip's WAV is synthesized **and** fetched into a ready Blob
  (`libraryPreloadChunk`) while the current clip plays, so playback continues
  with no load gap. Sentence splitting protects dotted tokens and abbreviation
  periods (`libraryProtectDots`, same rules as the console splitter): `3.14`,
  `beakerboard.net`, `vs.`, `e.g.`, `Dr. Smith` and lowercase continuations
  ("etc. however") never end a sentence; a capitalized word after an unlisted
  period still does. If synthesis falls behind mid-document, a brief
  `Listen: buffering…` status note shows and playback waits (text is never
  skipped); the note clears on resume and does not fire for the initial
  lead-in load.
- **AI spoken-form normalization (2026-11-28).** Before synthesis, chunks
  containing digits or symbol-prone tokens go through an LLM rewrite
  (`POST /api/tts/normalize`, one-ahead preloaded like the audio) so the
  document is read the way it is meant to be read: decimals and numbers-with-units
  ("1.75 GB"), compound number words ("7-billion-parameter"), slash pairs
  ("and/or", "input/output"), paths/identifiers, clock times vs elapsed
  durations (context decides), and common abbreviations — never summarized,
  never omitted. Plain prose with no digits/symbols skips the LLM (zero added
  latency). Any failure falls back to the raw text with a visible warning that
  auto-clears after ~6 s — never garbled silence. The server-side plausibility
  guard (2026-12-27: length cap + markdown-structure rejection) also protects
  Listen chunks; the client mirror guard is console-summary-only.
- **Stop conditions:** the Listen/Stop toggle, opening another document, and
  page unload (`pagehide`/`beforeunload`) all stop playback instantly.

## Interrupt behavior

- New speakable hub reply cancels any in-flight utterance **and** HTMLAudio / Web Audio playback, then speaks the new text.
- Turning TTS **off** hard-stops immediately: bumps play generation, cancels synth **without** resume, stops BufferSource / HTMLAudio, and **suspends** the AudioContext so a late `source.start()` after an in-flight decode cannot be heard. `ttsEnabled` is cleared first so async synthesize/play paths bail before starting audio. No browser `speechSynthesis` fallback while disabled.
- Turning TTS **on** resumes AudioContext under the click gesture and speaks the confirmation phrase.
- Sending a user message cancels in-flight speech (avoids talking over the next turn).
- Persistence: ON sets `bizagent.tts.enabled = "1"`, OFF sets `"0"` — an explicit OFF is stored (not removed), so it wins on reload. Hard-refresh restores the chosen state (still needs one click to re-unlock autoplay — see Autoplay / unlock).

## Multi-reply reliability (Kokoro + browser)

**Root cause (2026-08-24 silence after toggle):** when a hub turn finished, the thinking SSE `done` handler called `loadConversation()`, which always reset `ttsPrimed` and `stopTtsSpeech()`. The new hub reply was then treated as the baseline (not spoken), and any in-flight Kokoro WAV was cancelled. Toggle confirmation still worked because it does not go through that path.

**Fix:** thinking `done` / stop use `softReloadConversation()` → `applyConversation()` only (no TTS baseline reset, no forced stop). Hard `loadConversation()` still baselines on open/switch so history is not read aloud.

## Unwanted browser fallback (2026-08-26)

**Root cause:** when oddbeaker-tts was healthy, `POST /api/tts/synthesize` succeeded and returned a proxied WAV URL, but async hub replies (and often the toggle confirmation after the network round-trip) called `HTMLAudioElement.play()` **outside** the original user-gesture window. Chrome rejected play (`NotAllowedError` / autoplay). `speakTtsText` treated that as “server failed” and fell through to `speechSynthesis` — so the operator heard the built-in browser voice even though Kokoro had already synthesized audio. A secondary footgun: `bindTtsToggle()` probed `/api/tts/health` before login (401), which could sticky-cache `ttsServerAvailable = false` and skip Kokoro entirely until reload.

**Fix (client only — oddbeaker-tts unchanged):**

1. **Web Audio unlock** on toggle ON (`AudioContext.resume()` under the click).
2. **Fetch WAV as ArrayBuffer** (cookie’d) and play via **`decodeAudioData` + BufferSource** (gesture-unlocked context survives async synthesize). HTMLAudio blob URL is secondary.
3. **No `speechSynthesis` after successful synthesize** — play-only failures stay on the Kokoro path (silent + one console warn) instead of switching engines mid-session.
4. **Browser fallback only** on real transport/API failure (health down, synthesize 5xx, network).
5. **Probe after session** (`boot` / toggle ON), not at script bind; sticky-false **re-probes after 15s**.

## Last-word cutoff (2026-08-29)

**Symptom:** operator heard every word of the spoken utterance except the final one.

**Causes (client only — oddbeaker-tts WAV already contained the last word + ~500ms tail silence):**

1. **`scrubDenseSpeechTokens`** stripped a lone trailing connector (`on` / `for` / `in` / …) before synthesize, so phrases like “Text to speech on.” became “Text to speech.”
2. **Web Audio `BufferSource`** could still clip the final phoneme at `onended` on some Chromium builds; playback now pads ~200ms of silence after the decoded buffer.
3. **Browser `speechSynthesis` fallback** pads a trailing pause so Chrome does not eat the last syllable.

First-sentence selection is unchanged by the pad (still the complete sentence 1 only).

## Multi-reply reliability (browser fallback)

Chrome `speechSynthesis` historically went silent after the first hub reply. Mitigations in `app.js` (fallback path only):

1. **Retain utterance objects** (`ttsCurrentUtterance` / `ttsUtteranceQueue`) so GC cannot kill mid-session speech.
2. **`resume()` after every `cancel()`** and before every `speak()` (cancel leaves `paused=true`).
3. **Chunk long text** (~180 chars at sentence boundaries) and queue chunks with retained refs.
4. **Keepalive** every 4s: if `speaking && paused`, call `resume()` (Chrome long-utterance stall).
5. **Idle retry:** if `speak()` leaves the synth idle, re-`speak` once after 50ms.
6. **Debug:** `localStorage.setItem('bizagent.tts.debug','1')` then reload → `[bizagent TTS]` console traces (enabled/paused/speaking/voices/gen/server).

## Autoplay / unlock

Browsers often block both `speechSynthesis.speak()` and `HTMLAudioElement.play()` without a user gesture. Console TTS:

1. **On toggle ON (click):** cancel/resume synth, **resume AudioContext**, play a tiny silent WAV, then speak “Text to speech on.” via Kokoro (Web Audio). Browser `speechSynthesis` only if `:9201` / proxy is actually down.
2. **Hub replies (async):** same Web Audio path — no gesture required after toggle unlock.
3. **Missing engines:** button title explains; first failure logs once to the browser console (includes synth snapshot). Toggle title shows `· oddbeaker-tts` when server path is preferred.

Restoring TTS from `localStorage` on reload does **not** auto-prime (no gesture yet). Click the TTS button off→on once after reload if speech is silent. After that, **every** new hub reply should speak via Kokoro without re-toggling when `:9201` is up.

**Default-ON with no gesture yet (2026-11-08):** a fresh profile starts ON, so the
first hub reply may be spoken before any click has happened. In that state a
play-only failure (autoplay-blocked Web Audio / HTMLAudio) falls back to browser
`speechSynthesis` — `ttsPlayFailureAllowsBrowserFallback()` — and if neither engine
can speak the toggle shows the existing unavailable state
(`TTS on by default — click TTS once to unlock speech`) instead of failing
silently. After the first click primes the tab, play-only failures stay on the
Kokoro path exactly as before. The toggle title carries
`· click once to unlock speech` until a gesture happens, and `index.html` static
markup paints the default-on state (`aria-pressed`/`aria-checked` true, label
`TTS ✓`) so first paint matches `updateTtsToggleUi()`.

## Verify

```bash
# 1. Service up (shared host port)
curl -sS http://127.0.0.1:9201/health
# → {"status":"ok","engine_loaded":true|false}

# 2. Control plane proxy (must be logged in — use browser session cookie)
curl -sS -b 'bizagent_session=…' http://127.0.0.1:8787/api/tts/health
# → {"ok":true,"available":true,"url":"http://127.0.0.1:9201",...}

# 3. UI: hard-refresh console → enable TTS → hear Kokoro confirmation (not OS voice).
#    Fresh profile (no localStorage key) → toggle already reads "TTS ✓" at first
#    paint; click once to unlock speech. Turning it OFF stores "0" and a reload
#    keeps it OFF.
#    Toggle title should include "oddbeaker-tts". Send a message → hub reply also Kokoro.
#    Debug: localStorage.setItem('bizagent.tts.debug','1'); reload → look for
#    "[bizagent TTS] server webaudio play" (not "server speak failed → browser").
# 4. Stop oddbeaker-tts → next speak uses browser speechSynthesis; restart service
#    → within ~15s or toggle OFF/ON, Kokoro is preferred again.
```

## Browser / OS limits (fallback only)

- Requires `window.speechSynthesis` and at least one installed system/browser voice when the server path is down.
- Remote desktop, locked-down VMs, headless, or some Linux installs may report an empty voice list.
- Quality and voice choice vary by OS when falling back; Kokoro quality is consistent when oddbeaker-tts is up.
- Tab must stay open; background-tab throttling can delay or pause speech.
- Edge case: if Web Audio decode/play fails after a good synthesize (corrupt WAV, suspended context never unlocked), console stays silent rather than switching to browser voice — re-toggle TTS ON to re-unlock.
