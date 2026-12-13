#!/usr/bin/env node
// rates.fixxe.app is FIXXE's private backend. Using it from any other app, website,
// script or service, for any purpose, is prohibited; only the official FIXXE apps may call it.

// Ежедневная самопроверка курсов: листы на сервере, клиентские и рыночные источники,
// сертификаты, сборщик, диск. Беда — сообщение в Telegram, по понедельникам — «всё в порядке».
// Токен и чат — /etc/default/fixxe-cb-health. --print: только вывести, ничего не отправлять.
import fs from 'node:fs';
import path from 'node:path';
import tls from 'node:tls';
import os from 'node:os';
import { X509Certificate } from 'node:crypto';
import { createRequire } from 'node:module';

const HERE = path.dirname(new URL(import.meta.url).pathname);
const CB = createRequire(import.meta.url)(path.join(HERE, 'cb.js'));
const cat = JSON.parse(fs.readFileSync(path.join(HERE, 'cb-banks.json'), 'utf8'));
const OUT = process.env.CB_OUT || '/var/www/fixxe-rates';
const FOLLOW = process.env.CB_FOLLOW || '';
const PRINT = process.argv.includes('--print');
const UA = 'FIXXE-health/1 (+https://fixxe.app)';
const now = new Date();
const bad = [], warn = [], stat = {};
const readJson = f => { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return null; } };
const ago = t => { const h = (now - new Date(t)) / 3600e3; return h < 48 ? `${Math.round(h)} ч` : `${Math.round(h / 24)} дн`; };

async function get(url, s = {}) {
  const ctrl = new AbortController(), to = setTimeout(() => ctrl.abort(), 20000);
  try {
    const r = await fetch(url, { signal: ctrl.signal, method: s.post ? 'POST' : 'GET', body: s.post,
      headers: { 'User-Agent': UA, ...(s.headers || {}), ...(s.web ? { Origin: 'https://fixxe.app' } : {}) } });
    if (!r.ok) throw new Error('HTTP ' + r.status);
    const text = new TextDecoder(s.enc || 'utf-8').decode(await r.arrayBuffer());
    return { text, cors: r.headers.get('access-control-allow-origin') };
  } finally { clearTimeout(to); }
}
const why = e => (e.cause && (e.cause.code || e.cause.message)) || e.message;

// 1. Сам сервер: сводка сборщика свежая (таймер раз в 30 мин), диск
const idx = readJson(path.join(OUT, 'cb', 'index.json'));
if (!idx || now - new Date(idx.built) > 75 * 60e3) bad.push(`сборщик: сводка ${idx ? 'обновлялась ' + ago(idx.built) + ' назад' : 'не найдена'}`);
const fsys = fs.statfsSync('/var');
if (fsys.bavail * fsys.bsize < 1 << 30) bad.push(`диск: свободно ${Math.round(fsys.bavail * fsys.bsize / 2 ** 20)} МБ`);

// 2. Листы на сервере: действуют ли сегодня. Праздник — когда источник недавно
// подтвердил, что новее нет (то же правило, что у клиентов: checked < 3 ч, здесь с запасом 6 ч)
let fresh = 0;
for (const bank of cat.banks) {
  const list = readJson(path.join(OUT, 'cb', bank.id + '.json'));
  if (!list || !list.rates) { bad.push(`${bank.short} (${bank.id}): на сервере нет листа`); continue; }
  const ok = CB.isCurrent(bank, list, now) || (list.checked && now - new Date(list.checked) < 6 * 3600e3);
  if (!ok) bad.push(`${bank.short} (${bank.id}): лист от ${list.date}, ждали не раньше ${CB.expectedMin(bank, now)}; ` +
    `источник подтверждал ${list.checked ? ago(list.checked) + ' назад' : 'никогда'}`);
  else if (list.checked && now - new Date(list.checked) > 26 * 3600e3)
    warn.push(`${bank.short} (${bank.id}): лист действует, но источники молчат ${ago(list.checked)}`);
  else fresh++;
}
stat.banks = `${fresh} из ${cat.banks.length} банков свежие`;

// Второй сервер дальше не проверяет: источники и сертификаты общие, их смотрит первый
if (!FOLLOW) {
  // 3. Источники, которые запрашивает сам клиент: как телефон (app) и браузер (web, с CORS)
  let srcOk = 0, srcAll = 0;
  for (const bank of cat.banks) for (const s of bank.src || []) {
    if (!s.app && !s.web) continue;
    srcAll++;
    const srv = readJson(path.join(OUT, 'cb', bank.id + '.json'));
    const probe = async at => {
      let found;
      if (s.pre) {
        const m = (await get(CB.fillUrl(s.pre.url, bank, at), s)).text.match(new RegExp(s.pre.re));
        if (!m) throw new Error('предварительный запрос: формат изменился');
        found = m[1];
      }
      const { text, cors } = await get(CB.fillUrl(s.url, bank, at, found), s);
      let list;
      try { list = CB.extract(s, text); } catch (e) { throw new Error('формат изменился: ' + e.message); }
      if (s.web && cors !== '*' && cors !== 'https://fixxe.app') throw new Error(`браузеру больше не отвечает (CORS: ${cors || 'нет'})`);
      const n = Object.keys(list.rates).length, m = srv ? Object.keys(srv.rates).length : 0;
      if (m && n < m / 2) throw new Error(`валют ${n}, на сервере ${m}`);
      if (!CB.isCurrent(bank, list, now) && !(srv && srv.date === list.date))
        throw new Error(`отдаёт старый лист ${list.date}, у сервера ${srv ? srv.date : '—'}`);
    };
    try {
      try { await probe(now); }
      catch (e) {
        // Адрес с датой: листа на сегодня может не быть (выходной, ещё не вышел) —
        // клиент тогда берёт следующий источник. Проверяем тот же адрес на дату действующего листа
        const today = CB.zoned(now, bank.tz).date;
        if (!/\{(d|ws|we):/.test(s.url) || !srv || !srv.date || srv.date >= today || !CB.isCurrent(bank, srv, now)) throw e;
        await probe(new Date(srv.date + 'T12:00:00Z'));
      }
      srcOk++;
    } catch (e) { warn.push(`${bank.short} · ${s.id}: ${why(e)}`); }
    await new Promise(r => setTimeout(r, 300));
  }
  stat.src = `${srcOk} из ${srcAll} клиентских источников в порядке`;

  // 4. Рыночные источники: отвечают и разбираются (как в приложениях)
  const nums = o => Object.values(o || {}).filter(v => +v > 0 && Number.isFinite(+v)).length;
  const MARKET = [
    ['Coinbase', 'https://api.coinbase.com/v2/exchange-rates?currency=EUR', j => nums(j.data.rates)],
    ['FXRatesAPI', 'https://api.fxratesapi.com/latest?base=EUR', j => j.success === true ? nums(j.rates) : 0],
    ['ExchangeRate-API', 'https://open.er-api.com/v6/latest/EUR', j => j.result === 'success' ? nums(j.rates) : 0],
    ['F.A.', 'https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@latest/v1/currencies/eur.json', j => nums(j.eur)],
    ['Frankfurter', 'https://api.frankfurter.dev/v2/providers/ecb/rates?base=EUR', j => j.filter(x => x.rate > 0).length],
    ['Wise', 'https://wise.com/rates/live?source=EUR&target=USD', j => (j.value > 0 ? 30 : 0)],
  ];
  let mOk = 0;
  for (const [name, url, count] of MARKET) {
    try { const n = count(JSON.parse((await get(url)).text)); if (n < 25) throw new Error(`курсов ${n}`); mOk++; }
    catch (e) { (name === 'Coinbase' || name === 'FXRatesAPI' ? bad : warn).push(`рынок ${name}: ${why(e)}`); }
  }
  stat.market = `${mOk} из ${MARKET.length} рыночных источников в порядке`;

  // 5. Сертификаты: сайты-источники (срок; цепочка без промежуточного — Android не примет)
  // и наши промежуточные в extra-ca.pem
  const hosts = new Set();
  for (const b of cat.banks) for (const s of [...(b.src || []), ...(b.srv || [])])
    for (const u of [s.url, s.pre && s.pre.url]) if (u && u.startsWith('https://')) hosts.add(new URL(u.replace(/\{[^}]*\}/g, 'x')).host);
  for (const [, u] of MARKET) hosts.add(new URL(u).host);
  const certOf = host => new Promise(res => {
    const sock = tls.connect({ host, port: 443, servername: host, rejectUnauthorized: false, timeout: 15000 }, () => {
      const c = sock.getPeerCertificate(); res({ to: c.valid_to, chainOk: sock.authorized, err: sock.authorizationError }); sock.end();
    });
    sock.on('error', e => res({ fail: e.code || e.message })); sock.on('timeout', () => { sock.destroy(); res({ fail: 'timeout' }); });
  });
  for (const h of hosts) {
    const c = await certOf(h);
    if (c.fail) continue;   // недоступность уже видна в пунктах выше
    const days = Math.floor((new Date(c.to) - now) / 864e5);
    if (days < 21) (days < 7 ? bad : warn).push(`сертификат ${h}: истекает через ${days} дн`);
    if (!c.chainOk && c.err === 'UNABLE_TO_VERIFY_LEAF_SIGNATURE') {
      const covered = (cat.banks.some(b => [...(b.src || [])].some(s => (s.url || '').includes(h))));
      if (covered) warn.push(`${h}: сайт не отдаёт промежуточный сертификат — Android может не открыть, выручит сервер`);
    }
  }
  const pem = fs.existsSync(path.join(HERE, 'extra-ca.pem')) ? fs.readFileSync(path.join(HERE, 'extra-ca.pem'), 'utf8') : '';
  for (const block of pem.match(/-----BEGIN CERTIFICATE-----[\s\S]+?-----END CERTIFICATE-----/g) || []) {
    const x = new X509Certificate(block), days = Math.floor((new Date(x.validTo) - now) / 864e5);
    if (days < 60) (days < 14 ? bad : warn).push(`extra-ca.pem: «${x.subject.split('\n').find(l => l.startsWith('CN=')) || x.subject}» истекает через ${days} дн`);
  }
  stat.certs = `${hosts.size} сайтов, сертификаты проверены`;
}

// --- отчёт ---
const host = os.hostname();
const lines = [];
if (bad.length) lines.push('❌ Сломано:', ...bad.map(x => '• ' + x));
if (warn.length) lines.push((bad.length ? '\n' : '') + '⚠️ Внимание:', ...warn.map(x => '• ' + x));
const monday = now.getUTCDay() === 1;
const head = `FIXXE · курсы · ${host} · ${now.toISOString().slice(0, 10)}`;
const summary = Object.values(stat).join('\n');
let text = bad.length || warn.length ? `${head}\n\n${lines.join('\n')}\n\n${summary}`
  : monday ? `${head}\n✅ Всё в порядке\n${summary}` : '';
if (text.length > 4000) text = text.slice(0, 3990) + '\n…';
console.log(text || `${head}: всё в порядке\n${summary}`);
if (text && !PRINT) {
  const { FIXXE_TG_TOKEN: tok, FIXXE_TG_CHAT: chat } = process.env;
  if (!tok || !chat) { console.error('нет FIXXE_TG_TOKEN / FIXXE_TG_CHAT — сообщение не отправлено'); process.exit(1); }
  const r = await fetch(`https://api.telegram.org/bot${tok}/sendMessage`, { method: 'POST',
    headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ chat_id: chat, text, disable_web_page_preview: true }) });
  if (!r.ok) { console.error('Telegram ответил', r.status); process.exit(1); }
}
