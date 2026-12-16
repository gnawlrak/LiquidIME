import { execFileSync } from 'node:child_process'
import { realpathSync } from 'node:fs'
import { tmpdir } from 'node:os'

const tuning = `
richangshuru 日常输入
richangshuruhaishibidingjibiyuanchahenduo 日常输入还是比顶级闭源差很多
dingjibiyuan 顶级闭源
dingjishurufa 顶级输入法
biyuanruanjian 闭源软件
biyuanmoxing 闭源模型
woxiangshuo 我想说
woxiangchiwanfan 我想吃晚饭
womenyiqiquchiwanfan 我们一起去吃晚饭
chiwanfanzaishuo 吃完饭再说
zaiguoshifenzhong 再过十分钟
wozaigongsijiaban 我在公司加班
wohaizaiditieshang 我还在地铁上
nihaiyaoduojiudao 你还要多久到
wodaojiale 我到家了
wozhengzailushang 我正在路上
zhegewentizenmejiejue 这个问题怎么解决
woxiangzhidaoweishenme 我想知道为什么
zhegegongnenghaishiyouwenti 这个功能还是有问题
shurufahaishibutaihaoyong 输入法还是不太好用
zhegeshurufabutaizhun 这个输入法不太准
shurufadehouxuanci 输入法的候选词
qingbangwokanyixia 请帮我看一下
zheyangjiukeyile 这样就可以了
wojuedekeyi 我觉得可以
wojuedezheyanggenghao 我觉得这样更好
womendehuiyigaidaomingtian 我们的会议改到明天
mingtianzaoshangjiudianjian 明天早上九点见
keyibangwoquerenyixiama 可以帮我确认一下吗
wohaimeiyoushoudao 我还没有收到
qingbawenjianfageiwo 请把文件发给我
shijianlaidejima 时间来得及吗
nizaiganma 你在干嘛
shenmeshihouhuijia 什么时候回家
jintianwanshangchishenme 今天晚上吃什么
wsmhzy 为什么会这样
wsmzys 为什么这样说
wymysj 我也没有时间
srf 输入法
zggongren 中国工人
zhge 这个
wozidaole 我知道了
woxiangqubeijin 我想去北京
jintiantianqizenbucuo 今天天气真不错
lanjing 蓝鲸
xingwen 行文
zongguo 中国
cezan 车站
surufa 输入法
senri 生日
banmang 帮忙
`
const validation = `
niyoukongdehuageiwohuigedianhua 你有空的话给我回个电话
mingtianwanshangyoukongma 明天晚上有空吗
nijintianzaijiama 你今天在家吗
wohaimeixiaban 我还没下班
wozaidenggongjiaoche 我在等公交车
wohaimeixianghaochishenme 我还没想好吃什么
qingwenditiezhanzenmezou 请问地铁站怎么走
nixiangqunalichifan 你想去哪里吃饭
bielailewoqujieni 别来了我去接你
womendehuochewandianle 我们的火车晚点了
zhegejiageyoudiangui 这个价格有点贵
woxiangmaiyigetoumingdeshoujike 我想买一个透明的手机壳
mingtianxiawuliangdiankaihui 明天下午两点开会
xiagexingqiyizaishuo 下个星期一再说
niyoumeiyoukandaowodexiaoxi 你有没有看到我的消息
wohaimeishoudaoyoujian 我还没收到邮件
mashangjiudao 马上就到
qingbalianjiefageiwo 请把链接发给我
zhegebanbenyijinggengxinle 这个版本已经更新了
diannaoyoukaishikadunle 电脑又开始卡顿了
weishenmehuichuxianzhegewenti 为什么会出现这个问题
zhegeyingyongdabukai 这个应用打不开
yaobuyaochongqiyixia 要不要重启一下
keyizaishiyicima 可以再试一次吗
woxianzaihaizaiwaimian 我现在还在外面
womenxiacizaiyue 我们下次再约
nihaishimeimingbaiwodeyisi 你还是没明白我的意思
nideyisishishenme 你的意思是什么
zhegefangfahaixing 这个方法还行
wobuzhidaogaizenmeban 我不知道该怎么办
wojintianmeishijian 我今天没时间
zhendebuhaoyisi 真的不好意思
zainalijianmian 在哪里见面
wjdky 我觉得可以
wbzd 我不知道
wsm 为什么
mywt 没问题
kyma 可以吗
dengyix 等一下
`
const samples = (process.argv[3] === '--validation' ? validation : tuning).trim().split('\n').map(line => line.split(' '))

for (const [input, expected] of samples) {
    if (!/^[a-z]+$/.test(input) || !expected) throw Error(`Invalid sample: ${expected}`)
}
const directory = realpathSync(process.argv[2])
if (!directory.startsWith('/private/tmp/liquid-') && !directory.startsWith(realpathSync(tmpdir()) + '/liquid-')) throw Error('Use an isolated liquid-* test home')
const output = execFileSync('/Library/Input Methods/Liquid.app/Contents/MacOS/LiquidInput',
    ['--rime-query', ...samples.map(([input]) => input)], {
        env: { ...process.env, CFFIXED_USER_HOME: directory, LIQUID_RIME_SHARED_DIR: `${process.env.HOME}/Library/Rime` },
        encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 4194304
    })
const results = new Map(output.trim().split('\n').map(line => line.split(': ')))
let first = 0
let topThree = 0
for (const [input, expected] of samples) {
    const choices = results.get(input)?.split(' | ')
    if (!choices) throw Error(`No result for ${input}`)
    if (choices[0] === expected) first++
    else console.log(`${expected} → ${choices.slice(0, 2).join(' | ')}`)
    if (choices.slice(0, 3).includes(expected)) topThree++
}
console.log(`${directory} first=${first}/${samples.length} top3=${topThree}/${samples.length}`)
