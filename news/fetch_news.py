#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""水果大王 · 果闻采集器（优先免费，不调用 AI 也能运行）。

- 从 Google News RSS 发现中文水果新闻；从人民网/中国新闻网公开 RSS 补充直链。
- 只保存标题、来源、原文链接、发布时间、分类；不转载全文。
- 可选：设置环境变量 DASHSCOPE_API_KEY 后，用 qwen3-vl-plus 只根据标题写短摘要；
  没有 Key / 调用失败时自动退回无摘要版本，不影响当天果闻生成。
- 每天 17:00（北京时间）由 GitHub Actions 运行；18:00 才显示当日果闻。
- 初次/手动强制：NEWS_FORCE=1 覆盖当天；NEWS_PUBLISH_NOW=1 立即发布；
  NEWS_RESOLVE_LINKS=0 可跳过去 Google 链接解析。
"""
import os
import re
import sys
import json
import time
import html as htmlmod
import urllib.request
import urllib.parse
import xml.etree.ElementTree as ET
from datetime import datetime, timezone, timedelta
from email.utils import parsedate_to_datetime

try:
    from googlenewsdecoder import gnewsdecoder
except Exception:
    gnewsdecoder = None

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(BASE_DIR, 'daily.json')
CST = timezone(timedelta(hours=8))
UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126 Safari/537.36 FruitKingNews/1.0'
MAX_DAYS = 30
MAX_ITEMS = 5

GOOGLE_QUERIES = [
    '水果 产业 when:3d',
    '水果 价格 市场 when:3d',
    '水果 新品种 种植 when:3d',
    '水果 丰收 产区 when:3d',
    '水果 出口 进口 when:3d',
]
DIRECT_FEEDS = [
    ('https://www.people.com.cn/rss/finance.xml', '人民网'),
    ('https://www.people.com.cn/rss/society.xml', '人民网'),
    ('https://www.people.com.cn/rss/health.xml', '人民网'),
    ('https://www.chinanews.com.cn/rss/scroll-news.xml', '中国新闻网'),
    ('https://www.chinanews.com.cn/rss/finance.xml', '中国新闻网'),
]

FRUIT_RE = re.compile(
    r'水果|苹果|柑橘|砂糖橘|橙子?|柚子?|柠檬|梨|桃|葡萄|香蕉|猕猴桃|奇异果|草莓|蓝莓|樱桃|车厘子|'
    r'芒果|菠萝|凤梨|荔枝|龙眼|西瓜|哈密瓜|火龙果|石榴|柿子|枇杷|杨梅|无花果|牛油果|百香果|枣|'
    r'圣女果|番茄|西红柿|果业|果园|果农|果价'
)
BAD_RE = re.compile(
    r'iPhone|iPad|MacBook|苹果手机|苹果电脑|苹果公司|库克|iOS|芯片|发布会|手机|电脑|游戏|综艺|电影|剧集|'
    r'水果姐|Katy|股票|概念股|股市|基金|彩票|征婚|桃色|桃花|樱桃小丸子',
    re.I,
)
TRUSTED_HOSTS = (
    'people.com.cn', 'xinhuanet.com', 'news.cn', 'gov.cn', 'moa.gov.cn', 'cctv.com',
    'chinanews.com.cn', 'ce.cn', 'cnr.cn', 'farmer.com.cn', 'gmw.cn', 'chinadaily.com.cn',
    'thepaper.cn', 'yicai.com', 'stcn.com', '21jingji.com', 'bjnews.com.cn', 'stdaily.com',
    'cnstock.com', 'eeo.com.cn', 'nbd.com.cn', 'rednet.cn', 'zjol.com.cn', 'cnhubei.com',
    'southcn.com', 'ynet.com', 'huanqiu.com',
)
SOURCE_LABELS = {
    'thepaper.cn': '澎湃新闻', 'sohu': '搜狐', 'sohu.com': '搜狐', 'guancha.cn': '观察者网',
    'people.com.cn': '人民网', 'news.cn': '新华网', 'xinhuanet.com': '新华网',
    'chinanews.com.cn': '中国新闻网', 'chinanews.com': '中国新闻网', 'cctv.com': '央视网',
}

CATEGORY_RULES = [
    ('价格行情', re.compile(r'价格|行情|批发|市场|涨价|跌价|售价|收购价|零售价|元/斤|价格指数|果价')),
    ('进出口', re.compile(r'出口|进口|贸易|海关|海外|东南亚|国际|跨境|东盟')),
    ('新品种·科技', re.compile(r'新品种|育种|栽培|种植技术|科研|实验室|技术|数字化|智慧农业|品种|研发|智能')),
    ('天气预警', re.compile(r'寒潮|降温|暴雨|台风|霜冻|灾害|天气|气候|干旱|冰雹')),
    ('政策动态', re.compile(r'政策|通知|农业农村部|监管|标准|法规|补贴|文件|政府')),
    ('产业种植', re.compile(r'产业|产区|丰收|产量|种植|果园|基地|农户|合作社|乡村振兴|销售|产销|采摘|果农')),
    ('消费健康', re.compile(r'营养|健康|养生|维生素|功效|热量|减肥|膳食|食用|吃法')),
]


def http_get(url, timeout=25):
    req = urllib.request.Request(url, headers={
        'User-Agent': UA,
        'Accept': 'application/rss+xml, application/xml, text/xml, */*',
        'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.5',
    })
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def clean_text(s):
    s = htmlmod.unescape(s or '')
    s = re.sub(r'<[^>]+>', ' ', s)
    s = re.sub(r'\s+', ' ', s).strip()
    return s


def norm(s):
    return re.sub(r'[\s\W_]+', '', s or '', flags=re.UNICODE).lower()


def parse_pub_date(s):
    s = (s or '').strip()
    if not s:
        return None
    try:
        d = parsedate_to_datetime(s)
        if d.tzinfo is None:
            d = d.replace(tzinfo=timezone.utc)
        return d.astimezone(timezone.utc)
    except Exception:
        return None


def category_for(title):
    for name, rx in CATEGORY_RULES:
        if rx.search(title):
            return name
    return '行业动态'


def is_trusted(host):
    h = (host or '').lower()
    return any(h == x or h.endswith('.' + x) for x in TRUSTED_HOSTS)


def feed_items(xml_bytes, fallback_source, direct):
    out = []
    root = ET.fromstring(xml_bytes)
    for it in root.findall('./channel/item'):
        raw_title = clean_text(it.findtext('title'))
        if not raw_title:
            continue
        src_el = None
        for ch in list(it):
            if ch.tag.endswith('source'):
                src_el = ch
                break
        source = fallback_source or (clean_text(src_el.text) if src_el is not None else '')
        source = source or '公开新闻'
        source = SOURCE_LABELS.get(source.lower(), source)
        source_url = (src_el.attrib.get('url', '') if src_el is not None else '') or ''
        title = raw_title
        if not direct and source and title.endswith(' - ' + source):
            title = title[:-(len(source) + 3)].strip()
        link = (it.findtext('link') or '').strip()
        pub = parse_pub_date(it.findtext('pubDate'))
        desc = clean_text(it.findtext('description'))
        if not desc or len(desc) < 12 or norm(desc) == norm(title) or norm(title) in norm(desc):
            desc = ''
        out.append({
            'title': title,
            'summary': desc[:240],
            'source': source,
            'source_url': source_url,
            'link': link,
            'published': pub,
            'published_at': pub.astimezone(timezone.utc).replace(microsecond=0).isoformat().replace('+00:00', 'Z') if pub else '',
            'direct': direct,
        })
    return out


def main():
    now = datetime.now(CST)
    now_utc = datetime.now(timezone.utc)
    today = now.strftime('%Y-%m-%d')
    force = os.environ.get('NEWS_FORCE', '') in ('1', 'true', 'yes')

    try:
        with open(OUT, 'r', encoding='utf-8') as f:
            data = json.load(f)
    except Exception:
        data = {}
    days = data.get('days') if isinstance(data.get('days'), list) else []
    if not force and any(d.get('date') == today for d in days if isinstance(d, dict)):
        print('今日果闻已存在，跳过：' + today)
        return 0

    candidates = []
    seen = {}

    def add_candidate(c):
        t = c['title']
        if BAD_RE.search(t) or not FRUIT_RE.search(t):
            return
        pub = c.get('published')
        if pub is None:
            return
        age_h = (now_utc - pub).total_seconds() / 3600.0
        if age_h < -2 or age_h > 72:
            return
        if len(t) < 8:
            return
        key = norm(t)[:36]
        if not key:
            return
        old = seen.get(key)
        if old is None or (c.get('direct') and not old.get('direct')):
            c['_age_h'] = age_h
            candidates.append(c)
            seen[key] = c
        # 同一事件被不同标题报道时，再做一次前 18 字的粗去重
        key2 = norm(t)[:18]
        if key2 and key2 not in seen:
            seen[key2] = c

    queries = GOOGLE_QUERIES
    for q in queries:
        url = 'https://news.google.com/rss/search?q=' + urllib.parse.quote_plus(q) + '&hl=zh-CN&gl=CN&ceid=CN:zh-Hans'
        try:
            raw = http_get(url)
            got = feed_items(raw, '', False)
            for c in got:
                add_candidate(c)
            print('Google RSS ok:', q, 'items', len(got))
        except Exception as e:
            print('Google RSS fail:', q, type(e).__name__, str(e)[:160])
    for url, src in DIRECT_FEEDS:
        try:
            raw = http_get(url)
            got = feed_items(raw, src, True)
            for c in got:
                add_candidate(c)
            print('Direct RSS ok:', src, 'items', len(got))
        except Exception as e:
            print('Direct RSS fail:', url, type(e).__name__, str(e)[:160])

    # 粗略时间过滤之后按质量打分。可信来源优先；官方/产业/价格/科技类靠前。
    now_ms = now_utc.timestamp()
    for c in candidates:
        title = c['title']
        age_h = c.get('_age_h', 99)
        score = 0
        host = urllib.parse.urlparse(c.get('source_url') or '').netloc
        if is_trusted(host):
            score += 40
        score += max(0, 26 - min(26, age_h * 0.8))
        cat = category_for(title)
        c['category'] = cat
        score += {'价格行情': 15, '政策动态': 14, '新品种·科技': 13, '产业种植': 12,
                  '进出口': 10, '天气预警': 8, '消费健康': 3}.get(cat, 5)
        if re.search(r'农业农村部|海关总署|新华社|人民网|新华网|中国新闻网|农民日报', title + ' ' + c['source']):
            score += 8
        if 10 <= len(title) <= 34:
            score += 4
        c['_score'] = score
        c['_cat'] = cat
    candidates.sort(key=lambda c: c['_score'], reverse=True)

    selected = []
    used_cat = set()
    for c in candidates:
        if c['_cat'] not in used_cat:
            selected.append(c)
            used_cat.add(c['_cat'])
            if len(selected) >= MAX_ITEMS:
                break
    for c in candidates:
        if len(selected) >= MAX_ITEMS:
            break
        if c not in selected:
            selected.append(c)
    selected = selected[:MAX_ITEMS]
    if not selected:
        print('没有找到可用的当日水果新闻，保留旧数据并退出（不编造新闻）。', file=sys.stderr)
        return 2

    def resolve_url(c):
        link = c.get('link') or ''
        if c.get('direct'):
            return link or c.get('source_url') or ''
        if gnewsdecoder is not None and 'news.google.com' in link and os.environ.get('NEWS_RESOLVE_LINKS', '1') not in ('0', 'false', 'off'):
            try:
                rr = gnewsdecoder(link, interval=1)
                if isinstance(rr, dict) and rr.get('success') and rr.get('decoded_url'):
                    u = rr['decoded_url']
                    if u.startswith('http://') or u.startswith('https://'):
                        return u
            except Exception as e:
                print('decode link fail:', type(e).__name__, str(e)[:120])
        # 不用 news.google.com 当原文链接；也不退回媒体主页。
        # 无法解析成具体新闻稿的条目由调用处跳过，避免“查看原文”只打开来源首页。
        return ''

    items = []
    for c in selected:
        url = resolve_url(c)
        if not (url.startswith('http://') or url.startswith('https://')):
            continue
        items.append({
            'title': c['title'],
            'summary': c.get('summary') or '',
            'source': c['source'],
            'url': url,
            'url_kind': 'article',
            'published_at': c.get('published_at') or '',
            'category': c.get('category') or '行业动态',
        })
    if not items:
        print('候选新闻均无可用链接，保留旧数据。', file=sys.stderr)
        return 2

    summary_mode = 'none'
    # 可选的 AI 短摘要：只有配置了 Key 且未显式关闭时才调用；失败自动退回无摘要版本。
    api_key = os.environ.get('DASHSCOPE_API_KEY', '').strip()
    ai_switch = os.environ.get('NEWS_AI_SUMMARY', 'auto').lower()
    if api_key and ai_switch not in ('0', 'false', 'off', 'no') and len(items):
        try:
            model = os.environ.get('NEWS_AI_MODEL', 'qwen3-vl-plus')
            lines = [{'i': i, 'title': it['title'], 'source': it['source'], 'category': it['category']} for i, it in enumerate(items)]
            prompt = (
                '下面是从公开新闻标题中选出的水果行业新闻。请只根据标题和来源，为每条写一句不超过55字的中文摘要。'
                '不得添加标题中没有的数字、结论或事实；不得夸大健康功效；不要编造内容。'
                '只返回 JSON 对象，键是下标字符串，值是摘要字符串。\n' + json.dumps(lines, ensure_ascii=False)
            )
            payload = {
                'model': model,
                'messages': [
                    {'role': 'system', 'content': '你是严谨的中文水果行业新闻编辑，只做标题摘要，不添加原文没有的信息。'},
                    {'role': 'user', 'content': prompt},
                ],
                'temperature': 0.2,
                'response_format': {'type': 'json_object'},
            }
            req = urllib.request.Request(
                'https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions',
                data=json.dumps(payload).encode('utf-8'),
                headers={'Authorization': 'Bearer ' + api_key, 'Content-Type': 'application/json'},
                method='POST',
            )
            with urllib.request.urlopen(req, timeout=40) as r:
                resp = json.loads(r.read().decode('utf-8'))
            content = resp['choices'][0]['message']['content']
            parsed = json.loads(content)
            if isinstance(parsed, dict):
                changed = 0
                for i, it in enumerate(items):
                    s = parsed.get(str(i), '')
                    if isinstance(s, str) and 8 <= len(s.strip()) <= 90:
                        it['summary'] = s.strip()
                        changed += 1
                if changed:
                    summary_mode = 'ai'
                    print('AI summary ok:', changed, 'items')
        except Exception as e:
            detail = ''
            try:
                detail = e.read().decode('utf-8', 'replace')[:260] if hasattr(e, 'read') else ''
            except Exception:
                pass
            print('AI summary fail (fallback to no-summary):', type(e).__name__, str(e)[:180], detail)

    publish_at = now.replace(microsecond=0)
    if os.environ.get('NEWS_PUBLISH_NOW', '') not in ('1', 'true', 'yes'):
        publish_at = publish_at.replace(hour=18, minute=0, second=0)
    day = {
        'date': today,
        'publish_at': publish_at.isoformat(),
        'generated_at': now.replace(microsecond=0).isoformat(),
        'title': '今日果闻',
        'lead': '为你精选 ' + str(len(items)) + ' 条水果行业动态',
        'summary_mode': summary_mode,
        'items': items,
    }
    days = [d for d in days if isinstance(d, dict) and d.get('date') != today]
    days.insert(0, day)
    days.sort(key=lambda d: d.get('date', ''), reverse=True)
    data = {
        'version': 1,
        'timezone': 'Asia/Shanghai',
        'updated_at': now.replace(microsecond=0).isoformat(),
        'schedule': '每天 18:00（北京时间）',
        'days': days[:MAX_DAYS],
    }
    with open(OUT, 'w', encoding='utf-8') as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write('\n')
    print('wrote', OUT, 'date', today, 'items', len(items), 'summary_mode', summary_mode)
    for it in items:
        print(' -', ascii(it['category']), ascii(it['source']), it['url'])
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception as e:
        print('FATAL', type(e).__name__, str(e), file=sys.stderr)
        sys.exit(3)
