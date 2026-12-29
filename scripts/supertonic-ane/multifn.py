# Combine the per-size models into one package per part (weights shared across sizes).
import coremltools as ct, shutil, os
from coremltools.models.utils import MultiFunctionDescriptor, save_multifunction
os.makedirs("pkg", exist_ok=True)
for part in ["duration_predictor", "text_encoder", "vector_estimator", "vocoder"]:
    d = MultiFunctionDescriptor()
    for B in (64, 128, 256): d.add_function(f"{part}_T{B}_L{B}.mlpackage", src_function_name="main", target_function_name=f"b{B}")
    d.default_function_name = "b128"
    out = f"pkg/{part}.mlpackage"; shutil.rmtree(out, ignore_errors=True); save_multifunction(d, out)
    print(part, os.popen(f"du -sh {out}").read().split()[0], "(separate:", os.popen(f"du -ch {part}_T*_L*.mlpackage | tail -1").read().split()[0] + ")")
