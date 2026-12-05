'use strict';

/**
 * FX-analysis Local 10-Second Signal Scanner for MT5 EA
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
const vm = require('node:vm');

const PORT = Number(process.env.PORT || 8787);
const HOST = process.env.HOST || '127.0.0.1';
const SCAN_INTERVAL_MS = Math.max(5, Number(process.env.SCAN_INTERVAL_SEC || 10)) * 1000;
const SNAPSHOT_REFRESH_MS = 60 * 1000;
const CODE_REFRESH_MS = 30 * 60 * 1000;
const CONCURRENCY = 6;
const INTERVAL = '5m';
const STEP = 300;
const LOOKBACK = 15 * 60;

const RAW_MAIN = 'https://raw.githubusercontent.com/timsam8888-lab/fx-analysis-web/main';
const RAW_DATA = 'https://raw.githubusercontent.com/timsam8888-lab/fx-analysis-web/strategy-data';
const API_DATA = 'https://api.github.com/repos/timsam8888-lab/fx-analysis-web/contents/strategy-performance.json?ref=strategy-data';

const CACHE_DIR = path.join(__dirname, '.cache');
fs.mkdirSync(CACHE_DIR, { recursive: true });

let runtime = null;
let snapshot = null;
let snapshotEtag = '';
let macroEvents = [];
let lastCodeSync = 0;
let lastSnapshotSync = 0;
let scanning = false;

let latestFeed = {
  version: 1,
  generatedAt: Math.floor(Date.now() / 1000),
  snapshotCutoff: null,
  minWinRate: 75,
  style: 'steady',
  eligibleCount: 0,
  signals: [],
};
let latestFeedJson = JSON.stringify(latestFeed, null, 2) + '\n';
let latestEtag = '"init"';

function ts() {
  return new Date().toLocaleTimeString('zh-TW', { hour12: false });
}

async function fetchText(url, headers = {}, timeoutMs = 15000) {
  const res = await fetch(url, {
    headers: { 'User-Agent': 'FXAnalysis-LocalScanner/1.0', ...headers },
    signal: AbortSignal.timeout(timeoutMs),
  });
  return res;
}

async function downloadToCache(relPath) {
  const localPath = path.join(CACHE_DIR, relPath.replace(/\//g, '__'));
  try {
    const res = await fetchText(`${RAW_MAIN}/${relPath}`);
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

async function loadStrategyRuntime() {
  console.log(`[${ts()}] Syncing latest strategy engine from fx-analysis-web...`);
  const [
    instrumentsCode,
    dailyRotationCode,
    rangeScanCode,
    appCode,
    phoneHtml,
    cryptoCode,
    calendarText,
  ] = await Promise.all([
    downloadToCache('instruments.js'),
    downloadToCache('daily-rotation.js'),
    downloadToCache('range-scan.js'),
    downloadToCache('app.js'),
    downloadToCache('FX-analysis-phone/index.html'),
    downloadToCache('crypto-candles.mjs'),
    downloadToCache('economic-calendar.json'),
  ]);

  const instrumentsMod = { exports: {} };
  vm.runInNewContext(instrumentsCode, { module: instrumentsMod, exports: instrumentsMod.exports });
  const instruments = instrumentsMod.exports;
  const { specialInstruments } = instruments;

  const cryptoPath = path.join(CACHE_DIR, 'crypto-candles.mjs');
  fs.writeFileSync(cryptoPath, cryptoCode, 'utf8');
  const { fetchCryptoCandles } = await import(`file://${cryptoPath}?t=${Date.now()}`);

  const minWinRate = Number(phoneHtml.match(/id="smart-rotation-panel" data-min-win-rate="(\d+)"/)?.[1]) || 75;

  const context = vm.createContext({
    URL,
    URLSearchParams,
    fetch,
    energyInstruments: specialInstruments,
    cryptoInstruments: Object.fromEntries(
      Object.entries(specialInstruments).filter(([pair]) => /^(BTC|ETH)\//.test(pair)),
    ),
    compareTime: (a, b) => a - b,
    refreshBySource: {},
  });

  vm.runInContext(dailyRotationCode, context, { filename: 'daily-rotation.js' });
  vm.runInContext(rangeScanCode, context, { filename: 'range-scan.js' });

  for (const name of [
    'intervalMeta', 'nyClock', 'pipSizes', 'patternScanners', 'isNyWeekendClosed',
    'isFxBarClosed', 'getSmtPeerPair', 'fetchBiquote', 'rangeMatchKey', 'resolveEffectiveSignalStatus',
  ]) {
    const declaration = appCode.match(new RegExp(
      `^(?:const |(?:async )?function )${name}\\b[\\s\\S]*?^\\}[);]*`, 'm',
    ));
    if (!declaration) throw new Error(`Missing app.js declaration: ${name}`);
    vm.runInContext(declaration[0], context, { filename: 'app.js' });
  }

  try {
    const parsedCal = JSON.parse(calendarText);
    macroEvents = Array.isArray(parsedCal?.events) ? parsedCal.events : [];
  } catch {
    macroEvents = [];
  }

  const pairs = instruments.flatMap(([, rows]) => rows.map(([pair]) => pair));
  runtime = {
    context,
    pairs,
    specialInstruments,
    fetchCryptoCandles,
    minWinRate,
    strategyIds: vm.runInContext('strategyGroups.all', context),
    scanners: vm.runInContext('patternScanners', context),
    pipSizes: vm.runInContext('pipSizes', context),
  };
  lastCodeSync = Date.now();
  console.log(`[${ts()}] Strategy engine ready (${pairs.length} instruments, minWinRate=${minWinRate}%, ${macroEvents.length} macro events).`);
}

async function refreshSnapshot() {
  try {
    const headers = { Accept: 'application/vnd.github.raw' };
    if (snapshotEtag) headers['If-None-Match'] = snapshotEtag;
    const res = await fetchText(API_DATA, headers, 12000);
    if (res.status === 304) {
      lastSnapshotSync = Date.now();
      return;
    }
    if (res.ok) {
      const etag = res.headers.get('etag');
      if (etag) snapshotEtag = etag;
      snapshot = await res.json();
      lastSnapshotSync = Date.now();
      return;
    }
  } catch {}

  // Fallback to raw.githubusercontent.com
  try {
    const res = await fetchText(`${RAW_DATA}/strategy-performance.json`, {}, 12000);
    if (res.ok) {
      snapshot = await res.json();
      lastSnapshotSync = Date.now();
    }
  } catch (err) {
    console.warn(`[${ts()}] Snapshot refresh warning: ${err.message}`);
  }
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

async function runScanCycle() {
  if (scanning) return;
  scanning = true;
  const started = Date.now();
  try {
    if (!runtime || Date.now() - lastCodeSync > CODE_REFRESH_MS) {
      await loadStrategyRuntime();
    }
    if (!snapshot || Date.now() - lastSnapshotSync > SNAPSHOT_REFRESH_MS) {
      await refreshSnapshot();
    }
    if (!snapshot || !snapshot.byRr) {
      console.warn(`[${ts()}] Waiting for strategy-performance.json...`);
      return;
    }

    const { context, pairs, specialInstruments, fetchCryptoCandles, minWinRate, strategyIds, scanners, pipSizes } = runtime;
    const plan = context.computeDailyRotation(snapshot, pairs, 'steady', {
      maxPerPair: Infinity,
      minWinRate,
      rankByWinRate: true,
      rejectNegativeWindows: true,
      strategyIds,
    });

    const required = new Set(plan.primary.map(job => job.pair));
    for (const job of plan.primary) {
      if (job.stratId === 4) {
        const peer = context.getSmtPeerPair(job.pair);
        if (peer) required.add(peer);
      }
    }

    const candles = new Map();
    const queue = [...required];
    await Promise.all(Array.from({ length: Math.min(CONCURRENCY, queue.length) }, async () => {
      while (queue.length) {
        const pair = queue.shift();
        try {
          const signal = AbortSignal.timeout(8000);
          const bars = context.cryptoInstruments[pair]
            ? await fetchCryptoCandles(pair, INTERVAL, { limit: 300, signal, closedOnly: false })
            : (await context.fetchBiquote(pair, INTERVAL, signal, { scanWindow: true })).candles;
          candles.set(pair, bars);
        } catch {}
      }
    }));

    const asOf = Math.floor(Date.now() / 1000);
    const mt5Signals = [];
    const seenIds = new Set();

    for (const job of plan.primary) {
      const { pair, rr } = job;
      const bars = candles.get(pair);
      const peerData = job.stratId === 4 ? candles.get(context.getSmtPeerPair(pair)) : undefined;
      if (!bars?.length || (job.stratId === 4 && !peerData?.length)) continue;
      const pipSize = specialInstruments[pair]?.pip ?? pipSizes[pair] ?? 0.0001;
      const options = {
        pair,
        isMetal: job.isMetal,
        peerData,
        pipSize,
        rr,
        spread: context.proTradeCost(pipSize, pair),
      };
      const isClosed = time => context.isFxBarClosed(time, INTERVAL, pair);
      for (const kind of [job.bullKind, job.bearKind]) {
        const { match } = scanners[kind](bars, STEP, asOf, isClosed, options);
        const formedAt = match?.setupFormedAt ?? match?.formedAt;
        if (!(formedAt >= asOf - LOOKBACK && formedAt <= asOf)) continue;
        const isMarket = job.orderType === 'market';
        const eligibleStatus = isMarket ? 'fresh-entry' : 'pending';
        if (context.resolveEffectiveSignalStatus(match, asOf) !== eligibleStatus) continue;
        const id = context.rangeMatchKey({ ...match, pair, interval: INTERVAL, kind, rr, rotationJobKey: true });
        if (seenIds.has(id)) continue;
        const entry = Number(match.entry ?? match.smcPlan?.entry);
        const sl = Number(match.sl ?? match.smcPlan?.sl);
        const tp = Number(match.target ?? match.smcPlan?.tp);
        if (!Number.isFinite(entry) || !Number.isFinite(sl) || !Number.isFinite(tp)) continue;
        seenIds.add(id);
        const side = kind.endsWith('-bull') ? 'buy' : 'sell';
        const expiresAt = Number.isFinite(match.expiresAt)
          ? Math.floor(match.expiresAt)
          : Math.floor(formedAt + (isMarket ? 10 * 60 : 60 * 60));
        const newsPause = getNewsPause(macroEvents, pair, asOf);
        mt5Signals.push({
          id,
          pair,
          side,
          orderType: isMarket ? 'market' : 'limit',
          stratId: job.stratId,
          stratLabel: job.stratLabel,
          rr,
          entry,
          sl,
          tp,
          formedAt: Math.floor(formedAt),
          expiresAt,
          wr72: Number(job.wr72.toFixed(1)),
          netR72: Number(job.netR72.toFixed(2)),
          newsPaused: Boolean(newsPause),
          newsReason: newsPause || '',
        });
      }
    }

    latestFeed = {
      version: 1,
      generatedAt: asOf,
      snapshotCutoff: snapshot.cutoff ?? null,
      minWinRate,
      style: 'steady',
      eligibleCount: plan.primary.length,
      signals: mt5Signals,
    };
    latestFeedJson = JSON.stringify(latestFeed, null, 2) + '\n';
    const hash = crypto.createHash('sha1').update(JSON.stringify(mt5Signals)).digest('hex').slice(0, 12);
    latestEtag = `"${hash}-${Math.floor(asOf / 60)}"`;

    const elapsed = ((Date.now() - started) / 1000).toFixed(1);
    console.log(`[${ts()}] Scan OK (${elapsed}s) | Pairs: ${candles.size}/${required.size} | Primary: ${plan.primary.length} | Active Signals: ${mt5Signals.length}`);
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
      generatedAt: latestFeed.generatedAt,
      eligibleCount: latestFeed.eligibleCount,
      signals: latestFeed.signals.length,
    }));
    return;
  }
  res.writeHead(404);
  res.end('Not Found');
});

server.listen(PORT, HOST, async () => {
  console.log('==============================================================');
  console.log('  FX-analysis Local 10s Scanner for MT5 EA');
  console.log(`  Feed URL : http://${HOST}:${PORT}/mt5-signals.json`);
  console.log(`  Interval : every ${SCAN_INTERVAL_MS / 1000} seconds`);
  console.log('==============================================================');
  await runScanCycle();
  setInterval(runScanCycle, SCAN_INTERVAL_MS);
});
