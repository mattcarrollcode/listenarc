"""The prescribed optional MiniLM distillation loss."""

from __future__ import annotations

from typing import Any


def blended_token_loss(
    student_logits: Any,
    teacher_logits: Any,
    labels: Any,
    class_weights: Any,
    *,
    temperature: float = 2.0,
    alpha: float = 0.5,
) -> Any:
    """Blend weighted CE with tokenwise KL, ignoring special/pad labels."""
    import torch
    import torch.nn.functional as F

    if student_logits.shape != teacher_logits.shape:
        raise ValueError("student and teacher logits must have the same token-aligned shape")
    mask = labels != -100
    student = student_logits[mask]
    teacher = teacher_logits[mask].detach()
    target = labels[mask]
    if student.numel() == 0:
        return student_logits.sum() * 0.0
    ce = F.cross_entropy(student, target, weight=class_weights)
    student_log_probs = F.log_softmax(student / temperature, dim=-1)
    teacher_probs = F.softmax(teacher / temperature, dim=-1)
    kl = F.kl_div(student_log_probs, teacher_probs, reduction="batchmean") * (temperature ** 2)
    return (1.0 - alpha) * ce + alpha * kl
