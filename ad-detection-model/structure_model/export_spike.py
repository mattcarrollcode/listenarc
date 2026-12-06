"""Core ML export of the structure model: ``encode`` and ``decode_title``
packages (FP16, then 4-bit palettized) and a ``report.json`` with size,
speed, Neural Engine placement and error against the float32 model.

Without ``--run`` it is the spike: random weights in the published 270M shape
with a pruned 32K vocabulary, for shapes, placement, size and speed only.
With ``--run RUN --base BASE`` it exports a trained run and measures the
error on a real held-out window.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import time

import numpy as np

from structure_model import t5gemma2 as T

# Gemma 3 270M's text shape, used for both halves of T5Gemma 2 270M-270M.
SHAPE = dict(hidden_size=640, intermediate_size=2048, num_hidden_layers=18,
             num_attention_heads=4, num_key_value_heads=1, head_dim=256,
             sliding_window=512, query_pre_attn_scalar=256.0)
LENGTH, TITLE_LEN, VOCAB = 2048, 16, 32768


def config() -> T.Config:
    layers = tuple("full_attention" if (i + 1) % 6 == 0 else "sliding_attention"
                   for i in range(SHAPE["num_hidden_layers"]))
    text = T.TextConfig(vocab_size=VOCAB, layer_types=layers, eoi_token_index=VOCAB - 1, **SHAPE)
    return T.Config(text, T.TextConfig(**{**text.__dict__, "final_logit_softcapping": None}))


def random_params(cfg: T.Config, seed: int = 0) -> dict:
    rng = np.random.default_rng(seed)
    h, f = SHAPE["hidden_size"], SHAPE["intermediate_size"]
    nq, nkv, d = SHAPE["num_attention_heads"], SHAPE["num_key_value_heads"], SHAPE["head_dim"]
    params = {T.ENC + "embed_tokens.weight": rng.normal(0, 0.02, (VOCAB, h)),
              T.ENC + "embed_tokens.eoi_embedding": np.zeros(h),
              T.ENC + "norm.weight": np.zeros(h), T.DEC + "norm.weight": np.zeros(h)}
    for prefix in (T.ENC, T.DEC):
        for i in range(SHAPE["num_hidden_layers"]):
            p = f"{prefix}layers.{i}."
            params.update({
                p + "self_attn.q_proj.weight": rng.normal(0, 0.02, (nq * d, h)),
                p + "self_attn.k_proj.weight": rng.normal(0, 0.02, (nkv * d, h)),
                p + "self_attn.v_proj.weight": rng.normal(0, 0.02, (nkv * d, h)),
                p + "self_attn.o_proj.weight": rng.normal(0, 0.02, (h, nq * d)),
                p + "self_attn.q_norm.weight": np.zeros(d), p + "self_attn.k_norm.weight": np.zeros(d),
                p + "mlp.gate_proj.weight": rng.normal(0, 0.02, (f, h)),
                p + "mlp.up_proj.weight": rng.normal(0, 0.02, (f, h)),
                p + "mlp.down_proj.weight": rng.normal(0, 0.02, (h, f)),
                **{p + n + ".weight": np.zeros(h) for n in (
                    "pre_self_attn_layernorm", "post_self_attn_layernorm",
                    "pre_feedforward_layernorm", "post_feedforward_layernorm")}})
    params.update({"time_proj.weight": rng.normal(0, 0.02, (h, 5)),
                   "type_head.weight": rng.normal(0, 0.02, (7, h)), "type_head.bias": np.zeros(7),
                   "start_head.weight": rng.normal(0, 0.02, (1, h)), "start_head.bias": np.zeros(1)})
    return {k: v.astype(np.float32) for k, v in params.items()}


def placement(compiled: Path) -> dict:
    """Ops per compute device, from Core ML's compute plan."""
    import coremltools as ct
    plan = ct.models.compute_plan.MLComputePlan.load_from_path(
        str(compiled), compute_units=ct.ComputeUnit.CPU_AND_NE)
    counts: dict[str, int] = {}
    program = plan.model_structure.program
    for function in program.functions.values():
        for op in function.block.operations:
            usage = plan.get_compute_device_usage_for_mlprogram_operation(op)
            device = type(usage.preferred_compute_device).__name__ if usage else "none"
            counts[device] = counts.get(device, 0) + 1
    return counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--run", type=Path, help="a trained sweep run (params.npz, vocab.json)")
    parser.add_argument("--base", type=Path, help="its base directory (config.json)")
    parser.add_argument("--window", type=Path, default=Path(
        "runs/structure-model/windows-t5g2/feed-1fc3c9b5291dda0ce008-78580430-AF55-4501-A192-4ECBE0B98B6C.npz"),
        help="a cached held-out window file, for --run")
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    import coremltools as ct
    import coremltools.optimize.coreml as cto
    import torch
    from structure_model.torch_mirror import DecodeTitle, Encode, Mirror

    rng = np.random.default_rng(1)
    if args.run:
        from structure_model import model as M, prune as P
        cfg = T.Config.from_dict(json.loads((args.base / "config.json").read_text()))
        params = M.load_params(args.run / "params.npz")
        vocab = P.load(args.run / "vocab.json")
        table = P.lookup(vocab, vocab["unk"])
        with np.load(args.window) as z:
            w = {k: z[k][0] for k in ("input_ids", "attention_mask", "time", "title_inputs", "title_span")}
        from structure_model.data import TITLE_TOKENS
        length, vocab_size, title_len = len(w["input_ids"]), vocab["size"], TITLE_TOKENS
        ids = torch.tensor(table[w["input_ids"]][None], dtype=torch.int32)
        mask = torch.tensor(w["attention_mask"][None], dtype=torch.int32)
        timing = torch.tensor(w["time"][None], dtype=torch.float32)
        title = torch.tensor(table[w["title_inputs"][0]][None], dtype=torch.int32)
        span = torch.tensor(w["title_span"][0][None], dtype=torch.int32)
    else:
        cfg, length, vocab_size, title_len = config(), LENGTH, VOCAB, TITLE_LEN
        params = random_params(cfg)
        ids = torch.tensor(rng.integers(4, VOCAB - 1, (1, LENGTH)), dtype=torch.int32)
        mask = torch.ones(1, LENGTH, dtype=torch.int32)
        mask[0, 1900:] = 0
        timing = torch.rand(1, LENGTH, 5)
        title = torch.tensor(rng.integers(4, VOCAB - 1, (1, TITLE_LEN)), dtype=torch.int32)
        span = torch.zeros(1, LENGTH, dtype=torch.int32)
        span[0, 300:700] = 1
    mirror = Mirror(params, cfg.encoder, cfg.decoder, length, title_len).eval()
    report = {"run": str(args.run) if args.run else None, "shape": SHAPE, "length": length,
              "title_len": title_len, "vocab": vocab_size,
              "parameters_millions": round(sum(v.size for v in params.values()) / 1e6, 1)}

    # The mirror must match the JAX model before anything is exported.
    import jax.numpy as jnp
    with torch.no_grad():
        states, type_logits, start_logits = mirror.encode(ids.long(), mask, timing)
        title_logits = mirror.decode_title(title.long(), states, span)
    jparams = {k: jnp.asarray(v) for k, v in params.items()}
    jstates = T.encode(jparams, cfg.encoder, jnp.asarray(ids.numpy()), jnp.asarray(mask.numpy()),
                       jnp.asarray(timing.numpy()) @ jparams["time_proj.weight"].T)
    jtitle = T.decode(jparams, cfg.decoder, jnp.asarray(title.numpy()), jstates, jnp.asarray(span.numpy()))
    valid = mask.numpy()[0].astype(bool)
    report["mirror_vs_jax_max_abs"] = {
        "states": float(np.abs(np.asarray(jstates)[0][valid] - states.numpy()[0][valid]).max()),
        "title_logits": float(np.abs(np.asarray(jtitle) - title_logits.numpy()).max())}
    print(json.dumps(report["mirror_vs_jax_max_abs"]), flush=True)

    traced_encode = torch.jit.trace(Encode(mirror), (ids, mask, timing))
    traced_title = torch.jit.trace(DecodeTitle(mirror), (title, states, span))
    packages = {}
    for name, traced, inputs, outputs in (
            ("encode", traced_encode,
             [ct.TensorType("input_ids", (1, length), np.int32),
              ct.TensorType("attention_mask", (1, length), np.int32),
              ct.TensorType("time", (1, length, 5), np.float32)],
             [ct.TensorType("states"), ct.TensorType("type_logits"), ct.TensorType("start_logits")]),
            ("decode_title", traced_title,
             [ct.TensorType("title_ids", (1, title_len), np.int32),
              ct.TensorType("states", (1, length, cfg.encoder.hidden_size), np.float16),
              ct.TensorType("span", (1, length), np.int32)],
             [ct.TensorType("logits")])):
        started = time.time()
        model = ct.convert(traced, inputs=inputs, outputs=outputs, convert_to="mlprogram",
                           compute_precision=ct.precision.FLOAT16,
                           minimum_deployment_target=ct.target.iOS18)
        fp16 = args.out / f"{name}-fp16.mlpackage"
        model.save(str(fp16))
        palettized = cto.palettize_weights(model, cto.OptimizationConfig(
            global_config=cto.OpPalettizerConfig(nbits=4, mode="kmeans",
                                                 granularity="per_grouped_channel", group_size=16)))
        int4 = args.out / f"{name}-int4.mlpackage"
        palettized.save(str(int4))
        packages[name] = {"convert_seconds": round(time.time() - started, 1),
                          "fp16_mb": round(sum(f.stat().st_size for f in fp16.rglob("*") if f.is_file()) / 1e6, 1),
                          "int4_mb": round(sum(f.stat().st_size for f in int4.rglob("*") if f.is_file()) / 1e6, 1)}
        for variant, path in (("fp16", fp16), ("int4", int4)):
            loaded = ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_AND_NE)
            feed = ({"input_ids": ids.numpy(), "attention_mask": mask.numpy(), "time": timing.numpy()}
                    if name == "encode" else
                    {"title_ids": title.numpy(), "states": states.numpy().astype(np.float16),
                     "span": span.numpy()})
            loaded.predict(feed)  # first call compiles and loads
            started = time.time()
            for _ in range(5):
                out = loaded.predict(feed)
            packages[name][f"{variant}_predict_ms"] = round((time.time() - started) / 5 * 1000, 1)
            if name == "encode":
                diff = np.abs(out["type_logits"][0][valid] - type_logits.numpy()[0][valid]).max()
                packages[name][f"{variant}_type_argmax_agreement"] = float(
                    (out["type_logits"][0][valid].argmax(-1) == type_logits.numpy()[0][valid].argmax(-1)).mean())
            else:
                diff = np.abs(out["logits"] - title_logits.numpy()).max()
                packages[name][f"{variant}_title_argmax_agreement"] = float(
                    (out["logits"][0].argmax(-1) == title_logits.numpy()[0].argmax(-1)).mean())
            packages[name][f"{variant}_max_abs_vs_fp32"] = float(diff)
            compiled = Path(loaded.get_compiled_model_path())
            packages[name][f"{variant}_placement"] = placement(compiled)
        print(name, json.dumps(packages[name]), flush=True)
    report["packages"] = packages
    (args.out / "report.json").write_text(json.dumps(report, indent=1) + "\n")


if __name__ == "__main__":
    main()
