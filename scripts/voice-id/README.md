# Voice ID (who is talking)

`convert.py <out.mlpackage> [folder of <voice>-<n>.wav, 16 kHz mono]` turns SpeechBrain's ECAPA-TDNN speaker model
(`speechbrain/spkrec-ecapa-voxceleb`, Apache 2.0) into one Core ML model: 3 s of 16 kHz audio in, a 192-number voiceprint
out, mel front end included. 21 MB (8-bit weights; the sound analysis tables stay 32-bit, rounding them cost up to 9 % of the match).
The app ships the model; `VoiceprintModel` in the `VoiceID` product runs it.

```
uv run --python 3.11 --with torch==2.5.1 --with torchaudio==2.5.1 --with coremltools==8.3.0 --with 'numpy<2' \
  --with 'huggingface_hub<0.30' --with speechbrain==1.0.2 python scripts/voice-id/convert.py VoiceID.mlpackage clips
```

Checked 2026-12-22 with 11 macOS voices, 3 sentences each: cosine with the original ≥ 0.997, 13 ms a clip on this Mac. 3 s of speech:
same voice 0.74 on average (worst 0.60), different voices 0.16 (closest 0.70). Synthetic voices, not people.
