#!/usr/bin/env node
// rates.fixxe.app is FIXXE's private backend. Using it from any other app, website,
// script or service, for any purpose, is prohibited; only the official FIXXE apps may call it.
// Сборщик курсов центробанков для FIXXE: третий, последний шаг после двух
// источников, которые запрашивает сам телефон или браузер. Запускается таймером
// раз в 30 минут; банк в окне публикации опрашивается при каждом запуске, вне
// окна — раз в 2 часа. На каждый банк пишет OUT/cb/<id>.json:
//   { v, bank, cur, date, inv, rates: {CODE: [значение, единиц]}, next?, checked, src, agree }
// checked — когда сборщик последний раз видел этот лист у живого источника.
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

const HERE = path.dirname(new URL(import.meta.url).pathname);
const CB = createRequire(import.meta.url)(path.join(HERE, 'cb.js'));
const cat = JSON.parse(fs.readFileSync(path.join(HERE, 'cb-banks.json'), 'utf8'));
const OUT = process.env.CB_OUT || '/var/www/fixxe-rates';
const STATE = process.env.CB_STATE || '/var/lib/fixxe-cb';
const FORCE = process.env.CB_FORCE === '1';           // опросить всех сейчас
const ONLY = process.argv.slice(2);
const FK = 'https://api.frankfurter.dev/v2';
const UA = 'FIXXE-rates/1 (+https://fixxe.app)';

fs.mkdirSync(path.join(OUT, 'cb'), { recursive: true });
fs.mkdirSync(STATE, { recursive: true });
const sleep = ms => new Promise(r => setTimeout(r, ms));
const log = (...a) => console.log(new Date().toISOString().slice(11, 19), ...a);

// Отказ «слишком часто» (429/503): хост не трогаем час (или сколько просит
// Retry-After), при повторных — дольше, до 6 часов. Пауза общая для всех банков хоста.
const pauseFile = path.join(STATE, 'pause.json');
const pause = fs.existsSync(pauseFile) ? JSON.parse(fs.readFileSync(pauseFile, 'utf8')) : {};
class Paused extends Error {}
async function get(url, s = {}) {
  const host = new URL(url).host, p = pause[host];
  if (p && Date.now() < p.until) throw new Paused(`${host}: пауза до ${new Date(p.until).toISOString().slice(11, 16)}`);
  const ctrl = new AbortController();
  const to = setTimeout(() => ctrl.abort(), 25000);
  try {
    const r = await fetch(url, { signal: ctrl.signal, method: s.post ? 'POST' : 'GET', body: s.post,
      headers: { 'User-Agent': UA, ...(s.headers || {}) } });
    if (r.status === 429 || r.status === 503) {
      const n = (p?.n || 0) + 1, ra = +r.headers.get('retry-after');
      const ms = Math.min(6 * 3600e3, Math.max(ra > 0 ? ra * 1e3 : 0, 3600e3 * 2 ** (n - 1)));
      pause[host] = { n, until: Date.now() + ms };
      fs.writeFileSync(pauseFile, JSON.stringify(pause));
      throw new Error(`HTTP ${r.status}, пауза ${Math.round(ms / 60e3)} мин`);
    }
    if (p) { delete pause[host]; fs.writeFileSync(pauseFile, JSON.stringify(pause)); }
    if (!r.ok) throw new Error('HTTP ' + r.status);
    return new TextDecoder(s.enc || 'utf-8').decode(await r.arrayBuffer());
  } finally { clearTimeout(to); }
}

// ---- источники, которые разбираются только здесь (на клиентах их нет) ----
const cells = tr => [...tr.matchAll(/<t[dh]\b[^>]*>([\s\S]*?)<\/t[dh]>/gi)]
  .map(m => m[1].replace(/<[^>]+>/g, ' ').replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&').replace(/\s+/g, ' ').trim());
const CUSTOM = {
  // таблица на сайте банка: номера ячеек кода, единиц и курса; дата — первое совпадение dateRe
  async html(bank, s, now) {
    const t = await get(CB.fillUrl(s.url, bank, now), s);
    const rates = {};
    for (const [tr] of t.matchAll(/<tr\b[\s\S]*?<\/tr>/gi)) {
      const c = cells(tr), code = c[s.code];
      if (!/^[A-Z]{3}$/.test(code || '') || rates[code]) continue;   // первая таблица на странице — основная
      const v = CB.num(c[s.value]), u = s.unit != null ? CB.num(c[s.unit]) : 1;
      if (v > 0 && u > 0) rates[code] = [v, u];
    }
    const m = t.match(new RegExp(s.dateRe));
    if (!m) throw new Error('no date');
    return { date: CB.parseDate(m[1], s.dateFmt), rates, inv: false };
  },
  // таможня Японии: CSV на неделю (вс–сб), иена за 1 или за 100 единиц
  async jpc(bank, s, now) {
    const t = await get(CB.fillUrl(s.url, bank, now), s);
    const rates = {};
    for (const line of t.split(/\r?\n/)) {
      const c = line.split(',');
      if (!/^[A-Z]{3}$/.test(c[3] || '')) continue;
      const one = CB.num(c[4]), hundred = CB.num(c[5]);
      if (one > 0) rates[c[3]] = [one, 1]; else if (hundred > 0) rates[c[3]] = [hundred, 100];
    }
    if (!Object.keys(rates).length) throw new Error('no rates');
    const z = CB.zoned(now, bank.tz).date;
    return { date: CB.addDays(z, -(CB.dow(z) % 7)), rates, inv: false };
  },
  // таможня Индии (ICEGATE): последнее уведомление, курсы ввоза
  async cbic(bank, s) {
    const H = { 'Content-Type': 'application/json', Accept: 'application/json' };
    const list = JSON.parse(await get(s.url + 'getnotdetails', { post: '{}', headers: H }));
    const n = list[0]?.notificationNumber;
    if (!n) throw new Error('no notification');
    const d = JSON.parse(await get(s.url + 'igexratepublishnot', { post: JSON.stringify({ notNum: n }), headers: H }));
    const rates = {};
    for (const r of d.currencyDetail || []) if (r.cbicImport > 0) rates[r.currencyCode] = [r.cbicImport, CB.num(r.units) || 1];
    return { date: CB.parseDate(d.notPublishDate, 'dd-MM-yyyy'), rates, inv: false };
  },
  // налоговая Швейцарии (ICTax): сессия, csrf-токен, курсы на последний рабочий день
  async ictax(bank, s) {
    const r = await fetch(s.url + 'authentication/session.json', { headers: { 'User-Agent': UA, Accept: 'application/json' } });
    const cookie = (r.headers.getSetCookie?.() || []).map(c => c.split(';')[0]).join('; ');
    const tok = (await r.json()).data?.csrfToken;
    const H = { Accept: 'application/json', cookie };
    const codes = JSON.parse(await get(s.url + 'coreGadget/currencies.json', { headers: H })).data.map(x => x.currency.shortName);
    const year = CB.zoned(new Date(), bank.tz).date.slice(0, 4);
    const day = JSON.parse(await get(s.url + `coreGadget/getLastWorkingDay/${year}.json`, { headers: H })).data.valueDate;
    const d = JSON.parse(await get(s.url + 'coreGadget/exchangeRates.json', { headers: { ...H, 'Content-Type': 'application/json', 'X-CSRF-TOKEN': tok },
      post: JSON.stringify({ from: 0, size: 1000, sort: [], referenceDate: day, currencies: codes }) }));
    const rates = {};
    for (const x of d.data.currencies || []) if (x.value > 0) rates[x.currency.shortName] = [x.value, x.denomination || 1];
    return { date: CB.zoned(new Date(day), bank.tz).date, rates, inv: false };
  },
};

async function fromSource(bank, s, now) {
  if (s.custom) return CUSTOM[s.custom](bank, s, now);
  let found;
  if (s.pre) {
    const m = (await get(CB.fillUrl(s.pre.url, bank, now), s)).match(new RegExp(s.pre.re));
    if (!m) throw new Error('pre: no match');
    found = m[1];
  }
  return CB.extract(s, await get(CB.fillUrl(s.url, bank, now, found), s));
}

// Frankfurter: таблица целиком приходит с округлёнными обратными курсами,
// точная официальная цифра — только запросом пары «валюта → местная». Поэтому
// сначала узнаём дату и список валют, а по валютам ходим, лишь когда лист новый.
async function fromFrankfurter(bank, st) {
  const key = bank.fk.toLowerCase();
  const head = JSON.parse(await get(`${FK}/providers/${key}/rates?base=${bank.cur}`));
  if (!head.length) throw new Error('empty');
  // у курсов на срок (Казначейство США) поправки идут отдельными датами — берём основной лист
  const count = {}; for (const x of head) count[x.date] = (count[x.date] || 0) + 1;
  const date = bank.period ? Object.keys(count).sort((a, b) => count[b] - count[a] || (a < b ? 1 : -1))[0]
                           : head.map(x => x.date).sort().at(-1);
  // банк публикует «чужой валюты за свою» (HMRC, Казначейство): этот запрос и есть точные цифры
  if (bank.fkInv) {
    const rates = {};
    for (const x of head) if (x.date === date && x.rate > 0 && /^[A-Z]{3}$/.test(x.quote)) rates[x.quote] = [x.rate, 1];
    if (!Object.keys(rates).length) throw new Error('no rates');
    return { date, rates, inv: true };
  }
  if (st.fk && st.fk.date === date) return st.fk;
  const rates = {};
  for (const q of head.filter(x => x.date === date).map(x => x.quote)) {
    if (!/^[A-Z]{3}$/.test(q) || q === bank.cur) continue;
    const one = JSON.parse(await get(`${FK}/providers/${key}/rates?base=${q}&quotes=${bank.cur}&date=${date}`));   // 429 → пауза и выход
    const r = one.find(x => x.quote === bank.cur);
    if (r && r.rate > 0 && r.date === date) rates[q] = [r.rate, 1];
    await sleep(150);
  }
  if (!Object.keys(rates).length) throw new Error('no rates');
  return { date, rates, inv: false };
}

const hm = s => { const [h, m] = s.split(':'); return +h * 60 + +m; };
// окно публикации по местному времени банка
function window(bank) {
  if (bank.win) return bank.win.map(hm);
  if (bank.pub && bank.pub !== '00:00') return [hm(bank.pub) - 60, hm(bank.pub) + 150];
  return [hm('07:00'), hm('19:00')];   // курс на завтра публикуют днём; у прочих время неизвестно
}

const same = (a, b, cur) => Object.keys(a.rates).every(c => {
  const x = CB.localPerOne(a, cur, c), y = CB.localPerOne(b, cur, c);
  return y == null || Math.abs(x / y - 1) < 1e-9;
});

async function collect(bank, now) {
  const stFile = path.join(STATE, bank.id + '.json');
  const st = fs.existsSync(stFile) ? JSON.parse(fs.readFileSync(stFile, 'utf8')) : {};
  const z = CB.zoned(now, bank.tz);
  const [w0, w1] = window(bank);
  const due = FORCE || ONLY.length || (z.min >= w0 && z.min <= w1) || !st.ran || now - new Date(st.ran) >= 115 * 60e3;
  if (!due) return null;

  const got = [];
  for (const s of [...bank.src, ...(bank.srv || [])]) {
    try { got.push({ id: s.id, list: await fromSource(bank, s, now) }); }
    catch (e) { log(bank.id, s.id, '✗', e.message); }
  }
  // Frankfurter — когда свои источники ничего не дали (или их нет)
  if (bank.fk && !got.some(g => g.list.date <= z.date)) {
    try { st.fk = await fromFrankfurter(bank, st); got.push({ id: 'frankfurter', list: st.fk }); }
    catch (e) { log(bank.id, 'frankfurter', '✗', e.message); }
  }
  st.ran = now.toISOString();

  // прошлые листы тоже кандидаты: «завтрашний» из прошлого запуска сегодня может стать действующим
  const cands = [...got];
  if (st.cur) cands.push({ id: st.cur.src, list: st.cur, old: true });
  if (st.next) cands.push({ id: st.next.src, list: st.next, old: true });
  // самый свежий лист; при равной дате — полученный сейчас, а не из прошлого запуска
  const pick = f => cands.filter(f).sort((a, b) =>
    (a.list.date < b.list.date ? 1 : a.list.date > b.list.date ? -1 : 0) || (a.old ? 1 : 0) - (b.old ? 1 : 0))[0];
  const cur = pick(g => g.list.date <= z.date);
  const next = pick(g => g.list.date > z.date);
  if (!cur) { fs.writeFileSync(stFile, JSON.stringify(st)); log(bank.id, 'нет действующего листа'); return null; }

  // лист «проверен», если сегодня его подтвердил хотя бы один живой источник
  const seen = got.filter(g => g.list.date === cur.list.date && same(cur.list, g.list, bank.cur));
  const clash = got.filter(g => g.list.date === cur.list.date && !same(cur.list, g.list, bank.cur));
  if (clash.length) log(bank.id, '⚠ расходятся:', cur.id, 'vs', clash.map(g => g.id).join(','));
  const checked = seen.length ? now.toISOString() : (st.cur && st.cur.date === cur.list.date ? st.cur.checked : null);

  st.cur = { ...cur.list, src: seen[0]?.id || cur.id, checked };
  st.next = next ? { ...next.list, src: next.id } : null;
  fs.writeFileSync(stFile, JSON.stringify(st));

  const out = { v: 1, bank: bank.id, cur: bank.cur, date: st.cur.date, inv: st.cur.inv, rates: st.cur.rates,
    checked: st.cur.checked, src: st.cur.src, agree: seen.map(g => g.id) };
  if (st.next) out.next = { date: st.next.date, inv: st.next.inv, rates: st.next.rates };
  const file = path.join(OUT, 'cb', bank.id + '.json');
  fs.writeFileSync(file + '.tmp', JSON.stringify(out));
  fs.renameSync(file + '.tmp', file);
  log(bank.id, st.cur.date, Object.keys(st.cur.rates).length, 'вал.', st.cur.src, seen.length ? `✓${seen.length}` : 'не подтверждён',
    st.next ? `завтра ${st.next.date}` : '');
  return out;
}

const now = new Date();
for (const bank of cat.banks) {
  if (ONLY.length && !ONLY.includes(bank.id)) continue;
  try { await collect(bank, now); } catch (e) { log(bank.id, '✗', e.stack || e.message); }
}
// сводка: какие банки есть и на какую дату
const index = {};
for (const f of fs.readdirSync(path.join(OUT, 'cb'))) if (f.endsWith('.json') && f !== 'index.json') {
  try { const j = JSON.parse(fs.readFileSync(path.join(OUT, 'cb', f), 'utf8')); index[j.bank] = { date: j.date, checked: j.checked }; } catch {}
}
fs.writeFileSync(path.join(OUT, 'cb', 'index.json'), JSON.stringify({ v: 1, built: now.toISOString(), banks: index }));
