'use strict';

/**
 * FX-analysis Local 10-Second Combo Signal Scanner for MT5 EA (v2.0)
 * Uses the exact replay-combo-engine.mjs + replay-advanced.mjs from fx-analysis-web
 * Zero external npm dependencies (requires Node.js 20+).
 *
 * Serves:
 *   GET http://127.0.0.1:8787/mt5-signals.json
 *   GET http://127.0.0.1:8787/health
 */

const crypto = require('node:crypto');
const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const zlib = require('node:zlib');

const PORT = Number(process.env.PORT || 8787);
const HOST = process.env.HOST || '127.0.0.1';
const SCAN_INTERVAL_MS = Math.max(5, Number(process.env.SCAN_INTERVAL_SEC || 10)) * 1000;
const ARCHIVE_REFRESH_MS = 10 * 60 * 1000;
const CODE_REFRESH_MS = 30 * 60 * 1000;
const DAY = 86400;
const STEP = 300;
const SIGNAL_LOOKBACK_SEC = 600; // accept signals from closed bars within last 10m (2 bars); EA deduplicates by ID

const RAW_MAIN = 'https://raw.githubusercontent.com/timsam8888-lab/fx-analysis-web/main';
const RAW_REPLAY = 'https://raw.githubusercontent.com/timsam8888-lab/fx-analysis-web/strategy-data/replay-m5';

const CONFIG_PATH = path.join(__dirname, 'combos.json');
const CACHE_DIR = path.join(__dirname, '.cache');
fs.mkdirSync(CACHE_DIR, { recursive: true });

let config = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8'));
let engine = null;          // { PRODUCTS, STRATEGIES, normalizeRows, buildSignals, walkForwardSignals }
let macroEvents = [];
let archiveBySymbol = new Map(); // symbol -> Map(time -> [t,o,h,l,c,v])
let lastCodeSync = 0;
let lastArchiveSync = 0;
let scanning = false;

let latestFeed = {
  version: 2,
  mode: 'combo-5m',
  generatedAt: Math.floor(Date.now() / 1000),
  eligibleCount: config.combos.length,
  signals: [],
};
let latestFeedJson = JSON.stringify(latestFeed, null, 2) + '\n';
let latestEtag = '"init"';

function ts() {
  return new Date().toLocaleTimeString('zh-TW', { hour12: false });
}

async function fetchUrl(url, headers = {}, timeoutMs = 15000) {
  return fetch(url, {
    headers: { 'User-Agent': 'FXAnalysis-ComboScanner/2.0', ...headers },
    signal: AbortSignal.timeout(timeoutMs),
  });
}

async function downloadToCache(relPath, cacheName) {
  const localPath = path.join(CACHE_DIR, cacheName || relPath.replace(/\//g, '__'));
  try {
    const res = await fetchUrl(`${RAW_MAIN}/${relPath}`);
    if (res.ok) {
      const text = await res.text();
      fs.writeFileSync(localPath, text, 'utf8');
      return text;
    }
  } catch (err) {
    console.warn(`[${ts()}] Warning: failed to refresh ${relPath}: ${err.message}`);
  }
  if (fs.existsSync(localPath)) {
    return fs.readFileSync(localPath, 'utf8');
  }
  throw new Error(`Unable to load ${relPath} from GitHub or local cache.`);
}

async function loadEngineAndCalendar() {
  console.log(`[${ts()}] Syncing latest replay-combo-engine.mjs from fx-analysis-web...`);
  config = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8'));

  const [engineSrc, advancedSrc, calendarText] = await Promise.all([
    downloadToCache('replay-combo-engine.mjs', 'replay-combo-engine.raw.mjs'),
    downloadToCache('replay-advanced.mjs', 'replay-advanced.mjs'),
    downloadToCache('economic-calendar.json', 'economic-calendar.json'),
  ]);

  // Write local ESM modules with clean import and ensure buildSignals is exported
  const hasExport = /export\s+function\s+buildSignals\b/.test(engineSrc);
  const patchedEngine = engineSrc
    .replace(/['"]\.\/replay-advanced\.mjs\?[^'"]*['"]/g, "'./replay-advanced.mjs'")
    + (hasExport ? '' : '\nexport { buildSignals };\n');

  const engineFile = path.join(CACHE_DIR, 'replay-combo-engine.mjs');
  const advancedFile = path.join(CACHE_DIR, 'replay-advanced.mjs');
  fs.writeFileSync(advancedFile, advancedSrc, 'utf8');
  fs.writeFileSync(engineFile, patchedEngine, 'utf8');

  const stamp = `?t=${Date.now()}`;
  const comboMod = await import(pathToFileURL(engineFile).href + stamp);
  const advMod = await import(pathToFileURL(advancedFile).href + stamp);

  if (typeof comboMod.buildSignals !== 'function' || typeof advMod.walkForwardSignals !== 'function') {
    throw new Error('Failed to load buildSignals / walkForwardSignals from fx-analysis-web.');
  }

  engine = {
    PRODUCTS: comboMod.PRODUCTS,
    STRATEGIES: comboMod.STRATEGIES,
    normalizeRows: comboMod.normalizeRows,
    buildSignals: comboMod.buildSignals,
    walkForwardSignals: advMod.walkForwardSignals,
  };

  try {
    const parsedCal = JSON.parse(calendarText);
    macroEvents = Array.isArray(parsedCal?.events) ? parsedCal.events : [];
  } catch {
    macroEvents = [];
  }

  lastCodeSync = Date.now();
  console.log(`[${ts()}] Combo engine ready (${config.combos.length} products, ${macroEvents.length} macro events).`);
  for (const c of config.combos) {
    console.log(`   - ${c.pair.padEnd(8)} | RR 1:${c.rr} | [${c.strategies.join(', ')}]`);
  }
}

async function refreshReplayArchive() {
  try {
    const idxRes = await fetchUrl(`${RAW_REPLAY}/index.json`, {}, 12000);
    if (!idxRes.ok) throw new Error(`HTTP ${idxRes.status}`);
    const index = await idxRes.json();
    const weeks = Array.isArray(index.weeks) ? index.weeks.filter(k => /^\d{4}-\d{2}-\d{2}$/.test(k)) : [];
    // Keep the most recent 4 weeks (~21-28 days, plenty for 14-day walkMl training + 60-bar warmup)
    const recentWeeks = weeks.slice(-4);
    const wantedSymbols = new Set(config.combos.map(c => c.symbol));
    const merged = new Map();
    for (const sym of wantedSymbols) merged.set(sym, new Map());

    for (const weekKey of recentWeeks) {
      const res = await fetchUrl(`${RAW_REPLAY}/${weekKey}.json.gz`, {}, 20000);
      if (!res.ok) continue;
      const buf = Buffer.from(await res.arrayBuffer());
      const json = JSON.parse(zlib.gunzipSync(buf).toString('utf8'));
      for (const sym of wantedSymbols) {
        const rows = json[sym];
        if (!Array.isArray(rows)) continue;
        const map = merged.get(sym);
        for (const row of rows) {
          if (Array.isArray(row) && row.length >= 5) {
            map.set(row[0], [row[0], row[1], row[2], row[3], row[4], Number.isFinite(row[5]) ? row[5] : 0]);
          }
        }
      }
    }

    archiveBySymbol = merged;
    lastArchiveSync = Date.now();
    const counts = config.combos.map(c => `${c.symbol}:${merged.get(c.symbol)?.size ?? 0}`).join(' ');
    console.log(`[${ts()}] Archive synced (${recentWeeks.join(', ')}) -> ${counts}`);
  } catch (err) {
    console.warn(`[${ts()}] Archive refresh warning: ${err.message}`);
  }
}

async function fetchLiveRows(combo) {
  const nowSec = Math.floor(Date.now() / 1000);
  if (combo.provider === 'bitstamp' || combo.symbol === 'BTCUSD') {
    const url = 'https://www.bitstamp.net/api/v2/ohlc/btcusd/?step=300&limit=500&exclude_current_candle=true';
    const res = await fetchUrl(url, {}, 8000);
    if (!res.ok) throw new Error(`Bitstamp HTTP ${res.status}`);
    const payload = await res.json();
    const ohlc = payload?.data?.ohlc;
    if (!Array.isArray(ohlc)) throw new Error('Invalid Bitstamp response');
    const out = [];
    for (const row of ohlc) {
      const t = Number(row.timestamp);
      const o = Number(row.open), h = Number(row.high), l = Number(row.low), c = Number(row.close);
      const v = Number(row.volume);
      if (Number.isInteger(t) && t % STEP === 0 && t + STEP <= nowSec &&
          [o, h, l, c].every(n => Number.isFinite(n) && n > 0) &&
          h >= Math.max(o, c) && l <= Math.min(o, c)) {
        out.push([t, o, h, l, c, Number.isFinite(v) && v > 0 ? v : 0]);
      }
    }
    return out;
  }

  const bqSym = combo.biquote || combo.symbol;
  const url = `https://biquote.io/api/${bqSym}/ohlc?interval=5m&limit=500`;
  const res = await fetchUrl(url, {}, 8000);
  if (!res.ok) throw new Error(`biquote ${bqSym} HTTP ${res.status}`);
  const payload = await res.json();
  if (!Array.isArray(payload?.bars)) throw new Error(`Invalid biquote response for ${bqSym}`);
  const out = [];
  for (const row of payload.bars) {
    if (row.isOpen === true) continue;
    const t = Math.floor(Date.parse(row.openTime) / 1000);
    const o = Number(row.open), h = Number(row.high), l = Number(row.low), c = Number(row.close);
    const rawVol = Number(row.volume);
    const rawTick = Number(row.tickVolume);
    const v = (Number.isFinite(rawVol) && rawVol > 0) ? rawVol : ((Number.isFinite(rawTick) && rawTick > 0) ? rawTick : 0);
    if (Number.isInteger(t) && t % STEP === 0 && t + STEP <= nowSec &&
        [o, h, l, c].every(n => Number.isFinite(n) && n > 0) &&
        h >= Math.max(o, c) && l <= Math.min(o, c)) {
      out.push([t, o, h, l, c, v]);
    }
  }
  return out;
}

function eventAffectsPair(ev, pair) {
  const p = String(pair || '').toUpperCase();
  if (p === 'XAU/USD' || p === 'XAG/USD') {
    return ev.currency === 'USD' || ev.category === 'rate';
  }
  const [base, quote] = p.split('/');
  return Boolean(ev.currency && (ev.currency === base || ev.currency === quote));
}

function getNewsPause(events, pair, nowSec) {
  const halfHour = 30 * 60;
  let latest = null;
  for (const ev of events) {
    if (ev.impact !== 'high' || !Number.isFinite(ev.timestamp)) continue;
    if (!eventAffectsPair(ev, pair)) continue;
    if (nowSec >= ev.timestamp - halfHour && nowSec < ev.timestamp + halfHour) {
      if (!latest || ev.timestamp > latest.timestamp) latest = ev;
    }
  }
  if (!latest) return null;
  return `${latest.currency} ${latest.titleZh || latest.title || 'High Impact News'}`;
}

function evaluateComboSignals(combo, bars, nowSec) {
  const product = engine.PRODUCTS[combo.symbol];
  if (!product || bars.length < 70) return [];

  const allOrder = Object.keys(engine.STRATEGIES);
  const stratOrder = new Map(allOrder.map((id, idx) => [id, idx]));

  const normalIds = combo.strategies.filter(id => id !== 'walkMl' && id !== 'bookImbalance');
  const rawSignals = engine.buildSignals(bars, normalIds);

  if (combo.strategies.includes('walkMl')) {
    const commission = Number(config.commissionPerLot ?? 6);
    const slipRate = Number(config.slippageBps ?? 1) / 10000;
    const fee = product.units ? commission / product.units : 0;
    const feeRate = fee / bars[0][4] + slipRate;
    rawSignals.push(...engine.walkForwardSignals(bars, feeRate));
  }

  // Group signals by bar index (only recent closed bars within SIGNAL_LOOKBACK_SEC)
  const byBar = new Map();
  for (const sig of rawSignals) {
    const bar = bars[sig.i];
    if (!bar) continue;
    const formedAt = bar[0] + STEP;
    if (formedAt < nowSec - SIGNAL_LOOKBACK_SEC || formedAt > nowSec) continue;
    if (!byBar.has(sig.i)) byBar.set(sig.i, []);
    byBar.get(sig.i).push(sig);
  }

  const emitted = [];
  for (const [barIdx, candidates] of byBar) {
    // Follow replay-combo-engine.mjs conflict rule:
    // Same-bar opposite directions cancel out; same direction picks earliest strategy in STRATEGIES order.
    candidates.sort((a, b) => (stratOrder.get(a.id) ?? 999) - (stratOrder.get(b.id) ?? 999));
    let chosen = null;
    let agreedSide = null;
    let conflict = false;
    for (const cand of candidates) {
      if (agreedSide != null && cand.side !== agreedSide) {
        conflict = true;
        break;
      }
      agreedSide = cand.side;
      if (!chosen) chosen = cand;
    }
    if (conflict || !chosen) continue;

    const bar = bars[barIdx];
    const barTime = bar[0];
    const formedAt = barTime + STEP;
    const isLimit = chosen.limit != null;
    const entry = isLimit ? chosen.limit : bar[4];
    const sl = chosen.stop;
    const risk = (entry - sl) * chosen.side;
    if (!(risk > entry * 1e-10)) continue;

    const tp = entry + chosen.side * risk * combo.rr;
    const sideStr = chosen.side > 0 ? 'buy' : 'sell';
    const expiresAt = isLimit ? (barTime + STEP * 11) : (formedAt + 120);
    const newsPause = getNewsPause(macroEvents, combo.pair, nowSec);
    const stratName = engine.STRATEGIES[chosen.id]?.name || chosen.id;

    emitted.push({
      id: `combo2:${combo.symbol}:${barTime}:${sideStr}:rr${combo.rr}`,
      pair: combo.pair,
      side: sideStr,
      orderType: isLimit ? 'limit' : 'market',
      stratId: (stratOrder.get(chosen.id) ?? 0) + 1,
      stratKey: chosen.id,
      stratLabel: stratName,
      rr: combo.rr,
      entry,
      sl,
      tp,
      formedAt,
      expiresAt,
      maxHoldMinutes: Number(config.maxHoldMinutes ?? 240),
      score: combo.score,
      wr72: combo.score,
      netR72: 0,
      newsPaused: Boolean(newsPause),
      newsReason: newsPause || '',
    });
  }

  return emitted;
}

async function runScanCycle() {
  if (scanning) return;
  scanning = true;
  const started = Date.now();
  try {
    if (!engine || Date.now() - lastCodeSync > CODE_REFRESH_MS) {
      await loadEngineAndCalendar();
    }
    if (!archiveBySymbol.size || Date.now() - lastArchiveSync > ARCHIVE_REFRESH_MS) {
      await refreshReplayArchive();
    }

    const nowSec = Math.floor(Date.now() / 1000);
    const allSignals = [];
    let okCount = 0;
    const barSummaries = [];

    await Promise.all(config.combos.map(async combo => {
      try {
        const liveRows = await fetchLiveRows(combo);
        const mergedMap = new Map(archiveBySymbol.get(combo.symbol) ?? []);
        for (const row of liveRows) {
          mergedMap.set(row[0], row);
        }
        const cutoff16d = nowSec - 16 * DAY;
        const recentRows = [];
        for (const row of mergedMap.values()) {
          if (row[0] >= cutoff16d) recentRows.push(row);
        }
        const bars = engine.normalizeRows(recentRows, nowSec);
        okCount++;
        const sigs = evaluateComboSignals(combo, bars, nowSec);
        allSignals.push(...sigs);
        barSummaries.push(`${combo.symbol}:${bars.length}`);
      } catch (err) {
        console.warn(`[${ts()}] ${combo.pair} fetch error: ${err.message}`);
      }
    }));

    allSignals.sort((a, b) => a.formedAt - b.formedAt || a.pair.localeCompare(b.pair));

    latestFeed = {
      version: 2,
      mode: 'combo-5m',
      generatedAt: nowSec,
      eligibleCount: config.combos.length,
      signals: allSignals,
    };
    latestFeedJson = JSON.stringify(latestFeed, null, 2) + '\n';
    const hash = crypto.createHash('sha1').update(JSON.stringify(allSignals)).digest('hex').slice(0, 12);
    latestEtag = `"${hash}-${Math.floor(nowSec / 30)}"`;

    const elapsed = ((Date.now() - started) / 1000).toFixed(1);
    console.log(`[${ts()}] Scan OK (${elapsed}s) | ${okCount}/${config.combos.length} [${barSummaries.join(' ')}] | Signals: ${allSignals.length}`);
    for (const s of allSignals) {
      console.log(`   >>> SIGNAL ${s.pair} ${s.orderType.toUpperCase()} ${s.side.toUpperCase()} (${s.stratKey} 1:${s.rr}) Entry=${s.entry} SL=${s.sl} TP=${s.tp}${s.newsPaused ? ' [NEWS PAUSED]' : ''}`);
    }
  } catch (err) {
    console.error(`[${ts()}] Scan error: ${err.message}`);
  } finally {
    scanning = false;
  }
}

const server = http.createServer((req, res) => {
  if (req.url?.startsWith('/mt5-signals.json')) {
    if (req.headers['if-none-match'] === latestEtag) {
      res.writeHead(304, { ETag: latestEtag });
      res.end();
      return;
    }
    res.writeHead(200, {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
      ETag: latestEtag,
    });
    res.end(latestFeedJson);
    return;
  }
  if (req.url === '/health') {
    res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify({
      ok: true,
      mode: 'combo-5m',
      products: config.combos.map(c => c.pair),
      generatedAt: latestFeed.generatedAt,
      signals: latestFeed.signals.length,
    }));
    return;
  }
  res.writeHead(404);
  res.end('Not Found');
});

server.listen(PORT, HOST, async () => {
  console.log('==============================================================');
  console.log(`  FX-analysis Combo Scanner v2.0 (${config.combos.map(c => c.pair).join(' + ')})`);
  console.log(`  Feed URL : http://${HOST}:${PORT}/mt5-signals.json`);
  console.log(`  Interval : every ${SCAN_INTERVAL_MS / 1000} seconds (5m closed bars)`);
  console.log('==============================================================');
  await runScanCycle();
  setInterval(runScanCycle, SCAN_INTERVAL_MS);
});
