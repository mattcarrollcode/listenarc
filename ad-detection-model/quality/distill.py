"""Distillation loss for separately fitted train-only teachers, with strict provenance."""
import torch
from .schema import canonical_hash
from torch.nn import functional as F


def validate_teacher(record,manifest,teacher):
    if record['split']!='train':raise ValueError('Distillation is training-only')
    if manifest.get('used_splits')!=['train']:raise ValueError('Teacher must disclose train-only fitting')
    if teacher.get('record_sha256')!=canonical_hash(record) or teacher.get('teacher_manifest_sha256')!=canonical_hash(manifest):
        raise ValueError('Teacher record or provenance changed')
    if teacher['audio_sha256']!=record['audio']['sha256'] or teacher['transcript_sha256']!=record['transcript']['sha256']:
        raise ValueError('Teacher asset mismatch')
    if len(teacher['ad_logits'])!=len(record['rows']) or len(teacher['boundary_logits'])!=len(record['rows']):
        raise ValueError('Teacher row mismatch')
    return teacher


def distillation_loss(student,teacher_ad,teacher_boundary,temperature=2.):
    if temperature<=0:raise ValueError('Temperature must be positive')
    ad,_,boundary=student
    if ad[0].shape!=teacher_ad.shape or boundary[0].shape!=teacher_boundary.shape:raise ValueError('Teacher shape mismatch')
    if not torch.isfinite(teacher_ad).all() or not torch.isfinite(teacher_boundary).all():raise ValueError('Nonfinite teacher output')
    return temperature**2*(F.binary_cross_entropy_with_logits(ad[0]/temperature,(teacher_ad/temperature).sigmoid())+
        .5*F.binary_cross_entropy_with_logits(boundary[0]/temperature,(teacher_boundary/temperature).sigmoid()))
