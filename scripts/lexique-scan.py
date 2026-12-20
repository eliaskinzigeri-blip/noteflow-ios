"""python3 scripts/lexique-scan.py /chemin/vers/noteflow/frontend/data"""
from collections import Counter
import json
from pathlib import Path
import re
import sys

def strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)
    elif isinstance(value, dict):
        for key, item in value.items():
            if key not in ('id', 'subject', 'level', 'kind', 'type'):
                yield from strings(item)

data = Path(sys.argv[1])
freq = Counter()
for source in [data / 'programme.json', *sorted((data / 'parcours').glob('*.json'))]:
    for text in strings(json.loads(source.read_text(encoding="utf-8"))):
        freq.update(re.findall('[a-zà-öø-ÿœ]{3,}', text.lower()))
out = Path(__file__).resolve().parents[1] / 'ios/NoteFlow/LexiqueScan.txt'
out.write_text('\n'.join(f'{word} {count}' for word, count in sorted(freq.items())) + '\n', encoding='utf-8')
