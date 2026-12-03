"""从 Tushare 拉真实历史日线，生成「盘感练习」关卡数据。

产物：assets/price_action/levels_v1.json
- 每个关卡 280 根真实日线，标的与日期全部脱敏（只留数值）。
- 每个关卡 15 道题，题目落在「关键位置」：突破、回踩、区间边界、衰竭。
- 每题带结算：未来 3 根的涨跌幅，换算成 ATR 倍数（R），以及同一套规则下的
  AI 对手选择。AI 只用题目当时可见的数据，不看未来。

用法：python tools/price_action/build_levels.py
"""

from __future__ import annotations

import json
import pathlib
import statistics
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
ENV = ROOT / ".env"
OUT = ROOT / "assets" / "price_action" / "levels_v1.json"
REPORT = ROOT / "tools" / "price_action" / "build_report.json"

SLICE = 280          # 每关 K 线根数
CONTEXT = 60         # 出题时展示的上下文根数
HORIZON = 3          # 揭晓的未来根数
ROUNDS = 15          # 每关题目数
MIN_GAP = 12         # 相邻题目最小间隔
TEACH_WINDOW = 20    # 判断突破用的前高前低窗口
ATR_N = 14
THRESHOLD = 0.35     # 未来 3 根涨跌幅 / ATR，超过才算走出方向

# (代码, 接口, 中文备注——不写进产物，只用于目测)
SOURCES = [
    ("000300.SH", "index_daily", "沪深300"),
    ("000905.SH", "index_daily", "中证500"),
    ("399006.SZ", "index_daily", "创业板指"),
    ("510300.SH", "fund_daily", "沪深300ETF"),
    ("588000.SH", "fund_daily", "科创50ETF"),
    ("600519.SH", "daily", "贵州茅台"),
    ("300750.SZ", "daily", "宁德时代"),
    ("002594.SZ", "daily", "比亚迪"),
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
    "exhaust_down": "区间下沿的长下影说明下方有人接，杀跌的胜率不高。",
}


def read_token() -> str:
    for line in ENV.read_text(encoding="utf-8").splitlines():
        if line.strip().startswith("TUSHARE_TOKEN"):
            return line.split("=", 1)[1].strip()
    raise SystemExit("TUSHARE_TOKEN 未配置")


def fetch(token: str, api: str, code: str) -> list[dict]:
    body = json.dumps(
        {
            "api_name": api,
            "token": token,
            "params": {"ts_code": code, "start_date": START, "end_date": END},
            "fields": "trade_date,open,high,low,close,vol",
        }
    ).encode()
    req = urllib.request.Request(
        "http://api.tushare.pro", data=body, headers={"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        payload = json.load(resp)
    if payload.get("code") != 0:
        raise SystemExit(f"{code} {api} 失败：{payload.get('msg')}")
    data = payload["data"]
    rows = [dict(zip(data["fields"], item)) for item in data["items"]]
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
        if r.get("close") is not None
    ]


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
    """判断第 i 根是不是关键位置；返回类型或 None。只用第 i 根及之前的数据。"""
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


def realized(bars: list[dict], a: list[float], i: int) -> tuple[str, float] | None:
    """未来 HORIZON 根的走势：方向标签 + ATR 倍数。"""
    if i + HORIZON >= len(bars):
        return None
    r = (bars[i + HORIZON]["c"] - bars[i]["c"]) / max(a[i], 1e-9)
    if r > THRESHOLD:
        return ("up", r)
    if r < -THRESHOLD:
        return ("down", r)
    return ("flat", r)


def pick_pivots(bars: list[dict], e20: list[float], a: list[float]) -> list[tuple[int, str]]:
    cands: list[tuple[int, str]] = []
    for i in range(CONTEXT, len(bars) - HORIZON):
        kind = classify(bars, e20, a, i)
        if kind is None:
            continue
        if realized(bars, a, i) is None:
            continue
        cands.append((i, kind))
    picked: list[tuple[int, str]] = []
    for i, kind in cands:
        if len(picked) >= ROUNDS:
            break
        if picked and i - picked[-1][0] < MIN_GAP:
            continue
        picked.append((i, kind))
    if len(picked) < ROUNDS:
        have = {i for i, _ in picked}
        for i, kind in cands:
            if len(picked) >= ROUNDS:
                break
            if i in have:
                continue
            if picked and i - picked[-1][0] < 6:
                continue
            picked.append((i, kind))
            have.add(i)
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


def build() -> None:
    token = read_token()
    levels = []
    report = []
    lid = 0
    for code, api, memo in SOURCES:
        bars = fetch(token, api, code)
        if len(bars) < SLICE * 3:
            raise SystemExit(f"{code} 数据不足：{len(bars)} 根")
        for seg in range(3):
            sl = bars[seg * SLICE : seg * SLICE + SLICE]
            closes = [b["c"] for b in sl]
            e20 = ema(closes, 20)
            a = atr(sl, ATR_N)
            pivots = pick_pivots(sl, e20, a)
            if len(pivots) < ROUNDS:
                raise SystemExit(f"{code} 第 {seg + 1} 段只找到 {len(pivots)} 个关键位置")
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
                    }
                )
            lid += 1
            ai_r = sum(
                0.0 if r["ai"] == "flat" else (r["ret"] if r["ai"] == "up" else -r["ret"])
                for r in rounds
            )
            directional = sum(1 for r in rounds if r["answer"] != "flat")
            hits = sum(
                1
                for r in rounds
                if r["ai"] != "flat" and r["answer"] != "flat" and r["ai"] == r["answer"]
            )
            levels.append(
                {
                    "id": f"L{lid:02d}",
                    "title": level_title([r["kind"] for r in rounds]),
                    "bars": [
                        [
                            round(b["o"], 2),
                            round(b["h"], 2),
                            round(b["l"], 2),
                            round(b["c"], 2),
                            int(b["v"] / 100) if b["v"] else 0,
                        ]
                        for b in sl
                    ],
                    "rounds": rounds,
                }
            )
            report.append(
                {
                    "level": f"L{lid:02d}",
                    "source": memo,
                    "api": api,
                    "first": sl[0]["date"],
                    "last": sl[-1]["date"],
                    "ai_r": round(ai_r, 2),
                    "ai_hit_rate": round(hits / max(directional, 1), 3),
                    "answers": {
                        k: sum(1 for r in rounds if r["answer"] == k)
                        for k in ("up", "down", "flat")
                    },
                    "kinds": {
                        k: sum(1 for r in rounds if r["kind"] == k)
                        for k in sorted({r["kind"] for r in rounds})
                    },
                }
            )

    OUT.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "version": 1,
        "note": "真实历史日线，标的与日期已脱敏；ret 为未来 3 根涨跌幅的 ATR 倍数，ai 为同规则规则模型的选择。",
        "horizon": HORIZON,
        "context": CONTEXT,
        "levels": levels,
    }
    OUT.write_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    REPORT.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")

    hit_rates = [r["ai_hit_rate"] for r in report]
    rs = [r["ai_r"] for r in report]
    flat = sum(r["answers"]["flat"] for r in report)
    total = sum(sum(r["answers"].values()) for r in report)
    print(f"关卡 {len(levels)}，总题 {total}，没走出方向的题占比 {flat / total:.1%}")
    print(f"AI 方向命中率 均值 {statistics.mean(hit_rates):.1%} 区间 {min(hit_rates):.1%}~{max(hit_rates):.1%}")
    print(f"AI 每关 R 合计 均值 {statistics.mean(rs):+.2f} 区间 {min(rs):+.2f}~{max(rs):+.2f}")
    print(f"写出 {OUT.relative_to(ROOT)} ({OUT.stat().st_size / 1024:.0f} KB)")


if __name__ == "__main__":
    build()
