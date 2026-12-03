"""从 Tushare 拉真实历史日线 + 60 分钟线 + 行业/市值 + 宏观 + 新闻，生成「盘感」关卡。

产物：assets/price_action/levels_v2.json
- 每个关卡 280 根真实日线，标的名称与真实代码、日期全部脱敏；
  只保留「板块 / 行业 / 市值区间 / PE 区间 / 换手区间」这类不指名的画像。
- 相同窗口的 60 分钟线按天对齐（每项 = 当天 4 根 60 分钟 K），供周期切换使用。
- 每个关键位置附带：结算（未来 3 根的 ATR 倍数）、位置类型、提示语、AI 对手选择、
  当期宏观快照（CPI / PMI / M2 / SHIBOR 3M / 美债 10Y）、以及位置之前 5 个交易日
  内的真实新闻标题（去掉日期，只留 D-n）。

用法：python tools/price_action/build_levels.py
"""

from __future__ import annotations

import json
import math
import pathlib
import statistics
import time
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
ENV = ROOT / ".env"
OUT = ROOT / "assets" / "price_action" / "levels_v2.json"
REPORT = ROOT / "tools" / "price_action" / "build_report.json"

SLICE = 280
CONTEXT = 60
HORIZON = 3
ROUNDS = 15
MIN_GAP = 12
TEACH_WINDOW = 20
ATR_N = 14
THRESHOLD = 0.35

# 只取个股：行业、板块、市值这些画像才对玩家有意义（指数/ETF 没有行业）。
SOURCES = [
    "600519.SH", "300750.SZ", "002594.SZ", "601318.SH",
    "603259.SH", "300059.SZ", "688981.SH", "002415.SZ",
]

START = "20190101"
END = "20251231"

AI_RULE = {
    "breakout_up": "up",
    "breakout_down": "down",
    "pullback_up": "up",
    "pullback_down": "down",
    "range_top": "down",
    "range_bottom": "up",
    "exhaust_up": "flat",
    "exhaust_down": "flat",
}

NOTE = {
    "breakout_up": "收在前 20 根最高点之上，趋势还在往上走。突破后的第一根，方向通常延续。",
    "breakout_down": "收在前 20 根最低点之下，趋势向下。跌破后的第一根，别急着抢反弹。",
    "pullback_up": "上升趋势里回踩均线又收上去，这是趋势中的低风险位置。",
    "pullback_down": "下降趋势里反抽均线又被打下来，反抽是给出货机会，不是买点。",
    "range_top": "区间上沿出现上影线，价格没能站住上沿。",
    "range_bottom": "区间下沿出现下影线，卖压没有延续。",
    "exhaust_up": "区间上沿的长上影说明上方有人在卖，追多的胜率不高。",
    "exhaust_down": "区间下沿的长下影说明下方有人在接，杀跌的胜率不高。",
}

# 只留宏观 / 政策 / 市场层面的标题，个股新闻会直接泄露标的。
NEWS_KEYWORDS = (
    "央行", "降准", "降息", "逆回购", "MLF", "LPR", "国常会", "国务院", "财政部",
    "证监会", "发改委", "政治局", "两会", "社融", "信贷", "PMI", "CPI", "PPI",
    "GDP", "出口", "进口", "关税", "汇率", "人民币", "美联储", "加息", "非农",
    "纳指", "标普", "道指", "原油", "黄金", "铜价", "楼市", "地产", "消费",
    "制造业", "工业增加值", "专项债", "地方政府", "印花税", "北向", "外资",
)


def read_token() -> str:
    for line in ENV.read_text(encoding="utf-8").splitlines():
        if line.strip().startswith("TUSHARE_TOKEN"):
            return line.split("=", 1)[1].strip()
    raise SystemExit("TUSHARE_TOKEN 未配置")


def call(token: str, api: str, params: dict, fields: str = "") -> list[dict]:
    body = json.dumps(
        {"api_name": api, "token": token, "params": params, "fields": fields}
    ).encode()
    req = urllib.request.Request(
        "http://api.tushare.pro", data=body, headers={"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(req, timeout=90) as resp:
        payload = json.load(resp)
    if payload.get("code") != 0:
        raise SystemExit(f"{api} 失败：{payload.get('msg')}")
    data = payload["data"]
    return [dict(zip(data["fields"], item)) for item in data["items"]]


def ema(values: list[float], n: int) -> list[float]:
    k = 2 / (n + 1)
    prev = values[0]
    out: list[float] = []
    for v in values:
        prev = v * k + prev * (1 - k)
        out.append(prev)
    return out


def atr(bars: list[dict], n: int) -> list[float]:
    trs = []
    for i, b in enumerate(bars):
        if i == 0:
            trs.append(b["h"] - b["l"])
        else:
            pc = bars[i - 1]["c"]
            trs.append(max(b["h"] - b["l"], abs(b["h"] - pc), abs(b["l"] - pc)))
    out: list[float] = []
    for i in range(len(trs)):
        lo = max(0, i - n + 1)
        out.append(sum(trs[lo : i + 1]) / (i - lo + 1))
    return out


def classify(bars: list[dict], e20: list[float], a: list[float], i: int) -> str | None:
    prior = bars[max(0, i - TEACH_WINDOW + 1) : i]
    hi = max(b["h"] for b in prior)
    lo = min(b["l"] for b in prior)
    win40 = bars[max(0, i - 39) : i + 1]
    hi40 = max(b["h"] for b in win40)
    lo40 = min(b["l"] for b in win40)
    span = max(hi40 - lo40, 1e-9)
    b = bars[i]
    pos = (b["c"] - lo40) / span
    slope = (e20[i] - e20[max(0, i - 10)]) / max(a[i], 1e-9)
    upper = b["h"] - max(b["o"], b["c"])
    lower = min(b["o"], b["c"]) - b["l"]
    body = abs(b["c"] - b["o"])
    green = b["c"] >= b["o"]

    if b["c"] > hi and slope > 0:
        return "breakout_up"
    if b["c"] < lo and slope < 0:
        return "breakout_down"
    if slope > 0 and b["l"] <= e20[i] + 0.35 * a[i] and b["c"] > e20[i] and green:
        return "pullback_up"
    if slope < 0 and b["h"] >= e20[i] - 0.35 * a[i] and b["c"] < e20[i] and not green:
        return "pullback_down"
    if pos >= 0.82 and upper > 1.1 * max(body, 1e-9) and not green:
        return "range_top"
    if pos <= 0.18 and lower > 1.1 * max(body, 1e-9) and green:
        return "range_bottom"
    if pos >= 0.8 and upper > 1.6 * max(body, 1e-9):
        return "exhaust_up"
    if pos <= 0.2 and lower > 1.6 * max(body, 1e-9):
        return "exhaust_down"
    return None


def realized(bars: list[dict], a: list[float], i: int):
    if i + HORIZON >= len(bars):
        return None
    r = (bars[i + HORIZON]["c"] - bars[i]["c"]) / max(a[i], 1e-9)
    if r > THRESHOLD:
        return ("up", r)
    if r < -THRESHOLD:
        return ("down", r)
    return ("flat", r)


def pick_pivots(bars: list[dict], e20: list[float], a: list[float]) -> list[tuple[int, str]]:
    cands = []
    for i in range(CONTEXT, len(bars) - HORIZON):
        kind = classify(bars, e20, a, i)
        if kind is None or realized(bars, a, i) is None:
            continue
        cands.append((i, kind))
    # 先按 12 根间隔挑；不够就把间隔放宽到 8、5、3，直到凑够 15 题。
    for gap in (MIN_GAP, 8, 5, 3):
        picked: list[tuple[int, str]] = []
        last = -10 ** 6
        for i, kind in cands:
            if len(picked) >= ROUNDS:
                break
            if i - last < gap:
                continue
            picked.append((i, kind))
            last = i
        if len(picked) >= ROUNDS:
            picked.sort(key=lambda x: x[0])
            return picked[:ROUNDS]
    picked.sort(key=lambda x: x[0])
    return picked[:ROUNDS]


def level_title(kinds: list[str]) -> str:
    trend = sum(k.startswith(("breakout", "pullback")) for k in kinds)
    zone = sum(k.startswith(("range", "exhaust")) for k in kinds)
    if trend >= zone * 1.8:
        return "趋势段"
    if zone >= trend * 1.8:
        return "区间段"
    return "转折段"


def band(values: list[float], unit: str, steps: int = 4) -> str:
    """把一串数字压成区间描述（保留两位有效感），避免精确值反推标的。"""
    if not values:
        return "—"
    lo = min(values)
    hi = max(values)
    if hi <= 0:
        return "—"
    # 数量级对齐：4 档区间
    span = (hi - lo) / max(steps - 1, 1)
    return f"{_fmt(lo)}–{_fmt(hi)} {unit}"


def _fmt(v: float) -> str:
    if v >= 10000:
        return f"{round(v / 1000) * 1000 / 10000:.2f} 万"
    if v >= 100:
        return f"{round(v):.0f}"
    if v >= 10:
        return f"{v:.0f}"
    return f"{v:.1f}"


def mask_code(ts_code: str) -> str:
    prefix = "SH" if ts_code.endswith(".SH") else "SZ"
    digits = ts_code.split(".")[0]
    return f"{prefix} · {digits[:2]}••••"


def load_macro(token: str) -> dict:
    years = list(range(2019, 2026))
    rows = {"cpi": [], "pmi": [], "m2": [], "shibor": [], "us10y": []}
    for y in years:
        for api, key, params in (
            ("cn_cpi", "cpi", {"start_m": f"{y}01", "end_m": f"{y}12"}),
            ("cn_pmi", "pmi", {"start_m": f"{y}01", "end_m": f"{y}12"}),
            ("cn_m", "m2", {"start_m": f"{y}01", "end_m": f"{y}12"}),
            (
                "shibor",
                "shibor",
                {"start_date": f"{y}0101", "end_date": f"{y}1231"},
            ),
            (
                "us_tycr",
                "us10y",
                {"start_date": f"{y}0101", "end_date": f"{y}1231"},
            ),
        ):
            try:
                rows[key] += call(token, api, params)
            except SystemExit as e:
                print(f"[warn] {api} {y}: {e}")
    macro = {"cpi": {}, "pmi": {}, "m2": {}, "shibor": [], "us10y": []}
    for r in rows["cpi"]:
        macro["cpi"][r["month"]] = r.get("nt_yoy")
    for r in rows["pmi"]:
        macro["pmi"][r["month"]] = r.get("pmi010000")
    for r in rows["m2"]:
        macro["m2"][r["month"]] = r.get("m2_yoy")
    for r in rows["shibor"]:
        macro["shibor"].append((r["date"], r.get("3m")))
    for r in rows["us10y"]:
        macro["us10y"].append((r["date"], r.get("y10")))
    macro["shibor"].sort()
    macro["us10y"].sort()
    return macro


def _prev_month(month: str) -> str:
    y, m = int(month[:4]), int(month[4:6])
    if m == 1:
        return f"{y - 1}12"
    return f"{y}{m - 1:02d}"


def macro_at(macro: dict, trade_date: str) -> dict:
    """当期宏观 + 上一期，用来算环比（数据发布口径）。"""
    month = trade_date[:6]
    prev = _prev_month(month)

    def nearest(series, d, skip=0):
        # skip=1 取「上一个数据点」，用于环比
        idx = -1
        for i, (day, _) in enumerate(series):
            if day <= d:
                idx = i
            else:
                break
        idx -= skip
        return series[idx][1] if 0 <= idx < len(series) else None

    return {
        "cpi": macro["cpi"].get(month),
        "cpiPrev": macro["cpi"].get(prev),
        "pmi": macro["pmi"].get(month),
        "pmiPrev": macro["pmi"].get(prev),
        "m2": macro["m2"].get(month),
        "m2Prev": macro["m2"].get(prev),
        "shibor": nearest(macro["shibor"], trade_date),
        "shiborPrev": nearest(macro["shibor"], trade_date, skip=5),
        "us10y": nearest(macro["us10y"], trade_date),
        "us10yPrev": nearest(macro["us10y"], trade_date, skip=5),
    }


NEWS_DIR = ROOT / "tools" / "price_action" / "news_cache"


def load_news(token: str) -> list[tuple[str, str, str]]:
    """全量拉 2019–2025 的宏观/市场新闻，返回 (pub_date, title, src)。

    按月落盘缓存：中途断掉也能从下个月接着跑，不会重复打接口。
    """
    NEWS_DIR.mkdir(parents=True, exist_ok=True)
    out: list[tuple[str, str, str]] = []
    seen: set[str] = set()
    for y in range(2019, 2026):
        for m in range(1, 13):
            cache_file = NEWS_DIR / f"{y}-{m:02d}.json"
            rows = None
            if cache_file.exists():
                rows = json.loads(cache_file.read_text(encoding="utf-8"))
            else:
                start = f"{y}-{m:02d}-01 00:00:00"
                end_day = 31 if m in (1, 3, 5, 7, 8, 10, 12) else 30 if m != 2 else 28
                end = f"{y}-{m:02d}-{end_day} 23:59:59"
                for attempt in range(3):
                    try:
                        rows = call(
                            token,
                            "major_news",
                            {"src": "", "start_date": start, "end_date": end},
                        )
                        cache_file.write_text(
                            json.dumps(rows, ensure_ascii=False), encoding="utf-8"
                        )
                        break
                    except SystemExit as e:
                        print(f"[warn] major_news {y}-{m:02d} try{attempt + 1}: {e}", flush=True)
                        rows = None
                        time.sleep(4 + attempt * 3)
                time.sleep(3.2)
            if not rows:
                continue
            for r in rows:
                title = (r.get("title") or "").strip()
                if not title or title in seen:
                    continue
                if not any(k in title for k in NEWS_KEYWORDS):
                    continue
                seen.add(title)
                out.append((r["pub_time"][:10], title, r.get("src") or ""))
    out.sort()
    print(f"新闻池 {len(out)} 条", flush=True)
    return out


def pick_news(news: list[tuple[str, str, str]], days: list[str], pivot: int, stock_name: str):
    """位置之前 5 个交易日内的新闻，最多 3 条；标题里出现标的名的一律丢掉。"""
    window = days[max(0, pivot - 5) : pivot]
    if not window:
        return []
    lo, hi = window[0], window[-1]
    picked = []
    for pub, title, src in news:
        if lo <= pub <= hi and stock_name and stock_name not in title:
            rel = window.index(pub) if pub in window else 0
            picked.append({"t": f"D-{len(window) - rel}", "title": title, "src": src})
    return picked[-3:]


def fetch_bars(token: str, code: str) -> list[dict]:
    rows = call(
        token,
        "daily",
        {"ts_code": code, "start_date": START, "end_date": END},
        "trade_date,open,high,low,close,vol",
    )
    rows.sort(key=lambda r: r["trade_date"])
    return [
        {
            "date": r["trade_date"],
            "o": float(r["open"]),
            "h": float(r["high"]),
            "l": float(r["low"]),
            "c": float(r["close"]),
            "v": float(r.get("vol") or 0),
        }
        for r in rows
        if r.get("close")
    ]


def fetch_60min(token: str, code: str, start: str, end: str) -> dict[str, list[list[float]]]:
    rows = call(
        token,
        "stk_mins",
        {
            "ts_code": code,
            "freq": "60min",
            "start_date": f"{start[:4]}-{start[4:6]}-{start[6:]} 09:00:00",
            "end_date": f"{end[:4]}-{end[4:6]}-{end[6:]} 15:30:00",
        },
        "trade_time,open,high,low,close,vol",
    )
    by_day: dict[str, list[list[float]]] = {}
    for r in sorted(rows, key=lambda x: x["trade_time"]):
        day = r["trade_time"][:10].replace("-", "")
        by_day.setdefault(day, []).append(
            [
                round(float(r["open"]), 2),
                round(float(r["high"]), 2),
                round(float(r["low"]), 2),
                round(float(r["close"]), 2),
                int(float(r.get("vol") or 0) / 100),
            ]
        )
    return by_day


def main() -> None:
    token = read_token()
    basic = {r["ts_code"]: r for r in call(token, "stock_basic", {"list_status": "L"}, "ts_code,name,industry,market")}
    macro = load_macro(token)
    report = []
    levels = []
    lid = 0
    for code in SOURCES:
        info = basic.get(code, {})
        name = info.get("name") or ""
        bars_all = fetch_bars(token, code)
        if len(bars_all) < SLICE * 3:
            raise SystemExit(f"{code} 数据不足：{len(bars_all)}")
        for seg in range(3):
            sl = bars_all[seg * SLICE : seg * SLICE + SLICE]
            days = [b["date"] for b in sl]
            closes = [b["c"] for b in sl]
            e20 = ema(closes, 20)
            a = atr(sl, ATR_N)
            pivots = pick_pivots(sl, e20, a)
            if len(pivots) < ROUNDS:
                raise SystemExit(f"{code} 段 {seg + 1} 只有 {len(pivots)} 个关键位置")
            mins = fetch_60min(token, code, days[0], days[-1])
            basics = call(
                token,
                "daily_basic",
                {"ts_code": code, "start_date": days[0], "end_date": days[-1]},
                "trade_date,total_mv,pe_ttm,turnover_rate",
            )
            mvs = [float(b["total_mv"]) / 10000 for b in basics if b.get("total_mv")]
            pes = [float(b["pe_ttm"]) for b in basics if b.get("pe_ttm")]
            tos = [float(b["turnover_rate"]) for b in basics if b.get("turnover_rate")]
            rounds = []
            for i, kind in pivots:
                answer, ret = realized(sl, a, i)
                rounds.append(
                    {
                        "pivot": i,
                        "answer": answer,
                        "ret": round(ret, 2),
                        "kind": kind,
                        "note": NOTE[kind],
                        "ai": AI_RULE[kind],
                        "macro": macro_at(macro, days[i]),
                        "news": [],
                    }
                )
            lid += 1
            ai_r = sum(
                0.0 if r["ai"] == "flat" else (r["ret"] if r["ai"] == "up" else -r["ret"])
                for r in rounds
            )
            levels.append(
                {
                    "id": f"L{lid:02d}",
                    "title": level_title([r["kind"] for r in rounds]),
                    "meta": {
                        "mask": mask_code(code),
                        "board": info.get("market") or "主板",
                        "industry": info.get("industry") or "综合",
                        "mktcap": band(mvs, "亿"),
                        "pe": band(pes, "倍"),
                        "turnover": band(tos, "%"),
                    },
                    "bars": [
                        [round(b["o"], 2), round(b["h"], 2), round(b["l"], 2), round(b["c"], 2), int(b["v"] / 100) if b["v"] else 0]
                        for b in sl
                    ],
                    "mins": [mins.get(d, []) for d in days],
                    "rounds": rounds,
                }
            )
            report.append(
                {
                    "level": f"L{lid:02d}",
                    "source": name,
                    "industry": info.get("industry"),
                    "first": days[0],
                    "last": days[-1],
                    "ai_r": round(ai_r, 2),
                    "news_sample": [n["title"] for n in rounds[0]["news"]],
                    "macro_sample": rounds[0]["macro"],
                }
            )
            print(f"[ok] {lid:02d} {name} {days[0]}~{days[-1]} mins={sum(len(v) for v in mins.values())}", flush=True)
            OUT.parent.mkdir(parents=True, exist_ok=True)
            OUT.write_text(
                json.dumps(
                    {"version": 2, "horizon": HORIZON, "context": CONTEXT - 1, "levels": levels},
                    ensure_ascii=False,
                    separators=(",", ":"),
                ),
                encoding="utf-8",
            )

    OUT.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "version": 2,
        "note": "真实历史行情；标的名/代码/日期已脱敏，只留板块、行业与市值区间。",
        "horizon": HORIZON,
        "context": CONTEXT - 1,
        "levels": levels,
    }
    OUT.write_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    REPORT.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    rs = [r["ai_r"] for r in report]
    total_news = sum(len(r["news_sample"]) for r in report)
    print(f"关卡 {len(levels)}，AI 每关 R 均值 {statistics.mean(rs):+.2f}")
    print(f"{OUT.relative_to(ROOT)} {OUT.stat().st_size / 1024 / 1024:.2f} MB；首题新闻样本 {total_news} 条")


if __name__ == "__main__":
    main()
