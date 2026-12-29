#!/usr/bin/env python3
"""Generate deploy/site/privacy.html from PRIVACY.md; --check fails on drift."""

from __future__ import annotations

import html
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MARKDOWN = ROOT / "PRIVACY.md"
HTML = ROOT / "deploy/site/privacy.html"

TEMPLATE = """<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="description" content="PingScope privacy policy">
  <title>Privacy Policy — PingScope</title>
  <style>
    :root {{ color-scheme: light dark; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; }}
    body {{ margin: 0; line-height: 1.65; background: #f7f8fa; color: #1d232a; }}
    main {{ max-width: 820px; margin: 0 auto; padding: 56px 24px 72px; }}
    h1 {{ font-size: 2rem; margin: 0 0 28px; }}
    p {{ margin: 0 0 18px; }}
    code {{ overflow-wrap: anywhere; }}
    a {{ color: #2563eb; }}
    footer {{ margin-top: 40px; font-size: 0.9rem; color: #5b6470; }}
    @media (prefers-color-scheme: dark) {{
      body {{ background: #101418; color: #e6e9ee; }}
      a {{ color: #7aa7ff; }}
      footer {{ color: #9aa3ad; }}
    }}
  </style>
</head>
<body>
  <main>
    <h1>{title}</h1>
{paragraphs}
    <footer>{title}</footer>
  </main>
</body>
</html>
"""


INLINE = re.compile(
    r"`(?P<code>[^`\n]+)`|(?<!!)\[(?P<label>[^\[\]\n*`]+)\]\((?P<url>https?://[^)\s]+)\)"
)


def render_inline(text: str) -> str:
    parts: list[str] = []
    last = 0
    for match in INLINE.finditer(text):
        parts.append(html.escape(text[last:match.start()], quote=False))
        if match["code"] is not None:
            code = html.escape(match["code"], quote=False)
            parts.append(f"<code>{code}</code>")
        else:
            label = html.escape(match["label"], quote=False)
            url = html.escape(match["url"], quote=True)
            parts.append(f'<a href="{url}">{label}</a>')
        last = match.end()
    parts.append(html.escape(text[last:], quote=False))
    return "".join(parts)


def render() -> str:
    blocks = [b.strip() for b in re.split(r"\n\s*\n", MARKDOWN.read_text(encoding="utf-8")) if b.strip()]
    title = "PingScope Privacy Policy"
    paragraphs = []
    for index, block in enumerate(blocks):
        # Strip only the exact spans the renderer recognizes. Unsupported
        # Markdown must fail the release check before it reaches the website.
        is_title = index == 0 and block.startswith("# ") and "\n" not in block
        prose = INLINE.sub("", block[2:] if is_title else block)
        if re.search(
            r"(?m)^\s*(?:#+\s|[-+]\s|\d+[.)]\s|>|~{3}|[=-]+[ \t]*$|(?:-[ \t]*){3,}$)|[|`*\[\]]|~~|__|(?<!\w)_(?=\S)",
            prose,
        ):
            raise SystemExit("Unsupported Markdown in PRIVACY.md. Use plain paragraphs, inline code or links.")
        if is_title:
            title = render_inline(block[2:].strip())
            continue
        text = " ".join(line.strip() for line in block.splitlines())
        paragraphs.append(f"    <p>{render_inline(text)}</p>")
    return TEMPLATE.format(title=title, paragraphs="\n".join(paragraphs))


def main() -> int:
    expected = render()
    if "--check" in sys.argv[1:]:
        actual = HTML.read_text(encoding="utf-8") if HTML.exists() else ""
        if actual != expected:
            print(
                "deploy/site/privacy.html is out of date; run scripts/sync-privacy-policy.py",
                file=sys.stderr,
            )
            return 1
        return 0
    HTML.parent.mkdir(parents=True, exist_ok=True)
    HTML.write_text(expected, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
