import os
import pytest
import tempfile

from app import create_app


@pytest.fixture
def data_dir(tmp_path):
    (tmp_path / "TASKS.md").write_text("# Tasks\n\n- item one\n- item two")
    (tmp_path / "TASKS-ARCHIVE.md").write_text("# Archive\n\n- old item")
    return tmp_path


@pytest.fixture
def client(data_dir):
    app = create_app(data_dir=str(data_dir))
    app.config["TESTING"] = True
    with app.test_client() as c:
        yield c


def test_index_returns_200(client):
    r = client.get("/")
    assert r.status_code == 200


def test_index_contains_title(client):
    r = client.get("/")
    assert b"Tasks at hand" in r.data


def test_index_shows_card_per_file(client):
    r = client.get("/")
    assert b"Tasks" in r.data
    assert b"Tasks Archive" in r.data


def test_view_renders_markdown(client):
    r = client.get("/view/TASKS")
    assert r.status_code == 200
    assert b"<h1>" in r.data
    assert b"item one" in r.data


def test_view_missing_file_returns_404(client):
    r = client.get("/view/NONEXISTENT")
    assert r.status_code == 404


def test_view_contains_back_button(client):
    r = client.get("/view/TASKS")
    assert b"href=\"/\"" in r.data
