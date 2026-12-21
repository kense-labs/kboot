#!/usr/bin/env python3
"""Generate the static JSON search index for the KBoot bilingual documentation site."""
import glob
import hashlib
import json
import os
import re

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def collect_pages():
    pages = [
        ("README.md", "index.html"),
        ("README.zh-CN.md", "README.zh-CN.html"),
        ("ARCHITECTURE.md", "ARCHITECTURE.html"),
        ("AGENTS.md", "AGENTS.html"),
        ("docs/index.md", "docs/index.html"),
    ]
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "*.md"))):
        name = os.path.basename(src)
        if name != "index.md":
            pages.append(("docs/" + name, "docs/" + name[:-3] + ".html"))
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "stdlib", "*.md"))):
        name = os.path.basename(src)
        pages.append(("docs/stdlib/" + name, "docs/stdlib/" + name[:-3] + ".html"))
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "formal-verification", "*.md"))):
        name = os.path.basename(src)
        pages.append(("docs/formal-verification/" + name, "docs/formal-verification/" + name[:-3] + ".html"))
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "packages", "*.md"))):
        name = os.path.basename(src)
        pages.append(("docs/packages/" + name, "docs/packages/" + name[:-3] + ".html"))
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "tutorial", "*.md"))):
        name = os.path.basename(src)
        pages.append(("docs/tutorial/" + name, "docs/tutorial/" + name[:-3] + ".html"))
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "kboot-via-k", "*.md"))):
        name = os.path.basename(src)
        pages.append(("docs/kboot-via-k/" + name, "docs/kboot-via-k/" + name[:-3] + ".html"))
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "*.md"))):
        name = os.path.basename(src)
        pages.append(("docs/zh/" + name, "docs/zh/" + name[:-3] + ".html"))
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "stdlib", "*.md"))):
        name = os.path.basename(src)
        pages.append(("docs/zh/stdlib/" + name, "docs/zh/stdlib/" + name[:-3] + ".html"))
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "formal-verification", "*.md"))):
        name = os.path.basename(src)
        pages.append(("docs/zh/formal-verification/" + name, "docs/zh/formal-verification/" + name[:-3] + ".html"))
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "packages", "*.md"))):
        name = os.path.basename(src)
        pages.append(("docs/zh/packages/" + name, "docs/zh/packages/" + name[:-3] + ".html"))
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "tutorial", "*.md"))):
        name = os.path.basename(src)
        pages.append(("docs/zh/tutorial/" + name, "docs/zh/tutorial/" + name[:-3] + ".html"))
    for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "kboot-via-k", "*.md"))):
        name = os.path.basename(src)
        pages.append(("docs/zh/kboot-via-k/" + name, "docs/zh/kboot-via-k/" + name[:-3] + ".html"))
    pages.append(("docs/site/README.md", "docs/site/index.html"))
    return pages


def slug(h):
    h = re.sub(r"<[^>]+>", "", h).lower()
    h = re.sub(r"[^\w\- ]", "", h)
    return h.strip().replace(" ", "-")


def plain(text):
    text = re.sub(r"!\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"<[^>]+>", " ", text)
    text = re.sub(r"[`*~|]", " ", text)
    return re.sub(r"\s+", " ", text).strip()


def build_index(out_dir):
    search_index = []
    for src_rel, out_url in collect_pages():
        src_path = os.path.join(ROOT, src_rel)
        if not os.path.exists(src_path):
            continue
        with open(src_path, encoding="utf-8") as f:
            lines = f.read().split("\n")

        page_lang = "zh" if (src_rel == "README.zh-CN.md" or src_rel.startswith("docs/zh/")) else "en"
        page_title = os.path.basename(src_rel).replace(".md", "")
        for line in lines:
            m = re.match(r"^#\s+(.*)", line)
            if m:
                page_title = plain(m.group(1))
                break

        sections = [(page_title, "", [])]
        in_code = False
        for line in lines:
            if line.startswith("```"):
                in_code = not in_code
            m = None if in_code else re.match(r"^(#{1,4})\s+(.*)", line)
            if m:
                sections.append((plain(m.group(2)), slug(m.group(2)), []))
            else:
                sections[-1][2].append(line)

        for heading, anchor, body in sections[1:] if len(sections) > 1 and sections[0][2] == [] else sections:
            text = plain("\n".join(body))
            if not text and not anchor:
                continue
            search_index.append({
                "title": page_title,
                "heading": heading if anchor else "",
                "url": out_url + ("#" + anchor if anchor else ""),
                "content": text,
                "lang": page_lang,
            })

    data = json.dumps(search_index, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    name = "search.%s.json" % hashlib.sha256(data).hexdigest()[:10]
    with open(os.path.join(out_dir, name), "wb") as f:
        f.write(data)
    print(f"Generated {name} with {len(search_index)} entries")
    return name
