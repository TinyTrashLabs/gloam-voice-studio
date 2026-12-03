# The `.gvoice` pack format

**This document is the source of truth for `.gvoice`.** The Swift
implementation (`Sources/GVoiceKit/`, chiefly `GVoice.swift`) conforms to it,
and is the only one: the macOS app and the iOS app both consume that target
rather than each keeping a copy. When they disagree, this document wins; when
this document is wrong, fix it here first.

`gloam-voice-engine`'s `voices.py` does NOT implement this format — it reads
and writes a flat zip of `meta.json` + `ref.wav` with no manifest, no
`source/`, and no `engines/`, and cannot open a real pack. Treat it as a
separate legacy container that happens to share the extension until it is
either brought into conformance or renamed.

The key words **MUST**, **MUST NOT**, **REQUIRED**, **SHOULD**, and **MAY** in
this document are to be interpreted as in RFC 2119: MUST/MUST NOT are hard
conformance requirements; SHOULD is a strong default an implementation needs a
real reason to deviate from; MAY is a genuine option, not a suggestion either
way is fine to ignore silently.

A `.gvoice` file is a zip holding **one voice identity**, its **source
material**, and **per-engine renditions** derived from that material. The zip
MAY use deflate or store compression; readers MUST accept either.

The current version is `gvoice: 2`. Packs now ship inside the apps (the iOS
app bundles starter voices as `.gvoice` files), so changes follow Versioning
below. Version 2 changed one thing: an engine's variant now maps to a LIST of
member paths rather than a single one. Under version 1 a rendition needing
more than one file (audio plus its transcript, say) wrote every file into the
zip but could name only the last of them in the manifest, so import silently
dropped the rest. No version 1 pack was ever distributed, so there is no
migration: the reference implementation rejects one with a "rebuild it" error
(see the `gvoice` field below).

---

## Why the container is not audio-centric

A voice is not always a recording. Per `BackendID` (`Sources/EngineKit/Backend.swift`),
backends vary in what they need:

| Backend | `voiceClone` | `instruct` | Preset speakers | What a pack must carry |
| --- | --- | --- | --- | --- |
| `qwen3-0.6b` | optional | none | — | `source/` audio + transcript (optionally its prepared voice, `engines/qwen3-0.6b/`) |
| `qwen3-1.7b` | optional | none | — | `source/` audio + transcript (optionally its prepared voice, `engines/qwen3-1.7b/`) |
| `qwen3-design` | **none** | **required** | — | an `instruct` string — the description *is* the voice |
| `qwen3-custom` | **none** | optional | 9 (`qwenPresetSpeakers`) | a `speaker` id + optional `instruct` |
| `chatterbox` | **required** | none | — | `source/` audio |
| `chatterbox-turbo` | **required** | none | — | `source/` audio |
| `fish-s2-pro` | optional | none | — | `source/` audio (stock voice also valid) |
| `breeze-tts-2` | optional | optional | — | `source/` audio + transcript (an `instruct` may accompany it, or stand alone to design a voice) |
| `kokoro` | **none** | none | `kokoroVoices` | a `speaker` id |
| `lux-tts` | **required** | none | — | `source/` audio, plus a stored `lux-tts` section when the master runs long |
| `pocket-tts` | **required** | none | — | `source/` audio, plus a stored `pocket-tts` section when the master runs long |
| `dia2` | optional | none | — | Word-aligned reference audio; may carry a dedicated `dia2` clip |
| `supertonic` | **none** | none | F1–F5 / M1–M5 (`supertonicVoices`) | `style.json` — `style_ttl` + `style_dp` |

A pack's engine id names the model family, not the runtime that serves it. The
Neural Engine builds (`qwen3-0.6b-ane`, `qwen3-1.7b-ane`) read and write the
`qwen3-0.6b` / `qwen3-1.7b` folders; `qwen3-0.6b-mobile` clones from `source/`.
No pack carries an engine id with an `-ane` or `-mobile` suffix.

`supertonic` is one backend, not two — there is no separate `supertonic-2`/
`supertonic-3` `BackendID`. If a future SuperTonic generation needs a
genuinely different pack shape, it MUST get its own `BackendID` and engine id
rather than overloading `supertonic`.

A pack's assets are optional *individually*, but a pack MUST carry at least
one — see Rule 2 below for exactly what "at least one" means; this table is
not itself a licence to ship an empty pack.

---

## Layout

```
billie-frost.gvoice          (zip)
├── manifest.json            required
├── avatar.png               optional — 256×256 PNG, named by the manifest's `avatar`
├── source/                  optional — the master; everything else derives from it
│   ├── ref.wav
│   └── ref-hype.wav
└── engines/                 optional — one directory per engine
    ├── lux-tts/
    │   ├── ref.wav          the section LuxTTS conditions on (a master over 30 s)
    │   └── voice.json       { "audio": …, "text": …, "derivedFrom": { … } }
    ├── pocket-tts/
    │   ├── ref.wav          the section Pocket conditions on (a master over 10 s)
    │   └── voice.json       { "audio": …, "text": "", "derivedFrom": { … } }
    ├── qwen3-0.6b/          optional — Qwen3-TTS's prepared voice (a cache of source/)
    │   ├── ref.wav          only when the master is longer than the speech encoder takes: the section
    │   ├── ref_codes.npy    int32 (1, 16, T) speech-tokenizer codes
    │   ├── spk_embed.npy    float32 (1024,) x-vector speaker embedding
    │   └── voice.json       { "refCodes": …, "spkEmbedding": …, "text": …, "derivedFrom": { … } }
    ├── qwen3-1.7b/          optional — the same prepared voice for the 1.7B Base (2048-float embedding)
    │   ├── ref_codes.npy
    │   ├── spk_embed.npy    float32 (2048,)
    │   └── voice.json
    ├── dia2/
    │   ├── ref.wav          optional — a clean excerpt for dialogue conditioning
    │   └── alignment.json   word timings of that clip
    ├── supertonic/
    │   ├── style.json
    │   ├── style-hype.json
    │   └── voice.json       { "speaker": "M1" }   (preset, instead of a style)
    ├── qwen3-design/
    │   └── voice.json       { "instruct": "a warm, gravelly late-night host" }
    ├── breeze-tts-2/
    │   └── voice.json       { "instruct": "Speaks English with an Argentine accent.", "cfgScale": 2 }
    ├── qwen3-custom/
    │   └── voice.json       { "speaker": "Dylan", "instruct": "…" }
    ├── kokoro/
    │   └── voice.json       { "speaker": "af_heart" }
    └── elevenlabs/
        └── voice.json       { "voiceId": "…" }   (a library may hold it; never exported)
```

A library MAY hold `elevenlabs`, `kokoro` and `qwen3-design` renditions, but
exporters do not always write them — see "Exporting".

`chatterbox`, `chatterbox-turbo`, `fish-s2-pro`, `breeze-tts-2` and the Qwen Base models need
no `engines/` directory to render — they consume `source/` audio directly, so a reader
serving them reads `source` and ignores `engines` entirely. (`qwen3-0.6b` MAY
additionally carry its prepared voice, and `breeze-tts-2` the voice's Direction,
both below; `source/` stays the master.) A manifest MAY
still list such an engine pointing back into `source/`; readers MUST tolerate
that but writers need not emit it.

### Engine sections

A voice's master (`source/ref.wav` and its full transcript) may be any
length. Some engines condition on less: LuxTTS takes at most 30 s (its
saturating relative positional encoding stops separating positions past
roughly 50 s, and the sampler degrades into bursts around dead air — nothing
errors, the audio simply comes back wrong), Pocket 10 s, Qwen3-TTS 0.6B as
much as its speech encoder's fixed input (40 s; 20 s on older model sets).

**An engine never picks a section while it renders.** The section is chosen
ONCE, when the voice is prepared — saved, imported, its master replaced, or
the person edits the window — and stored in the pack under that engine's
folder: `engines/<engine>/ref.wav` (the section's audio) and its exact
transcript and span in `engines/<engine>/voice.json`. A render reads what is
stored. A voice that lacks the section for an engine (an older pack) has it
prepared at the first use, written into the voice (so it is in every later
export) and used; it is never an ephemeral pick.

The choice is the same everywhere (`ReferenceSection.cut`, GVoiceKit): start at
the first speech, end in a pause near the tail so the section never stops
mid-word. The transcript is the on-device transcription of THE SECTION when it
reads at 1–6 words per second; otherwise (no recognizer, an implausible read)
the master's own transcript sliced to the span at sentence ends. Either way it
is stored and never recomputed. Where a function does this for a voice, it is
the one in GVoiceKit / QwenANE (`QwenVoicePrep.prepareEngineFolder`) /
EngineKit (`ReferenceSections.prepare`); an app that only renders reads the
folders.

For `lux-tts` and `pocket-tts` the folder holds:

```json
{
  "audio": "engines/lux-tts/ref.wav",
  "text": "the transcript of the SECTION, not of the master",
  "derivedFrom": {
    "audio": "source/ref.wav",
    "startSeconds": 0.0,
    "endSeconds": 28.54,
    "sourceSeconds": 58.6,
    "by": "on-device-asr",
    "sourceSha256": "9f2c…SHA-256 of the master's bytes…"
  }
}
```

`by` is `"on-device-asr"`, `"transcript-slice"` or `"user"` (the window editor).
`sourceSha256` is the hash of the master the section was cut from: a reader
whose master no longer hashes to it MUST treat the section as stale and
prepare a new one; a section without it (written before the field existed) is
accepted. Pocket needs no transcript, so its `text` is empty. For
`qwen3-0.6b` the same facts live in its own `voice.json` (below): `ref.wav`
is the section, `derivedFrom.audio` is `engines/qwen3-0.6b/ref.wav`,
`startSeconds`/`endSeconds` its span, and the codes are computed FROM it.

The section is stored as **real audio**, not as offsets into the master:
offsets would force every implementation to reproduce the cut — including its
edge fade — sample for sample. It is written at the reference standard
(`ReferenceStandard`), so importing it (which applies the standard to every
engine wav) leaves its bytes, and the hashes recorded beside it, unchanged.
`source/` MUST still hold the untouched master. Import keeps a section that
is present and whose master hash matches; it does not re-pick.

`text` is REQUIRED for engines that condition on it and describes the
section. A transcript that under-counts its audio is worse than none: LuxTTS
derives output length from the prompt's frames-per-token ratio, so a short
transcript against long audio inflates that ratio and the predicted duration
runs away with it.

A reader that finds a master inside an engine's limit uses `source/`. One
that finds a master over the limit and no stored section prepares it once and
stores it; it MUST NOT refuse the voice for its length and MUST NOT cut
anything it does not store. A pack's `revision` should be raised when a
section changes.

Transcript text lives inline in the manifest (`source.<key>.text`), not as a
sibling file — there is no `transcript.txt` member. (An earlier draft of this
doc showed one; it was never implemented and this is the correction.)

### The Qwen prepared voice (`qwen3-0.6b`, `qwen3-1.7b`)

The rest of this section is written for `engines/qwen3-0.6b/`. The 1.7B Base
has the same folder, files, checks and rules at `engines/qwen3-1.7b/`; only the
speaker embedding differs (see "Scope" below).

Qwen3-TTS clones from a reference clip, but the model never sees the clip:
it sees the clip's speech-tokenizer **codes** and an x-vector **speaker
embedding**. Producing both takes two encoder passes over the reference —
about 5 s on a phone, once per voice per device. Both are deterministic
functions of the reference audio, so a pack MAY carry them and let a device
skip the work:

```
engines/qwen3-0.6b/
├── ref_codes.npy     int32 (`<i4`), C order, shape (1, 16, T)
├── spk_embed.npy     float32 (`<f4`), C order, shape (1024,)
└── voice.json
```

```json
{
  "refCodes": "engines/qwen3-0.6b/ref_codes.npy",
  "spkEmbedding": "engines/qwen3-0.6b/spk_embed.npy",
  "text": "the exact transcript of the audio the codes encode",
  "derivedFrom": {
    "audio": "source/ref.wav",
    "sha256": "9f2c…64 lowercase hex digits…",
    "by": "QwenVoicePrep",
    "prepVersion": 1,
    "mel": "upstream"
  }
}
```

- **`ref_codes.npy`** is the 12 Hz speech tokenizer's output: 16 codebooks by
  `T` frames (a reader accepts `1 <= T <= 256`; a 20 s encoder emits at most
  250). Every code is in `0..<2048`. `.npy` format 1.0, little-endian, C order,
  no pickling.
- **`spk_embed.npy`** is the x-vector: 1024 floats for `qwen3-0.6b`, 2048 for
  `qwen3-1.7b`. Every value is finite.
- Readers SHOULD bound sizes before parsing, as the members are
  attacker-controlled: the Swift reader rejects a `voice.json` over 64 KiB and
  an `.npy` over 256 KiB.
- **`text`** is REQUIRED: the exact transcript of the audio the codes encode.
  For a window, that is the transcript of the WINDOW, as for `lux-tts`.
- **`derivedFrom.audio`** is the pack-relative path of the audio file that was
  encoded: `source/ref.wav` normally, or a window such as
  `engines/qwen3-0.6b/ref.wav` (the section) when the master is longer than the encoder takes. It MUST start with `source/` or `engines/`, with no `..` segment.
  **`sha256`** is the SHA-256 of that file's bytes (not of decoded samples),
  as 64 lowercase hex digits. **`startSeconds` / `endSeconds`** are present,
  as a pair, when the file is a section cut from a longer master — as in the
  `lux-tts` section's `derivedFrom`; they are provenance, not an input to
  anything. **`sourceSha256`** (optional, with a section) is the SHA-256 of the
  master's bytes it was cut from; a master that no longer hashes to it makes
  the section stale. **`by`** names the recipe (`QwenVoicePrep`, the Core ML encoders
  in `Sources/QwenANE`) and **`prepVersion`** is that recipe's integer version,
  bumped whenever a change (mel front end, tail rule, encoder) could alter the
  output; `prepVersion` is only meaningful under its `by`. **`mel`** names the
  mel front end (`upstream`: the reference implementation's log-mel).
- The paths in `voice.json` MUST stay inside the engine's own folder
  (`engines/qwen3-0.6b/` or `engines/qwen3-1.7b/`), and a
  reader MUST resolve them only there. For a non-`base` variant the file names
  carry the variant suffix like every other member (`ref_codes-hype.npy`,
  `voice-hype.json`) and `voice.json` names those. The manifest lists all three
  members under `engines["qwen3-0.6b"][<variant>]` (Rule 1: a reader reads
  every member listed).

**Writers.** The folder is OPTIONAL, and a writer SHOULD emit it only when it
can compute it (or already holds it from a prior prep) for the exact audio it
puts in the pack. A writer that changes `source/ref.wav` (or the window) MUST
refresh or drop the folder: a stale one costs a recipient a wasted check at
best. Exporters MUST omit the folder whenever they omit `source/`: the codes
and the embedding clone the voice exactly as the audio does, so they are
governed by the same "shared outside the owner's own machines" rule.

**Readers.** A reader MUST NOT trust the folder on its say-so. Before using it
a reader MUST verify that:

1. `derivedFrom.sha256` equals the SHA-256 of the audio file the reader would
   otherwise prepare from — its CURRENT bytes, which can differ from the
   pack's if the reader's library re-levels references on import;
2. `derivedFrom.prepVersion` is a version the reader implements for that
   `by`, and `derivedFrom.mel` is the front end it implements;
3. `text` equals (after trimming whitespace) the transcript the reader will
   condition with;
4. both arrays have the exact dtype and shape above, a length matching their
   header, and every code in range.

If ANY check fails the reader MUST ignore the folder and prepare the voice
itself (the folder is a cache of `source/`, never the voice itself). A reader that cannot verify (it has no audio to hash) MUST NOT use
it. A reader that verifies the folder MAY seed its own prep cache from it. A
folder that is malformed is skipped, not fatal (Rule 1).

**Scope: one folder per model size.** Both sizes share the 12 Hz speech
tokenizer, so the codes have the same shape. The speaker encoders differ: the
0.6B Base's x-vector is 1024 floats, the 1.7B Base's 2048, so a voice prepared
for one is not interchangeable with the other. Each size therefore keeps its
own folder under the same rules, and a reader MUST consume only the folder for
the model it runs: a `qwen3-1.7b` reader MUST NOT read `engines/qwen3-0.6b/`
(wrong-size embedding), nor the reverse. Neither folder is the other's
fallback; a reader without its own folder prepares the voice from `source/`.
This document makes no claim that codes alone are reusable across sizes.

**Not in the pack.** The decoder's KV warm-up state for a voice depends on the
device and runtime and is rebuilt locally on first use; it is NOT part of this
folder and MUST NOT be added to it.

**Why no version bump.** These are new engine ids with an optional folder: per
Versioning, "a new engine id … anything an old reader can safely ignore per
Rule 1 — MUST ship without bumping `gvoice`". An old reader sees an unknown
`engines` entry (or, for `qwen3-0.6b`, an engine it serves from `source/`
alone), skips it, and still gets the whole voice. `engines/qwen3-1.7b/`
is the same case. `gvoice` stays `2`.

### The `dia2` conditioning reference

A pack MAY carry a dedicated `engines/dia2/ref.wav` and its word timings in
`engines/dia2/alignment.json`. This lets producers select a complete, clean
excerpt for dialogue conditioning while keeping the master recording intact.
No new pack version is needed: both files belong to the engine's existing
variant asset list.

When present, Dia2 MUST use that reference instead of `source/ref.wav`.
The alignment MUST describe the selected clip, with times in seconds relative
to its beginning, not the master recording. It is an array of objects with
`w` (word), `start`, and `end` fields. Replacing or trimming the dedicated
reference requires replacing or regenerating its alignment too.

If no dedicated reference exists, readers MAY use the master and its cached
Dia2 alignment. If an alignment is missing, the app creates it from the audio
it actually selected. The master's transcript is not passed to the aligner
for a dedicated clip, since it may describe different material.

Exporters MUST include both assets when present, and importers MUST preserve
their association. Other engines continue to select their own assets or the
master recording.

### The `breeze-tts-2` Direction

`breeze-tts-2` clones from `source/` like the engines above, and it is directed
by a free-text instruction. Some voices need one to sound like themselves: a
reference can carry an accent that Breeze only half hears (Benson's Argentine
English came out faintly British until "Speaks English with an Argentine
accent." at CFG 2 put it back). That instruction is a property of the voice,
so a pack MAY carry it as `engines/breeze-tts-2/voice.json`:

| Key | Required | Meaning |
| --- | --- | --- |
| `instruct` | yes | The voice's default Direction. Blank means none. |
| `cfgScale` | no | The CFG it was tuned at. Absent means Breeze's own default. |

A reader SHOULD offer it as the starting Direction when this voice is picked
for Breeze, and use it when a request names the voice but sends no instruction
of its own. An instruction the user or caller gives always replaces it,
`cfgScale` included. It is not a rendition: the voice still renders from
`source/`, so a reader that ignores the file renders the voice undirected,
which is a valid reading. Each variant MAY carry its own; a take without one
uses its base voice's.

It lives in the engine's directory, not in a manifest key, so readers that
know nothing about Breeze keep it through import and re-export, per Rule 1.
Engine members already travel per variant and survive stores that only keep
what they are given. No `gvoice` bump was needed when it was added on
2026-10-03.

### The default take and its language

`base` is the voice's **default take**: its home recording, in its own language. The manifest's
top-level `language` names that language; writers MUST set it (a Mandarin speaker's pack says
`"zh"`, and English is then a variant). Readers MUST NOT assume English when it is absent: they
treat the default take's language as unknown. A take without a `language` field speaks the home
language.

### Styles

A take's `style` says how it is delivered, in the shape W3C EmotionML uses for emotions: a
**name** from a declared **vocabulary**, and optionally its position on two dimensions,
**arousal** (0 calm … 1 energetic) and **valence** (0 unpleasant … 1 pleasant). A reader that
doesn't know a vocabulary can still choose by the numbers ("the most energetic take").
`vocabulary` absent means `gloam`, Gloam Voice Studio's five:

| name | arousal | valence | delivery note |
|---|---|---|---|
| `flat` | 0.15 | 0.45 | minimal inflection, almost bored |
| `neutral` | 0.4 | 0.55 | natural, explaining to a friend |
| `warm` | 0.35 | 0.85 | gentle, comforting |
| `excited` | 0.8 | 0.8 | real energy, sharing good news |
| `hype` | 0.95 | 0.75 | maximum energy, hyping a crowd |

Writers SHOULD attach the dimensions; other vocabularies are welcome (name them, e.g.
`"vocabulary": "com.example.studio"`).

### Choosing a take: language × style

A take can be another language (`es`), a style (`excited`) or both: an acted take in another
language is keyed `<language>-<style>` (`es-excited`) and carries BOTH fields. Keys stay flat so
packs remain readable by every version-2 reader, and the audio keeps the exporters' flat names
(`source/ref-es-excited.wav`, as for any variant) so a pack round-trips through an app unchanged.
The structure lives in the fields.

Readers MUST decide from the fields, not by parsing keys; a key's spelling is only a hint for
packs written before these fields existed (`excited` and `<lang>-excited` then mean the gloam
style of that name). For a line in language L with style S chosen, a reader SHOULD use the first
that exists:

1. the take with `language == L` and `style.name == S`
2. the take with `language == L` and no `style`
3. a take in the home language with `style.name == S`
4. `base`

A reader that ignores `style` still lists every take as a variant, which is a valid reading, so
adding it did NOT bump `gvoice` (added 2026-10-05).

### The persona

`persona` is the voice's character, written once and read by whichever app
hosts the voice: the radio app as a host, the party app as a DJ, Studio as a
chat character.

| Key | Required | Meaning |
| --- | --- | --- |
| `systemPrompt` | yes | Who the voice is, written for an LLM. |
| `greeting` | no | What the character says first. |
| `tagline` | no | One line under the name. |
| `catchphrases` | no | Short lines the character says now and then. |
| `color` | no | Signature colour, `#RRGGBB`. |
| `language` | no | BCP-47 language the character speaks. Absent means automatic: the listener's language when the voice speaks it, else the pack's `language`. |

A voice without a persona gets the app's default character for its name. Persona belongs to the voice: it is not per-variant, and import
applies it to the base. Adding it did not bump `gvoice`.

### Variant member names

Inside a pack, a variant's engine files carry the variant key before the
extension (`style-hype.json`, `voice-hype.json`) so they cannot collide with
the base's in one `engines/<id>/` directory. That suffix is a packing detail:
importers MUST install a take's file under its plain name (`voice.json`),
because engines look their files up by name. A file without the suffix is
installed as named. Before 2026-10-03 the Swift importer kept the suffix, so a
take's `lux-tts` window was never found and the take rendered from its base's
window.

### The avatar

A pack MAY carry one picture of the voice, named by the manifest's `avatar`
key. The canonical member is `avatar.png` at the pack root.

- Writers MUST emit a PNG, square, exactly **256×256** pixels
  (`AvatarImage.side`), and MUST NOT emit `avatar` without the member it
  names. The size is fixed so every library shows every voice at the same
  fidelity and no pack ships a camera-roll original: apps process the
  user's photo on the way in (EXIF orientation applied, centre-cropped on
  the short edge, resampled) — `GVoiceKit.AvatarImage` is that step, shared
  by both apps.
- Readers MUST accept a square PNG of any size and SHOULD display it scaled;
  a reader MAY re-process it to 256×256 on import. Readers MUST reject —
  by skipping, per Rule 1 — a member that is not a PNG, and MUST cap what
  they read (`AvatarImage.maxBytes`, 4 MB) before decoding: the member is
  attacker-controlled like every other.
- The avatar is one picture per pack. Variants share it; there is no
  per-variant avatar.
- It travels whether or not `source/` does. A picture reveals no more than
  the `name` already does, and a renditions-only pack still needs a face
  in the recipient's library.
- It is the one member that is not an asset in Rule 2's sense: a pack whose
  only member beyond the manifest is an avatar is not importable.

## `manifest.json`

```json
{
  "gvoice": 2,
  "name": "Billie Frost",
  "slug": "billie-frost",
  "createdAt": "2026-07-24T04:11:00Z",
  "variants": ["base", "hype"],
  "pace": 1.0,
  "enginePace": { "supertonic": 1.08 },
  "gain": -2.0,
  "source": {
    "base": { "audio": "source/ref.wav",      "text": "…" },
    "hype": { "audio": "source/ref-hype.wav", "text": "…" }
  },
  "engines": {
    "supertonic":   { "base": ["engines/supertonic/style.json"],
                      "hype": ["engines/supertonic/style-hype.json"] },
    "lux-tts":      { "base": ["engines/lux-tts/ref.wav",
                               "engines/lux-tts/voice.json"] },
    "chatterbox":   { "base": ["source/ref.wav"] },
    "qwen3-design": { "base": ["engines/qwen3-design/voice.json"] }
  },
  "provenance": {
    "source": "latent-inversion",
    "config": { "…": "tool-specific; opaque to readers" }
  },
  "avatar": "avatar.png"
}
```

| Field | Required | Meaning |
| --- | --- | --- |
| `gvoice` | yes | Format version. Currently `2`. Readers MUST reject a `gvoice` value higher than the newest version they implement (forward incompatibility); they MUST NOT reject a lower one merely for being lower, but MAY reject one whose shape they cannot decode (see Versioning below). A value below `1` is simply malformed. The Swift reference implementation reads exactly version 2: it rejects `1` with a "rebuild it" message, since version 1's `engines` shape does not decode and no such pack was ever distributed. |
| `name` | yes | Human-readable display name. The only truly required payload. |
| `slug` | no | The producing library's own slug for the voice. Informational only — see "What import does NOT preserve" below; a reader MUST NOT rely on it as a stable cross-library identifier. |
| `createdAt` | no | RFC 3339 UTC, from the producing library. Informational only, same caveat as `slug`. |
| `variants` | no | Ordered variant keys. `base` is semantically first regardless of list position — see Rule 4. |
| `language` | no | BCP-47 default language of the voice, i.e. of its `base` take (`"en"`). A bilingual voice keeps one take per language: `base` in this language and a variant per other language, tagged with `source[variant].language`. A host app SHOULD let a host pick among the voice's languages and default to this one. Readers that ignore it lose nothing renderable, so adding it did NOT bump `gvoice`. |
| `pace` | no | Delivery pace, `1.0` = the reference's own pace. Absent means `1.0`. A property of the VOICE: a slow, deliberate reference needs ~1.7 to sound like radio while a brisk one is right at 1.0, so no single app-wide setting serves both. A reader that ignores it renders at the reference's own pace, which is always a valid reading. |
| `gain` | no | Per-voice loudness trim in **dB**, applied to rendered OUTPUT. Absent means 0 — the voice sits exactly where the reference loudness standard put it. Readers MUST clamp to ±12 dB and MUST treat a non-finite value as absent. Exists because the standard makes every reference MEASURE the same (−17.0 LUFS, K-weighted) but cannot settle how a voice SITS in a mix: two references at an identical level still differ by timbre and delivery. It belongs to the voice rather than the listener for the same reason `pace` does — so a recipient hears it at the level its maker chose instead of re-dialling it. Applied to output, never baked into `ref.wav`: baking would move the asset off the standard, so the next measurement would "correct" it straight back. A reader that ignores this key gets the standard's level, which is a valid reading, so adding it does NOT bump `gvoice`. |
| `notes` | no | Free-form human description of the voice — what it sounds like, where it came from. A property of the VOICE, so it travels with the pack rather than living in whichever app happens to display it. Readers that ignore it lose nothing renderable, so adding it does NOT bump `gvoice`. |
| `persona` | no | The voice's character, generic: `{ systemPrompt, greeting?, tagline?, catchphrases?, color?, language? }` — see "The persona" above. Apps interpret it in their own terms, together with `name`, `avatar` and `language`. A voice without one gets the app's default character for its name. Added 2026-10-04 (it was previously kept local to each library); readers that ignore it lose nothing renderable, so it did NOT bump `gvoice`. |
| `id` | no | Stable identity of the voice across shares: a UUID minted when the voice is created and kept by every export (a copy of a voice gets a NEW id). Two packs with the same `id` are versions of one voice. |
| `revision` | no | Integer version of the voice, bumped whenever its audio, character or photo changes. On import, an `id` the library already has SHOULD prompt: a higher `revision` is an update (offer **Update**, replacing the local voice, or **Keep both**, saving it as a copy with a new `id`); an equal or lower one is the same or an older version (offer **Keep both**). Absent `id` means every import is a new voice. Added 2026-10-04 without a `gvoice` bump. Gloam Voice Studio mints `id` at creation (or on a voice's first edit or export if it predates ids), bumps `revision` on every edit of the audio, transcript, name, notes, persona, avatar or language takes, writes both on export and restores them on import; a pack whose `id` the library already has is imported as a copy with a new `id`, unless the caller asks to update and the pack's `revision` is higher. An update parks the old voice, imports the new pack, and puts the old one back if the import fails, so a bad pack never costs the voice it was meant to replace. A voice without an `id` compares as `revision` 0. Takes carry no `id` of their own. |
| `enginePace` | no | Engine id → pace, overriding `pace` for that engine alone. Resolution is `enginePace[engine] ?? pace ?? 1.0`; a non-positive value MUST be treated as absent. Exists because engines do not implement speed alike — on `lux-tts` it is native and graph-level and on `supertonic` it feeds the duration predictor, while other backends apply a generic time-domain stretch that is audibly wrong on a voice. A reader that ignores this key falls back to `pace`, which is why adding it does NOT bump `gvoice`. |
| `source` | no | Variant key → `{ audio, text, language?, style? }`. `style` is how the take is delivered: `{ name, vocabulary?, arousal?, valence? }` (see "Styles" below); absent means the voice's natural delivery. See "Choosing a take" below. Paths are pack-relative. `language` is the take's BCP-47 language (`"es"`, `"en-US"`); absent means unstated. A bilingual voice carries one take per language (e.g. variant `es` beside `base`); a reader rendering a line in a given language SHOULD use the take whose `language` matches, else `base`. Readers that ignore it render every line from `base`, which is a valid reading, so adding it did NOT bump `gvoice`. |
| `engines` | no | Engine id → variant key → **list** of pack-relative paths. One rendition can be several files (`lux-tts` is audio + transcript); a single-file engine carries a one-element list. Readers MUST read every member listed, not just the first. |
| `avatar` | no | Pack-relative path of the voice's picture — see "The avatar" below. Cosmetic, not identity: a reader that ignores it renders the voice exactly as before, so adding it did NOT bump `gvoice`. One per pack, shared by every variant. |
| `provenance` | no | Free-form record of how the renditions were produced. Opaque to readers — whatever the producing tool needs to reproduce its own output. Readers MUST preserve it unchanged through import → re-export even though they don't interpret it; see Rule 1. |

Engine ids SHOULD match `BackendID.rawValue` where a backend exists in
`EngineKit` (`supertonic`, `elevenlabs`, etc. included). A third party
extending the format with an engine `BackendID` doesn't know about MUST
namespace its id (e.g. `x-mycompany-engine` or reverse-DNS) so it can never
collide with a future built-in id — this is what makes Rule 1 safe to rely on
across independently-evolving implementations.

## Versioning

`gvoice` is a **breaking-change counter**, not a build number. A new field, a
new engine id, a new optional manifest key — anything an old reader can
safely ignore per Rule 1 — MUST ship without bumping `gvoice`. Only a change
an old reader would misinterpret if it tried to read it (a field changing
meaning, a required-ness change, restructuring `source`/`engines`) justifies a
bump.

`enginePace` (added 2026-08-23) is the worked example: a new optional key that
an old reader ignores, falling back to `pace`. No bump. `avatar` (added
2026-09-08) is another: an old reader imports the voice without its picture,
which was the only outcome before the key existed. `engines/qwen3-0.6b/` (added
2026-10-03) is a third: an old reader skips the folder and serves the voice from
`source/`, as before.

A reader MAY refuse a version below its own only because the shape no longer
decodes, never as a policy of "exactly mine". The Swift implementation does this
for `gvoice: 1` alone, for the reason given in the field table.

That split is what makes forward compatibility possible at all: readers
reject `gvoice` values *above* what they implement (they don't understand the
breaking change yet) and accept anything at or below it, trusting Rule 1 to
carry them through every additive change in between. Rejecting on `!=` instead
of `>` — treating your own current version as the only valid one — defeats
that: it means a version bump orphans every reader that hasn't shipped yet,
which is the opposite of the point of having a version field.

---

## Rules

These rules are what let one pack serve clients that ship months apart, and
what an implementation MUST do to conform.

1. **Unknown keys, and any member a manifest points at that turns out not to
   exist in the pack, are non-fatal.** A reader that does not understand an
   `engines/*` entry, or an entry whose `manifest.json`-declared engine id it
   has never heard of, MUST skip it and import everything else. A manifest
   entry pointing at a zip member that is missing, corrupt, or oversized MUST
   likewise degrade to "skip that one asset," not abort the whole import — a
   single bad reference in an otherwise-good pack must not sink it. iOS
   understands `supertonic` and nothing else; the macOS engine understands
   `chatterbox` and not `supertonic`. Both MUST import the same pack
   successfully. This also covers `provenance` and any other manifest field a
   given reader doesn't interpret: unknown fields MUST be preserved through
   re-export, not silently dropped.

2. **A pack MUST carry at least one importable asset for `base` beyond its
   name** — reference audio, or at least one engine's rendition. A manifest
   with a `name` and nothing else is syntactically valid JSON but is not an
   importable `.gvoice` pack; readers MUST reject it (with a clear "nothing to
   install" error, not a crash). This is not in tension with "every asset is
   optional" above — that means no *particular* asset is required, not that
   zero assets total is a valid pack. A `qwen3-design` pack whose only asset
   is its `engines/qwen3-design/voice.json` (holding just an `instruct`
   string) satisfies this rule; a pack with no `source/` and no `engines/` at
   all does not.

3. **Import is atomic per pack.** If the `base` variant does not satisfy Rule
   2, the reader MUST install nothing from the pack — no orphaned non-base
   variant directories left behind — regardless of what order `manifest.variants`
   lists keys in. `variants` order is untrusted input; a reader MUST resolve
   `base` first internally no matter where it appears in that list.

4. **Variants travel with the pack.** Emotion/style variants are *inside* one
   pack, not sibling slugs. A reader that resolves `<slug>-<emotion>` from its
   own library MUST still export those takes into the parent pack's
   `variants`, or the emotional range is silently lost in transit. `base` is
   implied even if absent from an explicit `variants` list.

## `source/` is the master

Renditions are derived; the reference audio is not. Keeping `source/` in the pack
is what lets a voice be re-baked for an engine that did not exist when the pack
was written — a new Supertonic version, a new backend — instead of re-recorded.
`provenance.config` exists so that re-bake is reproducible rather than
approximate — which only holds if readers actually preserve it (Rule 1).

**Exporters include `source/` by default.** It is what keeps one voice identity
coherent across clients that run different models — iOS on Supertonic, macOS on
Chatterbox or Qwen, a cloud path on a hosted voice. A pack without it is only a
voice on the one engine it was baked for; a pack with it is the voice itself, and
any client can derive what it needs.

Exporters MUST still offer an option to omit `source/` for packs shared outside
the owner's own machines, since `source/` lets any recipient re-clone the voice
into any engine. Omitting it is the exception, not the default.

## Exporting

What the Swift reference exporter writes, so a byte-for-byte comparison of two
exports of one voice means something:

- **Order.** `variants` lists `base` first, then the other keys alphabetically.
  Each take's audio is `source/ref-<key>.wav` and its engine members carry the
  `-<key>` suffix (see "Variant member names"). The manifest uses sorted keys.
- **Byte-stable.** Every zip entry carries the fixed date 1980-01-01 and is
  deflated, and engine members are written in sorted order. Sync clients hash
  an export to tell whether a voice changed, and a moving timestamp made every
  pack look changed on every cycle. Writers SHOULD preserve this property.
- **Engines that do not travel.** `elevenlabs` is never exported: its `voiceId`
  resolves against the exporter's own account. `kokoro` and `qwen3-design` are
  omitted from a voice that carries `source/`, because a pointer to a preset or
  text-designed voice inside a cloned pack claims a likeness that does not exist
  (a pack "including" `kokoro` would render its person as a stranger). They ARE
  kept for a pack with no source of its own, where the preset is the identity
  and stripping it would leave an empty, unimportable pack. A library may hold
  all three; the exporter, not the library, decides.
- **Prepared voices follow `source/`.** `engines/qwen3-0.6b/` and
  `engines/qwen3-1.7b/` are written only when `source/` is.
- **Avatar.** `avatar.png` is written whether or not `source/` is, and is not
  counted as an asset: a voice with only an avatar has nothing to export, and
  the export fails.

## Importing

What a reader SHOULD bound, and what the Swift reference importer does with the
parts the rules above leave open:

- **Limits, checked before extracting.** A pack with more than 1000 entries is
  rejected outright. A member over 200 MB uncompressed is skipped as if absent
  (Rule 1). The Qwen files and the avatar have tighter caps, stated in their
  sections.
- **Hostile paths abort, missing ones skip.** An engine id, variant key or
  member file name that is empty, `.`, `..`, or contains `/` or `\` is not a
  dangling reference but an attack: the import fails. In the base variant that
  happens before anything is written; in a take it happens after the base is
  already installed, so the failure is not atomic (Rule 3 covers only a base
  with nothing installable). A leading `./` on a member path is tolerated. A member that is
  merely absent is skipped as Rule 1 says.
- **Base first.** `base` is resolved and written before any take is touched
  (Rule 3). When `variants` is absent the keys are derived from `source` and
  `engines`.
- **Takes** are installed as `<baseSlug>-<key>` named `<name> <key>`, and take
  their `language` and `style` from `source[<key>]`. A `style` on `base` is read
  but not applied: the base is the voice's own delivery.
- **Language** of the voice is `language` if present, else `source.base.language`.
- **Identity** is set last, because the setters above bump `revision`. An `id`
  already present in the library makes the import a copy and gives it a fresh
  `id`; "update" replaces the old voice instead (see the `revision` field).
- **Legacy take packs.** Before takes lived inside their voice, a take was
  exported as a standalone pack whose slug was `<voice>-<key>`. A pack with only
  `base`, whose slug and name mark it as a take of a voice already in the
  library, is installed as that voice's take. If it is already there, nothing
  is rewritten.

## The reference standard

A reference is not stored as handed over. When one enters a library — recorded,
combined, imported or baked — it passes through `ReferenceStandard`: first its
cut-off ending is trimmed, then its level is set.

- **Tail.** A clip must not end on a sound it cuts off, because Qwen3-TTS
  continues the reference and its first generated frame picks up wherever the
  clip stops. When a clip ends on speech-loud sound that follows a quiet stretch
  (at least 60 ms below −50 dB, within the last 0.5 s), it is shortened to end
  at that quiet. A clip that already ends quiet, or fades with no quiet before
  the end, is untouched.
- **Loudness.** −17.0 LUFS (K-weighted); the `gain` field carries only the
  per-voice trim on top.

The standard applies to a member named `ref.wav` (source or any engine copy) or
`ref-<key>.wav`. Sections are written already at the standard so that applying it
again leaves their bytes, and the hashes beside them, unchanged.

## What import does NOT preserve

Import installs a pack into *this* library, which already has its own
slugging and timestamping conventions — it does not adopt the producing
library's identifiers verbatim:

- **`slug`** — the installed voice gets a freshly-derived local slug (from
  `name`), or an existing base's slug for variants (`<baseSlug>-<key>`). The
  manifest's own `slug` is read but not used to name the local copy; treat it
  as informational metadata about where the pack came from, not a stable
  cross-library id.
- **`createdAt`** — the local copy gets the local install time, not the
  manifest's `createdAt`. The original creation time is still visible in the
  manifest inside the pack itself if that provenance matters.
- **Variant membership** (`variantOf`, local-only, not a manifest field) is
  assigned at install time from the *local* base slug a variant was installed
  alongside, so a library's own bookkeeping of "which voices are variants of
  which" never depends on slug-string pattern-matching (an independently
  named voice like "dj-nova" must never be mistaken for a variant of "dj").

`provenance`, by contrast, IS preserved verbatim (Rule 1) — it is opaque
producer metadata, not a local identifier this library owns.

## Known gaps

- **Unknown manifest keys are not preserved.** Rule 1 requires unknown fields
  to survive import → re-export. The Swift implementation decodes the manifest
  into a fixed struct, so an unrecognised top-level key (or one inside a
  `source` entry) is dropped on re-export. It does preserve `provenance`, and
  it stores and re-exports the members of engines it has never heard of.
  Until that is fixed the implementation does not meet this rule, and a
  third-party key MUST NOT be relied on to survive a round trip through it.
- **Manifest decoding is strict for known fields.** A wrong-typed value in a
  field the implementation knows (a `persona` with no `systemPrompt`, a `pace`
  that is a string) fails the whole import as an invalid archive, rather than
  being dropped. Unknown keys and absent members are the cases Rule 1 covers;
  this one it does not, and a lenient reader that skips the bad field is also
  valid.
- **The `ref_codes.npy` frame ceiling assumes a 20 s encoder.** The reader
  accepts at most 256 frames, enough for the 20 s encoder (≤ 250). The shipped
  encoder takes 40 s, which can emit about twice that. The reader and this
  document should agree on one number before a long section is stored.

- **Cross-implementation zip edge cases are untested.** Duplicate member
  names and directory-entry case sensitivity are handled however each zip
  library's reader happens to handle them (Swift's `ZIPFoundation` vs.
  Python's `zipfile`), and the two have not been cross-checked against each
  other on either point. Don't rely on either behavior until that's verified;
  writers SHOULD simply never emit duplicate member names.

## Conformance

An implementation conforms when it can:

- import a pack whose `engines` map contains ids it does not recognise;
- import a pack with no `source/`;
- import a pack with no `engines/`;
- import a pack where some manifest-referenced member is missing, without
  losing the rest of that variant's installable assets (Rule 1);
- reject a pack whose `base` variant has nothing installable (Rule 2), without
  leaving any other variant partially installed (Rule 3);
- round-trip a multi-variant pack without dropping variants;
- round-trip `provenance` unchanged even though its shape is not understood;
- round-trip an `avatar`, and import a pack whose `avatar` names a missing
  or non-PNG member without failing (Rule 1);
- export with and without `source/`, dropping `engines/qwen3-0.6b/` and
  `engines/qwen3-1.7b/` with it;
- ignore (and re-prepare) an `engines/qwen3-0.6b/` or `engines/qwen3-1.7b/`
  whose `derivedFrom.sha256`, `prepVersion`, `mel` or `text` does not match what
  it would prepare from, or whose arrays are malformed, without failing the pack;
- never consume the other size's prepared-voice folder;
- fail the whole import on a path with an empty, `.`/`..`, `/` or `\` component,
  and on a `gvoice` above the newest version it reads.

## Roadmap (documented, not yet in the format)

Toward a format other apps and vendors can adopt. Each is additive unless noted.

- **Consent and licence.** A cloned voice is someone's likeness. Planned: `consent` (whose voice,
  that they agreed, when, for what use) and `license` (an SPDX identifier, or a short statement
  such as "personal use only"), plus an optional C2PA content-credentials member for labelling
  synthetic media.
- **Identification.** A `mimetype` file as the first, uncompressed zip entry and a registered media
  type (e.g. `application/vnd.gloam.voice+zip`), the way EPUB is recognised without the extension.
- **Portable core vs. extensions.** The core: identity, takes (language, style), transcripts,
  consent, licence, avatar. Engine renditions move under reverse-DNS ids
  (`fm.gloam.qwen3-0.6b`) so other vendors add theirs without colliding.
- **Text and audio rules.** Transcripts in UTF-8, Unicode NFC. Loudness measured per ITU-R
  BS.1770; allowed sample rates stated.
- **Machine-checkable spec.** A JSON Schema for `manifest.json`, a set of valid and invalid test
  packs, and the Swift reader named as the reference implementation.
- **Standards venue.** If another party wants to adopt it, a W3C Community Group.
