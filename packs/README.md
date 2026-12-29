# `.gvoice` packs

**2026-12-28: seven packs ship inside the Mac app**, the same voices as the iPhone app: `benson`,
`billie-frost`, `dot`, `jeff`, `marcus`, `ms-hart`, `sonny-vale` (`project.yml` lists them;
`StarterVoices` installs them on first launch). They are the iPhone repo's `Packs/` plus
`engines/supertonic/`: a SuperTonic voice, and the longer recording it was made from (Benson's own
is long enough). When the iPhone packs change, copy them again and put that folder back.

**2026-10-05: emotion and language packs.** `benson` now carries the five Gloam styles in English
and in Spanish (`es-flat` … `es-hype`, plus his original `es` take), and four new voices ship
with all five styles: `ms-hart`, `marcus`, `dot` and `dj-rocksteady`. Styles and languages follow
docs/gvoice-format.md ("Styles", "Choosing a take"); each take carries explicit `language` /
`style` fields. Built with the `gloam-voice-pack` skill: base = the voice's Clone Studio read
(Rocksteady keeps the Shane base read of the same ElevenLabs voice), style and Spanish takes read
with ElevenLabs `eleven_v4`, normalised to 24 kHz mono at -17 LUFS; headshots are generated
portraits in the starter style (no real likeness). Qwen prepared voices refreshed with
`spike gvoice-qwen-prep … --models <qwen3-0.6b-ane>`.

The two starter voices, built with `spike gvoice-build` (see
`Sources/spike/main.swift`) per `docs/gvoice-format.md`. Both are ElevenLabs
voices whose rights Tiny Trash Labs holds, shipped with the repo so a fresh
clone has something to speak with.

Built from a debug binary at `.build/arm64-apple-macosx/debug/spike`; adjust
the path if your build config differs (e.g. `.build/release/spike`).

## What `source/` holds

Each pack's `source/ref.wav` is a ~10 s read at **24 kHz mono** — LuxTTS's
native rate, so nothing resamples on the way in — with the exact submitted
text inline in the manifest. Per the format spec `lux-tts` consumes `source/`
directly and needs no `engines/` entry, so this reference *is* the LuxTTS
voice.

Two properties matter and are easy to lose:

- **The transcript must be verbatim.** Audio and words have to describe the
  same span, because the text encoder sizes its output from the reference's
  frames-per-token ratio. A mismatch produces a rushed, clipped read.
- **Short beats long.** The fm_decoder ODE runs over prompt + text frames on
  every one of its steps, and the reference dominates that sequence. These
  replaced 27 s and 19 s masters and cut render cost roughly 2.4×, with no
  loss of likeness.

These reads were generated from the same ElevenLabs voices the `elevenlabs`
rendition names, which is what makes them verbatim by construction.

**Benson is the exception (2026-10-03):** its `source/ref.wav` is a 64.7 s
master (`eleven_v4`, 24 kHz, an in-character monologue, transcript checked
word for word), because Qwen and Breeze TTS 2 clone his accent much better
from a long reference. LuxTTS keeps a short reference through the pack's
`engines/lux-tts/` window: the first 14.2 s of that same master, cut in
silence after a full sentence, with its own transcript and `derivedFrom`.
Readers that honour the window (the app, `unpack-gvoice.py`) never hand
LuxTTS the long master.
It also carries `engines/breeze-tts-2/voice.json`: "Speaks English with an
Argentine accent." at CFG 2. Without it, Breeze renders him faintly British.
That setting was picked by ear from a set of accent-only takes.

## Prepared Qwen voice

Each pack also carries `engines/qwen3-0.6b/` (`ref_codes.npy`, `spk_embed.npy`, `voice.json`;
see "The `qwen3-0.6b` prepared voice" in `docs/gvoice-format.md`), so a device running Qwen3-TTS
0.6B skips the on-device voice prep. It is derived from `source/ref.wav` and carries that file's
sha256, so it must be refreshed whenever the reference changes (readers ignore a stale one):

```sh
QWEN_ANE_MODELS=<models dir> $SPIKE gvoice-qwen-prep packs/*.gvoice          # add / refresh
QWEN_ANE_MODELS=<models dir> $SPIKE gvoice-qwen-prep packs/*.gvoice --check  # report only
```

## Consumers

`gloam-dj` imports both with `scripts/unpack-gvoice.py`, which writes
`supertonic-voices/<slug>.json` and `luxtts-sources/<slug>.{wav,txt}` into the
iOS bundle. That round-trip is byte-identical to what ships today.

## Building

```sh
SPIKE=.build/arm64-apple-macosx/debug/spike
SRC=../gloam-dj/apps/android/ios/App/App

$SPIKE gvoice-build --name "Billie Frost" --slug billie-frost \
  --out packs/billie-frost.gvoice \
  --ref-wav "$SRC/luxtts-sources/billie-frost.wav" \
  --ref-text-file "$SRC/luxtts-sources/billie-frost.txt" \
  --engine "supertonic:style.json=@$SRC/supertonic-voices/billie-frost.json" \
  --engine 'kokoro:voice.json={"speaker": "bf_emma"}' \
  --engine 'elevenlabs:voice.json={"voiceId": "hHUgSJ0by3cJ5z5U0fRp"}' \
  --engine 'qwen3-design:voice.json={"instruct": "A warm, chatty British woman with a soft working-class accent - conversational and easygoing, like catching up with a mate over a cuppa."}'

$SPIKE gvoice-build --name "Shane Ember" --slug shane \
  --out packs/shane.gvoice \
  --ref-wav "$SRC/luxtts-sources/shane.wav" \
  --ref-text-file "$SRC/luxtts-sources/shane.txt" \
  --engine "supertonic:style.json=@$SRC/supertonic-voices/shane.json" \
  --engine 'kokoro:voice.json={"speaker": "am_michael"}' \
  --engine 'elevenlabs:voice.json={"voiceId": "MuZSq16KJKpvg4F181TX"}' \
  --engine 'qwen3-design:voice.json={"instruct": "A warm, easygoing late-night American radio host - smooth, unhurried delivery, like spinning records at 2am for the night owls."}'
```

## Voices

| | `billie-frost` | `shane` |
| --- | --- | --- |
| name | Billie Frost | Shane Ember |
| read | British, warm, late-night | American, unhurried, late-night |
| `source/ref.wav` | 11.5 s | 9.4 s |
| kokoro speaker | `bf_emma` | `am_michael` |
