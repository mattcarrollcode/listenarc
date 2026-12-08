"""The JAX T5Gemma 2 matches Hugging Face's on a tiny random model.

Needs JAX and transformers 5 (the `.venv` from requirements.txt); skipped elsewhere.
"""

import importlib.util
import unittest

import numpy as np

HAVE = all(importlib.util.find_spec(m) for m in ("jax", "torch", "transformers")) and \
    importlib.util.find_spec("transformers.models.t5gemma2") is not None


def tiny_hf():
    import torch
    from transformers import SiglipVisionConfig, T5Gemma2Config, T5Gemma2ForConditionalGeneration
    from transformers.models.t5gemma2.configuration_t5gemma2 import (
        T5Gemma2DecoderConfig, T5Gemma2EncoderConfig, T5Gemma2TextConfig)

    text = dict(vocab_size=97, hidden_size=32, intermediate_size=64, num_hidden_layers=3,
                num_attention_heads=4, num_key_value_heads=2, head_dim=16, sliding_window=5,
                query_pre_attn_scalar=16, layer_types=["sliding_attention", "sliding_attention",
                                                       "full_attention"])
    vision = SiglipVisionConfig(hidden_size=16, intermediate_size=32, num_hidden_layers=1,
                                num_attention_heads=2, image_size=28, patch_size=14)
    config = T5Gemma2Config(
        encoder=T5Gemma2EncoderConfig(text_config=T5Gemma2TextConfig(**text),
                                      vision_config=vision, mm_tokens_per_image=4),
        decoder=T5Gemma2DecoderConfig(**text, final_logit_softcapping=30.0),
        eoi_token_index=96)
    torch.manual_seed(0)
    model = T5Gemma2ForConditionalGeneration(config).eval()
    with torch.no_grad():  # norms start at zero; give them values so they are exercised
        for name, p in model.named_parameters():
            if "norm" in name or "eoi_embedding" in name:
                p.normal_(0, 0.3)
        # The real checkpoint is bf16, so its embedding scale is bf16-rounded.
        for module in model.modules():
            if hasattr(module, "scalar_embed_scale"):
                module.embed_scale.copy_(module.embed_scale.to(torch.bfloat16).float())
    return model


@unittest.skipUnless(HAVE, "needs JAX and transformers 5")
class ParityTests(unittest.TestCase):
    def test_encoder_and_decoder_match(self):
        import jax.numpy as jnp
        import torch
        from structure_model import t5gemma2 as T

        model = tiny_hf()
        cfg = T.Config.from_hf(model.config)
        params = T.text_params(model.state_dict())
        rng = np.random.default_rng(1)
        ids = rng.integers(3, 97, size=(2, 12))
        ids[0, 4] = 96  # the end-of-image token has its own embedding
        mask = np.ones_like(ids)
        mask[1, 9:] = 0
        target = rng.integers(3, 97, size=(2, 6))
        with torch.no_grad():
            out = model(input_ids=torch.tensor(ids), attention_mask=torch.tensor(mask),
                        decoder_input_ids=torch.tensor(target))
            hf_enc = out.encoder_last_hidden_state.numpy()
            hf_logits = out.logits.numpy()
        enc = T.encode(params, cfg.encoder, jnp.asarray(ids), jnp.asarray(mask))
        logits = T.decode(params, cfg.decoder, jnp.asarray(target), enc, jnp.asarray(mask))
        valid = mask.astype(bool)
        np.testing.assert_allclose(np.asarray(enc)[valid], hf_enc[valid], atol=2e-5, rtol=1e-4)
        np.testing.assert_allclose(np.asarray(logits), hf_logits, atol=2e-5, rtol=1e-4)


if __name__ == "__main__":
    unittest.main()
