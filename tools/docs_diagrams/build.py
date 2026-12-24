#!/usr/bin/env python3
"""画 docs/images/ 里的流程插图（macOS）。

用法：python3 tools/docs_diagrams/build.py [名字 ...]
需要 Chrome / Chromium；不在默认位置时用环境变量 CHROME 指定。
"""
import base64
import glob
import os
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / 'docs/images'
W = 1000
INK = '#5C3B28'
WHO = {  # 卡片底色、图标底色
    'phone': ('#FFF0D6', '#FFC870'),
    'server': ('#E2F0FF', '#9CCBFF'),
    'ai': ('#EFE7FF', '#C9B3FF'),
    'you': ('#E3F7E1', '#9BE0A8'),
}
WHO_NAME = {'you': '你来做', 'phone': '手机完成', 'server': '自己的服务器', 'ai': 'AI 模型'}

S = f'stroke="{INK}" stroke-width="4.5" stroke-linecap="round" stroke-linejoin="round"'


def face(x, y, k=1.0):
    return (f'<g transform="translate({x} {y}) scale({k})"><circle cx="-9" r="2.8" fill="{INK}"/><circle cx="9" r="2.8" fill="{INK}"/>'
            f'<path d="M-5 6q5 5 10 0" fill="none" stroke="{INK}" stroke-width="3" stroke-linecap="round"/>'
            '<circle cx="-16" cy="5" r="3.5" fill="#FFB3AF"/><circle cx="16" cy="5" r="3.5" fill="#FFB3AF"/></g>')


# 都画在 96×96 里，和 App 的分类图标同一种画法。
ICONS = {
    'phone': f'<rect x="28" y="16" width="40" height="64" rx="10" fill="#fff" {S}/><rect x="35" y="25" width="26" height="42" rx="4" fill="#FFE3B0"/>' + face(48, 43, .75),
    'image': f'<rect x="20" y="24" width="56" height="48" rx="9" fill="#fff" {S}/><circle cx="62" cy="37" r="5" fill="#FFB938"/><path d="M24 66l15-17 11 11 8-8 14 14" fill="#BDEBC2" {S}/>',
    'scan': f'<path d="M20 34V24a5 5 0 015-5h10M61 19h10a5 5 0 015 5v10M76 62v10a5 5 0 01-5 5H61M35 77H25a5 5 0 01-5-5V62" fill="none" {S}/><rect x="31" y="32" width="34" height="32" rx="6" fill="#fff" {S}/>' + face(48, 45, .75),
    'lock': f'<path d="M35 44V34a13 13 0 0126 0v10" fill="none" {S}/><rect x="25" y="43" width="46" height="35" rx="10" fill="#fff" {S}/>' + face(48, 57, .85),
    'robot': f'<path d="M48 28V18" {S}/><circle cx="48" cy="16" r="5" fill="#FFD166" {S}/><path d="M17 48v12M79 48v12" {S}/><rect x="23" y="29" width="50" height="44" rx="15" fill="#fff" {S}/>' + face(48, 49, 1.05),
    'check': f'<rect x="25" y="21" width="46" height="57" rx="8" fill="#fff" {S}/><rect x="37" y="15" width="22" height="12" rx="5" fill="#FFD166" {S}/><path d="M34 41l4 4 7-8M34 59l4 4 7-8M53 42h10M53 60h10" fill="none" {S}/>',
    'edit': f'<rect x="21" y="20" width="44" height="57" rx="8" fill="#fff" {S}/><path d="M31 34h22M31 46h14" {S}/><path d="M45 68l4-13 22-22 9 9-22 22z" fill="#FFD166" {S}/>',
    'list': f'<rect x="19" y="21" width="58" height="22" rx="8" fill="#fff" {S}/><rect x="19" y="53" width="58" height="22" rx="8" fill="#fff" {S}/><circle cx="32" cy="32" r="4" fill="#FF9BA0"/><circle cx="32" cy="64" r="4" fill="#FFB938"/><path d="M44 32h22M44 64h22" {S}/>',
    'jar': f'<rect x="31" y="15" width="34" height="12" rx="5" fill="#FF9B8F" {S}/><path d="M34 27c-10 5-13 13-13 25 0 18 8 27 27 27s27-9 27-27c0-12-3-20-13-25z" fill="#fff" {S}/><path d="M24 56c8-5 14 4 24 0s16-4 24 0c-1 14-9 20-24 20S25 70 24 56z" fill="#FFC95C"/>' + face(48, 51, 1),
    'house': f'<path d="M15 47L48 19l33 28" fill="#fff" {S}/><path d="M24 43v34h48V43L48 23z" fill="#fff" {S}/><rect x="60" y="22" width="9" height="13" rx="2" fill="#FF9B8F" {S}/>' + face(48, 53, 1.05),
    'sync': f'<path d="M22 44a27 27 0 0148-13M74 52a27 27 0 01-48 13" fill="none" {S}/><path d="M71 18v14H57M25 78V64h14" fill="none" {S}/>' + face(48, 46, .85),
    'plane': f'<path d="M17 47l62-26-18 56-15-20z" fill="#fff" {S}/><path d="M46 57l33-36" {S}/>',
    'heart': f'<path d="M48 77C12 53 18 25 35 24c8 0 12 6 13 10 1-4 5-10 13-10 17 1 23 29-13 53z" fill="#FF9BA8" {S}/>' + face(48, 45, .95),
    'camera': f'<path d="M19 34h13l6-9h20l6 9h13v41H19z" fill="#fff" {S}/><circle cx="48" cy="54" r="14" fill="#BFE0FF" {S}/><circle cx="43" cy="49" r="3.5" fill="#fff"/>',
    'chat': f'<path d="M48 20c20 0 32 11 32 26S68 72 48 72c-4 0-8 0-11-1L22 79l3-14c-6-5-9-11-9-19 0-15 12-26 32-26z" fill="#fff" {S}/>' + face(48, 44, 1.1),
    'search': f'<circle cx="43" cy="43" r="24" fill="#fff" {S}/><path d="M61 61l17 17" stroke="{INK}" stroke-width="9" stroke-linecap="round"/>' + face(43, 41, .95),
    'file': f'<path d="M26 17h28l17 17v45H26z" fill="#fff" {S}/><path d="M54 17v17h17" fill="#FFD166" {S}/>' + face(48, 53, 1),
    'code': f'<rect x="17" y="23" width="62" height="51" rx="10" fill="#fff" {S}/><path d="M37 40l-9 9 9 9M59 40l9 9-9 9M52 37l-8 24" fill="none" {S}/>',
    'box': f'<path d="M18 37l30-15 30 15v31L48 82 18 68z" fill="#fff" {S}/><path d="M18 37l30 14 30-14" fill="none" {S}/><path d="M48 51V22L18 37z" fill="#FFE3B0" {S}/>' + face(48, 64, .7),
    'eye': f'<path d="M13 48c18-30 52-30 70 0-18 30-52 30-70 0z" fill="#fff" {S}/><circle cx="48" cy="48" r="13" fill="#FFB938" {S}/><circle cx="44" cy="44" r="4" fill="#fff"/>',
    'book': f'<path d="M22 24a7 7 0 017-7h43v55H29a7 7 0 00-7 7z" fill="#FF9B8F" {S}/><path d="M22 79a7 7 0 017-7h43v8H29" fill="#fff" {S}/>' + face(49, 42, 1.05),
    'bulb': f'<path d="M37 65c-1-9-13-13-13-27a24 24 0 0148 0c0 14-12 18-13 27z" fill="#FFE27A" {S}/><path d="M39 74h18M43 82h10" {S}/>' + face(48, 40, 1),
    'ball': f'<circle cx="48" cy="50" r="28" fill="#FFB347" {S}/><path d="M48 23c2-10 12-13 20-10-3 9-11 13-20 10z" fill="#8FD873" {S}/>' + face(48, 50, 1.1),
}


def dango(size, mood='happy', extra=''):
    """站着的小团子。"""
    eyes = {
        'happy': '<circle cx="74" cy="108" r="6.5" fill="#4A2E1F"/><circle cx="126" cy="108" r="6.5" fill="#4A2E1F"/><circle cx="76" cy="105" r="2.2" fill="#fff"/><circle cx="128" cy="105" r="2.2" fill="#fff"/>',
        'joy': f'<path d="M64 110q9-12 18 0M118 110q9-12 18 0" fill="none" {S}/>',
        'sleep': f'<path d="M64 106q9 9 18 0M118 106q9 9 18 0" fill="none" {S}/>',
    }[mood]
    mouth = f'<circle cx="100" cy="126" r="5" fill="{INK}"/>' if mood == 'sleep' else f'<path d="M88 122q6 8 12 0q6 8 12 0" fill="none" {S}/>'
    return f'''<svg width="{size}" height="{size}" viewBox="0 0 200 200"><defs>
<radialGradient id="m" cx=".38" cy=".28" r=".85"><stop offset="0" stop-color="#fff"/><stop offset=".68" stop-color="#FFFDF8"/><stop offset="1" stop-color="#FFE3C4"/></radialGradient>
<linearGradient id="l" x2="1" y2="1"><stop offset="0" stop-color="#9BE077"/><stop offset="1" stop-color="#5EBE57"/></linearGradient></defs>
<ellipse cx="100" cy="184" rx="62" ry="8" fill="#E9C9A2" opacity=".55"/>
<path d="M100 44c48 0 78 34 78 78 0 42-30 60-78 60s-78-18-78-60c0-44 30-78 78-78z" fill="url(#m)" stroke="{INK}" stroke-width="7"/>
<ellipse cx="66" cy="70" rx="17" ry="9" transform="rotate(-28 66 70)" fill="#fff"/>
<path d="M100 47q0-14 7-22" fill="none" {S}/><path d="M105 31c12-17 32-20 43-14-8 17-25 23-41 18z" fill="url(#l)" {S}/><path d="M101 33C90 19 72 16 62 21c7 13 22 18 38 16z" fill="url(#l)" {S}/>
{eyes}<ellipse cx="52" cy="125" rx="13" ry="8" fill="#FFB3AF" opacity=".85"/><ellipse cx="148" cy="125" rx="13" ry="8" fill="#FFB3AF" opacity=".85"/>{mouth}{extra}</svg>'''


class Pic:
    def __init__(self, title, sub, height, who=('you', 'phone', 'server', 'ai')):
        self.title, self.sub, self.h, self.who = title, sub, height, who
        self.nodes, self.html, self.svg = {}, [], []

    def card(self, key, x, y, who, icon, title, sub='', w=256, h=126, n=None):
        """x、y 是卡片左上角；图标骑在上边框上。"""
        bg, dot = WHO[who]
        self.nodes[key] = (x, y, w, h, 36)
        num = f'<b class="n">{n}</b>' if n else ''
        self.html.append(
            f'<div class="card" style="left:{x}px;top:{y}px;width:{w}px;height:{h}px;background:{bg}">'
            f'<svg class="ic" viewBox="0 0 96 96"><circle cx="48" cy="48" r="46" fill="{dot}" stroke="#fff" stroke-width="4"/><g transform="translate(9.6 9.6) scale(.8)">{ICONS[icon]}</g></svg>'
            f'{num}<h3>{title}</h3><p>{sub}</p></div>')

    def panel(self, key, x, y, w, h, title, color):
        self.nodes[key] = (x, y, w, h, 0)
        self.html.insert(0, f'<div class="panel" style="left:{x}px;top:{y}px;width:{w}px;height:{h}px;border-color:{color}"><span style="background:{color}">{title}</span></div>')

    def pt(self, ref):
        key, side = ref.split('.', 1)
        frac = .5
        if ':' in side:
            side, f = side.split(':')
            frac = float(f)
        x, y, w, h, top = self.nodes[key]
        return {'l': ((x - 6, y + h * frac), (-1, 0)), 'r': ((x + w + 6, y + h * frac), (1, 0)),
                't': ((x + w * frac, y - (top if abs(frac - .5) < .15 else 0) - 8), (0, -1)), 'b': ((x + w * frac, y + h + 8), (0, 1))}[side]

    def edge(self, a, b, label='', dash=False, both=False, color='#B07A4F', at=.5, bend=None):
        (x1, y1), (dx1, dy1) = self.pt(a)
        (x2, y2), (dx2, dy2) = self.pt(b)
        k = bend if bend is not None else max(18, min(110, (abs(x2 - x1) + abs(y2 - y1)) * .4))
        p = [(x1, y1), (x1 + dx1 * k, y1 + dy1 * k), (x2 + dx2 * k, y2 + dy2 * k), (x2, y2)]
        d = 'M{:.0f} {:.0f}C{:.0f} {:.0f} {:.0f} {:.0f} {:.0f} {:.0f}'.format(*[v for q in p for v in q])
        self.svg.append(f'<path d="{d}" fill="none" stroke="{color}" stroke-width="5" stroke-linecap="round" marker-end="url(#ar)"'
                        + (' marker-start="url(#ar)"' if both else '') + (' stroke-dasharray="3 12"' if dash else '') + '/>')
        if label:
            t = at
            c = [(1 - t) ** 3, 3 * (1 - t) ** 2 * t, 3 * (1 - t) * t * t, t ** 3]
            lx, ly = (sum(c[i] * p[i][j] for i in range(4)) for j in (0, 1))
            cls = 'lab'
            if abs(x1 - x2) < 2:  # 竖箭头：标签放右边，不挡箭头
                cls, lx = 'lab side', lx + 16
            elif abs(y1 - y2) < 12 and abs(x1 - x2) < 100:  # 短横箭头：标签放上面
                ly -= 30
            self.html.append(f'<div class="{cls}" style="left:{lx:.0f}px;top:{ly:.0f}px">{label}</div>')

    def dango(self, x, y, size, mood='happy', say='', side='r', w=230):
        self.html.append(f'<div style="position:absolute;left:{x}px;top:{y}px">{dango(size, mood)}</div>')
        if say:
            bx = x + size + 8 if side == 'r' else x - w - 8
            self.html.append(f'<div class="say {side}" style="left:{bx}px;top:{y + size * .3:.0f}px;width:{w}px">{say}</div>')

    def page(self):
        legend = ''.join(f'<span><i style="background:{WHO[k][1]}"></i>{WHO_NAME[k]}</span>' for k in self.who)
        star = 'M0-13l4 9 9 4-9 4-4 9-4-9-9-4 9-4z'
        deco = ''.join(f'<path transform="translate({x} {y}) scale({k})" d="{star}" fill="#FFC857"/>' for x, y, k in [(958, 118, 1), (30, 190, .7), (972, self.h - 130, .8), (26, self.h - 170, .9)])
        return f'''<!doctype html><meta charset="utf-8"><style>
*{{box-sizing:border-box;margin:0}}html{{background:transparent}}
body{{width:{W}px;height:{self.h}px;position:relative;font-family:"Yuanti SC";color:#4A2E1F;overflow:hidden;border-radius:40px;border:5px solid #F6D3A3;background:radial-gradient(circle at 8% 4%,#FFFDF7 0 170px,transparent 171px),radial-gradient(circle at 97% 97%,#FFE2BB 0 210px,transparent 211px),linear-gradient(150deg,#FFF9EF,#FFEFD8)}}
.abs{{position:absolute;left:-5px;top:-5px}}
header{{position:absolute;left:30px;top:22px;display:flex;align-items:center;gap:18px}}header img{{width:104px;height:88px;object-fit:cover}}h1{{font-size:38px;line-height:1.2}}header p{{font-size:21px;color:#9A7355}}
.card{{position:absolute;border:4px solid {INK};border-radius:28px;text-align:center;padding:38px 8px 6px;box-shadow:0 7px 0 #EBCDA5}}
.ic{{position:absolute;left:50%;top:-40px;width:76px;height:76px;margin-left:-38px}}
h3{{font-size:25px;line-height:1.25}}.card p{{font-size:19.5px;line-height:1.32;color:#7A573F}}
.n{{position:absolute;left:-15px;top:-15px;width:38px;height:38px;line-height:32px;border-radius:50%;background:#FF9455;color:#fff;border:3px solid {INK};font-size:21px}}
.panel{{position:absolute;border:4px dashed;border-radius:36px;background:#ffffff80}}.panel span{{position:absolute;left:26px;top:-20px;padding:4px 18px;border-radius:18px;font-size:21px;font-weight:700}}
.lab{{position:absolute;transform:translate(-50%,-50%);background:#fff;border:3px solid #E5B98A;border-radius:16px;padding:1px 11px;font-size:19px;font-weight:700;white-space:nowrap;color:#8A5A35;text-align:center}}
.lab.side{{transform:translate(0,-50%)}}
.say{{position:absolute;background:#fff;border:4px solid {INK};border-radius:24px;padding:10px 14px;font-size:21px;line-height:1.35;font-weight:700;text-align:center}}
.say.l:after,.say.r:after{{content:"";position:absolute;top:22px;width:16px;height:16px;background:#fff;border:4px solid {INK};border-top:0;border-right:0;transform:rotate(45deg)}}.say.r:after{{left:-12px}}.say.l:after{{right:-12px;transform:rotate(225deg)}}
footer{{position:absolute;left:0;right:0;bottom:16px;display:flex;justify-content:center;gap:30px;font-size:19px;color:#8A654A}}footer i{{display:inline-block;width:20px;height:20px;border-radius:50%;border:3px solid {INK};margin-right:8px;vertical-align:-3px}}
</style><body><svg class="abs" width="{W}" height="{self.h}"><defs><marker id="ar" viewBox="0 0 12 12" refX="8" refY="6" markerWidth="4.4" markerHeight="4.4" orient="auto-start-reverse"><path d="M2 2l7 4-7 4z" fill="#B07A4F" stroke="#B07A4F" stroke-width="2.5" stroke-linejoin="round"/></marker></defs>{deco}</svg>
<div class="abs">{''.join(h for h in self.html if 'class="panel"' in h)}</div><svg class="abs" width="{W}" height="{self.h}">{''.join(self.svg)}</svg>
<div class="abs">{''.join(h for h in self.html if 'class="panel"' not in h)}</div>
<header><img src="{LOGO}"><div><h1>{self.title}</h1><p>{self.sub}</p></div></header><footer>{legend}</footer></body>'''


# 图标四周留白很多，裁掉再用。
LOGO = 'data:image/svg+xml;base64,' + base64.b64encode(
    (ROOT / 'design/app_icon_foreground.svg').read_text().replace('viewBox="0 0 1024 1024"', 'viewBox="250 270 524 480"', 1).encode()).decode()
C1, C2, C3 = 48, 372, 696  # 三列卡片的左边


def overview():
    p = Pic('橙团记账是怎么工作的', '账本住在你的手机里，服务器可有可无', 950)
    p.panel('ph', 34, 178, 318, 662, '你的手机', '#FFC870')
    p.panel('sv', 398, 392, 282, 448, '你自己的服务器 · 可选', '#9CCBFF')
    p.card('in', 65, 246, 'phone', 'edit', '记一笔', '手动 · 图记<br>助手 · 导入文件', h=140)
    p.card('db', 65, 468, 'phone', 'jar', '本地账本', '没有网络也能记')
    p.card('ai', 65, 684, 'phone', 'lock', 'AI 小管家', '遮住隐私 · 检查答案')
    p.card('sync', 419, 468, 'server', 'sync', '同步', '账单和图片', w=240)
    p.card('fw', 419, 684, 'server', 'house', '转发', '帮你保管 AI 密钥', w=240)
    p.card('fam', 734, 468, 'phone', 'heart', '家人的手机', '一起记同一本账', w=226)
    p.card('model', 734, 684, 'ai', 'robot', 'AI 模型', '只看文字，不看图', w=226)
    p.edge('in.b', 'db.t')
    p.edge('ai.t', 'db.b', '你确认后')
    p.edge('db.r', 'sync.l', both=True)
    p.edge('sync.r', 'fam.l', both=True)
    p.edge('ai.r', 'fw.l')
    p.edge('fw.r', 'model.l')
    p.edge('ai.b:.8', 'model.b', '也可以直接用自己的 AI 渠道', dash=True, bend=56)
    p.dango(420, 186, 150, 'joy', 'AI 只写草稿，<br>你点头才入账！', w=250)
    return p


def tuji():
    p = Pic('图记：截图变成账单', '选几张支付截图，剩下的交给团子', 1010)
    r = [190, 392, 594, 796]
    p.card('pick', C1, r[0], 'you', 'image', '选截图', '最多 30 张', n=1)
    p.card('ocr', C2, r[0], 'phone', 'scan', '手机认字', '图片不发给 AI', n=2)
    p.card('mask', C3, r[0], 'phone', 'lock', '遮住隐私', '再带上你的记账习惯', n=3)
    p.card('srv', C2, r[1], 'server', 'house', '服务器帮忙认字', '图片用完就删')
    p.card('ai', C3, r[2], 'ai', 'robot', 'AI 写草稿', '金额、店名、分类…', n=4)
    p.card('chk', C2, r[2], 'phone', 'check', '手机检查', '金额 · 名称 · 重复', n=5)
    p.card('one', C1, r[2], 'you', 'edit', '核对这一笔', '内容都填好了', n=6)
    p.card('many', C2, r[3], 'you', 'list', '逐条核对', '不要的可以去掉', n=6)
    p.card('db', C1, r[3], 'phone', 'jar', '记好啦', '存进本地账本', n=7)
    p.edge('pick.r', 'ocr.l')
    p.edge('ocr.r', 'mask.l')
    p.edge('ocr.b', 'srv.t', '一个字都没认出', dash=True, at=.35)
    p.edge('srv.r', 'mask.b:.25', dash=True)
    p.edge('mask.b:.75', 'ai.t:.75')
    p.edge('ai.l', 'chk.r')
    p.edge('chk.l', 'one.r', '一笔')
    p.edge('chk.b', 'many.t', '好几笔', at=.35)
    p.edge('one.b', 'db.t', '保存', at=.35)
    p.edge('many.l', 'db.r', '保存')
    p.dango(56, 372, 128, 'happy', '猜错笔数？<br>一键重来', w=150)
    p.dango(746, 780, 150, 'joy')
    return p


def capture():
    p = Pic('截屏记账：按钮何时冒出来', '全程在手机上判断，不联网', 830, ('you', 'phone'))
    r = [196, 402, 616]
    p.card('page', C1, r[0], 'phone', 'phone', '打开了新页面', '只看支持的应用')
    p.card('read', C2, r[0], 'phone', 'search', '读页面文字', '看看写了什么')
    p.card('is', C2, r[1], 'phone', 'eye', '像账单页吗？', '有关键词，也有金额')
    p.card('ocr', C3, r[1], 'phone', 'scan', '截一次屏认字', '有些应用不让读文字')
    p.card('btn', C2, r[2], 'phone', 'ball', '团子按钮出现', '15 秒没人理就收起')
    p.card('shot', C3, r[2], 'you', 'camera', '点一下，截屏', '可连截几张，再去图记')
    p.edge('page.r', 'read.l')
    p.edge('read.b', 'is.t')
    p.edge('is.r:.28', 'ocr.l:.28')
    p.edge('ocr.l:.78', 'is.r:.78')
    p.html.append('<div class="lab" style="left:662px;top:376px">文字太少，就再认一遍</div>')
    p.edge('is.b', 'btn.t', '像', at=.35)
    p.edge('btn.r', 'shot.l')
    p.nodes['zz'] = (96, 408, 150, 130, 0)
    p.edge('is.l', 'zz.r', '不像')
    p.dango(96, 392, 158, 'sleep')
    p.html.append('<div class="lab" style="left:176px;top:572px">不打扰你</div>')
    return p


def prompt():
    p = Pic('AI 每次能看到什么', 'AI 记不住上次，所以每次都要带好小抄', 990, ('phone', 'ai'))
    p.card('a', C1, 200, 'phone', 'book', '每次都带', '填账单的固定规则<br>分类和标签名单<br>账户和成员名单<br>你写的要求', h=184)
    p.card('b', C2, 200, 'phone', 'bulb', '有关才带', '你教过的规则<br>记住的店<br>自动总结的经验<br>相似的旧账（≤ 8 条）', h=184)
    p.card('c', C3, 200, 'phone', 'image', '这次的内容', '截图里认出来的文字', h=184)
    p.card('m', C2, 484, 'phone', 'lock', '遮住隐私', '手机号、卡号、地址…')
    p.card('ai', C3, 484, 'ai', 'robot', 'AI 模型', '看完小抄再写草稿')
    p.edge('a.b', 'm.l', bend=80)
    p.edge('b.b', 'm.t')
    p.edge('c.b', 'm.t:.85', bend=50)
    p.edge('m.r', 'ai.l')
    p.panel('rank', 40, 694, 920, 216, '说法不一样时，听谁的？', '#FFB3AF')
    items = [('截图上写的', '#FFB38A'), ('你教过的', '#FFCB7D'), ('记住的店', '#FFE08A'), ('总结的经验', '#CDEBA8'), ('旧账', '#BFE3F5')]
    for i, (t, c) in enumerate(items):
        x = 66 + i * 176
        p.html.append(f'<div style="position:absolute;left:{x}px;top:{738 + i * 14}px;width:164px;height:{136 - i * 14}px;border:4px solid {INK};border-radius:22px;background:{c};text-align:center;padding-top:{12 - i}px"><b style="font-size:{36 - i * 3}px;line-height:1.1">{i + 1}</b><h3 style="font-size:23px">{t}</h3></div>')
    return p


def learn():
    p = Pic('团子怎么越来越懂你', '三种方法，都记在你自己的账本里', 1010, ('you', 'phone', 'ai'))
    r, w = [206, 412, 618], 200
    x = [40, 272, 504, 760]
    p.panel('book', 738, 150, 238, 628, '小本本', '#FFC870')
    p.card('tick', x[0], r[0], 'you', 'heart', '勾上「记住」', '默认不勾', w=w)
    p.card('edit', x[0], r[1], 'you', 'edit', '改了 AI 的账', '比如换了分类', w=w)
    p.card('teach', x[0], r[2], 'you', 'chat', '直接教它', '设置里或对助手说', w=w)
    p.card('cmp', x[1], r[1], 'phone', 'search', '每天比一比', '改了哪里？', w=w)
    p.card('ai', x[2], r[1], 'ai', 'robot', 'AI 找规律', '没改动就不找', w=w)
    p.card('s1', x[3], r[0], 'phone', 'house', '记住的店', '', w=w - 6, h=108)
    p.card('s2', x[3], r[1], 'phone', 'bulb', '总结的经验', '', w=w - 6, h=108)
    p.card('s3', x[3], r[2], 'phone', 'book', '要求和规则', '说到就要做到', w=w - 6, h=118)
    p.edge('tick.r', 's1.l', '喜欢这家店的记法')
    p.edge('edit.r', 'cmp.l')
    p.edge('cmp.r', 'ai.l')
    p.edge('ai.r', 's2.l')
    p.edge('teach.r', 's3.l', '「打车都用支付宝」')
    p.card('next', 372, 826, 'phone', 'ball', '下次记账更准', '每一条都能看、能删', w=300, h=112)
    p.edge('book.b', 'next.r', bend=70)
    p.dango(60, 790, 160, 'joy')
    return p


def assistant():
    p = Pic('助手：动动嘴就能查账改账', 'AI 负责听懂，手机负责动手', 880, ('you', 'phone', 'ai'))
    r = [196, 420, 650]
    p.card('ask', C1, r[0], 'you', 'chat', '说一句话', '「这个月奶茶花了多少」')
    p.card('ai', C2, r[0], 'ai', 'robot', 'AI 想一想', '下一步该做什么')
    p.card('q', C3, r[0], 'phone', 'search', '手机查账', '合计也由手机算')
    p.card('ans', C1, r[1], 'phone', 'bulb', '告诉你答案', '点数字能看到账单')
    p.card('card', C2, r[1], 'phone', 'list', '给你看清单', '要记哪笔、要改哪些')
    p.card('ok', C3, r[1], 'you', 'check', '你来点头', '可以先去掉几笔')
    p.card('db', C3, r[2], 'phone', 'jar', '写进账本', '改错了可以撤销')
    p.edge('ask.r', 'ai.l')
    p.edge('ai.r:.28', 'q.l:.28')
    p.edge('q.l:.78', 'ai.r:.78')
    p.edge('ai.b:.18', 'ans.t', '想好了', bend=44)
    p.edge('ai.b', 'card.t', '要记账、改账', at=.4)
    p.edge('card.r', 'ok.l')
    p.edge('ok.b', 'db.t', '确认', at=.35)
    p.nodes['no'] = (420, 660, 150, 130, 0)
    p.edge('ok.l:.88', 'no.r', '不要', dash=True, bend=46)
    p.dango(414, 634, 164, 'happy', '没点头，<br>一个字都不改！', side='l', w=236)
    return p


def importing():
    p = Pic('导入账单文件', '各家格式都不一样？让 AI 现写一段小程序', 1040, ('you', 'phone', 'ai'))
    r = [196, 408, 620, 832]
    p.card('f', C1, r[0], 'you', 'file', '把文件发给助手', 'CSV · Excel · 压缩包')
    p.card('rd', C2, r[0], 'phone', 'search', '手机打开看看', '原文件不会改动')
    p.card('pre', C3, r[0], 'phone', 'bulb', '认识的格式', '直接用现成的方法')
    p.card('ai', C2, r[1], 'ai', 'code', 'AI 写小程序', '只看表头和部分内容')
    p.card('chk', C3, r[1], 'phone', 'check', '手机检查', '漏行 · 金额 · 重复')
    p.card('box', C2, r[2], 'phone', 'box', '关进小盒子里跑', '不能上网，碰不到账本')
    p.card('pv', C3, r[2], 'you', 'list', '你来预览', '去掉几笔、改改分类')
    p.card('db', C3, r[3], 'phone', 'jar', '一次记好', '还能整批撤销')
    p.edge('f.r', 'rd.l')
    p.edge('rd.r', 'pre.l')
    p.edge('rd.b', 'ai.t', '没见过的格式', at=.35)
    p.edge('pre.b', 'chk.t')
    p.edge('chk.l:.3', 'ai.r:.3')
    p.html.append('<div class="lab" style="left:662px;top:412px">有问题</div>')
    p.edge('ai.b', 'box.t')
    p.edge('box.r', 'chk.l:.85', bend=34)
    p.edge('chk.b', 'pv.t', '没问题', at=.35)
    p.edge('pv.b', 'db.t', '确认', at=.35)
    p.dango(96, 412, 150, 'happy')
    p.html.append('<div class="say" style="left:52px;top:578px;width:240px">每一行都要有着落，<br>跳过也得说原因</div>')
    p.dango(420, 822, 150, 'joy', '微信、支付宝、一木记账<br>没有 AI 也能导入', side='l', w=300)
    return p


def sync():
    p = Pic('家庭同步：两个人，一本账', '先存在自己手机，有网了再碰头', 760, ('phone', 'server'))
    p.card('a', C1, 236, 'phone', 'phone', '你的手机', '改动先排队<br>约 3 秒后送出', h=150)
    p.card('s', C2, 236, 'server', 'house', '你自己的服务器', '给每个改动编号<br>保存账单和图片', h=150)
    p.card('b', C3, 236, 'phone', 'heart', '家人的手机', '打开 App 就更新<br>原图点开才下载', h=150)
    for l, rr in (('a', 's'), ('s', 'b')):
        p.edge(f'{l}.r', f'{rr}.l', both=True)
    p.html.append('<div class="lab" style="left:338px;top:196px">送出改动，取回新的</div>')
    p.html.append('<div class="lab" style="left:662px;top:196px">送出改动，取回新的</div>')
    tips = [('plane', '没网怎么办？', '先记着，<br>连上了自动补交'), ('edit', '同时改了一笔？', '听改得晚的那个人，<br>整笔一起换'), ('book', '有好几本账？', '手机只放当前这本，<br>随时可以切换')]
    for i, (ic, t, s) in enumerate(tips):
        p.card(f't{i}', (C1, C2, C3)[i], 500, 'phone', ic, t, s, h=150)
    return p


PICS = {'overview': overview, 'tuji': tuji, 'screenshot-capture': capture, 'ai-context': prompt,
        'ai-learning': learn, 'assistant': assistant, 'import-file': importing, 'sync': sync}


def chrome():
    found = [os.environ.get('CHROME'), '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', shutil.which('chromium'), shutil.which('google-chrome')]
    found += glob.glob(os.path.expanduser('~/Library/Caches/ms-playwright/chromium_headless_shell-*/*/chrome-headless-shell'))
    for f in found:
        if f and os.path.exists(f):
            return f
    sys.exit('找不到 Chrome，请用环境变量 CHROME 指定路径')


def main():
    names = sys.argv[1:] or list(PICS)
    exe = chrome()
    OUT.mkdir(parents=True, exist_ok=True)

    def draw(name):
        pic = PICS[name]()
        with tempfile.TemporaryDirectory() as tmp:
            page = Path(tmp) / 'page.html'
            page.write_text(pic.page())
            subprocess.run([exe, '--headless', f'--user-data-dir={tmp}/profile', '--hide-scrollbars', '--force-device-scale-factor=1.6',
                            '--default-background-color=00000000', f'--window-size={W},{pic.h}',
                            f'--screenshot={OUT / (name + ".png")}', page.as_uri()], check=True, capture_output=True, timeout=60)
        return name

    with ThreadPoolExecutor(4) as pool:
        for name in pool.map(draw, names):
            print(f'{name}.png  {(OUT / (name + ".png")).stat().st_size // 1024} KB')


if __name__ == '__main__':
    main()
