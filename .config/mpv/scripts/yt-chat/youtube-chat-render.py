"""Draw the chat column into an mpv-compatible premultiplied BGRA buffer."""

import json
import re
import subprocess
import sys
import unicodedata
from functools import lru_cache
from io import BytesIO
from pathlib import Path
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, build_opener

from PIL import Image, ImageDraw, ImageFont, ImageOps, features


# Keep flags, modifiers, variation selectors, keycaps, and ZWJ emoji together.
BASE = r"[\u00a9\u00ae\u203c\u2049\u2122\u2139\u2194-\u21ff\u2300-\u23ff\u24c2\u25a0-\u27ff\u2934\u2935\u2b00-\u2bff\u3030\u303d\u3297\u3299\U0001f000-\U0001faff]"
PART = BASE + r"\ufe0f?[\U0001f3fb-\U0001f3ff]?(?:[\U000e0020-\U000e007e]+\U000e007f)?"
EMOJI = re.compile(rf"([#*0-9]\ufe0f?\u20e3|[\U0001f1e6-\U0001f1ff]{{2}}|{PART}(?:\u200d{PART})*)(?!\ufe0e)")
ARABIC = r"[\u0600-\u06ff\u0750-\u077f\u0870-\u089f\u08a0-\u08ff\ufb50-\ufdff\ufe70-\ufefc\U0001ee00-\U0001eeff]"
ARABIC_RUN = re.compile(rf"({ARABIC}+(?:[\s\u200c\u200d0-9.,!?]+{ARABIC}+)*)")


def text_runs(text):
    runs = []
    for i, part in enumerate(EMOJI.split(text)):
        if i % 2:
            runs.append(("emoji", part))
        else:
            for j, run in enumerate(ARABIC_RUN.split(part)):
                if run:
                    runs.append(("arabic" if j % 2 else "text", run))
    # Pillow shapes each Arabic run. Place the runs in reverse order for a
    # right-to-left field so a trailing emoji appears after the Arabic text.
    first_strong = next((direction for direction in map(unicodedata.bidirectional, text)
                         if direction in ("L", "R", "AL")), "L")
    return reversed(runs) if first_strong != "L" else runs


def font_path(pattern):
    return subprocess.check_output(["fc-match", "-f", "%{file}", pattern], text=True)


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def fetch_avatar(url, output):
    # Local replay files are untrusted too. Only fetch known YouTube image hosts.
    parsed = urlsplit(url)
    if parsed.scheme != "https" or not re.fullmatch(
        r"yt[34]\.ggpht\.com|yt3\.googleusercontent\.com|lh[3-6]\.googleusercontent\.com", parsed.netloc
    ):
        return False
    limit = 512 * 1024
    try:
        with build_opener(NoRedirect()).open(url, timeout=3) as response:
            data = response.read(limit + 1)
        if len(data) > limit:
            return False
        with Image.open(BytesIO(data), formats=("JPEG", "PNG", "WEBP")) as source:
            if max(source.size) > 1024:
                return False
            avatar = ImageOps.fit(source.convert("RGBA"), (96, 96), Image.Resampling.LANCZOS)
            avatar.save(output, format="PNG")
    except (OSError, ValueError, Image.DecompressionBombError):
        return False
    return True


def word_units(word):
    for i, part in enumerate(EMOJI.split(word)):
        if i % 2:
            yield part
        else:
            unit = ""
            for char in part:
                if unit and not unicodedata.category(char).startswith("M"):
                    yield unit
                    unit = ""
                unit += char
            if unit:
                yield unit


def wrap_message(author, message, width, measure, indent):
    """Wrap styled fields together; reserve avatar space only on the first line."""
    lines = []
    fields = ["", ""]
    used = 0

    def new_line():
        nonlocal fields, used, indent
        lines.append(fields)
        fields, used, indent = ["", ""], 0, 0

    for i, text in enumerate((author, (" " if author else "") + message)):
        space = ""
        for token in re.findall(r"\s+|\S+", text):
            if token.isspace():
                space = token
                continue
            part = fields[i] + (space if fields[i] or fields[1 - i] else "") + token
            space = ""
            length = measure(part) + measure(fields[1 - i])
            if length + indent > width and used:
                new_line()
                part, length = token, measure(token)
            if length + indent <= width:
                fields[i], used = part, length
                continue
            for unit in word_units(token):
                part = fields[i] + unit
                length = measure(part)
                if length + indent > width and (fields[i] or indent):
                    new_line()
                    part, length = unit, measure(unit)
                fields[i], used = part, length
    if used or not lines:
        new_line()
    return lines


def render(request):
    if not features.check_feature("raqm"):
        raise RuntimeError("Pillow needs RAQM support to shape emoji sequences")
    width, height = request["width"], request["height"]
    size, pitch, gap = request["size"], request["pitch"], request["gap"]
    stroke = max(1, round(size / 10))
    content_width = max(1, width - 2 * stroke)
    avatar_size = max(1, round(size * 1.5))
    avatar_gap = max(1, size // 3)
    border_width, border_pad = 2, 4
    text_path = request["text_font"] or font_path("sans-serif")
    color_path = request["emoji_font"] or font_path("Noto Color Emoji")
    text_font = ImageFont.truetype(text_path, size)
    # The default CBDT/CBLC Noto Color Emoji font has a single 109 px strike.
    try:
        emoji_font = ImageFont.truetype(color_path, 109)
    except OSError:
        emoji_font = ImageFont.truetype(color_path, size)
    if not request["emoji_font"] and emoji_font.getname()[0] != "Noto Color Emoji":
        raise RuntimeError("Noto Color Emoji font not found")

    @lru_cache(maxsize=1)
    def arabic_font():
        path = request.get("arabic_font")
        if path:
            return ImageFont.truetype(path, size)
        try:
            return ImageFont.truetype(font_path("Noto Naskh Arabic:charset=0627"), size)
        except (OSError, subprocess.CalledProcessError):
            return text_font

    @lru_cache(maxsize=256)
    def glyph(sequence):
        left, top, right, bottom = emoji_font.getbbox(sequence)
        sprite = Image.new("RGBA", (max(1, right - left), max(1, bottom - top)))
        ImageDraw.Draw(sprite).text((-left, -top), sequence, font=emoji_font, embedded_color=True)
        sprite.thumbnail((2 * size, size), Image.Resampling.LANCZOS)
        return sprite

    @lru_cache(maxsize=256)
    def avatar_sprite(path, edge):
        try:
            with Image.open(path, formats=("PNG",)) as source:
                return source.convert("RGBA").resize((edge, edge), Image.Resampling.LANCZOS)
        except OSError:
            return None

    @lru_cache(maxsize=1024)
    def field_runs(text):
        runs = []
        for kind, part in text_runs(text):
            if kind == "emoji":
                sprite = glyph(part)
                runs.append((sprite.width, sprite, None))
            else:
                font = arabic_font() if kind == "arabic" else text_font
                direction = "rtl" if kind == "arabic" else None
                runs.append((font.getlength(part, direction=direction), None, (part, font, direction)))
        return runs

    def measure(text):
        return sum(advance for advance, _, _ in field_runs(text))

    messages = []
    used = 2 * stroke
    for row in reversed(request["rows"]):
        author, border = row["author"], row.get("border")
        pad = border_pad if border else 0
        inner_width = max(1, content_width - 2 * pad)
        avatar = (avatar_sprite(row["photo"], min(avatar_size, inner_width))
                  if author and row.get("photo") else None)
        first_height = max(pitch, avatar.height) if avatar is not None else pitch
        lines = wrap_message(author + ":" if author else "", row["text"], inner_width,
                             measure, avatar.width + avatar_gap if avatar is not None else 0)
        block = first_height + pitch * (len(lines) - 1) + 2 * pad
        if messages and used + gap + block > height:
            break
        used += block + (gap if messages else 0)
        messages.append((avatar, first_height, lines, border, pad))

    image = Image.new("RGBA", (width, height))
    draw = ImageDraw.Draw(image)
    y = stroke
    for avatar, first_height, lines, border, pad in reversed(messages):
        start = y
        y += pad
        for i, (author, text) in enumerate(lines):
            line_height = first_height if i == 0 else pitch
            if y >= height or (border and y + line_height + pad > height):
                break
            center = y + line_height // 2
            x = stroke + pad
            if i == 0 and avatar is not None:
                image.alpha_composite(avatar, (x, center - avatar.height // 2))
                x += avatar.width + avatar_gap
            for field, fill in ((author, "#aaddff"), (text, "white")):
                for advance, sprite, style in field_runs(field):
                    if sprite is not None:
                        if round(x) < width:
                            image.alpha_composite(sprite, (round(x), center - sprite.height // 2))
                    else:
                        part, font, direction = style
                        ascent, descent = font.getmetrics()
                        baseline = center + (ascent - descent) // 2
                        draw.text((x, baseline), part, anchor="ls", font=font, direction=direction,
                                  fill=fill, stroke_width=stroke, stroke_fill="black")
                    x += advance
            y += line_height
        y = min(y + pad, height)
        if border and y > start:
            draw.rectangle((0, start, width - 1, y - 1), outline=border, width=border_width)
        y += gap
    # Pillow's RGBa conversion premultiplies alpha; swap R and B for mpv.
    r, g, b, a = image.convert("RGBa").split()
    return Image.merge("RGBA", (b, g, r, a)).tobytes()


if __name__ == "__main__":
    try:
        if sys.argv[1] == "--avatar":
            sys.exit(0 if fetch_avatar(sys.argv[2], sys.argv[3]) else 1)
        request = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
        Path(sys.argv[2]).write_bytes(render(request))
    except Exception as error:
        sys.exit(str(error))
