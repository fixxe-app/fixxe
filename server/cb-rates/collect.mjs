#!/usr/bin/env node
// rates.fixxe.app is FIXXE's private backend. Using it from any other app, website,
// script or service, for any purpose, is prohibited; only the official FIXXE apps may call it.
// Сборщик курсов центробанков для FIXXE: третий, последний шаг после двух
// источников, которые запрашивает сам телефон или браузер. Запускается таймером
// раз в 30 минут; банк в окне публикации опрашивается при каждом запуске, вне
// окна — раз в 2 часа. На каждый банк пишет OUT/cb/<id>.json:
//   { v, bank, cur, date, inv, rates: {CODE: [значение, единиц]}, next?, checked, src, agree }
// checked — когда сборщик последний раз видел этот лист у живого источника.
// Каждый банк собирается в отдельном процессе с пределом по времени: зависший
// или враждебный источник не останавливает остальные банки.
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';

const HERE = path.dirname(new URL(import.meta.url).pathname);
const CB = createRequire(import.meta.url)(path.join(HERE, 'cb.js'));
const cat = JSON.parse(fs.readFileSync(path.join(HERE, 'cb-banks.json'), 'utf8'));
const OUT = process.env.CB_OUT || '/var/www/fixxe-rates';
const STATE = process.env.CB_STATE || '/var/lib/fixxe-cb';
const FORCE = process.env.CB_FORCE === '1';           // опросить всех сейчас
const FOLLOW = process.env.CB_FOLLOW || '';           // второй сервер: брать файлы у первого (user@host)
const CHILD = process.argv[2] === '--bank';
const ONLY = CHILD ? [] : process.argv.slice(2);
const MAX_BYTES = 4 << 20, BANK_MS = 150e3;
const FK = 'https://api.frankfurter.dev/v2';
const UA = 'FIXXE-rates/1 (+https://fixxe.app)';

fs.mkdirSync(path.join(OUT, 'cb'), { recursive: true });
fs.mkdirSync(STATE, { recursive: true });
const sleep = ms => new Promise(r => setTimeout(r, ms));
const log = (...a) => console.log(new Date().toISOString().slice(11, 19), ...a);

// Отказ «слишком часто» (429/503): хост не трогаем час (или сколько просит
// Retry-After), при повторных — дольше, до 6 часов. Пауза общая для всех банков хоста.
// запись через временный файл и rename: оборванная запись не портит прежний файл
const writeJson = (file, obj) => { fs.writeFileSync(file + '.tmp', JSON.stringify(obj)); fs.renameSync(file + '.tmp', file); };
const readJson = file => { try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return {}; } };
const pauseFile = path.join(STATE, 'pause.json');
const pause = readJson(pauseFile);
class Paused extends Error {}
// Обрыв соединения повторяем один раз через 3 с: Эксимбанк Кореи рвёт первое
// соединение после паузы, следующее проходит. Ошибки сертификата не повторяем
async function fetchRetry(u, o) {
  try { return await fetch(u, o); } catch (e) {
    if (o.signal.aborted || /CERT|SIGNATURE|SELF_SIGNED/.test(e.cause?.code || '')) throw e;
    await sleep(3000); return fetch(u, o);
  }
}
const why = e => e.message + (e.cause?.code ? ' ' + e.cause.code : '');

async function get(url, s = {}) {
  const host = new URL(url).host, p = pause[host];
  if (p && Date.now() < p.until) throw new Paused(`${host}: пауза до ${new Date(p.until).toISOString().slice(11, 16)}`);
  const ctrl = new AbortController();
  // 30 с на запрос с повтором: тайм-аут подключения 10 с + пауза 3 с + полная вторая попытка
  const to = setTimeout(() => ctrl.abort(), 30000);
  try {
    // s.cookies: переадресации проходим сами и несём куки — балансировщик Эксимбанка Кореи
    // ставит куку и шлёт на тот же адрес, без неё — по кругу
    let r, jar = [], u = url;
    for (let hop = 0; ; hop++) {
      r = await fetchRetry(u, { signal: ctrl.signal, method: s.post ? 'POST' : 'GET', body: s.post, redirect: s.cookies ? 'manual' : 'follow',
        headers: { 'User-Agent': UA, ...(s.headers || {}), ...(jar.length ? { Cookie: jar.join('; ') } : {}) } });
      if (!s.cookies || r.status < 300 || r.status > 399 || hop >= 5) break;
      jar.push(...(r.headers.getSetCookie?.() || []).map(c => c.split(';')[0]));
      u = new URL(r.headers.get('location') || u, u).href;
    }
    if (r.status === 429 || r.status === 503) {
      const n = (p?.n || 0) + 1, ra = +r.headers.get('retry-after');
      const ms = Math.min(6 * 3600e3, Math.max(ra > 0 ? ra * 1e3 : 0, 3600e3 * 2 ** (n - 1)));
      pause[host] = { n, until: Date.now() + ms };
      writeJson(pauseFile, pause);
      throw new Error(`HTTP ${r.status}, пауза ${Math.round(ms / 60e3)} мин`);
    }
    if (p) { delete pause[host]; writeJson(pauseFile, pause); }
    if (!r.ok) throw new Error('HTTP ' + r.status);
    // ответ читаем потоком и обрываем после MAX_BYTES (распакованных): бомба не пройдёт
    const parts = []; let n = 0;
    for await (const c of r.body) { n += c.length; if (n > MAX_BYTES) { ctrl.abort(); throw new Error('ответ больше 4 МБ'); } parts.push(c); }
    const text = new TextDecoder(s.enc || 'utf-8').decode(Buffer.concat(parts));
    return s.full ? { text, headers: r.headers } : text;
  } finally { clearTimeout(to); }
}

// В опубликованный лист попадают только трёхбуквенные коды с конечными
// положительными числами в разумных пределах (1e999 → Infinity, 0, мусор — нет).
const okNum = (x, lo, hi) => Number.isFinite(x) && x >= lo && x <= hi;
function sane(list, bank) {
  const rates = {};
  for (const [c, r] of Object.entries(list.rates || {}))
    if (/^[A-Z]{3}$/.test(c) && c !== bank.cur && Array.isArray(r) && r.length === 2 && okNum(r[0], 1e-12, 1e12) && okNum(r[1], 1e-6, 1e9)) rates[c] = r;
  if (!Object.keys(rates).length) throw new Error('no sane rates');
  if (!/^\d{4}-\d\d-\d\d$/.test(list.date || '')) throw new Error('bad date');
  return { date: list.date, rates, inv: !!list.inv };
}

// ---- источники, которые разбираются только здесь (на клиентах их нет) ----
const cells = tr => [...tr.matchAll(/<t[dh]\b[^>]*>([\s\S]*?)<\/t[dh]>/gi)]
  .map(m => m[1].replace(/<[^>]+>/g, ' ').replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&').replace(/\s+/g, ' ').trim());
// Месяц словом (dateFmt с MMM/MMMM): английские и французские названия, «8th» → 8
const MONTHS = { jan: 1, feb: 2, fév: 2, fev: 2, mar: 3, apr: 4, avr: 4, may: 5, mai: 5, jun: 6, juin: 6, jul: 7, juil: 7,
  aug: 8, aoû: 8, aou: 8, sep: 9, oct: 10, nov: 11, dec: 12, déc: 12 };
function wordDate(s, fmt) {
  if (s == null) return null;
  if (!/MMM/.test(fmt || '')) return CB.parseDate(s, fmt);
  s = String(s).replace(/(\d)(st|nd|rd|th)\b/i, '$1').replace(/\p{L}+/u, w => {
    const k = w.toLowerCase(), n = MONTHS[k.slice(0, 4)] || MONTHS[k.slice(0, 3)];
    return n ? String(n) : w;
  });
  return CB.parseDate(s, fmt.replace(/MMMM|MMM/, 'MM'));
}
// число: dec "," — десятичная запятая и точки между тысячами («1.954,7240» у BCEAO)
const numDec = (x, dec) => dec === ',' && x != null ? CB.num(String(x).replace(/\./g, '').replace(',', '.')) : CB.num(x);
// дата из групп y/m/d; месяц числом или названием (es/en/fr): «Dic», «Setiembre», «déc.»
const RE_MONTHS = ['jan|ene', 'feb|fév|fev', 'mar', 'apr|abr|avr', 'may|mai', 'jun|juin', 'jul|juil', 'aug|ago|aoû|aou', 'sep|set', 'oct', 'nov', 'dec|dic|déc'];
function reDate(g) {
  const m = /^\d+$/.test(g.m) ? +g.m : RE_MONTHS.findIndex(p => new RegExp('^(' + p + ')', 'i').test(g.m)) + 1;
  const y = g.y.length === 2 ? 2000 + +g.y : +g.y, d = +g.d;
  if (!(m >= 1 && m <= 12 && d >= 1 && d <= 31 && y > 1990)) return null;
  return `${y}-${String(m).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
}
// Корея: на дату либо лист, либо пусто (выходной, праздник, ещё не вышел). Даты в ответе
// нет — идём от сегодня назад по будням, не больше 5 запросов; дата листа — запрошенная.
async function krBack(bank, s, now, parse) {
  let d = CB.zoned(now, bank.tz).date;
  for (let n = 0; n < 5; d = CB.addDays(d, -1)) {
    if (CB.dow(d) > 5) continue;
    n++;
    const rates = parse(await get(s.url.replace(/\{d:([^}]+)\}/g, (_, f) => CB.fmtDate(d, f)), s), d);
    delete rates[bank.cur];
    if (rates.USD) return { date: d, rates, inv: false };
  }
  throw new Error('no list in 5 business days');
}

const CUSTOM = {
  // таблица на сайте банка: номера ячеек кода, единиц и курса; дата — первое совпадение dateRe.
  // names — код по названию валюты в ячейке (без учёта регистра); codeRe — код из ячейки
  // (первая группа); dec — десятичная запятая; dateFmt может называть месяц словом
  async html(bank, s, now) {
    const t = await get(CB.fillUrl(s.url, bank, now), s);
    const names = s.names && Object.fromEntries(Object.entries(s.names).map(([k, v]) => [k.toLowerCase(), v]));
    const cre = s.codeRe && new RegExp(s.codeRe);
    const rates = {};
    for (const [tr] of t.matchAll(/<tr\b[\s\S]*?<\/tr>/gi)) {
      const c = cells(tr);
      let code = c[s.code];
      if (names) code = names[(code || '').toLowerCase()];
      if (cre) code = ((code || '').match(cre) || [])[1];
      if (!/^[A-Z]{3}$/.test(code || '') || rates[code]) continue;   // первая таблица на странице — основная
      const v = numDec(c[s.value], s.dec), u = s.unit != null ? numDec(c[s.unit], s.dec) : 1;
      if (v > 0 && u > 0) rates[code] = [v, u];
    }
    const m = t.match(new RegExp(s.dateRe, 'u'));
    if (!m) throw new Error('no date');
    return { date: wordDate(m[1], s.dateFmt), rates, inv: false };
  },
  // Курс по регулярным выражениям — когда в ответе нет кода валюты (Banguat, BCN, BCH),
  // дата с названием месяца или таблица не по силам html (Банк Албании, Банк Алжира).
  // s.re — строка с группами c (код, иначе s.codeConst), v и v2 (два — среднее покупки и
  // продажи), u (единиц, иначе s.units[код] или 1), y/m/d (дата строки). s.dateRe — дата
  // листа теми же группами; s.until обрезает текст (первая таблица страницы). {d:…} — в url
  // и post. Берётся самый свежий лист не позже сегодняшнего: завтрашний за сегодняшний не выдаём.
  async re(bank, s, now) {
    const fill = t => t && CB.fillUrl(t, bank, now);
    let t = await get(fill(s.url), { ...s, post: fill(s.post) });
    let listDate = null;
    if (s.dateRe) {
      const m = t.match(new RegExp(s.dateRe));
      if (!m) throw new Error('no date');
      listDate = reDate(m.groups);
      t = t.slice(m.index);
    }
    if (s.until) { const i = t.search(new RegExp(s.until)); if (i > 0) t = t.slice(0, i); }
    const today = CB.zoned(now, bank.tz).date, byDate = {};
    for (const m of t.matchAll(new RegExp(s.re, 'g'))) {
      const g = m.groups, d = g.d ? reDate(g) : listDate;
      if (!d || d > today) continue;
      const code = (g.c || s.codeConst || '').trim().toUpperCase();
      const xs = [g.v, g.v2].filter(x => x != null).map(CB.num);
      const v = +(xs.reduce((a, b) => a + b, 0) / xs.length).toFixed(10);
      const u = g.u ? CB.num(g.u) : (s.units?.[code] || 1);
      if (/^[A-Z]{3}$/.test(code) && v > 0 && u > 0) (byDate[d] ||= {})[code] ||= [v, u];
    }
    const date = Object.keys(byDate).sort().at(-1);
    if (!date) throw new Error('no rates');
    return { date, rates: byDate[date], inv: false };
  },
  // одна валюта по регулярному выражению с группами d (дата) и v (курс); thou — знаки
  // разделителя тысяч, которые убрать (у Банка Лаоса «22.505» — это 22 505 кипов)
  async rx(bank, s, now) {
    const t = await get(CB.fillUrl(s.url, bank, now), s);
    const m = t.match(new RegExp(s.re));
    if (!m || !m.groups) throw new Error('no match');
    let v = m.groups.v;
    if (s.thou) for (const ch of s.thou) v = v.split(ch).join('');
    const date = CB.parseDate(m.groups.d, s.dateFmt);
    if (!date) throw new Error('bad date ' + m.groups.d);
    return { date, rates: { [s.code]: [CB.num(v), s.unitConst || 1] }, inv: false };
  },
  // Банк Монголии: «день → {валюта: курс}» за 10 дней (POST); самый свежий не позже сегодня. SDR → XDR
  async bom(bank, s, now) {
    const today = CB.zoned(now, bank.tz).date;
    const d = JSON.parse(await get(`${s.url}?startDate=${CB.addDays(today, -10)}&endDate=${today}`,
      { ...s, post: '{}', headers: { ...(s.headers || {}), 'Content-Type': 'application/json' } }));
    const row = (Array.isArray(d.data) ? d.data : []).filter(r => /^\d{4}-\d\d-\d\d$/.test(r.RATE_DATE) && r.RATE_DATE <= today)
      .sort((a, b) => a.RATE_DATE < b.RATE_DATE ? 1 : -1)[0];
    if (!row) throw new Error('no rows');
    const rates = {};
    for (const [k, x] of Object.entries(row)) {
      const code = k === 'SDR' ? 'XDR' : k, v = CB.num(x);
      if (/^[A-Z]{3}$/.test(code) && v > 0) rates[code] = [v, 1];
    }
    return { date: row.RATE_DATE, rates, inv: false };
  },
  // Банк Уругвая: SOAP awsbcucotizaciones, группа 1 (по строке на валюту) за 10 дней;
  // разбор — общий xml из каталога, он сам берёт самый свежий день
  async bcu(bank, s, now) {
    const today = CB.zoned(now, bank.tz).date;
    const body = '<soapenv:Envelope xmlns:soapenv="http://schemas.xmlsoap.org/soap/envelope/" xmlns:cot="Cotiza"><soapenv:Body>' +
      '<cot:wsbcucotizaciones.Execute><cot:Entrada><cot:Moneda><cot:item>0</cot:item></cot:Moneda>' +
      `<cot:FechaDesde>${CB.addDays(today, -10)}</cot:FechaDesde><cot:FechaHasta>${today}</cot:FechaHasta><cot:Grupo>1</cot:Grupo>` +
      '</cot:Entrada></cot:wsbcucotizaciones.Execute></soapenv:Body></soapenv:Envelope>';
    return CB.extract(s, await get(s.url, { ...s, post: body, headers: { ...(s.headers || {}), 'Content-Type': 'text/xml; charset=utf-8' } }));
  },
  // ЦБ Восточных Карибов: месяц листов блоками div, свежий первым; валюта — по флагу страны (names)
  async eccb(bank, s, now) {
    const t = await get(CB.fillUrl(s.url, bank, now), s);
    const blk = t.split(/class="rates-date"/)[1];
    if (!blk) throw new Error('no list');
    const d = blk.replace(/<[^>]+>/g, ' ').match(/(\d{1,2}(?:st|nd|rd|th)?\s+\p{L}+\s+\d{4})/u);
    const rates = {};
    for (const m of blk.matchAll(/\bfi-([a-z]{2})\b[\s\S]*?<div class="value">\s*([\d.,]+)/g)) {
      const code = s.names[m[1]], v = CB.num(m[2]);
      if (code && v > 0 && !rates[code]) rates[code] = [v, 1];
    }
    return { date: d && wordDate(d[1].replace(/\s+/g, ' '), 'dd MMMM yyyy'), rates, inv: false };
  },
  // Сеульский брокер (SMBS), 매매기준율 — только http: «?USD=1,316.80&…&JPY=819.13&…&loading=ok&»;
  // за 100 единиц — валюты из s.u100. Юань у них только CNH — так и публикуем
  async smbs(bank, s, now) {
    return krBack(bank, s, now, t => {
      if (!/loading=ok/.test(t)) throw new Error('unexpected answer');
      const rates = {};
      for (const [, c, v] of t.matchAll(/[?&]([A-Z]{3})=([\d.,]+)(?=&)/g)) {
        const x = +v.replace(/,/g, ''); if (x > 0) rates[c] = [x, (s.u100 || []).includes(c) ? 100 : 1];
      }
      return rates;
    });
  },
  // Эксимбанк Кореи (https): та же 매매기준율 SMBS в столбце s.value, «JPY(100)» — единиц в
  // скобках, числа «1,321» без точки. Подтверждает http-лист SMBS
  async exim(bank, s, now) {
    return krBack(bank, s, now, (t, d) => {
      const m = t.match(/조회기준일\s*:\s*(\d{4}\.\d{2}\.\d{2})/);
      if (!m || CB.parseDate(m[1], 'yyyy.MM.dd') !== d) throw new Error('date mismatch');
      const rates = {};
      for (const [tr] of t.matchAll(/<tr\b[\s\S]*?<\/tr>/gi)) {
        const c = cells(tr), k = (c[0] || '').match(/^([A-Z]{3})(?:\s*\((\d+)\))?$/);
        const v = k && +String(c[s.value]).replace(/,/g, '');
        if (v > 0) rates[k[1]] = [v, k[2] ? +k[2] : 1];
      }
      return rates;
    });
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
    const r = await get(s.url + 'authentication/session.json', { full: true, headers: { Accept: 'application/json' } });
    const cookie = (r.headers.getSetCookie?.() || []).map(c => c.split(';')[0]).join('; ');
    const tok = JSON.parse(r.text).data?.csrfToken;
    if (!tok) throw new Error('no csrf token');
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

async function fromSource(bank, s, now) { return sane(await fromSource1(bank, s, now), bank); }
async function fromSource1(bank, s, now) {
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
// Полученные валюты копятся в st.fkPart: после сбоя или паузы продолжаем с места.
async function fromFrankfurter(bank, st, save) {
  const key = bank.fk.toLowerCase();
  const head = JSON.parse(await get(`${FK}/providers/${key}/rates?base=${bank.cur}`));
  if (!Array.isArray(head) || !head.length) throw new Error('empty');
  // у курсов на срок (Казначейство США) поправки идут отдельными датами — берём основной лист
  const count = {}; for (const x of head) count[x.date] = (count[x.date] || 0) + 1;
  const date = bank.period ? Object.keys(count).sort((a, b) => count[b] - count[a] || (a < b ? 1 : -1))[0]
                           : head.map(x => x.date).sort().at(-1);
  // банк публикует «чужой валюты за свою» (HMRC, Казначейство): этот запрос и есть точные цифры
  if (bank.fkInv) {
    const rates = {};
    for (const x of head) if (x.date === date) rates[x.quote] = [x.rate, 1];
    return sane({ date, rates, inv: true }, bank);
  }
  if (st.fk && st.fk.date === date) return st.fk;
  if (!st.fkPart || st.fkPart.date !== date) st.fkPart = { date, rates: {} };
  const rates = st.fkPart.rates;
  try {
    for (const q of head.filter(x => x.date === date).map(x => x.quote)) {
      if (!/^[A-Z]{3}$/.test(q) || q === bank.cur || rates[q]) continue;
      const one = JSON.parse(await get(`${FK}/providers/${key}/rates?base=${q}&quotes=${bank.cur}&date=${date}`));   // 429 → пауза и выход
      const r = Array.isArray(one) && one.find(x => x.quote === bank.cur);
      if (r && r.date === date) rates[q] = [r.rate, 1];
      await sleep(400);
    }
  } finally { save(); }
  const list = sane({ date, rates, inv: false }, bank);
  delete st.fkPart;
  return list;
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
// Доля валют, сдвинувшихся больше чем на 25% к прошлому листу (сбой разбора, подмена).
function jump(a, b, cur) {
  let n = 0, moved = 0;
  for (const c of Object.keys(a.rates)) {
    const x = CB.localPerOne(a, cur, c), y = CB.localPerOne(b, cur, c);
    if (y == null) continue;
    n++; if (Math.abs(x / y - 1) > 0.25) moved++;
  }
  return n >= 3 ? moved / n : 0;
}
const plain = s => /^http:/.test(s.url || '');

const stateFile = bank => path.join(STATE, bank.id + '.json');
// Опрашивать ли банк сейчас. Действующий лист, подтверждённый источником меньше
// 2 часов назад, не перезапрашиваем (клиенты верят серверу, пока checked < 3 ч).
function isDue(bank, st, now) {
  if (FORCE || ONLY.length) return true;
  if (!st.ran) return true;
  if (st.cur && st.cur.checked && CB.isCurrent(bank, st.cur, now) && now - new Date(st.cur.checked) < 110 * 60e3) return false;
  const z = CB.zoned(now, bank.tz), [w0, w1] = window(bank);
  return (z.min >= w0 && z.min <= w1) || now - new Date(st.ran) >= 115 * 60e3;
}

async function collect(bank, now) {
  const stFile = stateFile(bank);
  const st = readJson(stFile);
  const save = () => writeJson(stFile, st);
  const z = CB.zoned(now, bank.tz);

  // источники по порядку; хватает первого, давшего лист не старше уже известного.
  // Лист с http:// (без шифрования) публикуется, только если его подтвердил другой источник.
  const got = [];
  for (const s of [...bank.src, ...(bank.srv || [])]) {
    try {
      const list = await fromSource(bank, s, now);
      got.push({ id: s.id, list, plain: plain(s) });
      if (!plain(s) && (!st.cur || list.date >= st.cur.date)) break;
    } catch (e) { log(bank.id, s.id, '✗', why(e)); }
  }
  // Frankfurter — когда свои источники ничего надёжного не дали (или их нет)
  if (bank.fk && !got.some(g => !g.plain && g.list.date <= z.date)) {
    try { st.fk = await fromFrankfurter(bank, st, save); got.push({ id: 'frankfurter', list: st.fk }); }
    catch (e) { log(bank.id, 'frankfurter', '✗', why(e)); }
  }
  for (const g of got.filter(g => g.plain))
    if (!got.some(o => !o.plain && o.list.date === g.list.date && same(g.list, o.list, bank.cur))) {
      log(bank.id, g.id, '⚠ http-лист без подтверждения, не публикую'); got.splice(got.indexOf(g), 1);
    }
  // резкий скачок к прошлому листу без второго источника: публикуем, только если
  // тот же лист пришёл и в прошлый запуск (сбой разбора обычно не держится, девальвация держится)
  if (st.cur) for (const g of [...got]) {
    if (g.list.date <= st.cur.date || jump(g.list, st.cur, bank.cur) <= 0.3) continue;
    const twin = got.some(o => o !== g && o.list.date === g.list.date && same(g.list, o.list, bank.cur));
    const key = g.list.date + ':' + Object.keys(g.list.rates).length + ':' + JSON.stringify(Object.values(g.list.rates)[0]);
    if (twin || st.suspect === key) continue;
    log(bank.id, g.id, '⚠ скачок больше 25% у многих валют, жду подтверждения'); st.suspect = key; got.splice(got.indexOf(g), 1);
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
  if (!cur) { save(); log(bank.id, 'нет действующего листа'); return; }

  // лист «проверен», если сегодня его подтвердил хотя бы один живой источник
  const seen = got.filter(g => g.list.date === cur.list.date && same(cur.list, g.list, bank.cur));
  const clash = got.filter(g => g.list.date === cur.list.date && !same(cur.list, g.list, bank.cur));
  if (clash.length) log(bank.id, '⚠ расходятся:', cur.id, 'vs', clash.map(g => g.id).join(','));
  const checked = seen.length ? now.toISOString() : (st.cur && st.cur.date === cur.list.date ? st.cur.checked : null);

  st.cur = { ...cur.list, src: seen[0]?.id || cur.id, checked };
  st.next = next ? { ...next.list, src: next.id } : null;
  save();

  const out = { v: 1, bank: bank.id, cur: bank.cur, date: st.cur.date, inv: st.cur.inv, rates: st.cur.rates,
    checked: st.cur.checked, src: st.cur.src, agree: seen.map(g => g.id) };
  if (st.next) out.next = { date: st.next.date, inv: st.next.inv, rates: st.next.rates };
  writeJson(path.join(OUT, 'cb', bank.id + '.json'), out);
  log(bank.id, st.cur.date, Object.keys(st.cur.rates).length, 'вал.', st.cur.src, seen.length ? `✓${seen.length}` : 'не подтверждён',
    st.next ? `завтра ${st.next.date}` : '');
}

// Второй сервер: забрать готовые файлы у первого по SSH (ключ там пускает только
// на выдачу tar каталога cb). Принимаем свежую сводку (< 75 мин) и только файлы
// банков из каталога; иначе — собираем сами.
function follow(now) {
  const tmp = fs.mkdtempSync(path.join(STATE, 'pull-'));
  try {
    const r = spawnSync('ssh', ['-i', path.join(STATE, 'sync_key'), '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15',
      '-o', 'StrictHostKeyChecking=accept-new', '-o', `UserKnownHostsFile=${path.join(STATE, 'known_hosts')}`, FOLLOW],
      { timeout: 60e3, maxBuffer: 32 << 20 });
    if (r.status !== 0) throw new Error('ssh: ' + String(r.stderr || r.error).trim().slice(0, 200));
    const x = spawnSync('tar', ['-x', '--no-same-owner', '--no-same-permissions', '-C', tmp], { input: r.stdout, timeout: 30e3 });
    if (x.status !== 0) throw new Error('tar: ' + String(x.stderr).trim().slice(0, 200));
    const idx = readJson(path.join(tmp, 'cb', 'index.json'));
    if (!idx.built || now - new Date(idx.built) > 75 * 60e3) throw new Error('сводка первого сервера старая: ' + idx.built);
    const ids = new Set(cat.banks.map(b => b.id));
    let n = 0;
    for (const f of fs.readdirSync(path.join(tmp, 'cb'))) {
      const id = f.replace(/\.json$/, '');
      if (!f.endsWith('.json') || !ids.has(id)) continue;
      const j = readJson(path.join(tmp, 'cb', f));
      if (j.bank !== id || !j.rates) continue;
      writeJson(path.join(OUT, 'cb', f), j); n++;
    }
    log('взято у первого сервера:', n, 'банков');
    return n > 0;
  } catch (e) { log('✗ первый сервер:', e.message, '— собираю сам'); return false; }
  finally { fs.rmSync(tmp, { recursive: true, force: true }); }
}

const now = new Date();
if (CHILD) {
  const bank = cat.banks.find(b => b.id === process.argv[3]);
  try { await collect(bank, now); } catch (e) { log(bank.id, '✗', e.stack || e.message); }
  process.exit(0);
}
if (!(FOLLOW && !FORCE && !ONLY.length && follow(now))) {
  // давно не опрошенные — первыми: если запуск оборвётся, в следующий раз очередь сдвинется
  const banks = cat.banks.filter(b => !ONLY.length || ONLY.includes(b.id))
    .map(b => ({ b, st: readJson(stateFile(b)) })).filter(x => isDue(x.b, x.st, now))
    .sort((a, b) => (a.st.ran || '').localeCompare(b.st.ran || ''));
  for (const { b } of banks) {
    const r = spawnSync(process.execPath, [new URL(import.meta.url).pathname, '--bank', b.id],
      { stdio: 'inherit', timeout: BANK_MS, killSignal: 'SIGKILL', env: process.env });
    if (r.error || r.signal) log(b.id, '✗ остановлен по времени');
  }
}
// сводка: какие банки есть и на какую дату (по ней второй сервер видит, что данные свежие)
const index = {};
for (const f of fs.readdirSync(path.join(OUT, 'cb'))) if (f.endsWith('.json') && f !== 'index.json') {
  const j = readJson(path.join(OUT, 'cb', f)); if (j.bank) index[j.bank] = { date: j.date, checked: j.checked };
}
writeJson(path.join(OUT, 'cb', 'index.json'), { v: 1, built: now.toISOString(), banks: index });
