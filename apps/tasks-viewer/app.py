import os
import re
from pathlib import Path

import markdown
from flask import Flask, render_template, abort

DATA_DIR = os.environ.get("DATA_DIR", "/data")


def filename_to_title(name: str) -> str:
    """TASKS-ARCHIVE -> Tasks Archive"""
    return re.sub(r"[-_]", " ", name).title()


def create_app(data_dir: str = DATA_DIR) -> Flask:
    app = Flask(__name__)
    app.config["DATA_DIR"] = data_dir

    @app.route("/")
    def index():
        data_path = Path(app.config["DATA_DIR"])
        files = sorted(p.stem for p in data_path.glob("*.md"))
        cards = [{"name": f, "title": filename_to_title(f)} for f in files]
        return render_template("index.html", cards=cards)

    @app.route("/view/<name>")
    def view(name: str):
        data_path = Path(app.config["DATA_DIR"])
        md_file = data_path / f"{name}.md"
        if not md_file.exists():
            abort(404)
        content = md_file.read_text()
        html = markdown.markdown(content, extensions=["tables", "fenced_code"])
        return render_template("view.html", title=filename_to_title(name), content=html)

    return app


if __name__ == "__main__":
    app = create_app()
    app.run(host="0.0.0.0", port=5000)
