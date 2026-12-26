import numpy as np, soundfile as sf, glob
def mel(p):
    y, sr = sf.read(p); n=2048; h=512; w=np.hanning(n); fr=np.stack([y[i:i+n]*w for i in range(0,len(y)-n,h)])
    return 10*np.log10(np.abs(np.fft.rfft(fr,axis=1)).T**2+1e-6)
def dist(a, b):
    k = min(a.shape[1], b.shape[1]); return float(np.mean(np.abs(a[:, :k] - b[:, :k])))
for f in sorted(glob.glob("e2e/*-onnx.wav")):
    o = mel(f); a = mel(f.replace("-onnx", "-ane"))
    print(f.split("/")[-1][:-9], f"onnx vs ane {dist(o,a):.2f} dB")
