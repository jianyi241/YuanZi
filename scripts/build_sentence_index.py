"""Build a compact index of high-frequency multi-syllable words from the bundled dictionary."""
from pathlib import Path
import re

base = Path(__file__).resolve().parents[1] / 'data/rime_ice'
words = {}
for row in (base/'cn_dicts/base.dict.yaml').read_text().splitlines():
    fields = row.split('\t')
    if len(fields) != 3 or not fields[2].isdigit() or int(fields[2]) < 30000:
        continue
    word, pinyin, _ = fields
    code = pinyin.replace(' ', '')
    if (3 <= len(word) <= 8 and len(word) == len(pinyin.split()) and
        re.fullmatch('[a-z]{7,28}', code) and re.fullmatch('[一-鿿]+', word)):
        words.setdefault(code, set()).add(word)
with (base/'sentence_words.tsv').open('w') as out:
    for code, items in sorted(words.items()):
        if len(items) == 1:
            print(code, next(iter(items)), sep='\t', file=out)
