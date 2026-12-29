# App Guide

Use the toolbar or ⌘1–⌘5 to switch between Studio, Create Voice, Chat, Dialogue,
and News. When enabled, Lab is available with ⌘6.

## Voices and the library

A **voice** is a reference clip + transcript (and optionally a chat persona and
acted emotion variants). Voices live in the sidebar:

- **▶** previews the reference clip; **✎** opens the voice in Create Voice's
  edit mode; **⋯** has export (`.gvoice` pack), emotion variants, and delete.
- Voices with acted variants fold their `<voice>-<emotion>` clips under a
  disclosure with a count badge.
- **Renaming is safe**: chats, emotion variants, and selection follow the
  voice automatically.
- **Seven voices come with the app**: Benson, Billie, Dot, Jeff, Marcus, Ms. Hart and
  Sonny, each with a picture, five moods and Spanish. SuperTonic, Qwen, LuxTTS and
  Pocket can speak them. Delete one and it stays deleted.
- Import `.gvoice` packs or browse the free voice catalog from the sidebar
  header buttons.

## Studio

Write a line (or switch to Script mode for multi-line batches), pick a voice
and a model in the toolbar chip, and Generate. Emotion chips, speed, and
model-specific knobs (exaggeration, temperature, direction) appear per
backend. Takes land in the History drawer (⌘Y) for replay, A/B, and export.

**Models** (one TTS resident at a time, managed from the toolbar chip):

- `qwen3-0.6b` / `qwen3-1.7b` — multilingual voice cloning
- `qwen3-design` — invent a voice from a text description (Create Voice only)
- `qwen3-custom` — direct a preset speaker with natural-language instructions
- `chatterbox` / `chatterbox-turbo` — expressive cloning; turbo is the fast one
- `fish-s2-pro` — quality-first cloning (research/non-commercial license;
  acknowledge in Settings)
- `breeze-tts-2` — BreezeBlue's Breeze TTS 2 (3B, English + Chinese, 24 kHz).
  Three ways to drive it from the same Direct pane:
  - **Clone** — pick a voice. It needs the voice's transcript, like the
    Qwen Base models; a voice without one shows the "can't speak this voice"
    warning until you add it.
  - **Design** — choose **No voice — design from Direction** at the top of
    the voice picker and write a Direction ("a warm, unhurried late-night
    radio host"); every take is a fresh speaker matching it. Generate stays
    off until there is a Direction, so a take is never a random stranger.
    Design is a Studio-bench mode: chat and Script mode speak a call per
    sentence or line, which would be a new person each time, so they ask for
    a voice instead.
  - **Direct** — pick a voice *and* write a Direction. The voice keeps its
    identity; the Direction steers tone, pace and emotion. It is the only
    model where a Direction is honored alongside a cloned voice.
  - **A voice's own Direction** — some voices need a Direction to sound like
    themselves (Benson's accent drifts British without "Speaks English with an
    Argentine accent." at CFG 2). Presets → **Make this Benson's default**
    saves the Direction and CFG with the voice. Picking the voice for Breeze
    fills them in, marked as the voice's default, and you can edit them freely.
    The setting travels in the voice's `.gvoice` pack, and the API uses it when
    a request sends no `instruct`.

  **Emotion** works in all three modes. The Emotion chips (flat → hype) and
  the **Expression** menu (whisper, angry, sad, laughing, …) are turned into
  words and appended to your Direction, because Breeze's emotion control *is*
  its instruction. If the voice has an acted take for the chosen emotion
  (`<voice>-excited`), that take is cloned instead and the emotion isn't
  added on top. Any emotion or expression adds a guided second pass, so it
  renders more slowly than a plain clone.

  Sounds come from the TAGS chips: `(laugh)` / `(sigh)` / `(cough)` /
  `(clears throat)` for English (parenthesised — a `[bracketed]` English tag
  is read aloud) and `[笑]` / `[叹气]` / `[咳嗽]` / `[清嗓子]` for Chinese.

  Advanced has Temperature, Top-p, Top-k and Repetition — Breeze's own,
  starting at its defaults (top-k 50, repetition 1.1) rather than the Qwen
  sliders' — plus **Guidance (CFG)**, default 4: how strongly a take follows
  the Direction, Emotion and Expression. Higher is more pronounced and less
  natural; 1 turns it off (and the slower guided pass with it). It does
  nothing on a plain clone with nothing to follow. **Identity strength**
  (1 = off, up to 4) pulls a cloned take harder toward the reference voice —
  for an accent or timbre that drifts — at the cost of an extra model pass
  per frame; with a Direction it weighs the voice and the Direction
  separately (upstream's dual guidance). **Fixed seed** makes takes
  repeatable, so changing one slider changes only what that slider does.
  Reset restores all of these. Settings → Models offers 4-bit (≈3.0 GB), 8-bit
  (≈4.6 GB, default) and bf16 (≈7.6 GB) from mlx-community; it needs 16 GB of
  RAM. Breeze stops at about 60 seconds of speech per pass, so a longer line
  is rendered in sentence-sized pieces with the same voice and Direction and
  joined with a short breath (streamed piece by piece where the caller
  streams). A long *designed* line opens with a short piece and clones it for
  the rest, so the whole line keeps one speaker. As a chat voice, Breeze
  speaks with the Studio's Direction, the same as `qwen3-custom`. The weights and the audio you generate with them are under the
  BreezeBlue Research and Non-Commercial License — acknowledge it in
  Settings first.
- `lux-tts` — fast cloning-only English, 48 kHz, the lightest of the set
  (~529 MB). Weights come from
  [`tinytrashlabs/LuxTTS-mlx`](https://huggingface.co/tinytrashlabs/LuxTTS-mlx),
  the MLX conversion of [LuxTTS](https://huggingface.co/YatharthS/LuxTTS)
  (Apache-2.0) — upstream ships torch and ONNX, which MLX cannot load. Until
  2026-09-14 the backend pointed at upstream directly and every machine
  without a hand-run conversion got "lux-tts weights are not installed"; it
  downloads like any other model now.

- `supertonic` / `supertonic-3-ane` — ten built-in voices, plus voices you make
  from a recording (see Create Voice). Very fast, on the GPU or the Neural Engine.
  Long text is spoken in pieces of a few sentences so it isn't rushed. Emotion
  chips don't apply.

## Create Voice

One page, two paths, switched at the top:

- **From a description** — the Voice Foundry: describe timbre/age/accent/mood,
  audition `qwen3-design` candidates until one clicks, save it to the library.
- **From a recording** — record, or drop audio files. The **source picker in
  the recorder** chooses **Microphone** or **System Audio** (macOS 14.2+;
  records whatever the Mac is playing — Gloam's own audio is excluded; the OS
  asks for System Audio Recording permission on first use). Multiple clips
  combine into one steadier reference; transcripts auto-fill via on-device
  Whisper and stay editable.

A saved voice can also be made into a **SuperTonic voice**, on the save page or
later under **Engines** when you edit the voice. It takes about a minute and runs
in the background; the toolbar shows how far along it is. Use 20 to 40 seconds of
clean speech: the app warns you when a recording is short, noisy or muffled,
because the voice would come out that way too. The first one downloads a small
speech encoder and asks you to accept SuperTonic's license. The result works with
both `supertonic` and `supertonic-3-ane`, and travels in the voice's `.gvoice`
pack. These voices sound like the speaker, but can crack a little or sound hoarse.

**Engines** also shows which engines can speak the voice, and what the others need.

Only clone voices you have the right to use. After saving, the variants panel
offers acted emotion bakes (`<voice>-excited`, …) used by Studio's emotion
chips and the API's `emotion` parameter.

The panel's **Record a take** row is the second way to get emotion variants:
read a fixed guided script in character (each emotion shows its own delivery
note), and the recording is saved as `<voice>-<emotion>`. Recorded takes are
the **only** way to get emotional range on `chatterbox-turbo` — it has no
runtime emotion knob, so the reference clip itself carries the emotion.
Baking stays the recommended path when a `fish-s2-pro`, `breeze-tts-2` or
`chatterbox` render is good enough. The baker picker offers all three:
`fish-s2-pro` acts each expression from its inline marker, `breeze-tts-2`
directs a clone of the voice with the expression in words (needs the voice's
transcript), and `chatterbox` only varies intensity.

## Chat

Pick a voice, type (or push-to-talk with the mic button), and the voice
answers out loud — speech starts while the reply is still generating, and the
transcript karaoke-highlights the word being spoken.

**Inspector panels:**

- **MODEL** — local LLM picker (qwen3 / gemma-4 families) with
  download/load/unload/delete, context window (4k–32k), and a **Reasoning**
  control for models that support it (reasoning shows collapsed in the
  transcript and is never spoken).
- **VOICE** — chat's own TTS engine, independent of the Studio backend, with
  **measured speed labels** (`· 1.5× realtime`): above 1× means synthesis
  outruns playback — gapless speech. "Render in parallel with text" (default
  on) runs the voice on a second engine concurrent with token generation;
  turn it off to fall back to strictly serialized rendering.
- **PERSONA** — per-voice system prompt + optional greeting. Stored on the
  voice, travels with `.gvoice` exports.
- **SAMPLING / ADVANCED** — temperature and max tokens up front; topP/topK/
  minP/repetition/presence/frequency behind the disclosure, with reset.

**Conversation niceties:** rename/delete via right-click; retry button on
failed replies; replay any reply from its speaker icon — instant after the
first play, since reply audio is saved automatically; the chevron beside
the speaker icon lists every saved take, lets you regenerate the reply with
a different model (including `fish-s2-pro`, not offered in the live chat
picker since it's too slow for real-time — regenerate has no such
constraint), and export the current take as a WAV; image attachment for
vision models (gemma-4); dictating silences speech so replies can't
transcribe themselves into your draft.

## Dialogue

Two speakers in one Dia2 pass — an actual exchange, with the overlaps and
turn-taking a pair of separately-rendered single-voice takes can never have.

Dia2 is the only engine that speaks two voices at once, and only one speech
model stays in memory, so opening Dialogue asks before it unloads whatever
engine is resident and loads Dia2. That switch takes minutes on a cold start,
which is why it is a question and not a spinner.

Pick a voice per speaker and the app aligns that voice's reference clip right
away, so you learn whether it can condition the pass while you are still
choosing rather than at Generate. A voice with no recorded reference is fine —
that speaker simply conditions nothing, and its voice varies between takes.

**Passes.** Dia2 stops hard at about two minutes of audio, but it goes wrong
well before that: the two speakers' identities start merging around 95s, and a
voice stops matching its reference from about 45s. So the app splits a long
exchange into 45-second passes and shows you the plan — how many passes, and
which turns the seams land after — before you generate. Seams only ever land
where the speaker changes. Each pass starts from the reference clips again, so
the drift resets at every seam instead of accumulating; one speaker talking
past the budget can't be split without cutting mid-sentence, and the plan says
so.

**Inspector:** CFG scale (6 is the measured sweet spot — lower drifts off the
voice, higher clips and shouts), separate temperature/top-k for the text side
(what is said, and when the speaker changes) and the audio side (how it is
said), max padding for the beat between turns, and a keep-prefix-audio toggle
that prepends the conditioning clips so you can hear what the model was given.

Play the take, or export it as a WAV.

## News (beta)

News needs one installed speech model. The voices are already in your library, so a small model such as SuperTonic or Kokoro is enough. Dot reads until you pick someone else.

Open **News** with **⌘5**. Follow a starter topic, add an RSS or Atom site, or paste a story link. News shows the outlet and distinguishes feed text from a preview. Publisher-only stories open at the source. You can search stories, sites, and your Heard library from News.

Choose a 2-, 5-, or 10-minute briefing, or make an episode from an individual story. **Whole story** tries the eligible feed text or explicitly opens the article for reading. If complete text is unavailable, the episode identifies the preview or headline it can read. Eligible stories also offer 1-, 2-, and 5-minute **AI summaries** when the selected local chat model is ready. Briefings can use headlines without a chat model.

In **Who reads**, assign a main voice and voices for individual topics. Every episode uses one installed speech backend that supports its assigned voices. If there is a conflict, change the assignments or install a compatible backend. **Making** shows queued and rendering jobs and offers cancel and retry. You can start playing once the first story is ready.

Finished episodes land in **Heard**. Search, replay, star, or move episodes to Trash. The mini-player stays available when you switch sections. Open it for the chapter list, seeking, and playback speed. The library protects starred and unplayed episodes. It prunes eligible played episodes after 14 days or as needed within its 5 GB limit.

News connects to followed sites and eligible article pages. Summaries and speech run on your Mac. Episode audio stays in the app’s private News library. Episodes are made on demand.

## Settings

- **Models** — download/delete weights, Fish license acknowledgement, and
  **"Keep models loaded under memory pressure"** (default on: models survive
  routine pressure warnings so chat never cold-starts; critical pressure still
  evicts).
- **API Server** — enable the local HTTP server (default port 8790), watch the
  request console. See the [API reference](api.md) and [MCP](mcp.md).
- **Whisper** — dictation/transcription model choice.
