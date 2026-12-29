# SuperTonic voice encoder

Making a SuperTonic voice from a recording needs a speech encoder, which Supertone never released.
`export.py` converts the community one ([fdemelo/open-supertonic2-pytorch](https://huggingface.co/fdemelo/open-supertonic2-pytorch),
by Flávio De Melo) to `speech_encoder.safetensors` (88 MB) for `SupertonicVoiceFitter` in our mlx-audio-swift fork. The app downloads
it from `tinytrashlabs/supertonic-3-voice-encoder` the first time someone makes a voice.

    python export.py WEIGHTS_DIR 'renders/preset_*.wav' speech_encoder.safetensors

- `WEIGHTS_DIR` is a checkout of the weights repo; the `open-supertonic-tts` package must be installed to unpickle it.
- The renders are about 40 lines spoken by SuperTonic 3's own ten presets at 44.1 kHz. They train the small regression that rebuilds the
  band above 12 or 16 kHz: most recordings and all our stored references stop there, and the encoder returns noise without it.

License: BigScience Open RAIL-M, like SuperTonic, use restrictions included. Its author notes that some of its training recordings carry
non-commercial terms and that it is unsettled whether those reach the weights; check that before using it in something you sell.
