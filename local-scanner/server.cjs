'use strict';

const http = require('node:http');
const host = '127.0.0.1';
const port = Number(process.env.PORT || 8787);

http.createServer((req, res) => {
  const route = req.url?.split('?')[0];
  const generatedAt = Math.floor(Date.now() / 1000);
  let body;
  if (route === '/mt5-signals.json') {
    body = { version: 2, mode: 'retired', generatedAt, eligibleCount: 0, signals: [] };
  } else if (route === '/health') {
    body = { ok: true, mode: 'retired', products: [], generatedAt, signals: 0 };
  } else {
    res.writeHead(404).end();
    return;
  }
  res.writeHead(200, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
  });
  res.end(JSON.stringify(body) + '\n');
}).listen(port, host, () => {
  console.log(`Trading strategies retired. Empty feed available at http://${host}:${port}/mt5-signals.json`);
});
