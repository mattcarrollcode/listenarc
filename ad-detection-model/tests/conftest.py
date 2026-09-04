from __future__ import annotations

import pytest


def pytest_collection_modifyitems(items: list[pytest.Item]) -> None:
    """Make the fresh-checkout test boundary visible and selectable."""
    for item in items:
        if "corpus" not in item.keywords:
            item.add_marker(pytest.mark.hermetic)
