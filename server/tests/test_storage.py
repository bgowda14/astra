from datetime import date, datetime

import pytest

from astra_core import storage


def test_day_folder_layout(tmp_path):
    d = storage.day_dir(tmp_path, date(2026, 11, 16))
    assert d.relative_to(tmp_path).as_posix() == "2026/2026-11 November/2026-11-16 (Mon)"


def test_clip_path_by_kind_and_time(tmp_path):
    p = storage.clip_path(tmp_path, datetime(2026, 11, 16, 14, 5, 33), "cat")
    assert p.relative_to(tmp_path).as_posix() == "2026/2026-11 November/2026-11-16 (Mon)/Cats/14-05-33.mp4"
    assert p.parent.is_dir()
    assert ":" not in p.name


def test_clip_path_never_overwrites(tmp_path):
    t = datetime(2026, 11, 16, 2, 14, 9)
    first = storage.clip_path(tmp_path, t, "person")
    first.write_text("x")
    second = storage.clip_path(tmp_path, t, "person")
    assert second.name == "02-14-09 (2).mp4"


def test_list_day_groups_by_kind(tmp_path):
    for h in (9, 8):
        storage.clip_path(tmp_path, datetime(2026, 11, 16, h, 0, 0), "motion").write_text("x")
    days = storage.list_day(tmp_path, date(2026, 11, 16))
    assert days == {"cat": [], "person": [], "motion": ["08-00-00.mp4", "09-00-00.mp4"]}


def test_unknown_kind_rejected(tmp_path):
    with pytest.raises(ValueError):
        storage.clip_path(tmp_path, datetime(2026, 1, 1), "dog")
