import argparse
import re
from pathlib import Path
from pypinyin import lazy_pinyin


def build(shared, output):
    words = {}
    sources = [
        (shared / 'cn_dicts/8105.dict.yaml', 1, 10),
        (shared / 'cn_dicts/base.dict.yaml', 1, 10),
        (Path(__file__).resolve().parents[1] / 'Data/liquid_daily.dict.yaml', 1, 10),
        (shared / 'cn_dicts/tencent.dict.yaml', 5, 8),
    ]
    for source, minimum, maximum in sources:
        if not source.exists():
            continue
        with source.open(encoding='utf8') as stream:
            for line in stream:
                stripped = line.strip()
                if stripped.startswith('#'):
                    continue
                parts = stripped.split('\t')
                if parts[0] in ('---', '...'):
                    continue
                if len(parts) == 2 and source.name == 'tencent.dict.yaml':
                    spelling = ' '.join(lazy_pinyin(parts[0]))
                    parts = [parts[0], spelling, parts[1]]
                if len(parts) != 3 or not parts[2].isdigit():
                    continue
                word, spelling, weight = parts
                if not re.fullmatch(f'[一-鿿]{{{minimum},{maximum}}}', word):
                    continue
                if not re.fullmatch('[a-z]+( [a-z]+)*', spelling):
                    continue
                if len(spelling.split()) != len(word):
                    continue
                key = word, spelling
                words[key] = max(int(weight), words.get(key, 0))
    sentence = sorted(((word, spelling, weight) for (word, spelling), weight in words.items()
                       if 5 <= len(word) <= 8 and weight >= 100),
                      key=lambda item: -item[2])[:60000]
    common_sentences = [line.split('\t') for line in (Path(__file__).resolve().parents[1] / 'Data/liquid_sentences.tsv').read_text(encoding='utf8').splitlines()]
    sentence_keys = {(word, spelling) for word, spelling, _ in sentence}
    sentence.extend((word, spelling, int(weight)) for word, spelling, weight in common_sentences
                    if (word, spelling) in words and (word, spelling) not in sentence_keys)
    frequent = sorted(words.items(), key=lambda pair: -pair[1])[:180000]
    top = dict(frequent)
    sentence_keys = {(word, spelling) for word, spelling, _ in sentence}
    missing = sorted(((key, weight) for key, weight in words.items()
                      if key in sentence_keys and key not in top),
                     key=lambda pair: -pair[1])
    frequent += missing
    with output.open('x', encoding='utf8') as stream:
        for (word, spelling), weight in frequent:
            stream.write(f'{word}\t{spelling}\t{weight}\n')
    print(len(frequent), 'entries', output)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('output', type=Path)
    parser.add_argument('--shared', type=Path, default=Path.home() / 'Library/Rime')
    args = parser.parse_args()
    build(args.shared, args.output)
