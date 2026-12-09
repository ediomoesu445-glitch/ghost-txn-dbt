"""Copy dbt's static docs site into docs/ for GitHub Pages.

Run from the project root, after `dbt docs generate --static`:
    .venv\\Scripts\\python.exe scripts\\publish_docs.py

It copies target/static_index.html to docs/index.html and blanks dbt's
anonymous "user_id" (the same id .gitignore keeps out of git via .user.yml).
Then commit docs/index.html and push; GitHub Pages republishes automatically.
"""

import re
from pathlib import Path

SRC = Path("target/static_index.html")
DST = Path("docs/index.html")


def main() -> None:
    if not SRC.exists():
        raise SystemExit(f"{SRC} not found: run `dbt docs generate --static` first.")
    text = SRC.read_text(encoding="utf-8")
    text, blanked = re.subn(r'"user_id":\s*"[^"]*"', '"user_id": null', text)
    DST.parent.mkdir(exist_ok=True)
    DST.write_text(text, encoding="utf-8", newline="")
    (DST.parent / ".nojekyll").touch()  # stop GitHub's Jekyll step touching dbt's {{ }} text
    print(f"Wrote {DST} ({DST.stat().st_size:,} bytes); user_id values blanked: {blanked}")


if __name__ == "__main__":
    main()
