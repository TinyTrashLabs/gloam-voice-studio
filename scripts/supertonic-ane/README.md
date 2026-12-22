# SuperTonic 3 on the Neural Engine

`build.sh` turns the upstream SuperTonic 3 ONNX release into the `supertonic-3-ane` model set that
`SupertonicANESpeechModel` (backend `supertonic-3-ane`) loads.

1. **fixpad.py**: upstream pads its convolutions by repeating the edge frame (`Pad mode=edge`), so padding a
   short line up to a fixed size changed its audio (11 dB log-spectrogram difference). Before each edge pad
   on the time axis the graph now fills the padded tail with the last real frame, which makes any amount of
   padding give the same output as none (measured 0.00 dB with ONNX Runtime). Applied to the vector
   estimator (28 pads), the text encoder (6) and the duration predictor (6, using its internal mask, which
   has one extra leading token). The vocoder's pads are causal (left only), so padding at the end is harmless.
2. **convert.py**: fixes the input sizes per bucket, simplifies (onnxsim), converts ONNX to PyTorch
   (onnx2torch, with older converters allowed for opset 19) and PyTorch to a Core ML ML Program. The duration
   predictor and text encoder are fp32 (CPU; fp16 moved the predicted length by a frame), the vector
   estimator and vocoder fp16 (Neural Engine). Size 32 does not compile for the Neural Engine, so the sizes
   are 64, 128 and 256 latent frames (about 4.5, 8.9 and 17.8 s).
3. **multifn.py**: one multi-function package per network (functions `b64`, `b128`, `b256`); the weights are
   stored once: 223 MB in all.

Checks (`e2e.py`, `melcmp.py`, M-series Mac): the Core ML pipeline matches ONNX on the same noise within
1.5–2.5 dB log-spectrogram difference (two ONNX runs with different noise: 7.8 dB), with identical lengths.
A 9 s line renders in about 140 ms at 8 steps (ONNX on the CPU: 1.6–2.0 s).
