"""Check local inline links in repository Markdown using only Python and Git."""
import argparse
from pathlib import Path
import re
import subprocess
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
PRIVATE = ROOT / "docs/private"
LINK = re.compile(r"""\]\(<?([^\s)>]+)>?(?:\s+"[^"]*")?\)|(?:href|src)=["']([^"']+)["']""", re.I)


def git_files(*args):
    data = subprocess.check_output(["git", "ls-files", "-z", *args], cwd=ROOT)
    return {ROOT / name for name in data.decode().split("\0") if name}


def headings(path):
    # GitHub-style anchors for the simple ATX headings used in this repository.
    titles = re.findall(r"^#+ (.+)$", path.read_text(encoding="utf-8"), re.M)
    return {re.sub(r"[^\w -]", "", title.lower()).replace(" ", "-") for title in titles}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--private", action="store_true", help="also check local maintainer notes")
    args = parser.parse_args()
    files = git_files("--cached", "--others", "--exclude-standard")
    if any(PRIVATE in f.parents for f in files):
        raise SystemExit("私有文件已加入 Git 索引或未被忽略")
    public = files | {parent for f in files for parent in f.parents if ROOT in parent.parents}
    pages = {f for f in files if f.suffix == ".md" and f.is_file()}
    if args.private:
        pages.update(PRIVATE.rglob("*.md"))
    errors = count = 0
    for page in sorted(pages):
        private = PRIVATE in page.parents
        for match in LINK.finditer(page.read_text(encoding="utf-8")):
            url = urlsplit(match[1] or match[2])
            if url.scheme or url.netloc:
                continue
            count += 1
            target = (page.parent / unquote(url.path)).resolve() if url.path else page
            problem = None
            if ROOT not in target.parents or (not private and target not in public):
                problem = "链接超出可分发范围"
            elif not target.exists():
                problem = "目标不存在"
            elif url.fragment and target.suffix == ".md" and unquote(url.fragment) not in headings(target):
                problem = "标题锚点不存在"
            if problem:
                print(f"{page.relative_to(ROOT)}  {problem}  {match[0]}")
                errors += 1
    print(f"检查 {len(pages)} 份 Markdown，{count} 处本地链接，{errors} 处错误")
    return int(errors > 0)


if __name__ == "__main__":
    raise SystemExit(main())
