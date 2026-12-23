"""Fixtures shared by the whole suite."""

import pytest


@pytest.fixture(autouse=True)
def _isolated_home(
    monkeypatch: pytest.MonkeyPatch, tmp_path_factory: pytest.TempPathFactory
) -> None:
    """Resolve "~" to a temp directory.

    Config defaults live under ~/.joe-cloud, and a backup generates a missing
    secrets key there: without this, a test run on a new machine leaves a random
    key where the real one belongs.
    """
    home = str(tmp_path_factory.mktemp("home"))
    monkeypatch.setenv("HOME", home)
    monkeypatch.setenv("USERPROFILE", home)  # what expanduser reads on Windows
