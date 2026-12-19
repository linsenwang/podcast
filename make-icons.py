#!/usr/bin/env python3
"""生成 PWA 和 iOS 原生 App 的波形图标。改了样式重跑一次即可：
    python3 podcast/make-icons.py
"""
import os
from PIL import Image, ImageDraw

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, 'www', 'icons')
IOS_OUT = os.path.join(HERE, 'ios', 'Podcast', 'Assets.xcassets', 'AppIcon.appiconset')

BG = (15, 17, 21, 255)
ACCENT = (79, 140, 255, 255)
LIGHT_BG = (255, 255, 255, 255)
LIGHT_ACCENT = (52, 140, 255, 255)  # #348CFF
BARS = [0.30, 0.55, 0.86, 0.55, 0.30]   # 相对高度，中间最高


def render(size, radius_ratio, scale, bg=BG, accent=ACCENT):
    """scale 控制波形整体大小；radius_ratio=0 表示满幅直角底（maskable / apple-touch 用）"""
    s = size * 4
    img = Image.new('RGBA', (s, s), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)

    if radius_ratio > 0:
        d.rounded_rectangle([0, 0, s - 1, s - 1], radius=int(s * radius_ratio), fill=bg)
    else:
        d.rectangle([0, 0, s - 1, s - 1], fill=bg)

    n = len(BARS)
    bw = s * 0.095
    gap = bw * 0.62
    total = n * bw + (n - 1) * gap
    x = (s - total) / 2
    cy = s / 2
    for h in BARS:
        hh = s * scale * h
        d.rounded_rectangle([x, cy - hh / 2, x + bw, cy + hh / 2], radius=bw / 2, fill=accent)
        x += bw + gap

    return img.resize((size, size), Image.LANCZOS)


def save(img, name, directory=OUT):
    path = os.path.join(directory, name)
    img.save(path, 'PNG', optimize=True)
    print('写出', path, os.path.getsize(path), 'bytes')


os.makedirs(OUT, exist_ok=True)
save(render(192, 0.22, 0.60), 'icon-192.png')
save(render(512, 0.22, 0.60), 'icon-512.png')
save(render(512, 0.0, 0.50), 'icon-maskable-512.png')   # 内容留在中间安全区
save(render(180, 0.0, 0.60), 'apple-touch-icon.png')    # iOS 不认透明和圆角

# iOS 默认使用浅色图标，深色外观沿用原配色。各尺寸由 Xcode 生成。
os.makedirs(IOS_OUT, exist_ok=True)
save(render(1024, 0, 0.60, LIGHT_BG, LIGHT_ACCENT).convert('RGB'), 'AppIcon.png', IOS_OUT)
save(render(1024, 0, 0.60).convert('RGB'), 'AppIcon-dark.png', IOS_OUT)
