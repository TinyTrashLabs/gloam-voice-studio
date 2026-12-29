"""Export the community SuperTonic speech encoder for MLX voice fitting.

usage: export.py WEIGHTS_DIR PRESET_RENDERS_GLOB OUT.safetensors

WEIGHTS_DIR holds pt/speech-encoder.pt from hf.co/fdemelo/open-supertonic2-pytorch
(BigScience Open RAIL-M; needs the open-supertonic-tts package to unpickle).
PRESET_RENDERS_GLOB matches 44.1 kHz wavs spoken by SuperTonic 3's own presets. They
train the two small ridge regressions ("topend") that predict the level of the missing
top band for recordings that stop at 12 or 16 kHz. The encoder needs that band.
"""
import sys, glob
import numpy as np, librosa, torch
from safetensors.numpy import save_file
import open_supertonic_tts.models.modules.speech_autoencoding.speech_autoencoder as ae

SR, N, H = 44100, 2048, 512
weights, renders, out = sys.argv[1:4]
enc = torch.load(f"{weights}/pt/speech-encoder.pt", map_location="cpu", weights_only=False).eval()
t = {}
for k, v in enc.state_dict().items():
    if "num_batches" in k:
        continue
    a = v.numpy().astype(np.float32)
    if a.ndim == 3 and "gamma" not in k:  # torch conv [out, in, k] -> MLX [out, k, in]
        a = a.transpose(0, 2, 1)
    if k.startswith("cn_layers."):
        k = k.replace(".norm.", ".norm.norm.")
    t[k] = a
t["mel_basis"] = librosa.filters.mel(sr=SR, n_fft=N, n_mels=228, fmin=0.0, fmax=None).astype(np.float32)


def grid(cut):
    k = int(cut * 0.945 / SR * N)
    return (k, np.unique(np.linspace(0, k, 41).astype(int)),
            np.linspace(k, N // 2 + 1, 17 if cut < 14000 else 9).astype(int))


def spec(y):
    return librosa.stft(y / np.sqrt((y ** 2).mean()) * 0.1, n_fft=N, hop_length=H)


def bands(s, e):
    return np.log(np.stack([(np.abs(s[a:b]) ** 2).mean(0) for a, b in zip(e[:-1], e[1:])]) + 1e-9)


def features(s, e):
    x = bands(s, e)
    return np.concatenate([x, np.roll(x, 1, 1), np.roll(x, -1, 1), np.ones((1, x.shape[1]))])


def lowpass(y, cut):
    return librosa.resample(librosa.resample(y, orig_sr=SR, target_sr=2 * cut), orig_sr=2 * cut, target_sr=SR)


files = sorted(glob.glob(renders))
assert files, "no preset renders"
for cut in (12000, 16000):
    _, low, high = grid(cut)
    ys = [librosa.load(p, sr=SR)[0] for p in files]
    X = np.concatenate([features(spec(lowpass(y, cut)), low) for y in ys], 1)
    Y = np.concatenate([bands(spec(y), high) for y in ys], 1)
    t[f"topend.{cut}"] = np.linalg.solve(X @ X.T + 3 * np.eye(len(X)), X @ Y.T).T.astype(np.float32)
save_file({k: np.ascontiguousarray(v) for k, v in t.items()}, out)
print(out, len(t), "tensors", round(sum(v.nbytes for v in t.values()) / 1e6), "MB")
