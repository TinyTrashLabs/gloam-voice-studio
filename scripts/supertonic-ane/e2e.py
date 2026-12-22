# End-to-end check: the same Supertonic pipeline with Core ML (Neural Engine) parts in place of ONNX,
# same random noise, compared with the ONNX original. Inputs are padded up to a fixed bucket size.
import time, numpy as np, coremltools as ct, soundfile as sf
from supertonic import TTS
BUCKETS = [64, 128, 256]
HOP = 3072
class CML:
    def __init__(self, name, kind):
        self.kind = kind
        self.m = {B: ct.models.MLModel(f"{name}_T{B}_L{B}.mlpackage", compute_units=(ct.ComputeUnit.CPU_ONLY if kind in ("dp","te") else ct.ComputeUnit.CPU_AND_NE)) for B in BUCKETS}
        self.ms = 0.0
    def run(self, _, feed):
        n = max([v.shape[-1] for k, v in feed.items() if k in ("text_ids","text_mask","noisy_latent","text_emb","latent_mask","latent")])
        B = next(b for b in BUCKETS if b >= n)
        pad = {}
        for k, v in feed.items():
            if k in ("text_ids","text_mask","noisy_latent","text_emb","latent_mask","latent"):
                w = [(0,0)]*(v.ndim-1) + [(0, B - v.shape[-1])]
                v = np.pad(v, w)
            pad[k] = v.astype(np.int32) if k == "text_ids" else v.astype(np.float32)
        t = time.time(); out = list(self.m[B].predict(pad).values())[0]; self.ms += (time.time()-t)*1000
        if self.kind == "te": out = out[..., :feed["text_ids"].shape[-1]]
        if self.kind == "ve": out = out[..., :feed["noisy_latent"].shape[-1]]
        if self.kind == "voc": out = out[..., :feed["latent"].shape[-1] * HOP]
        return [out]
tts = TTS(auto_download=False) if "auto_download" in TTS.__init__.__code__.co_varnames else TTS()
eng = tts.model
orig = (eng.dp_ort, eng.text_enc_ort, eng.vector_est_ort, eng.vocoder_ort)
ane = (CML("duration_predictor","dp"), CML("text_encoder","te"), CML("vector_estimator","ve"), CML("vocoder","voc"))
lines = ["Ooh, really?", "I found the biggest berry this morning, and I was going to save it for you.",
         "Oh, hi! You're back! Okay, okay, guess what? I found the biggest berry this morning, and I was going to save it for you. I really was."]
for voice in ([] if "--seeds" in __import__("sys").argv else ["F4", "M1"]):
    style = tts.get_voice_style(voice)
    for i, line in enumerate(lines):
        for steps in [8, 4]:
            outs = {}
            for tag, parts in (("onnx", orig), ("ane", ane)):
                eng.dp_ort, eng.text_enc_ort, eng.vector_est_ort, eng.vocoder_ort = parts
                for p in ane: p.ms = 0
                np.random.seed(7); t = time.time()
                wav, dur = eng([line], style, total_step=steps, speed=1.05, lang="en")
                outs[tag] = (wav.squeeze(), (time.time()-t)*1000)
                sf.write(f"e2e/{voice}-{i}-s{steps}-{tag}.wav", wav.squeeze(), eng.sample_rate)
            a, b = outs["onnx"][0], outs["ane"][0]; k = min(len(a), len(b))
            snr = 10*np.log10(np.sum(a[:k]**2) / max(np.sum((a[:k]-b[:k])**2), 1e-12))
            print(f"{voice} line{i} s{steps}: {k/eng.sample_rate:.2f}s audio  onnx-cpu {outs['onnx'][1]:.0f} ms  ane {outs['ane'][1]:.0f} ms (models {sum(p.ms for p in ane):.0f})  len {len(a)} vs {len(b)}  SNR {snr:.1f} dB")
# Baseline: ONNX with two different noise seeds.
eng.dp_ort, eng.text_enc_ort, eng.vector_est_ort, eng.vocoder_ort = orig
style = tts.get_voice_style("F4")
for seed in (7, 8):
    np.random.seed(seed); wav, _ = eng([lines[1]], style, total_step=8, speed=1.05, lang="en")
    sf.write(f"e2e/seed{seed}.wav", wav.squeeze(), eng.sample_rate)
