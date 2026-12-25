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
REPO = 'https://github.com/rexding97/orangooo/blob/main/'
RELEASES = 'https://github.com/rexding97/orangooo/releases'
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


def to_html(text):
    out = markdown.markdown(text, extensions=['tables', 'sane_lists'], tab_length=2)
    # 文档之间的相对链接指到仓库里。
    return re.sub(r'href="(?!https?:|#)([^"]+)"', lambda m: f'href="{REPO}docs/{m[1]}"', out)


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
    data = apk.read_bytes()

    if OUT.exists():
        shutil.rmtree(OUT)
    (OUT / 'download').mkdir(parents=True)
    shutil.copy2(apk, OUT / 'download')
    shutil.copytree(SITE / 'shots', OUT / 'shots')
    shutil.copy2(ROOT / 'design/app_icon.svg', OUT / 'icon.svg')
    for f in ('style.css', 'app.js', 'og.png'):
        shutil.copy2(SITE / f, OUT)

    url = args.url.rstrip('/')
    values = {
        'url': url,
        'version': version,
        'size': f'{len(data) / 1e6:.0f}',
        'sha256': hashlib.sha256(data).hexdigest(),
        'apk': f'download/{apk.name}',
        'github': f'{RELEASES}/download/v{version}/{apk.name}',
        'asset': hashlib.sha256((SITE / 'style.css').read_bytes() + (SITE / 'app.js').read_bytes()).hexdigest()[:8],
        'qr': segno.make(f'{url}/#download', error='m').svg_inline(border=0, dark='#4A3F3A', omitsize=True),
        'icp': f' <a href="https://beian.miit.gov.cn/">{html.escape(args.icp)}</a>' if args.icp else '',
    }
    values['footer'] = (SITE / 'footer.html').read_text().replace('{{icp}}', values['icp'])

    def render(template, **extra):
        page = (SITE / template).read_text()
        page = re.sub(r'\{\{icon:([\w-]+)\}\}', lambda m: icon(m[1]), page)
        page = re.sub(r'\{\{(\w+)\}\}', lambda m: {**values, **extra}[m[1]], page)
        return page

    (OUT / 'index.html').write_text(render('index.html'))
    privacy = to_html((ROOT / 'docs/privacy.md').read_text())
    (OUT / 'privacy.html').write_text(render('doc.html', title='隐私与数据边界', page='privacy.html', body=privacy))
    log = '# 更新记录\n\n' + '\n\n'.join(f'## v{v}（{d}）\n\n{body}' for v, d, body in listed)
    log += f'\n\n更早的版本见 [GitHub 上的更新记录]({REPO}CHANGELOG.md)。'
    (OUT / 'changelog.html').write_text(render('doc.html', title='更新记录', page='changelog.html', body=to_html(log)))
    # App 每天来取一次：最新版本、更新内容和公告。
    (OUT / 'app.json').write_text(json.dumps({
        'latest': {'version': version, 'date': listed[0][1], 'url': values['apk'], 'size': len(data), 'sha256': values['sha256']},
        'changelog': [{'version': v, 'date': d, 'body': body} for v, d, body in listed[:APP_CHANGELOG]],
        'notices': notices(),
    }, ensure_ascii=False, indent=1))
    print(f'v{version} → {OUT}')


main()
