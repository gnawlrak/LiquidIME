import argparse
import collections
import hashlib
import random
import time
from pathlib import Path

import numpy as np
import torch
from torch import nn


LENGTH = 16
WIDTH = 128
BATCH = 8
CHARACTERS = 21000
BIGRAMS = 65536


def corpus(path):
    with path.open(encoding='utf-8') as source:
        for line in source:
            parts = line.rstrip().split('\t')
            if len(parts) != 3 or not parts[2].isdigit():
                continue
            phrase, code, frequency = parts
            if not (2 <= len(phrase) <= LENGTH and all('\u4e00' <= char <= '\u9fff' for char in phrase)):
                continue
            syllables = code.split()
            if len(syllables) == len(phrase):
                yield phrase, syllables, int(frequency)


def code_id(segment):
    value = 0
    for byte in segment.encode('utf-8'):
        value = (value * 131 + byte) % 257
    return value % 36


def tokens(context, candidate, codes):
    text = (context + candidate)[-LENGTH:]
    boundary = len(text) - len(candidate)
    result = np.zeros((LENGTH, 3), dtype=np.int32)
    previous = 0
    for position, char in enumerate(text):
        char_id = ord(char) - 0x4e00 + 1
        pair = (previous * 1009 + char_id) % BIGRAMS
        if position < boundary:
            feature = 1
        else:
            feature = 2 + code_id(codes[position - boundary]) * 2
        result[position] = char_id, pair, feature
        previous = char_id
    return result


def pairs(source, seed):
    randomizer = random.Random(seed)
    alternatives = collections.defaultdict(collections.Counter)
    train, heldout = [], []
    words = set()
    for phrase, syllables, frequency in corpus(source):
        if phrase in words or frequency < 100:
            continue
        words.add(phrase)
        if hashlib.blake2s(phrase.encode(), digest_size=1).digest()[0] < 10:
            heldout.append((phrase, syllables))
            continue
        train.append((phrase, syllables))
        for char, syllable in zip(phrase, syllables):
            for key in (syllable, syllable[0]):
                alternatives[key][char] += frequency ** 0.4
    common = {key: [char for char, _ in counts.most_common(20)] for key, counts in alternatives.items()}

    def examples(entries):
        randomizer.shuffle(entries)
        encoded = []
        for word, syllables in entries:
            cut = randomizer.randint(0, min(4, len(word) - 1)) if randomizer.random() < .55 else 0
            index = randomizer.randrange(cut, len(word))
            ratio = randomizer.choice([0, 0, .4, 1])
            codes = [syllable[:1] if randomizer.random() < ratio else syllable for syllable in syllables[cut:]]
            options = common.get(codes[index - cut], [])
            if len(options) < 2:
                continue
            replacement = randomizer.choice(options[:randomizer.randint(2, len(options))])
            wrong = word[:index] + replacement + word[index+1:]
            if wrong in words:
                continue
            encoded.append([tokens(word[:cut], variant[cut:], codes) for variant in (word, wrong)])
        return torch.from_numpy(np.asarray(encoded))

    return examples(train), examples(heldout)


def dump_eval(source, seed, path, limit):
    randomizer = random.Random(seed + 1)
    alternatives = collections.defaultdict(collections.Counter)
    heldout = []
    words = set()
    for phrase, syllables, frequency in corpus(source):
        if phrase in words or frequency < 100:
            continue
        words.add(phrase)
        if hashlib.blake2s(phrase.encode(), digest_size=1).digest()[0] < 10:
            heldout.append((phrase, syllables))
            continue
        for char, syllable in zip(phrase, syllables):
            for key in (syllable, syllable[0]):
                alternatives[key][char] += frequency ** 0.4
    common = {key: [char for char, _ in counts.most_common(20)] for key, counts in alternatives.items()}
    randomizer.shuffle(heldout)
    rows = []
    for word, syllables in heldout:
        if len(rows) >= limit:
            break
        cut = randomizer.randint(0, min(4, len(word) - 1)) if randomizer.random() < .55 else 0
        index = randomizer.randrange(cut, len(word))
        ratio = randomizer.choice([0, 0, .4, 1])
        codes = [syllable[:1] if randomizer.random() < ratio else syllable for syllable in syllables[cut:]]
        options = common.get(codes[index - cut], [])
        if len(options) < 2:
            continue
        replacement = randomizer.choice(options[:randomizer.randint(2, len(options))])
        wrong = word[:index] + replacement + word[index + 1:]
        if wrong in words:
            continue
        rows.append((word[:cut], word[cut:], wrong[cut:], ','.join(codes)))
    with path.open('w', encoding='utf8') as output:
        for row in rows:
            print(*row, sep='\t', file=output)
    print('wrote', len(rows), 'evaluation rows to', path)


class Ranker(nn.Module):
    def __init__(self):
        super().__init__()
        self.characters = nn.Embedding(CHARACTERS, WIDTH, padding_idx=0)
        self.pairs = nn.Embedding(BIGRAMS, WIDTH)
        self.inputs = nn.Embedding(81, WIDTH)
        self.position = nn.Parameter(torch.randn(LENGTH, WIDTH) * .02)
        self.qkv = nn.Linear(WIDTH, WIDTH * 3)
        self.projection = nn.Linear(WIDTH, WIDTH)
        self.norm = nn.LayerNorm(WIDTH)
        self.ff = nn.Sequential(nn.Linear(WIDTH, WIDTH * 2), nn.GELU(), nn.Linear(WIDTH * 2, WIDTH))
        self.final = nn.Sequential(nn.LayerNorm(WIDTH), nn.Linear(WIDTH, 1))
        for embedding in (self.characters, self.pairs, self.inputs):
            nn.init.normal_(embedding.weight, std=.04)

    def forward(self, tokens):
        valid = (tokens[:, :, :1] != 0).float()
        hidden = self.characters(tokens[:, :, 0]) + self.pairs(tokens[:, :, 1]) + self.inputs(tokens[:, :, 2]) + self.position
        query, key, value = self.qkv(hidden).reshape(-1, LENGTH, 3, 4, 32).permute(2, 0, 3, 1, 4).unbind(0)
        attention = (query @ key.transpose(-2, -1)) * (32 ** -.5)
        attention = attention + (valid.transpose(1, 2).unsqueeze(1) - 1) * 1000
        attended = (attention.softmax(-1) @ value).transpose(1, 2).reshape(-1, LENGTH, WIDTH)
        hidden = self.norm(hidden + self.projection(attended))
        scores = self.final(hidden + self.ff(hidden)) * valid
        return scores.sum(1) / valid.sum(1).clamp_min(1.0)


def train(model, training, validation, args):
    device = 'mps' if torch.backends.mps.is_available() else 'cpu'
    model.to(device)
    optimizer = torch.optim.AdamW(model.parameters(), lr=.002)
    print(device, sum(parameter.numel() for parameter in model.parameters()), training.shape, validation.shape, flush=True)
    start = time.monotonic()
    for epoch in range(args.epochs):
        model.train()
        for step, indices in enumerate(torch.randperm(len(training)).split(256)):
            batch = training[indices].flatten(0, 1).to(device)
            logits = model(batch).reshape(-1, 2)
            loss = nn.functional.softplus(logits[:, 1] - logits[:, 0]).mean() + .002 * logits.square().mean()
            optimizer.zero_grad(set_to_none=True)
            loss.backward()
            optimizer.step()
            if step % 200 == 0:
                print(epoch, step, round(loss.item(), 4), round(time.monotonic() - start, 2), flush=True)
        model.eval()
        with torch.no_grad():
            scores = torch.cat([model(batch.flatten(0, 1).to(device)).reshape(-1, 2).cpu() for batch in validation.split(256)])
            print('heldout', epoch, (scores[:, 0] > scores[:, 1]).float().mean().item(), scores.mean(0), scores.std(0), flush=True)
        torch.save(model.state_dict(), args.checkpoint)


def export(model, path):
    import coremltools as ct
    from coremltools.optimize import coreml as optimize
    model.cpu().eval()
    sample = torch.ones(BATCH, LENGTH, 3, dtype=torch.int32)
    traced = torch.jit.trace(model, sample)
    converted = ct.convert(traced, inputs=[ct.TensorType(name='tokens', shape=sample.shape, dtype=np.int32)],
                           outputs=[ct.TensorType(name='scores', dtype=np.float32)],
                           minimum_deployment_target=ct.target.macOS15, skip_model_load=True)
    settings = optimize.OpLinearQuantizerConfig(mode='linear_symmetric', dtype='int8', weight_threshold=256)
    config = optimize.OptimizationConfig(global_config=settings)
    quantized = optimize.linear_quantize_weights(converted, config=config)
    quantized.save(str(path))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--source', type=Path, default=Path.home() / 'Library/Rime/cn_dicts/base.dict.yaml')
    parser.add_argument('--checkpoint', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--epochs', type=int, default=3)
    parser.add_argument('--export-only', action='store_true')
    parser.add_argument('--evaluate-only', action='store_true')
    parser.add_argument('--dump-eval', type=Path)
    arguments = parser.parse_args()
    if arguments.dump_eval:
        dump_eval(arguments.source, 127, arguments.dump_eval, 250)
        raise SystemExit(0)
    torch.manual_seed(127)
    ranker = Ranker()
    if arguments.export_only or arguments.evaluate_only:
        ranker.load_state_dict(torch.load(arguments.checkpoint, map_location='cpu', weights_only=True))
        if arguments.evaluate_only:
            ranker.eval()
            validation = pairs(arguments.source, 127)[1]
            with torch.no_grad():
                scores = torch.cat([ranker(batch.flatten(0, 1)).reshape(-1, 2) for batch in validation.split(256)])
                print('heldout pairs:', len(scores), 'accuracy:', (scores[:, 0] > scores[:, 1]).float().mean().item(), 'mean:', scores.mean(0))
            raise SystemExit(0)
    else:
        train(ranker, *pairs(arguments.source, 127), arguments)
    export(ranker, arguments.output)
