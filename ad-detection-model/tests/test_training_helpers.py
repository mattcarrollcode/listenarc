import random

from admodel.augment import phonetic_corrupt
from admodel.train_pipeline import select_model


def test_model_selection_prefers_smaller_within_one_percentage_point():
    assert select_model({"blockMissRate": 0.10}, {"blockMissRate": 0.09}) == "minilm"
    assert select_model({"blockMissRate": 0.20}, {"blockMissRate": 0.05}) == "modernbert"


def test_phonetic_corruption_is_seeded_and_nonempty():
    first = phonetic_corrupt("Indeed", random.Random(42))
    second = phonetic_corrupt("Indeed", random.Random(42))
    assert first == second
    assert first


def test_distillation_loss_is_finite_for_token_aligned_logits():
    import torch

    from admodel.distill import blended_token_loss

    student = torch.randn(1, 3, 2, requires_grad=True)
    teacher = torch.randn(1, 3, 2)
    labels = torch.tensor([[0, 1, -100]])
    loss = blended_token_loss(student, teacher, labels, torch.tensor([1.0, 2.0]))
    assert torch.isfinite(loss)
