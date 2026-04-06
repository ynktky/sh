#!/usr/bin/env bash
set -e

APP_DIR="/opt/mtf-bot"
SERVICE_NAME="mtf-bot"
PYTHON_BIN="python3"

echo "==== [1/8] 安装系统依赖 ===="
apt update
apt install -y python3 python3-venv python3-pip curl nano jq

echo "==== [2/8] 创建目录 ===="
mkdir -p ${APP_DIR}/logs
cd ${APP_DIR}

echo "==== [3/8] 创建 Python 虚拟环境 ===="
if [ ! -d "${APP_DIR}/venv" ]; then
  ${PYTHON_BIN} -m venv ${APP_DIR}/venv
fi

echo "==== [4/8] 安装 Python 依赖 ===="
${APP_DIR}/venv/bin/pip install --upgrade pip
${APP_DIR}/venv/bin/pip install ccxt pandas requests python-dotenv

echo "==== [5/8] 写入 bot.py ===="
cat > ${APP_DIR}/bot.py <<'PYEOF'
import ccxt
import pandas as pd
import requests
import time
import json
import os
import logging
import warnings
from datetime import datetime, timedelta
from logging.handlers import RotatingFileHandler
from dotenv import load_dotenv

load_dotenv()

# ================= 1. 基础配置 =================
SYMBOLS = [
    'BTC/USDC', 'ETH/USDC', 'SOL/USDC', 'BNB/USDC', 'XRP/USDC',
    'ADA/USDC', 'AVAX/USDC', 'LINK/USDC', 'DOGE/USDC', 'DOT/USDC'
]

TIMEFRAMES = ['15m', '1h', '4h']
MA_LENGTH = 99
SCAN_INTERVAL = int(os.getenv("SCAN_INTERVAL", "60"))
HEARTBEAT_EVERY_ROUNDS = int(os.getenv("HEARTBEAT_EVERY_ROUNDS", "30"))

HTF_MAP = {
    '15m': ['1h', '4h'],
    '1h': ['4h'],
    '4h': ['1d']
}

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
DATA_DIR = BASE_DIR
LOG_DIR = os.path.join(BASE_DIR, "logs")
os.makedirs(LOG_DIR, exist_ok=True)

MEMORY_FILE = os.path.join(DATA_DIR, "signal_memory.json")
POSITIONS_FILE = os.path.join(DATA_DIR, "positions.json")
ACCOUNT_FILE = os.path.join(DATA_DIR, "paper_account.json")
COOLDOWN_FILE = os.path.join(DATA_DIR, "cooldowns.json")
RISK_STATE_FILE = os.path.join(DATA_DIR, "risk_state.json")
LOG_FILE = os.path.join(LOG_DIR, "bot.log")

# ================= 2. API 配置 =================
GEMINI_API_KEY = os.getenv("GEMINI_API_KEY", "")
TELEGRAM_BOT_TOKEN = os.getenv("TELEGRAM_BOT_TOKEN", "")
TELEGRAM_CHAT_ID = os.getenv("TELEGRAM_CHAT_ID", "")
AI_API_URL = os.getenv("AI_API_URL", "https://ai.t8star.cn")

# ================= 3. 模拟交易配置 =================
INITIAL_CAPITAL = float(os.getenv("INITIAL_CAPITAL", "145"))
RISK_PER_TRADE = float(os.getenv("RISK_PER_TRADE", "0.10"))
DEFAULT_RR = float(os.getenv("DEFAULT_RR", "2.0"))
MAX_OPEN_POSITIONS = int(os.getenv("MAX_OPEN_POSITIONS", "10"))
TRADING_FEE_RATE = float(os.getenv("TRADING_FEE_RATE", "0.001"))

ONE_POSITION_PER_SYMBOL = os.getenv("ONE_POSITION_PER_SYMBOL", "true").lower() == "true"
ALLOW_REVERSE_ON_OPPOSITE_SIGNAL = os.getenv("ALLOW_REVERSE_ON_OPPOSITE_SIGNAL", "true").lower() == "true"
DAILY_REPORT_HOUR = int(os.getenv("DAILY_REPORT_HOUR", "9"))
DAILY_REPORT_MINUTE = int(os.getenv("DAILY_REPORT_MINUTE", "0"))

# V4 增强
ENABLE_TRAILING_STOP = os.getenv("ENABLE_TRAILING_STOP", "true").lower() == "true"
BREAKEVEN_AT_R = float(os.getenv("BREAKEVEN_AT_R", "1.0"))
TRAILING_AT_R = float(os.getenv("TRAILING_AT_R", "1.5"))
TRAILING_LOCK_R = float(os.getenv("TRAILING_LOCK_R", "0.5"))
STOPLOSS_COOLDOWN_MINUTES = int(os.getenv("STOPLOSS_COOLDOWN_MINUTES", "120"))

ENABLE_PARTIAL_TP = os.getenv("ENABLE_PARTIAL_TP", "true").lower() == "true"
PARTIAL_TP_AT_R = float(os.getenv("PARTIAL_TP_AT_R", "1.0"))
PARTIAL_TP_CLOSE_RATIO = float(os.getenv("PARTIAL_TP_CLOSE_RATIO", "0.5"))

MAX_DAILY_LOSS_PCT = float(os.getenv("MAX_DAILY_LOSS_PCT", "5.0"))
MAX_CONSECUTIVE_LOSSES = int(os.getenv("MAX_CONSECUTIVE_LOSSES", "3"))
PAUSE_HOURS_AFTER_RISK = int(os.getenv("PAUSE_HOURS_AFTER_RISK", "12"))

MAX_TRADES_PER_SYMBOL_PER_DAY = int(os.getenv("MAX_TRADES_PER_SYMBOL_PER_DAY", "3"))
BLACKLIST_SYMBOLS = [s.strip().upper().replace("-", "/") for s in os.getenv("BLACKLIST_SYMBOLS", "").split(",") if s.strip()]

# ================= 4. 日志配置 =================
logger = logging.getLogger("mtf_bot")
logger.setLevel(logging.INFO)
logger.handlers.clear()

formatter = logging.Formatter(
    '%(asctime)s | %(levelname)s | %(message)s',
    datefmt='%Y-%m-%d %H:%M:%S'
)

stream_handler = logging.StreamHandler()
stream_handler.setFormatter(formatter)

file_handler = RotatingFileHandler(
    LOG_FILE,
    maxBytes=10 * 1024 * 1024,
    backupCount=7,
    encoding='utf-8'
)
file_handler.setFormatter(formatter)

logger.addHandler(stream_handler)
logger.addHandler(file_handler)

warnings.filterwarnings('ignore')

# ================= 5. 交易所初始化 =================
exchange = ccxt.binance({
    'enableRateLimit': True,
    'options': {'defaultType': 'spot'}
})

# ================= 6. JSON 工具 =================
def load_json(file_path, default_value):
    if os.path.exists(file_path):
        try:
            if os.path.getsize(file_path) == 0:
                return default_value
            with open(file_path, 'r', encoding='utf-8') as f:
                return json.load(f)
        except Exception as e:
            logger.error(f"加载JSON失败 {file_path}: {e}", exc_info=True)
    return default_value

def save_json(file_path, data):
    try:
        tmp_file = file_path + ".tmp"
        with open(tmp_file, 'w', encoding='utf-8') as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
        os.replace(tmp_file, file_path)
    except Exception as e:
        logger.error(f"保存JSON失败 {file_path}: {e}", exc_info=True)

# ================= 7. 数据加载 =================
def load_memory():
    data = load_json(MEMORY_FILE, {})
    return data if isinstance(data, dict) else {}

def save_memory(data):
    save_json(MEMORY_FILE, data)

def load_positions():
    data = load_json(POSITIONS_FILE, {})
    return data if isinstance(data, dict) else {}

def save_positions(data):
    save_json(POSITIONS_FILE, data)

def load_cooldowns():
    data = load_json(COOLDOWN_FILE, {})
    return data if isinstance(data, dict) else {}

def save_cooldowns(data):
    save_json(COOLDOWN_FILE, data)

def default_risk_state():
    return {
        "trading_paused_until": "",
        "pause_reason": "",
        "daily_start_equity": INITIAL_CAPITAL,
        "daily_loss_pct": 0.0,
        "consecutive_losses_today": 0,
        "trades_per_symbol_today": {},
        "last_reset_date": ""
    }

def load_risk_state():
    data = load_json(RISK_STATE_FILE, default_risk_state())
    if not isinstance(data, dict):
        data = default_risk_state()
    defaults = default_risk_state()
    for k, v in defaults.items():
        if k not in data:
            data[k] = v
    return data

def save_risk_state(data):
    save_json(RISK_STATE_FILE, data)

def default_account():
    return {
        "initial_capital": INITIAL_CAPITAL,
        "balance": INITIAL_CAPITAL,
        "equity": INITIAL_CAPITAL,
        "realized_pnl": 0.0,
        "unrealized_pnl": 0.0,
        "frozen_margin": 0.0,
        "peak_equity": INITIAL_CAPITAL,
        "max_drawdown_pct": 0.0,

        "total_trades": 0,
        "win_trades": 0,
        "loss_trades": 0,
        "long_trades": 0,
        "short_trades": 0,

        "today_realized_pnl": 0.0,
        "last_report_date": "",
        "last_reset_date": "",

        "current_win_streak": 0,
        "current_loss_streak": 0,
        "max_win_streak": 0,
        "max_loss_streak": 0,

        "gross_profit": 0.0,
        "gross_loss": 0.0,
        "avg_win": 0.0,
        "avg_loss": 0.0,

        "symbol_stats": {},
        "symbol_win_loss": {},

        "updated_at": datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    }

def load_account():
    acc = load_json(ACCOUNT_FILE, default_account())
    if not isinstance(acc, dict):
        acc = default_account()
    defaults = default_account()
    for k, v in defaults.items():
        if k not in acc:
            acc[k] = v
    return acc

def save_account(account):
    account["updated_at"] = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    save_json(ACCOUNT_FILE, account)

def get_win_rate(account):
    t = account.get("total_trades", 0)
    w = account.get("win_trades", 0)
    return (w / t * 100) if t > 0 else 0.0

def get_profit_factor(account):
    gp = account.get("gross_profit", 0.0)
    gl = abs(account.get("gross_loss", 0.0))
    if gl == 0:
        return gp if gp > 0 else 0.0
    return gp / gl

# ================= 8. Telegram =================
def send_telegram_text(text, parse_mode=None):
    if not TELEGRAM_BOT_TOKEN or not TELEGRAM_CHAT_ID:
        logger.warning("Telegram 未配置，跳过发送。")
        return False
    url = f"https://api.telegram.org/bot{TELEGRAM_BOT_TOKEN}/sendMessage"
    payload = {"chat_id": TELEGRAM_CHAT_ID, "text": text}
    if parse_mode:
        payload["parse_mode"] = parse_mode
    try:
        resp = requests.post(url, json=payload, timeout=15)
        resp.raise_for_status()
        return resp.json().get("ok", False)
    except Exception as e:
        logger.error(f"Telegram 推送失败: {e}", exc_info=True)
        return False

def send_startup_message(valid_symbols, account, positions, risk_state):
    paused = is_trading_paused(risk_state)
    text = (
        f"✅ MTF V4 机器人已启动\n"
        f"时间: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}\n"
        f"交易对数量: {len(valid_symbols)}\n"
        f"周期: {', '.join(TIMEFRAMES)}\n"
        f"模拟本金: {account['balance']:.2f} USDC\n"
        f"现有持仓: {len(positions)}\n"
        f"移动止损: {'开启' if ENABLE_TRAILING_STOP else '关闭'}\n"
        f"分批止盈: {'开启' if ENABLE_PARTIAL_TP else '关闭'}\n"
        f"交易状态: {'暂停中' if paused else '正常'}"
    )
    send_telegram_text(text)

def send_heartbeat(round_count, symbol_count, account, positions, risk_state):
    pause_info = ""
    if is_trading_paused(risk_state):
        pause_info = f"\n⛔ 暂停至: {risk_state.get('trading_paused_until','')}\n原因: {risk_state.get('pause_reason','')}"
    text = (
        f"💓 心跳通知\n"
        f"时间: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}\n"
        f"轮次: {round_count}\n"
        f"监控交易对: {symbol_count}\n"
        f"余额: {account['balance']:.2f} USDC\n"
        f"冻结资金: {account['frozen_margin']:.2f} USDC\n"
        f"未实现盈亏: {account['unrealized_pnl']:.2f} USDC\n"
        f"净值: {account['equity']:.2f} USDC\n"
        f"已实现盈亏: {account['realized_pnl']:.2f} USDC\n"
        f"今日已实现盈亏: {account['today_realized_pnl']:.2f} USDC\n"
        f"今日亏损比: {risk_state.get('daily_loss_pct',0):.2f}%\n"
        f"总交易数: {account['total_trades']}\n"
        f"胜率: {get_win_rate(account):.1f}%\n"
        f"Profit Factor: {get_profit_factor(account):.2f}\n"
        f"最大回撤: {account['max_drawdown_pct']:.2f}%\n"
        f"最大连胜: {account['max_win_streak']} | 最大连亏: {account['max_loss_streak']}\n"
        f"持仓数: {len(positions)}"
        f"{pause_info}"
    )
    send_telegram_text(text)

def send_telegram_alert(symbol, timeframe, action, price, rsi, ai_advice):
    action_str = "🟢 做多 (LONG)" if action == 'LONG' else "🔴 做空 (SHORT)"
    text = (
        f"🚨 <b>MTF 共振预警</b>\n\n"
        f"📌 标的: <b>{symbol}</b> | 周期: <b>{timeframe}</b>\n"
        f"🎯 方向: <b>{action_str}</b>\n"
        f"💰 现价: <b>{price:.6f}</b>\n"
        f"📊 RSI: <b>{rsi:.1f}</b>\n"
        f"⏰ 时间: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}\n\n"
        f"🧠 <b>AI 建议</b>\n"
        f"<i>{ai_advice}</i>"
    )
    send_telegram_text(text, parse_mode="HTML")

def send_open_position_alert(pos, account):
    text = (
        f"📥 <b>模拟开仓</b>\n\n"
        f"📌 标的: <b>{pos['symbol']}</b> | 周期: <b>{pos['timeframe']}</b>\n"
        f"🎯 方向: <b>{pos['side']}</b>\n"
        f"💰 开仓价: <b>{pos['entry_price']:.6f}</b>\n"
        f"📦 仓位资金: <b>{pos['margin_usdc']:.2f} USDC</b>\n"
        f"🔢 数量: <b>{pos['quantity']:.6f}</b>\n"
        f"🛑 止损: <b>{pos['stop_loss']:.6f}</b>\n"
        f"🎯 止盈: <b>{pos['take_profit']:.6f}</b>\n"
        f"R值: <b>{pos['risk_per_unit']:.6f}</b>\n"
        f"💼 余额: <b>{account['balance']:.2f} USDC</b>"
    )
    send_telegram_text(text, parse_mode="HTML")

def send_close_position_alert(pos, exit_price, pnl_usdc, pnl_pct, reason, account):
    emoji = "✅" if pnl_usdc >= 0 else "❌"
    text = (
        f"{emoji} <b>模拟平仓</b>\n\n"
        f"📌 标的: <b>{pos['symbol']}</b> | 周期: <b>{pos['timeframe']}</b>\n"
        f"🎯 方向: <b>{pos['side']}</b>\n"
        f"💰 开仓价: <b>{pos['entry_price']:.6f}</b>\n"
        f"💵 平仓价: <b>{exit_price:.6f}</b>\n"
        f"📊 盈亏: <b>{pnl_usdc:.2f} USDC</b> ({pnl_pct:.2f}%)\n"
        f"📍 原因: <b>{reason}</b>\n"
        f"💼 余额: <b>{account['balance']:.2f} USDC</b>\n"
        f"💎 净值: <b>{account['equity']:.2f} USDC</b>\n"
        f"🏆 胜率: <b>{get_win_rate(account):.1f}%</b>\n"
        f"📈 PF: <b>{get_profit_factor(account):.2f}</b>\n"
        f"📉 最大回撤: <b>{account['max_drawdown_pct']:.2f}%</b>"
    )
    send_telegram_text(text, parse_mode="HTML")

def send_partial_tp_alert(symbol, timeframe, side, close_qty, close_price, pnl, remain_qty):
    text = (
        f"💰 <b>分批止盈</b>\n\n"
        f"📌 标的: <b>{symbol}</b> | 周期: <b>{timeframe}</b>\n"
        f"🎯 方向: <b>{side}</b>\n"
        f"平仓数量: <b>{close_qty:.6f}</b>\n"
        f"平仓价格: <b>{close_price:.6f}</b>\n"
        f"实现盈亏: <b>{pnl:.2f} USDC</b>\n"
        f"剩余数量: <b>{remain_qty:.6f}</b>\n"
        f"⏰ 时间: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}"
    )
    send_telegram_text(text, parse_mode="HTML")

def send_trailing_alert(symbol, timeframe, side, old_sl, new_sl, reason):
    text = (
        f"🛡️ <b>移动止损更新</b>\n\n"
        f"📌 标的: <b>{symbol}</b> | 周期: <b>{timeframe}</b>\n"
        f"🎯 方向: <b>{side}</b>\n"
        f"旧止损: <b>{old_sl:.6f}</b>\n"
        f"新止损: <b>{new_sl:.6f}</b>\n"
        f"原因: <b>{reason}</b>\n"
        f"⏰ 时间: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}"
    )
    send_telegram_text(text, parse_mode="HTML")

def send_risk_pause_alert(reason, until_dt):
    text = (
        f"⛔ <b>交易已暂停</b>\n\n"
        f"原因: <b>{reason}</b>\n"
        f"恢复时间: <b>{until_dt.strftime('%Y-%m-%d %H:%M:%S')}</b>\n"
        f"⏰ 当前: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}"
    )
    send_telegram_text(text, parse_mode="HTML")

def send_daily_report(account, positions, risk_state):
    lines = []
    lines.append("📆 每日战报 V4")
    lines.append(f"时间: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}")
    lines.append(f"余额: {account['balance']:.2f} USDC")
    lines.append(f"冻结资金: {account['frozen_margin']:.2f} USDC")
    lines.append(f"未实现盈亏: {account['unrealized_pnl']:.2f} USDC")
    lines.append(f"已实现盈亏: {account['realized_pnl']:.2f} USDC")
    lines.append(f"今日已实现盈亏: {account['today_realized_pnl']:.2f} USDC")
    lines.append(f"净值: {account['equity']:.2f} USDC")
    lines.append(f"今日亏损比: {risk_state.get('daily_loss_pct',0):.2f}%")
    lines.append(f"总交易数: {account['total_trades']}")
    lines.append(f"胜率: {get_win_rate(account):.1f}%")
    lines.append(f"Profit Factor: {get_profit_factor(account):.2f}")
    lines.append(f"最大回撤: {account['max_drawdown_pct']:.2f}%")
    lines.append(f"最大连胜: {account['max_win_streak']} | 最大连亏: {account['max_loss_streak']}")
    lines.append(f"平均盈利: {account['avg_win']:.2f} | 平均亏损: {account['avg_loss']:.2f}")
    lines.append(f"多单数: {account['long_trades']} | 空单数: {account['short_trades']}")
    lines.append(f"当前持仓: {len(positions)}")

    if is_trading_paused(risk_state):
        lines.append(f"交易状态: 暂停中 -> {risk_state.get('trading_paused_until','')}")
        lines.append(f"暂停原因: {risk_state.get('pause_reason','')}")

    if positions:
        lines.append("")
        lines.append("📌 持仓明细:")
        for _, pos in positions.items():
            lines.append(
                f"{pos['symbol']} {pos['timeframe']} {pos['side']} | "
                f"开:{pos['entry_price']:.4f} 现:{pos.get('mark_price', pos['entry_price']):.4f} | "
                f"SL:{pos['stop_loss']:.4f} TP:{pos['take_profit']:.4f} | "
                f"浮盈:{pos.get('unrealized_pnl', 0.0):.2f}"
            )

    sym_stats = account.get("symbol_stats", {})
    if sym_stats:
        lines.append("")
        lines.append("📊 币种累计收益:")
        top_items = sorted(sym_stats.items(), key=lambda x: x[1], reverse=True)
        for sym, pnl in top_items[:10]:
            wl = account.get("symbol_win_loss", {}).get(sym, {"win":0,"loss":0})
            lines.append(f"{sym}: {pnl:.2f} USDC | W:{wl.get('win',0)} L:{wl.get('loss',0)}")

    send_telegram_text("\n".join(lines))

# ================= 9. AI =================
def get_ai_analysis(symbol, timeframe, action, price, rsi):
    if not GEMINI_API_KEY:
        return "未配置AI接口。建议轻仓，止损严格，盈亏比至少1:2。"
    prompt = f"""
你是一名资深量化交易员。
交易标的：{symbol} ({timeframe})，当前价格：{price}
信号：{action}，RSI：{rsi:.1f}
请用100字以内给出简洁建议，含止损思路和盈亏比参考。
""".strip()
    headers = {
        "Authorization": f"Bearer {GEMINI_API_KEY}",
        "Content-Type": "application/json"
    }
    payload = {
        "model": "gemini-3.1-pro-preview",
        "prompt": prompt,
        "max_tokens": 300
    }
    try:
        resp = requests.post(AI_API_URL, headers=headers, json=payload, timeout=20)
        resp.raise_for_status()
        data = resp.json()
        if data.get("success") and "result" in data:
            return str(data["result"]).strip()
        return "AI建议暂不可用，建议按MA99与ATR做风控。"
    except Exception as e:
        logger.error(f"调用AI接口失败: {e}", exc_info=True)
        return "AI建议暂不可用，建议按MA99与ATR做风控。"

# ================= 10. 市场 =================
def normalize_symbol(sym):
    return sym.upper().replace("-", "/").strip()

def validate_symbols():
    valid_symbols = []
    try:
        markets = exchange.load_markets()
        logger.info(f"市场加载成功，共 {len(markets)} 个交易对。")
        for s in SYMBOLS:
            s_norm = normalize_symbol(s)
            if s_norm in BLACKLIST_SYMBOLS:
                logger.info(f"黑名单跳过: {s_norm}")
                continue
            if s in markets:
                valid_symbols.append(s)
            else:
                logger.warning(f"交易对不存在，跳过: {s}")
    except Exception as e:
        logger.error(f"加载市场失败: {e}", exc_info=True)
    return valid_symbols

# ================= 11. 指标 =================
def calculate_indicators(df):
    df = df.copy()
    df['MA25'] = df['close'].rolling(window=25).mean()
    df['MA99'] = df['close'].rolling(window=MA_LENGTH).mean()

    high_low = df['high'] - df['low']
    high_close = (df['high'] - df['close'].shift()).abs()
    low_close = (df['low'] - df['close'].shift()).abs()
    tr = pd.concat([high_low, high_close, low_close], axis=1).max(axis=1)
    df['ATR'] = tr.rolling(14).mean()

    delta = df['close'].diff()
    gain = delta.where(delta > 0, 0.0).ewm(alpha=1/14, adjust=False).mean()
    loss = (-delta.where(delta < 0, 0.0)).ewm(alpha=1/14, adjust=False).mean()
    rs = gain / loss.replace(0, 1e-10)
    df['RSI'] = 100 - (100 / (1 + rs))
    return df

# ================= 12. 大周期过滤 =================
def verify_htf_alignment(symbol, timeframe, action):
    htfs = HTF_MAP.get(timeframe, [])
    if not htfs:
        return True
    for htf in htfs:
        try:
            bars = exchange.fetch_ohlcv(symbol, timeframe=htf, limit=120)
            if not bars or len(bars) < 100:
                return False
            df = pd.DataFrame(bars, columns=['timestamp', 'open', 'high', 'low', 'close', 'volume'])
            df = df.iloc[:-1].copy()
            df = calculate_indicators(df)
            current = df.iloc[-1]
            if pd.isna(current['MA99']):
                return False
            close_ = current['close']
            ma99 = current['MA99']
            if action == "LONG" and close_ < ma99:
                return False
            if action == "SHORT" and close_ > ma99:
                return False
        except Exception as e:
            logger.error(f"HTF 获取异常: {symbol} {htf} | {e}", exc_info=True)
            return False
    return True

# ================= 13. 策略 =================
def check_ma99_strategy(symbol, timeframe):
    try:
        bars = exchange.fetch_ohlcv(symbol, timeframe=timeframe, limit=200)
        if not bars or len(bars) < 150:
            return None, None, None
        df = pd.DataFrame(bars, columns=['timestamp', 'open', 'high', 'low', 'close', 'volume'])
        df = df.iloc[:-1].copy()
        df = calculate_indicators(df)
        if len(df) < 100:
            return None, None, None
        current = df.iloc[-1]

        if pd.isna(current['MA25']) or pd.isna(current['MA99']) or pd.isna(current['ATR']) or pd.isna(current['RSI']):
            return None, current, None

        is_bull = current['MA25'] > current['MA99']
        long_pullback = current['low'] <= current['MA99'] + (0.5 * current['ATR']) and current['close'] > current['MA99']
        long_rsi_ok = 40 < current['RSI'] < 65

        is_bear = current['MA25'] < current['MA99']
        short_pullback = current['high'] >= current['MA99'] - (0.5 * current['ATR']) and current['close'] < current['MA99']
        short_rsi_ok = 35 < current['RSI'] < 60

        logger.info(
            f"{symbol} {timeframe} | close={current['close']:.4f}, MA25={current['MA25']:.4f}, "
            f"MA99={current['MA99']:.4f}, ATR={current['ATR']:.4f}, RSI={current['RSI']:.2f}"
        )

        if is_bull and long_pullback and long_rsi_ok:
            return "LONG", current, current['RSI']
        if is_bear and short_pullback and short_rsi_ok:
            return "SHORT", current, current['RSI']
        return None, current, None
    except Exception as e:
        logger.error(f"策略计算异常: {symbol} {timeframe} | {e}", exc_info=True)
        return None, None, None

# ================= 14. 风控 =================
def reset_daily_states_if_needed(account, risk_state):
    today = datetime.now().strftime("%Y-%m-%d")
    if account.get("last_reset_date") != today:
        account["today_realized_pnl"] = 0.0
        account["last_reset_date"] = today
        save_account(account)

    if risk_state.get("last_reset_date") != today:
        risk_state["daily_start_equity"] = account.get("equity", account.get("balance", INITIAL_CAPITAL))
        risk_state["daily_loss_pct"] = 0.0
        risk_state["consecutive_losses_today"] = 0
        risk_state["trades_per_symbol_today"] = {}
        risk_state["last_reset_date"] = today
        save_risk_state(risk_state)

def refresh_risk_metrics(account, risk_state):
    start_eq = risk_state.get("daily_start_equity", INITIAL_CAPITAL)
    current_eq = account.get("equity", account.get("balance", INITIAL_CAPITAL))
    if start_eq > 0:
        loss_pct = max(0.0, (start_eq - current_eq) / start_eq * 100)
    else:
        loss_pct = 0.0
    risk_state["daily_loss_pct"] = loss_pct
    save_risk_state(risk_state)

def is_trading_paused(risk_state):
    paused_until = risk_state.get("trading_paused_until", "")
    if not paused_until:
        return False
    try:
        dt = datetime.strptime(paused_until, "%Y-%m-%d %H:%M:%S")
        return datetime.now() < dt
    except:
        return False

def pause_trading(risk_state, reason):
    until_dt = datetime.now() + timedelta(hours=PAUSE_HOURS_AFTER_RISK)
    risk_state["trading_paused_until"] = until_dt.strftime("%Y-%m-%d %H:%M:%S")
    risk_state["pause_reason"] = reason
    save_risk_state(risk_state)
    send_risk_pause_alert(reason, until_dt)

def maybe_trigger_risk_pause(account, risk_state):
    refresh_risk_metrics(account, risk_state)
    if risk_state.get("daily_loss_pct", 0.0) >= MAX_DAILY_LOSS_PCT and not is_trading_paused(risk_state):
        pause_trading(risk_state, f"触发日亏损熔断 {risk_state['daily_loss_pct']:.2f}% >= {MAX_DAILY_LOSS_PCT:.2f}%")
        return True
    if risk_state.get("consecutive_losses_today", 0) >= MAX_CONSECUTIVE_LOSSES and not is_trading_paused(risk_state):
        pause_trading(risk_state, f"触发连续亏损熔断 {risk_state['consecutive_losses_today']} >= {MAX_CONSECUTIVE_LOSSES}")
        return True
    return False

def can_trade_symbol_today(risk_state, symbol):
    count = risk_state.get("trades_per_symbol_today", {}).get(symbol, 0)
    if count >= MAX_TRADES_PER_SYMBOL_PER_DAY:
        return False, f"{symbol} 当日交易次数达到上限 {count}/{MAX_TRADES_PER_SYMBOL_PER_DAY}"
    return True, ""

def record_symbol_trade_today(risk_state, symbol):
    d = risk_state.get("trades_per_symbol_today", {})
    d[symbol] = d.get(symbol, 0) + 1
    risk_state["trades_per_symbol_today"] = d
    save_risk_state(risk_state)

# ================= 15. 交易辅助 =================
def build_position_key(symbol, timeframe):
    return f"{symbol}_{timeframe}"

def get_symbol_positions(positions, symbol):
    return {k: v for k, v in positions.items() if v.get("symbol") == symbol}

def has_open_position_on_symbol(positions, symbol):
    return len(get_symbol_positions(positions, symbol)) > 0

def get_any_position_by_symbol(positions, symbol):
    matches = get_symbol_positions(positions, symbol)
    for k, v in matches.items():
        return k, v
    return None, None

def can_open_new_position(positions, symbol, cooldowns, risk_state):
    if is_trading_paused(risk_state):
        return False, f"交易暂停中至 {risk_state.get('trading_paused_until','')}"
    if len(positions) >= MAX_OPEN_POSITIONS:
        return False, "达到最大持仓数"
    if ONE_POSITION_PER_SYMBOL and has_open_position_on_symbol(positions, symbol):
        return False, "该币种已有持仓"
    cooldown_until = cooldowns.get(symbol)
    if cooldown_until:
        try:
            expire_dt = datetime.strptime(cooldown_until, "%Y-%m-%d %H:%M:%S")
            if datetime.now() < expire_dt:
                return False, f"冷却中至 {cooldown_until}"
        except:
            pass
    can_trade, reason = can_trade_symbol_today(risk_state, symbol)
    if not can_trade:
        return False, reason
    return True, ""

def calc_sl_tp(side, entry_price, ma99, atr):
    if side == "LONG":
        stop_loss = min(ma99, entry_price - atr)
        risk = max(entry_price - stop_loss, entry_price * 0.003)
        take_profit = entry_price + risk * DEFAULT_RR
    else:
        stop_loss = max(ma99, entry_price + atr)
        risk = max(stop_loss - entry_price, entry_price * 0.003)
        take_profit = entry_price - risk * DEFAULT_RR
    return float(stop_loss), float(take_profit), float(risk)

def get_mark_price(symbol):
    ticker = exchange.fetch_ticker(symbol)
    return float(ticker['last'])

def calc_position_unrealized_pnl(pos, mark_price):
    side = pos['side']
    entry = pos['entry_price']
    qty = pos['quantity']
    if side == "LONG":
        gross_pnl = (mark_price - entry) * qty
    else:
        gross_pnl = (entry - mark_price) * qty
    estimated_fee = (qty * mark_price) * TRADING_FEE_RATE
    net_pnl = gross_pnl - estimated_fee
    margin_ref = max(pos.get('margin_usdc', 0.0), 1e-9)
    pnl_pct = (net_pnl / margin_ref) * 100
    return net_pnl, pnl_pct

def refresh_account_equity(account, positions, valid_symbols):
    frozen = 0.0
    total_unrealized = 0.0
    for key, pos in list(positions.items()):
        try:
            symbol = pos['symbol']
            if symbol not in valid_symbols:
                continue
            mark_price = get_mark_price(symbol)
            upnl, upnl_pct = calc_position_unrealized_pnl(pos, mark_price)
            pos['mark_price'] = mark_price
            pos['unrealized_pnl'] = upnl
            pos['unrealized_pnl_pct'] = upnl_pct
            frozen += pos.get('margin_usdc', 0.0)
            total_unrealized += upnl
        except Exception as e:
            logger.error(f"刷新浮盈亏失败: {key} | {e}", exc_info=True)

    account['frozen_margin'] = frozen
    account['unrealized_pnl'] = total_unrealized
    account['equity'] = account['balance'] + frozen + total_unrealized

    if account['equity'] > account['peak_equity']:
        account['peak_equity'] = account['equity']

    if account['peak_equity'] > 0:
        dd = (account['peak_equity'] - account['equity']) / account['peak_equity'] * 100
        if dd > account['max_drawdown_pct']:
            account['max_drawdown_pct'] = dd

    save_positions(positions)
    save_account(account)

def open_paper_position(account, positions, cooldowns, risk_state, symbol, timeframe, side, bar):
    can_open, reason = can_open_new_position(positions, symbol, cooldowns, risk_state)
    if not can_open:
        logger.info(f"跳过开仓 {symbol} {timeframe}: {reason}")
        return False

    entry_price = float(bar['close'])
    ma99 = float(bar['MA99'])
    atr = float(bar['ATR'])
    margin_usdc = account['balance'] * RISK_PER_TRADE

    if margin_usdc < 5:
        logger.info("余额过低，跳过开仓。")
        return False

    quantity = margin_usdc / entry_price
    stop_loss, take_profit, risk_per_unit = calc_sl_tp(side, entry_price, ma99, atr)
    fee = margin_usdc * TRADING_FEE_RATE

    account['balance'] -= (margin_usdc + fee)

    pos = {
        "symbol": symbol,
        "timeframe": timeframe,
        "side": side,
        "entry_price": entry_price,
        "quantity": quantity,
        "initial_quantity": quantity,
        "margin_usdc": margin_usdc,
        "stop_loss": stop_loss,
        "take_profit": take_profit,
        "initial_stop_loss": stop_loss,
        "risk_per_unit": risk_per_unit,
        "open_fee": fee,
        "mark_price": entry_price,
        "unrealized_pnl": -fee,
        "unrealized_pnl_pct": (-fee / margin_usdc * 100) if margin_usdc > 0 else 0,
        "breakeven_done": False,
        "trailing_done": False,
        "partial_tp_done": False,
        "realized_partial_pnl": 0.0,
        "opened_at": datetime.now().strftime('%Y-%m-%d %H:%M:%S'),
        "timestamp": int(bar['timestamp'])
    }

    key = build_position_key(symbol, timeframe)
    positions[key] = pos

    if side == "LONG":
        account['long_trades'] += 1
    else:
        account['short_trades'] += 1

    record_symbol_trade_today(risk_state, symbol)

    save_positions(positions)
    save_account(account)
    send_open_position_alert(pos, account)
    logger.info(f"模拟开仓成功: {key} | {side} | entry={entry_price}")
    return True

def update_account_trade_stats(account, risk_state, symbol, net_pnl):
    account['total_trades'] += 1
    account['realized_pnl'] += net_pnl
    account['today_realized_pnl'] += net_pnl

    sym_stats = account.get("symbol_stats", {})
    sym_stats[symbol] = sym_stats.get(symbol, 0.0) + net_pnl
    account["symbol_stats"] = sym_stats

    sym_wl = account.get("symbol_win_loss", {})
    if symbol not in sym_wl:
        sym_wl[symbol] = {"win": 0, "loss": 0}

    if net_pnl >= 0:
        account['win_trades'] += 1
        account['gross_profit'] += net_pnl
        account['current_win_streak'] += 1
        account['current_loss_streak'] = 0
        sym_wl[symbol]["win"] += 1
        if account['current_win_streak'] > account['max_win_streak']:
            account['max_win_streak'] = account['current_win_streak']
        risk_state["consecutive_losses_today"] = 0
    else:
        account['loss_trades'] += 1
        account['gross_loss'] += net_pnl
        account['current_loss_streak'] += 1
        account['current_win_streak'] = 0
        sym_wl[symbol]["loss"] += 1
        if account['current_loss_streak'] > account['max_loss_streak']:
            account['max_loss_streak'] = account['current_loss_streak']
        risk_state["consecutive_losses_today"] = risk_state.get("consecutive_losses_today", 0) + 1

    account["symbol_win_loss"] = sym_wl

    if account['win_trades'] > 0:
        account['avg_win'] = account['gross_profit'] / account['win_trades']
    if account['loss_trades'] > 0:
        account['avg_loss'] = abs(account['gross_loss']) / account['loss_trades']

    save_risk_state(risk_state)

def close_paper_position(account, positions, cooldowns, risk_state, key, exit_price, reason):
    if key not in positions:
        return False
    pos = positions[key]
    side = pos['side']
    entry = pos['entry_price']
    qty = pos['quantity']
    notional_exit = qty * exit_price
    close_fee = notional_exit * TRADING_FEE_RATE

    if side == "LONG":
        gross_pnl = (exit_price - entry) * qty
    else:
        gross_pnl = (entry - exit_price) * qty

    total_fee = pos.get("open_fee", 0) + close_fee
    net_pnl = gross_pnl - total_fee + pos.get("realized_partial_pnl", 0.0)
    pnl_pct = (net_pnl / pos['margin_usdc']) * 100 if pos['margin_usdc'] > 0 else 0

    account['balance'] += pos['margin_usdc'] + net_pnl
    update_account_trade_stats(account, risk_state, pos['symbol'], net_pnl)

    if "止损" in reason:
        cooldown_until = datetime.now() + timedelta(minutes=STOPLOSS_COOLDOWN_MINUTES)
        cooldowns[pos['symbol']] = cooldown_until.strftime("%Y-%m-%d %H:%M:%S")
        save_cooldowns(cooldowns)

    del positions[key]
    save_positions(positions)
    save_account(account)
    send_close_position_alert(pos, exit_price, net_pnl, pnl_pct, reason, account)
    logger.info(f"模拟平仓: {key} | reason={reason} | pnl={net_pnl:.4f}")
    return True

def execute_partial_tp(account, positions, key, tp_price):
    pos = positions.get(key)
    if not pos or pos.get("partial_tp_done"):
        return False

    close_ratio = PARTIAL_TP_CLOSE_RATIO
    close_qty = pos['quantity'] * close_ratio
    remain_qty = pos['quantity'] - close_qty
    if close_qty <= 0 or remain_qty <= 0:
        return False

    side = pos['side']
    entry = pos['entry_price']
    margin_release = pos['margin_usdc'] * close_ratio
    close_fee = (close_qty * tp_price) * TRADING_FEE_RATE

    if side == "LONG":
        gross_pnl = (tp_price - entry) * close_qty
    else:
        gross_pnl = (entry - tp_price) * close_qty

    allocated_open_fee = pos.get("open_fee", 0.0) * close_ratio
    partial_net_pnl = gross_pnl - allocated_open_fee - close_fee

    pos['quantity'] = remain_qty
    pos['margin_usdc'] = pos['margin_usdc'] - margin_release
    pos['open_fee'] = pos.get("open_fee", 0.0) - allocated_open_fee
    pos['realized_partial_pnl'] = pos.get("realized_partial_pnl", 0.0) + partial_net_pnl
    pos['partial_tp_done'] = True

    account['balance'] += margin_release + partial_net_pnl

    save_positions(positions)
    save_account(account)
    send_partial_tp_alert(pos['symbol'], pos['timeframe'], side, close_qty, tp_price, partial_net_pnl, remain_qty)
    logger.info(f"分批止盈完成: {key} | close_qty={close_qty:.6f} | pnl={partial_net_pnl:.4f}")
    return True

def apply_trailing_stop(positions):
    if not ENABLE_TRAILING_STOP:
        return
    changed = False
    for key, pos in positions.items():
        try:
            mark = pos.get("mark_price", pos['entry_price'])
            side = pos['side']
            entry = pos['entry_price']
            r = pos['risk_per_unit']
            old_sl = pos['stop_loss']

            if r <= 0:
                continue

            if side == "LONG":
                profit_r = (mark - entry) / r
                if (not pos.get("breakeven_done")) and profit_r >= BREAKEVEN_AT_R:
                    new_sl = max(old_sl, entry)
                    if new_sl > old_sl:
                        pos['stop_loss'] = new_sl
                        pos['breakeven_done'] = True
                        send_trailing_alert(pos['symbol'], pos['timeframe'], side, old_sl, new_sl, "达到保本阈值")
                        changed = True
                        old_sl = new_sl

                if (not pos.get("trailing_done")) and profit_r >= TRAILING_AT_R:
                    lock_sl = entry + r * TRAILING_LOCK_R
                    new_sl = max(pos['stop_loss'], lock_sl)
                    if new_sl > pos['stop_loss']:
                        prev = pos['stop_loss']
                        pos['stop_loss'] = new_sl
                        pos['trailing_done'] = True
                        send_trailing_alert(pos['symbol'], pos['timeframe'], side, prev, new_sl, "达到移动止损阈值")
                        changed = True

            else:
                profit_r = (entry - mark) / r
                if (not pos.get("breakeven_done")) and profit_r >= BREAKEVEN_AT_R:
                    new_sl = min(old_sl, entry)
                    if new_sl < old_sl:
                        pos['stop_loss'] = new_sl
                        pos['breakeven_done'] = True
                        send_trailing_alert(pos['symbol'], pos['timeframe'], side, old_sl, new_sl, "达到保本阈值")
                        changed = True
                        old_sl = new_sl

                if (not pos.get("trailing_done")) and profit_r >= TRAILING_AT_R:
                    lock_sl = entry - r * TRAILING_LOCK_R
                    new_sl = min(pos['stop_loss'], lock_sl)
                    if new_sl < pos['stop_loss']:
                        prev = pos['stop_loss']
                        pos['stop_loss'] = new_sl
                        pos['trailing_done'] = True
                        send_trailing_alert(pos['symbol'], pos['timeframe'], side, prev, new_sl, "达到移动止损阈值")
                        changed = True

        except Exception as e:
            logger.error(f"移动止损处理失败 {key}: {e}", exc_info=True)

    if changed:
        save_positions(positions)

def check_positions_exit(account, positions, cooldowns, risk_state, valid_symbols):
    if not positions:
        return
    for key in list(positions.keys()):
        pos = positions.get(key)
        if not pos:
            continue

        symbol = pos["symbol"]
        timeframe = pos["timeframe"]
        side = pos["side"]

        if symbol not in valid_symbols:
            continue

        try:
            bars = exchange.fetch_ohlcv(symbol, timeframe=timeframe, limit=3)
            if not bars or len(bars) < 2:
                continue
            current_bar = bars[-2]
            _, _, high, low, close, _ = current_bar

            stop_loss = pos["stop_loss"]
            take_profit = pos["take_profit"]
            entry = pos["entry_price"]
            r = pos["risk_per_unit"]

            # 分批止盈检查
            if ENABLE_PARTIAL_TP and not pos.get("partial_tp_done", False) and r > 0:
                if side == "LONG":
                    partial_tp_price = entry + r * PARTIAL_TP_AT_R
                    if high >= partial_tp_price:
                        execute_partial_tp(account, positions, key, partial_tp_price)
                        pos = positions.get(key)
                        if pos:
                            pos["stop_loss"] = max(pos["stop_loss"], entry)
                            save_positions(positions)
                else:
                    partial_tp_price = entry - r * PARTIAL_TP_AT_R
                    if low <= partial_tp_price:
                        execute_partial_tp(account, positions, key, partial_tp_price)
                        pos = positions.get(key)
                        if pos:
                            pos["stop_loss"] = min(pos["stop_loss"], entry)
                            save_positions(positions)

            pos = positions.get(key)
            if not pos:
                continue

            stop_loss = pos["stop_loss"]
            take_profit = pos["take_profit"]

            if side == "LONG":
                if low <= stop_loss:
                    close_paper_position(account, positions, cooldowns, risk_state, key, stop_loss, "止损")
                    continue
                if high >= take_profit:
                    close_paper_position(account, positions, cooldowns, risk_state, key, take_profit, "止盈")
                    continue
            else:
                if high >= stop_loss:
                    close_paper_position(account, positions, cooldowns, risk_state, key, stop_loss, "止损")
                    continue
                if low <= take_profit:
                    close_paper_position(account, positions, cooldowns, risk_state, key, take_profit, "止盈")
                    continue

        except Exception as e:
            logger.error(f"检查持仓退出失败: {key} | {e}", exc_info=True)

def handle_opposite_signal(account, positions, cooldowns, risk_state, symbol, new_signal):
    key, pos = get_any_position_by_symbol(positions, symbol)
    if not key or not pos:
        return False, False
    old_side = pos['side']
    if old_side == new_signal:
        return True, False
    if not ALLOW_REVERSE_ON_OPPOSITE_SIGNAL:
        return True, False
    try:
        exit_price = get_mark_price(symbol)
        close_paper_position(account, positions, cooldowns, risk_state, key, exit_price, f"反向信号平仓({new_signal})")
        return True, True
    except Exception as e:
        logger.error(f"反向平仓失败: {symbol} | {e}", exc_info=True)
        return True, False

# ================= 16. 每日任务 =================
def maybe_send_daily_report(account, positions, risk_state):
    now = datetime.now()
    today = now.strftime("%Y-%m-%d")
    report_time_reached = (now.hour > DAILY_REPORT_HOUR) or (
        now.hour == DAILY_REPORT_HOUR and now.minute >= DAILY_REPORT_MINUTE
    )
    if report_time_reached and account.get("last_report_date") != today:
        send_daily_report(account, positions, risk_state)
        account["last_report_date"] = today
        save_account(account)
        logger.info("每日战报已发送。")

# ================= 17. 主程序 =================
def main():
    logger.info("🚀 MTF VPS 守护版 V4 启动中...")

    signal_memory = load_memory()
    account = load_account()
    positions = load_positions()
    cooldowns = load_cooldowns()
    risk_state = load_risk_state()

    logger.info(f"已加载信号记忆: {len(signal_memory)} 条")
    logger.info(f"已加载持仓: {len(positions)} 条")
    logger.info(f"已加载冷却记录: {len(cooldowns)} 条")
    logger.info(f"模拟账户余额: {account['balance']:.2f} USDC")

    valid_symbols = validate_symbols()
    if not valid_symbols:
        logger.error("没有可用交易对，程序退出。")
        return

    refresh_account_equity(account, positions, valid_symbols)
    reset_daily_states_if_needed(account, risk_state)
    refresh_risk_metrics(account, risk_state)
    send_startup_message(valid_symbols, account, positions, risk_state)

    round_count = 0

    while True:
        try:
            round_count += 1
            logger.info(f"================ 第 {round_count} 轮扫描开始 ================")

            signal_memory = load_memory()
            account = load_account()
            positions = load_positions()
            cooldowns = load_cooldowns()
            risk_state = load_risk_state()

            reset_daily_states_if_needed(account, risk_state)

            refresh_account_equity(account, positions, valid_symbols)
            refresh_risk_metrics(account, risk_state)
            apply_trailing_stop(positions)
            check_positions_exit(account, positions, cooldowns, risk_state, valid_symbols)

            account = load_account()
            positions = load_positions()
            risk_state = load_risk_state()
            refresh_account_equity(account, positions, valid_symbols)
            refresh_risk_metrics(account, risk_state)
            maybe_trigger_risk_pause(account, risk_state)

            found_signals = 0

            for symbol in valid_symbols:
                for tf in TIMEFRAMES:
                    signal, last_bar, rsi = check_ma99_strategy(symbol, tf)
                    if not signal or last_bar is None:
                        continue

                    if not verify_htf_alignment(symbol, tf, signal):
                        continue

                    memory_key = f"{symbol}_{tf}_{signal}"
                    current_bar_time = int(last_bar['timestamp'])

                    if signal_memory.get(memory_key) == current_bar_time:
                        continue

                    signal_memory[memory_key] = current_bar_time
                    save_memory(signal_memory)

                    found_signals += 1
                    logger.info(f"🎯 信号确认: {symbol} ({tf}) -> {signal}")

                    ai_advice = get_ai_analysis(symbol, tf, signal, last_bar['close'], rsi)
                    send_telegram_alert(symbol, tf, signal, last_bar['close'], rsi, ai_advice)

                    account = load_account()
                    positions = load_positions()
                    cooldowns = load_cooldowns()
                    risk_state = load_risk_state()

                    if is_trading_paused(risk_state):
                        logger.info("当前处于风险暂停状态，跳过开仓。")
                        time.sleep(1)
                        continue

                    handle_opposite_signal(account, positions, cooldowns, risk_state, symbol, signal)

                    account = load_account()
                    positions = load_positions()
                    cooldowns = load_cooldowns()
                    risk_state = load_risk_state()

                    if ONE_POSITION_PER_SYMBOL and has_open_position_on_symbol(positions, symbol):
                        logger.info(f"{symbol} 已有持仓，跳过重复开仓。")
                        time.sleep(1)
                        continue

                    open_paper_position(account, positions, cooldowns, risk_state, symbol, tf, signal, last_bar)
                    time.sleep(1)

            account = load_account()
            positions = load_positions()
            risk_state = load_risk_state()
            refresh_account_equity(account, positions, valid_symbols)
            refresh_risk_metrics(account, risk_state)
            maybe_trigger_risk_pause(account, risk_state)
            maybe_send_daily_report(account, positions, risk_state)

            logger.info(f"================ 第 {round_count} 轮扫描结束 | 本轮信号数: {found_signals} ================")

            if round_count % HEARTBEAT_EVERY_ROUNDS == 0:
                send_heartbeat(round_count, len(valid_symbols), account, positions, risk_state)

            time.sleep(SCAN_INTERVAL)

        except KeyboardInterrupt:
            logger.info("检测到手动停止，程序退出。")
            break
        except Exception as e:
            logger.error(f"主循环异常: {e}", exc_info=True)
            time.sleep(SCAN_INTERVAL)

if __name__ == "__main__":
    main()
PYEOF

echo "==== [6/8] 创建 .env 模板（如不存在） ===="
if [ ! -f "${APP_DIR}/.env" ]; then
cat > ${APP_DIR}/.env <<'ENVEOF'
GEMINI_API_KEY=
TELEGRAM_BOT_TOKEN=
TELEGRAM_CHAT_ID=
AI_API_URL=https://ai.t8star.cn

INITIAL_CAPITAL=145
RISK_PER_TRADE=0.10
DEFAULT_RR=2.0
MAX_OPEN_POSITIONS=10
TRADING_FEE_RATE=0.001

ONE_POSITION_PER_SYMBOL=true
ALLOW_REVERSE_ON_OPPOSITE_SIGNAL=true
DAILY_REPORT_HOUR=9
DAILY_REPORT_MINUTE=0

ENABLE_TRAILING_STOP=true
BREAKEVEN_AT_R=1.0
TRAILING_AT_R=1.5
TRAILING_LOCK_R=0.5
STOPLOSS_COOLDOWN_MINUTES=120

ENABLE_PARTIAL_TP=true
PARTIAL_TP_AT_R=1.0
PARTIAL_TP_CLOSE_RATIO=0.5

MAX_DAILY_LOSS_PCT=5.0
MAX_CONSECUTIVE_LOSSES=3
PAUSE_HOURS_AFTER_RISK=12

MAX_TRADES_PER_SYMBOL_PER_DAY=3
BLACKLIST_SYMBOLS=

SCAN_INTERVAL=60
HEARTBEAT_EVERY_ROUNDS=30
ENVEOF
fi

echo "==== [7/8] 创建 systemd 服务 ===="
cat > /etc/systemd/system/${SERVICE_NAME}.service <<EOF
[Unit]
Description=MTF Crypto Signal Bot V4
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${APP_DIR}
EnvironmentFile=${APP_DIR}/.env
ExecStart=${APP_DIR}/venv/bin/python ${APP_DIR}/bot.py
Restart=always
RestartSec=10
KillSignal=SIGINT
TimeoutStopSec=30
StandardOutput=journal
StandardError=journal
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

echo "==== [8/8] 初始化数据文件并启动服务 ===="
mkdir -p ${APP_DIR}/logs
echo "{}" > ${APP_DIR}/signal_memory.json
echo "{}" > ${APP_DIR}/positions.json
echo "{}" > ${APP_DIR}/cooldowns.json
echo "{}" > ${APP_DIR}/paper_account.json
echo "{}" > ${APP_DIR}/risk_state.json

systemctl daemon-reload
systemctl enable ${SERVICE_NAME}
systemctl restart ${SERVICE_NAME}

echo ""
echo "======================================"
echo "安装完成。"
echo "配置文件: ${APP_DIR}/.env"
echo "主程序:   ${APP_DIR}/bot.py"
echo "日志查看: journalctl -u ${SERVICE_NAME} -f"
echo "文件日志: tail -f ${APP_DIR}/logs/bot.log"
echo "编辑配置: nano ${APP_DIR}/.env"
echo "重启服务: systemctl restart ${SERVICE_NAME}"
echo "服务状态: systemctl status ${SERVICE_NAME}"
echo "======================================"
