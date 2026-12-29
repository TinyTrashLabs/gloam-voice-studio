"""ECAPA-TDNN speaker model (speechbrain/spkrec-ecapa-voxceleb, Apache 2.0) -> one Core ML model: 3 s of 16 kHz audio in, 192 numbers out.
The mel front end is inside the model, so an app only hands it samples. usage: convert.py <out.mlpackage> [folder with <voice>-<n>.wav to check]"""
import sys, glob, os, time, wave, collections, numpy as np, torch, coremltools as ct
import coremltools.optimize.coreml as cto
from huggingface_hub import snapshot_download
from speechbrain.lobes.models.ECAPA_TDNN import ECAPA_TDNN
from speechbrain.lobes.features import Fbank

N = 48000
snap = snapshot_download("speechbrain/spkrec-ecapa-voxceleb", local_files_only=True)
ecapa = ECAPA_TDNN(80, channels=[1024] * 4 + [3072], kernel_sizes=[5, 3, 3, 3, 1], dilations=[1, 2, 3, 4, 1], attention_channels=128, lin_neurons=192)
ecapa.load_state_dict(torch.load(f"{snap}/embedding_model.ckpt", map_location="cpu")); ecapa.eval()
fbank = Fbank(n_mels=80).eval()

def reference(x):
    with torch.no_grad():
        f = fbank(torch.tensor(x)[None]); f = f - f.mean(1, keepdim=True)
        return ecapa(f)[0, 0].numpy()

class Whole(torch.nn.Module):
    def __init__(s):
        super().__init__()
        t = torch.arange(400).float(); k = torch.arange(201).float()[:, None]
        w = torch.hamming_window(400); a = 2 * np.pi * k * t / 400
        s.register_buffer("dft", torch.cat([torch.cos(a) * w, -torch.sin(a) * w])[:, None])
        # The filter bank exactly as speechbrain builds it: what comes out for each single frequency.
        fb = fbank.compute_fbanks
        fb.log_mel = False
        with torch.no_grad(): s.register_buffer("mel", fb(torch.eye(201)[None])[0])
        fb.log_mel = True
        s.ecapa = ecapa
    def forward(s, x):
        y = torch.nn.functional.conv1d(torch.nn.functional.pad(x[:, None], (200, 200)), s.dft, stride=160)
        p = y[:, :201] ** 2 + y[:, 201:] ** 2
        m = 10 * torch.log(torch.clamp(torch.matmul(p.transpose(1, 2), s.mel), min=1e-10)) / np.log(10)
        m = torch.maximum(m, m.amax((1, 2), keepdim=True) - 80)
        e = s.ecapa(m - m.mean(1, keepdim=True))[:, 0]
        return e / torch.sqrt((e * e).sum(1, keepdim=True))

whole = Whole().eval()
x = torch.randn(1, N) * 0.05
with torch.no_grad(): traced = torch.jit.trace(whole, x)
m = ct.convert(traced, inputs=[ct.TensorType("audio", (1, N))], outputs=[ct.TensorType("voiceprint")], minimum_deployment_target=ct.target.iOS17,
               compute_precision=ct.precision.FLOAT32, compute_units=ct.ComputeUnit.CPU_ONLY)
# 8 bits for the network, but never for the sound analysis tables: rounding those cost up to 9 % of the match.
eight = cto.OpLinearQuantizerConfig(mode="linear_symmetric", weight_threshold=4096)
big = cto.get_weights_metadata(m, weight_threshold=4096)
tables = {k: None for k, v in big.items() if tuple(v.val.shape) in ((402, 1, 400), (201, 80), (80, 201))}
assert len(tables) == 2, list(big)
m = cto.linear_quantize_weights(m, cto.OptimizationConfig(global_config=eight, op_name_configs=tables))
m.short_description = "Voiceprint: 3 s of 16 kHz mono audio -> 192 numbers (unit length). ECAPA-TDNN, speechbrain/spkrec-ecapa-voxceleb, Apache 2.0."
m.save(sys.argv[1])
if len(sys.argv) < 3: sys.exit()

def load(p):
    w = wave.open(p); assert w.getframerate() == 16000
    return np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(np.float32) / 32768
def fit(x): return np.resize(x, N) if len(x) < N else x[:N]     # short clips repeat
def core(x): return m.predict({"audio": fit(x)[None]})["voiceprint"][0]
cos = lambda a, b: float(np.dot(a, b) / np.linalg.norm(a) / np.linalg.norm(b))
clips = {os.path.basename(p)[:-4]: load(p) for p in sorted(glob.glob(sys.argv[2] + "/*.wav"))}
print("same clip, original vs converted: min cosine %.4f" % min(cos(reference(fit(x)), core(x)) for x in clips.values()))
t = time.time(); [core(x) for x in list(clips.values())[:10]]; print("%.0f ms each" % ((time.time() - t) * 100))
for sec in (1, 1.5, 2, 3):
    e = {k: core(x[:int(16000 * sec)]) for k, x in clips.items()}
    full = {k: core(x) for k, x in clips.items()}
    who = lambda k: k.split("-")[0]
    same = [cos(e[a], full[b]) for a in e for b in full if a != b and who(a) == who(b)]
    diff = [cos(e[a], full[b]) for a in e for b in full if who(a) != who(b)]
    print("%.1f s: same voice %.2f (worst %.2f) · different %.2f (closest %.2f)" % (sec, np.mean(same), min(same), np.mean(diff), max(diff)))
