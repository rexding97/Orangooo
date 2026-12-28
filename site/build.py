#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["markdown>=3.6", "pillow>=11", "segno>=1.6"]
# ///
"""生成官网到 dist/site/。

  uv run site/build.py --url https://example.com            # 用 pubspec 里的版本和 dist/ 里的安装包
  uv run site/build.py --url … --icp "某ICP备xxxxxxxx号"     # 页脚带备案号
  uv run site/build.py --shots                              # 先把 app/build/site_shots 的截图转进 site/shots

截图用 app/test/site_screenshots_test.dart 重拍。
"""
import argparse
import hashlib
import html
import json
import re
import shutil
from pathlib import Path

import markdown
import segno
from PIL import Image

SITE = Path(__file__).resolve().parent
ROOT = SITE.parent
OUT = ROOT / 'dist/site'
REPO = 'https://github.com/rexding97/orangooo'
BLOB = f'{REPO}/blob/main/'
RELEASES = f'{REPO}/releases'
SHOTS = ['review', 'devices', 'assistant']
FIRST_LISTED = (0, 4, 0)  # 更早的版本不在现在的仓库里
APP_CHANGELOG = 12  # App 里最多列这么多个版本


def convert_shots():
    for name in SHOTS:
        im = Image.open(ROOT / f'app/build/site_shots/{name}.png').convert('RGB')
        im.resize((585, 1266), Image.LANCZOS).save(SITE / f'shots/{name}.webp', quality=86, method=6)


def icon(name):
    for folder in ('icons', 'brand'):
        path = ROOT / f'app/assets/{folder}/{name}.svg'
        if path.exists():
            svg = re.sub(r'<title>.*?</title>', '', path.read_text(), flags=re.S)
            svg = re.sub(r'<\?xml.*?\?>|<!--.*?-->', '', svg, flags=re.S)
            # 同一页内联好几个 SVG，渐变的 id 要各用各的。
            for i in set(re.findall(r'\bid="([^"]+)"', svg)):
                svg = svg.replace(f'id="{i}"', f'id="{name}-{i}"').replace(f'url(#{i})', f'url(#{name}-{i})').replace(f'href="#{i}"', f'href="#{name}-{i}"')
            svg = re.sub(r' role="img"| aria-label="[^"]*"', '', svg)
            return svg.replace('<svg ', '<svg aria-hidden="true" ', 1).strip()
    raise SystemExit(f'找不到图标 {name}')


def anchor(title):
    plain = html.unescape(re.sub(r'<[^>]+>', '', title)).lower()
    return re.sub(r'[^\w\- ]', '', plain).replace(' ', '-')


def to_html(text):
    out = markdown.markdown(text, extensions=['tables', 'sane_lists'], tab_length=2)
    # 标题编号和 GitHub 一样，文内「见第几节」才跳得过去。
    out = re.sub(r'<h([2-4])>(.*?)</h\1>', lambda m: f'<h{m[1]} id="{anchor(m[2])}">{m[2]}</h{m[1]}>', out)
    # 官网上有的文档留在站内，其余相对链接指到仓库里。
    # 隐私说明里的相对 docs/，更新记录里的已经带着 docs/。
    out = re.sub(r'href="(?:docs/)?privacy\.md(#[^"]+)?"', lambda m: f'href="privacy.html{m[1] or ""}"', out)
    return re.sub(r'href="(?!https?:|#|privacy\.html)(?:docs/)?([^"]+)"', lambda m: f'href="{BLOB}docs/{m[1]}"', out)


def toc(body):
    items = re.findall(r'<h2 id="([^"]+)">(.*?)</h2>', body)
    links = ''.join(f'<li><a href="#{i}">{re.sub(r"^[0-9]+[.] ", "", t)}</a></li>' for i, t in items)
    return body.replace('</h1>', f'</h1>\n<nav class="toc" aria-label="本页目录"><ol>{links}</ol></nav>', 1)


def outside(page):
    """去别的网站的链接开新标签，样式里会带上 ↗；下载安装包的除外。"""
    return re.sub(r'<a (?![^>]*data-apk)([^>]*href="https?://[^>]*)>', r'<a \1 target="_blank" rel="noopener">', page)


def check_links(pages):
    """站内链接、锚点和指向仓库文件的链接都要真的存在。"""
    ids = {name: re.findall(r'\bid="([^"]+)"', page) for name, page in pages.items()}
    for name, page in pages.items():
        for href in map(html.unescape, re.findall(r'<a [^>]*href="([^"]+)"', page)):
            if href.startswith(f'{REPO}/blob/main/') or href.startswith(f'{REPO}/tree/main/'):
                path = href.removeprefix(REPO).split('/', 3)[3].split('#')[0]
                ok = (ROOT / path).exists()
            elif re.match(r'https?:', href):
                continue
            else:
                file, _, mark = href.partition('#')
                file = name if not file else 'index.html' if file == './' else file
                ok = (ids[file].count(mark) == 1 if mark else True) if file in ids else (OUT / file).is_file()
            if not ok:
                raise SystemExit(f'{name} 里的链接打不开：{href}')


def releases():
    text = (ROOT / 'CHANGELOG.md').read_text()
    found = re.findall(r'^## v(\d+)\.(\d+)\.(\d+) \((\d{4}-\d\d-\d\d)\)\n(.*?)(?=^## |\Z)', text, re.S | re.M)
    return [('.'.join(v), date, body.strip()) for *v, date, body in found if tuple(map(int, v)) >= FIRST_LISTED]


def notices():
    """App 里的公告，新的写在最前面。id 发出去以后不要改：App 靠它记住看过没有。"""
    items = json.loads((SITE / 'notices.json').read_text())
    seen = set()
    for n in items:
        if not all(isinstance(n.get(k), str) and n[k].strip() for k in ('id', 'date', 'title', 'body')):
            raise SystemExit(f'公告缺内容：{n}')
        if n['id'] in seen or not re.fullmatch(r'\d{4}-\d\d-\d\d', n['date']):
            raise SystemExit(f'公告编号重复或日期不对：{n["id"]}')
        for k in ('min_version', 'max_version'):
            if k in n and not re.fullmatch(r'\d+\.\d+\.\d+', n[k]):
                raise SystemExit(f'公告 {n["id"]} 的 {k} 不是版本号')
        seen.add(n['id'])
    return items


def bridge():
    """换包名前的旧 App 只能覆盖安装同一签名的包，永远给它过渡版，由过渡版把账本交给新版。"""
    note = json.loads((SITE / 'bridge.json').read_text())
    apk = ROOT / f"dist/orangooo-legacy-v{note['version']}-arm64.apk"
    return note, apk


def package(apk, version, date):
    data = apk.read_bytes()
    return {'version': version, 'date': date, 'url': f'download/{apk.name}', 'size': len(data),
            'sha256': hashlib.sha256(data).hexdigest()}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--url', required=True, help='网站地址，不带结尾的斜杠')
    ap.add_argument('--icp', default='', help='ICP 备案号')
    ap.add_argument('--shots', action='store_true')
    args = ap.parse_args()
    if args.shots:
        convert_shots()

    version = re.search(r'^version: ([\d.]+)', (ROOT / 'app/pubspec.yaml').read_text(), re.M)[1]
    listed = releases()
    if listed[0][0] != version:
        raise SystemExit(f'CHANGELOG 最新是 v{listed[0][0]}，pubspec 是 v{version}，先对齐')
    apk = ROOT / f'dist/orangooo-v{version}-arm64.apk'
    latest = package(apk, version, listed[0][1])
    old, old_apk = bridge()
    legacy = package(old_apk, old['version'], old['date'])

    if OUT.exists():
        shutil.rmtree(OUT)
    (OUT / 'download').mkdir(parents=True)
    shutil.copy2(apk, OUT / 'download')
    shutil.copy2(old_apk, OUT / 'download')
    shutil.copytree(SITE / 'shots', OUT / 'shots')
    shutil.copy2(ROOT / 'design/app_icon.svg', OUT / 'icon.svg')
    for f in ('style.css', 'app.js', 'page.js', 'og.png'):
        shutil.copy2(SITE / f, OUT)

    url = args.url.rstrip('/')
    values = {
        'url': url,
        'repo': REPO,
        'version': version,
        'size': f"{latest['size'] / 1e6:.0f}",
        'sha256': latest['sha256'],
        'apk': latest['url'],
        'legacy_version': old['version'],
        'legacy_apk': legacy['url'],
        'legacy_sha256': legacy['sha256'],
        'legacy_github': f'{RELEASES}/download/v{version}/{old_apk.name}',
        'github': f'{RELEASES}/download/v{version}/{apk.name}',
        'asset': hashlib.sha256(b''.join((SITE / f).read_bytes() for f in ('style.css', 'app.js', 'page.js'))).hexdigest()[:8],
        'qr': segno.make(f'{url}/download.html', error='m').svg_inline(border=0, dark='#4A3F3A', omitsize=True),
        'icp': f' <a href="https://beian.miit.gov.cn/">{html.escape(args.icp)}</a>' if args.icp else '',
    }

    def render(template, page, **extra):
        own = {**values, **extra, 'page': page}
        text = (SITE / template).read_text()
        for part in ('header', 'footer'):
            text = text.replace('{{%s}}' % part, (SITE / f'{part}.html').read_text().strip())
        text = text.replace(f'href="{page}"', f'href="{page}" aria-current="page"')
        text = re.sub(r'\{\{icon:([\w-]+)\}\}', lambda m: icon(m[1]), text)
        return outside(re.sub(r'\{\{(\w+)\}\}', lambda m: own[m[1]], text))

    privacy = to_html((ROOT / 'docs/privacy.md').read_text())
    log = '# 更新记录\n\n' + '\n\n'.join(f'## v{v}（{d}）\n\n{body}' for v, d, body in listed)
    log += f'\n\n更早的版本见 [GitHub 上的更新记录]({BLOB}CHANGELOG.md)。'
    pages = {
        'index.html': render('index.html', 'index.html'),
        'download.html': render('download.html', 'download.html'),
        'privacy.html': render('doc.html', 'privacy.html', title='隐私与数据边界', body=toc(privacy)),
        'changelog.html': render('doc.html', 'changelog.html', title='更新记录', body=to_html(log)),
    }
    check_links(pages)
    for name, page in pages.items():
        (OUT / name).write_text(page)
    # App 每天来取一次：最新版本、更新内容和公告。
    # orangooo.json 给新版读，app.json 给换包名以前的旧版读。
    # App 里的更新说明不显示链接，只留文字。
    plain = lambda body: re.sub(r'\[([^\]]+)\]\([^)]+\)', r'\1', body)
    log = [{'version': v, 'date': d, 'body': plain(body)} for v, d, body in listed]
    number = lambda v: tuple(map(int, v.split('.')))
    before = [n for n in log if number(n['version']) < number(old['version'])]
    for name, release, changes in (
        ('orangooo.json', latest, log),
        ('app.json', legacy, [{k: old[k] for k in ('version', 'date', 'body')}, *before]),
    ):
        (OUT / name).write_text(json.dumps(
            {'latest': release, 'changelog': changes[:APP_CHANGELOG], 'notices': notices()},
            ensure_ascii=False, indent=1))
    print(f'v{version} → {OUT}')


main()
