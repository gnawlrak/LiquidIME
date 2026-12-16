import itertools
import random
import sys
from collections import Counter
from pathlib import Path

from pypinyin import lazy_pinyin


rng = random.Random(127)
used = set()
rows = []


def sentences(*segments):
    return [''.join(parts) for parts in itertools.product(*(segment.split() for segment in segments))]


def add(group, texts, count):
    rng.shuffle(texts)
    remaining = count
    for text in texts:
        parts = lazy_pinyin(text.lower())
        key = ''.join(parts)
        if group == 'abbrev':
            probability = 1 if remaining % 2 else .55
            key = ''.join(part[0] if rng.random() < probability else part for part in parts)
        if group == 'typo':
            index = rng.randrange(1, len(key) - 1)
            letter = key[index]
            mode = remaining % 4
            if mode == 0:
                key = key[:index] + key[index + 1:]
            elif mode == 1:
                key = key[:index] + letter + key[index:]
            elif mode == 2:
                if key[index + 1] == letter:
                    continue
                key = key[:index] + key[index + 1] + letter + key[index + 2:]
            else:
                keyboard = next(row for row in ('qwertyuiop', 'asdfghjkl', 'zxcvbnm') if letter in row)
                position = keyboard.index(letter)
                key = key[:index] + keyboard[position - 1 if position else 1] + key[index + 1:]
        if key in used or not key.isascii() or not key.isalpha() or len(key) > 64:
            continue
        used.add(key)
        rows.append((group, key, text))
        remaining -= 1
        if not remaining:
            return
    raise ValueError((group, remaining))


times = '今天 明天 后天 今天晚上 明天早上 明天下午 下周一 这个周末 下个月 晚上 下班后 周五 周六 这两天 明天中午'
people = '我 你 他 她 我们 你们 他们 大家 同事 朋友'
actions = '去吃饭 去看电影 去逛街 早点回家 在家休息 去公司 上班 开会 去买菜 去健身 去打球 去图书馆 去医院 去学校 去超市 过来玩 出去走走 回去看看 去旅行 去喝咖啡 一起吃饭 去散步 去机场 回家吃饭 去爬山'
daily = sentences(people, times, actions) + sentences('请 记得 麻烦你 帮我 请你 今天记得 你能不能 有空的话 你可以 我想', '确认一下 检查一下 看看 发一下 整理一下 找一下 核对一下 打开 处理一下 重新发一下', '时间 地址 会议记录 订单号 收货地址 工作安排 文件 照片 视频 聊天记录 邮件 合同 计划')
longer = sentences('如果你有时间 如果方便的话 如果天气好的话 如果不用加班 如果你没别的安排 要是你有空的话 等你忙完之后 忙完手上的事情以后', '我们', times, '可以一起 要不要一起 就一起 还是一起', actions)
add('daily', daily.copy(), 3000)
add('long', longer, 2000)
add('abbrev', daily.copy(), 2000)
source = Path.home() / 'Library/Rime/cn_dicts/base.dict.yaml'
popular = []
with source.open(encoding='utf8') as stream:
    for line in stream:
        columns = line.rstrip().split('\t')
        if len(columns) == 3 and columns[2].isdigit() and int(columns[2]) > 50000 and 2 <= len(columns[0]) <= 4:
            popular.append(columns[0])
add('typo', popular, 1000)
products = 'ChatGPT iPhone iPad macOS Apple Swift Python GitHub Xcode Liquid Docker WeChat Android Windows Notion Safari Chrome Linux DeepSeek Claude Telegram Photoshop Word Excel Java'
add('mixed', sentences('我想用 我喜欢用 我最近在用 你试过 你觉得 我想了解 可以用 你会用 我用 你用过 我们在用', products, '吗 的新版本 的功能 的体验 的效果 的教程 的设置'), 1000)
add('tech', sentences('检查 优化 调整 配置 测试 查看 修改 更新 修复 验证', '本地 远程 系统 默认 用户 应用 开发 生产 网络 服务端 客户端', '数据库 缓存 日志 权限 配置文件 服务器 接口 连接 环境 参数 模型 依赖 版本'), 1000)
with Path(sys.argv[1]).open('x', encoding='utf8') as output:
    for row in rows:
        print(*row, sep='\t', file=output)
print(Counter(group for group, _, _ in rows))
