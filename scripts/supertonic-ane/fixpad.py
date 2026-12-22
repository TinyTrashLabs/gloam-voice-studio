# Make Supertonic's edge-padded convolutions padding-invariant: before each edge Pad on the time axis,
# fill the padded tail (mask == 0) with the last valid frame, so the edge copy matches an unpadded run.
import onnx, numpy as np, shutil
from onnx import helper, numpy_helper
D = "/Users/david/.cache/supertonic3/onnx/"
for name, maskname in (("vector_estimator", "latent_mask"), ("text_encoder", "text_mask"), ("duration_predictor", "/sentence_encoder/Concat_2_output_0")):
    m = onnx.load(D + name + ".onnx"); g = m.graph
    pre = []
    def node(op, ins, outs, **kw): pre.append(helper.make_node(op, ins, outs, **kw))
    g.initializer.extend([numpy_helper.from_array(np.array([1], np.int64), "fx_one"),
                          numpy_helper.from_array(np.array([2], np.int64), "fx_ax2"),
                          numpy_helper.from_array(np.array([np.iinfo(np.int64).max], np.int64), "fx_big"),
                          numpy_helper.from_array(np.array([0,0,0,0,0,1], np.int64), "fx_pad1"),
                          numpy_helper.from_array(np.array(1.0, np.float32), "fx_f1")])
    # onehot of the last valid frame = mask[t] - mask[t+1]
    node("Slice", [maskname, "fx_one", "fx_big", "fx_ax2"], ["fx_next0"])
    node("Pad", ["fx_next0", "fx_pad1"], ["fx_next"], mode="constant")
    node("Sub", [maskname, "fx_next"], ["fx_onehot"])
    node("Sub", ["fx_f1", maskname], ["fx_inv"])
    out_nodes = []; k = 0
    for n in g.node:
        mode = [a.s.decode() for a in n.attribute if a.name == "mode"]
        if n.op_type == "Pad" and mode and mode[0] == "edge":
            x = n.input[0]; p = f"fx{k}_"; k += 1
            out_nodes += [helper.make_node("Mul", [x, "fx_onehot"], [p+"xl"]),
                          helper.make_node("ReduceSum", [p+"xl", "fx_ax2"], [p+"last"], keepdims=1),
                          helper.make_node("Mul", [x, maskname], [p+"xm"]),
                          helper.make_node("Mul", [p+"last", "fx_inv"], [p+"tail"]),
                          helper.make_node("Add", [p+"xm", p+"tail"], [p+"x"])]
            n.input[0] = p + "x"
        out_nodes.append(n)
    producer = next((i for i, n in enumerate(out_nodes) if maskname in n.output), None)
    if producer is None: final = pre + out_nodes
    else: final = out_nodes[:producer+1] + pre + out_nodes[producer+1:]
    del g.node[:]; g.node.extend(final)
    onnx.checker.check_model(m)
    onnx.save(m, f"fixed/{name}.onnx"); print(name, "patched", k, "edge pads")
for f in ("vocoder.onnx", "tts.json", "unicode_indexer.json"): shutil.copy(D + f, "fixed/" + f)
