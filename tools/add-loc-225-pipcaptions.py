#!/usr/bin/env python3
# Adds the PiP-captions and fake-brightness keys to every Localizable.strings.
# English values everywhere except th.lproj, which gets real Thai.
import os, re

BUNDLE = '/home/water/YouMod/layout/Library/Application Support/YouMod.bundle'

EN = [
    ('PIP_CAPTIONS', 'Captions in PiP'),
    ('PIP_CAPTIONS_DESC', 'Show video captions inside the picture-in-picture window.'),
    ('FAKE_BRIGHTNESS', 'Fake brightness'),
    ('FAKE_BRIGHTNESS_DESC', 'Keep dimming below minimum system brightness with a black overlay.'),
    ('FAKE_BRIGHTNESS_MAX', 'Max fake dim'),
    ('FAKE_BRIGHTNESS_MAX_DESC', 'Maximum overlay opacity, so the UI never goes fully black.'),
]
TH = [
    ('PIP_CAPTIONS', 'คำบรรยายใน PiP'),
    ('PIP_CAPTIONS_DESC', 'แสดงคำบรรยายวิดีโอในหน้าต่างภาพซ้อนภาพ (PiP)'),
    ('FAKE_BRIGHTNESS', 'ความสว่างเทียม'),
    ('FAKE_BRIGHTNESS_DESC', 'หรี่หน้าจอต่ำกว่าความสว่างขั้นต่ำของระบบด้วยฉากดำ'),
    ('FAKE_BRIGHTNESS_MAX', 'ความทึบสูงสุดของฉากดำ'),
    ('FAKE_BRIGHTNESS_MAX_DESC', 'จำกัดความทึบของฉากดำเพื่อไม่ให้หน้าจอดำสนิท'),
]

PIP_ANCHOR = '"NONBACKGROUND_PIP_DESC"'
GEST_ANCHOR = '"GESTURE_HUD_DESC"'

def decode(raw):
    if raw.startswith(b'\xff\xfe') or raw.startswith(b'\xfe\xff'):
        return raw.decode('utf-16'), 'utf-16'
    return raw.decode('utf-8-sig'), 'utf-8'

def insert_after(lines, anchor, new_lines):
    for i, l in enumerate(lines):
        if anchor in l:
            return lines[:i + 1] + new_lines + lines[i + 1:]
    return None  # anchor missing

for lang in sorted(os.listdir(BUNDLE)):
    if not lang.endswith('.lproj'):
        continue
    path = os.path.join(BUNDLE, lang, 'Localizable.strings')
    if not os.path.exists(path):
        print(lang, ': no Localizable.strings, SKIPPED')
        continue
    text, enc = decode(open(path, 'rb').read())
    if '"PIP_CAPTIONS"' in text:
        print(lang, ': already has keys, SKIPPED')
        continue
    entries = TH if lang == 'th.lproj' else EN
    pip = ['/* Picture in Picture captions */\n', '\n'] + ['"%s" = "%s";\n' % kv for kv in entries[:2]]
    gest = ['/* Fake brightness */\n', '\n'] + ['"%s" = "%s";\n' % kv for kv in entries[2:]]
    lines = text.splitlines(keepends=True)
    out = insert_after(lines, PIP_ANCHOR, pip)
    if out is None:
        out = lines + ['\n'] + pip
    out2 = insert_after(out, GEST_ANCHOR, gest)
    if out2 is None:
        out2 = out + ['\n'] + gest
    open(path, 'wb').write(''.join(out2).encode(enc))
    print(lang, ': added 6 keys (%s)' % ('Thai' if lang == 'th.lproj' else 'English'))
