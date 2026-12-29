import sys, time, numpy as np, torch, onnx, coremltools as ct
from onnx2torch import convert
from onnx2torch.node_converters import registry as R
# Supertonic is opset 19; reuse the newest converter of each op for any missing version.
_get = R.get_converter
def _lenient(operation_type, version, domain=''):
    for v in range(version, 0, -1):
        try: return _get(operation_type=operation_type, version=v, domain=domain)
        except NotImplementedError: pass
    raise NotImplementedError(operation_type)
R.get_converter = _lenient
import onnx2torch.converter as C; C.get_converter = _lenient
import os; D = os.environ.get("SRC", "/Users/david/.cache/supertonic3/onnx/")
name = sys.argv[1]; T = int(sys.argv[2]); L = int(sys.argv[3])  # text length, latent length buckets
g = onnx.load(D + name + ".onnx")
# Fix the input sizes for this bucket, fold the shape arithmetic away, then fill empty Clip bounds.
dims = {"batch_size": 1, "text_length": T, "latent_length": L}
for i in g.graph.input:
    for d in i.type.tensor_type.shape.dim:
        if d.dim_param: d.dim_value = dims[d.dim_param]
try:
    from onnxsim import simplify
    g, ok = simplify(g); print("simplified", ok)
except Exception as e: print("no simplify:", str(e)[:120])
from onnx import helper, numpy_helper
# Constant nodes -> initializers (onnx2torch wants conv weights as initializers).
keep=[]
for n in g.graph.node:
    if n.op_type=="Constant" and n.attribute and n.attribute[0].name=="value":
        t=numpy_helper.to_array(n.attribute[0].t); g.graph.initializer.append(numpy_helper.from_array(t,n.output[0]))
    else: keep.append(n)
del g.graph.node[:]; g.graph.node.extend(keep)
producers={o:n for n in g.graph.node for o in n.output}
for n in g.graph.node:
    if n.op_type=="Conv" and n.input[1] in producers: print("conv weight from", producers[n.input[1]].op_type, n.input[1])
for n in g.graph.node:
    if n.op_type == "Clip":
        for k, val in ((1, -65504.0), (2, 65504.0)):
            if len(n.input) > k and n.input[k] == "":
                cname = f"{n.name}_bound{k}"; g.graph.initializer.append(numpy_helper.from_array(np.array(val, np.float32), cname)); n.input[k] = cname
            elif len(n.input) <= k:
                cname = f"{n.name}_bound{k}"; g.graph.initializer.append(numpy_helper.from_array(np.array(val, np.float32), cname)); n.input.append(cname)
m = convert(g).eval()
if name == "vocoder":
    ex = (torch.randn(1,144,L),)
    names = ["latent"]
elif name == "vector_estimator":
    ex = (torch.randn(1,144,L), torch.randn(1,256,T), torch.randn(1,50,256), torch.ones(1,1,L), torch.ones(1,1,T), torch.tensor([1.0]), torch.tensor([8.0]))
    names = ["noisy_latent","text_emb","style_ttl","latent_mask","text_mask","current_step","total_step"]
elif name == "duration_predictor":
    ex = (torch.randint(0,100,(1,T)), torch.randn(1,8,16), torch.ones(1,1,T))
    names = ["text_ids","style_dp","text_mask"]
elif name == "text_encoder":
    ex = (torch.randint(0,100,(1,T)), torch.randn(1,50,256), torch.ones(1,1,T))
    names = ["text_ids","style_ttl","text_mask"]
with torch.no_grad():
    ref = m(*ex)
    tr = torch.jit.trace(m, ex, check_trace=False)
inputs = [ct.TensorType(name=n, shape=e.shape, dtype=(np.int32 if e.dtype in (torch.int64,torch.int32) else np.float32)) for n,e in zip(names,ex)]
t=time.time()
ml = ct.convert(tr, inputs=inputs, convert_to="mlprogram", compute_precision=(ct.precision.FLOAT32 if os.environ.get("PREC")=="32" else ct.precision.FLOAT16), minimum_deployment_target=ct.target.iOS17)
out = f"{name}_T{T}_L{L}.mlpackage"; ml.save(out); print("converted", out, f"{time.time()-t:.0f}s")
feed = {n: e.numpy().astype(np.int32 if e.dtype==torch.int64 else np.float32) for n,e in zip(names,ex)}
r0 = ref[0] if isinstance(ref,(tuple,list)) else ref
for cu in ([ct.ComputeUnit.CPU_AND_NE] if "--fast" in sys.argv else [ct.ComputeUnit.CPU_AND_NE, ct.ComputeUnit.CPU_AND_GPU, ct.ComputeUnit.CPU_ONLY]):
    mm = ct.models.MLModel(out, compute_units=cu)
    o = mm.predict(feed); o = list(o.values())[0]
    ts=[]
    for _ in range(10):
        t=time.time(); mm.predict(feed); ts.append(time.time()-t)
    err = float(np.abs(o - r0.numpy()).max()); scale=float(np.abs(r0.numpy()).max())
    print(f"  {cu.name:12s} median {np.median(ts)*1000:6.1f} ms   max err {err:.4f} (of {scale:.2f})")
