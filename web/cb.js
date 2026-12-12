// Курс центробанка: разбор источников по описанию из каталога cb-banks.json и
// проверка, что курс действует сегодня. Тот же код работает на сервере-сборщике
// (server/cb-rates); Android (CbRates.kt) и iOS (CbRates.swift) повторяют его,
// общие проверки — tools/cb/cases.json.
(function (root) {
  'use strict';

  // ---- маленький разборщик XML: браузерный DOMParser на сервере (Node) недоступен ----
  const ENT = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'" };
  const unent = s => s.replace(/&(#x[0-9a-f]+|#\d+|\w+);/gi, (m, e) =>
    e[0] === '#' ? String.fromCodePoint(e[1] === 'x' || e[1] === 'X' ? parseInt(e.slice(2), 16) : +e.slice(1))
      : (ENT[e] ?? m));
  const local = n => n.slice(n.indexOf(':') + 1);   // пространства имён не нужны

  function parseXml(s) {
    const doc = { n: '#doc', a: {}, c: [], t: '' };
    const stack = [doc];
    const re = /<!\[CDATA\[([\s\S]*?)\]\]>|<!--[\s\S]*?-->|<\?[\s\S]*?\?>|<!DOCTYPE[^>]*>|<(\/?)([\w:.-]+)((?:\s+[\w:.-]+\s*=\s*(?:"[^"]*"|'[^']*'))*)\s*(\/?)>|([^<]+)/g;
    let m;
    while ((m = re.exec(s))) {
      const top = stack[stack.length - 1];
      if (m[1] !== undefined) top.t += m[1];
      else if (m[6] !== undefined) top.t += unent(m[6]);
      else if (m[3]) {
        if (m[2]) { if (stack.length > 1) stack.pop(); continue; }
        const el = { n: local(m[3]), a: {}, c: [], t: '' };
        m[4].replace(/([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g, (_, k, v1, v2) => { el.a[local(k)] = unent(v1 ?? v2); });
        top.c.push(el);
        if (!m[5]) stack.push(el);
      }
    }
    return doc;
  }
  function* walk(el) { for (const c of el.c) { yield c; yield* walk(c); } }
  // поле элемента: "@attr", "." (свой текст) или имя дочернего элемента
  function xmlField(el, f) {
    if (f === '.') return el.t.trim();
    if (f[0] === '@') return el.a[f.slice(1)];
    const c = el.c.find(x => x.n === f);
    return c ? c.t.trim() : undefined;
  }
  // первое вхождение атрибута или элемента с таким именем во всём документе
  function xmlFind(doc, f) {
    for (const el of walk(doc)) {
      if (f[0] === '@') { if (el.a[f.slice(1)] !== undefined) return el.a[f.slice(1)]; }
      else if (el.n === f) return el.t.trim();
    }
  }

  // ---- JSON: путь вида "a.b"; "*" — значения объекта ----
  function jsonPath(o, p) {
    if (!p) return o;
    for (const k of p.split('.')) {
      if (o == null) return undefined;
      o = k === '*' ? Object.values(o) : o[k];
    }
    return o;
  }

  // ---- даты ----
  const pad = n => String(n).padStart(2, '0');
  // разбор по формату из yyyy MM dd; "iso" — начало строки YYYY-MM-DD
  function parseDate(s, fmt) {
    if (s == null) return null;
    s = String(s).trim();
    if (!fmt || fmt === 'iso') { const m = s.match(/^(\d{4})-(\d{2})-(\d{2})/); return m ? `${m[1]}-${m[2]}-${m[3]}` : null; }
    const order = [];
    const re = new RegExp('^' + fmt.replace(/[.*+?^${}()|[\]\\/]/g, '\\$&')
      .replace(/yyyy|MM|dd/g, t => { order.push(t); return t === 'yyyy' ? '(\\d{4})' : '(\\d{1,2})'; }));
    const m = s.match(re);
    if (!m) return null;
    const v = {}; order.forEach((t, i) => v[t] = +m[i + 1]);
    return `${v.yyyy}-${pad(v.MM)}-${pad(v.dd)}`;
  }
  function fmtDate(iso, fmt) {
    const [y, mo, d] = iso.split('-');
    return fmt.replace('yyyy', y).replace('yy', y.slice(2)).replace('MM', mo).replace('dd', d);
  }
  // дата и время в поясе банка: {date:'YYYY-MM-DD', min: минут с полуночи, dow: 1..7 (пн..вс)}
  function zoned(now, tz) {
    const p = {};
    for (const x of new Intl.DateTimeFormat('en-GB', { timeZone: tz, year: 'numeric', month: '2-digit',
      day: '2-digit', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' }).formatToParts(now)) p[x.type] = x.value;
    const date = `${p.year}-${p.month}-${p.day}`;
    return { date, min: +p.hour * 60 + +p.minute, dow: dow(date) };
  }
  const dow = iso => { const d = new Date(iso + 'T12:00:00Z').getUTCDay(); return d === 0 ? 7 : d; };
  const addDays = (iso, n) => { const d = new Date(iso + 'T12:00:00Z'); d.setUTCDate(d.getUTCDate() + n); return d.toISOString().slice(0, 10); };
  const hm = s => { const [h, m] = s.split(':'); return +h * 60 + +m; };

  // Самая ранняя дата листа, которую ещё можно считать действующей сегодня.
  // days — дни недели (1..7), на которые у банка бывают листы; pub — к какому
  // местному времени лист на сегодня обычно уже есть. Праздники здесь не
  // учитываются: в праздник оба источника клиента «устареют», и курс подтвердит сервер.
  function expectedMin(bank, now) {
    const z = zoned(now, bank.tz);
    let d = z.date;
    if (z.min < hm(bank.pub || '00:00')) d = addDays(d, -1);
    for (let i = 0; i < 7 && !String(bank.days || '12345').includes(String(dow(d))); i++) d = addDays(d, -1);
    return d;
  }

  // ---- разбор ответа по описанию источника ----
  const num = s => {
    if (s == null) return NaN;
    if (typeof s === 'number') return s;
    s = String(s).replace(/[\s ]/g, '');
    if (s.includes(',') && !s.includes('.')) s = s.replace(',', '.');
    else s = s.replace(/,/g, '');
    return s === '' ? NaN : +s;
  };
  // value: имя поля или "avg:поле1,поле2" (среднее, например покупки и продажи TCMB)
  function readValue(get, f) {
    if (f.startsWith('avg:')) {
      const xs = f.slice(4).split(',').map(k => num(get(k)));
      // без хвоста двоичной арифметики: 55.36485, а не 55.364850000000004
      return xs.some(isNaN) ? NaN : +(xs.reduce((a, b) => a + b, 0) / xs.length).toFixed(10);
    }
    return num(get(f));
  }

  // единица: поле unit, а если его в строке нет (у BNR multiplier только у HUF,
  // JPY и т. п.) — 1; unitConst — одна на весь лист (у Нацбанка Дании 100)
  function unitOf(get, f) {
    if (!f.unit) return f.unitConst || 1;
    const u = get(f.unit);
    if (u == null || u === '') return 1;
    const m = String(u).match(/^\s*([\d.,\s\u00a0]*\d)/);   // «1 USD», «100 JPY» → число в начале
    return m ? num(m[1]) : NaN;
  }

  // → { date, rates: {CODE: [значение, за сколько единиц]} } в направлении,
  // заданном у источника: inv=false — местной валюты за unit единиц чужой,
  // inv=true — чужой валюты за 1 единицу местной (как у ЕЦБ).
  function extract(spec, text) {
    const rows = [];
    let listDate = null;
    if (spec.xml) {
      const x = spec.xml;
      let doc = parseXml(text);
      // ответ SOAP с XML внутри строки (MNB): разбираем вложенный документ
      if (x.inner) doc = parseXml(xmlFind(doc, x.inner) || '');
      for (const el of walk(doc)) if (el.n === x.row) {
        const get = f => xmlField(el, f);
        rows.push({ code: get(x.code), v: readValue(get, x.value), u: unitOf(get, x),
          d: x.rowDate ? parseDate(get(x.rowDate), x.dateFmt) : null });
      }
      if (x.date) listDate = parseDate(xmlFind(doc, x.date), x.dateFmt);
    } else if (spec.json) {
      const j = spec.json, data = JSON.parse(text);
      let list = jsonPath(data, j.rows);
      // codeConst: источник отдаёт курс одной валюты одним объектом (dólar blue), код — из каталога
      if (list && !Array.isArray(list)) list = j.codeConst ? [list] : Object.values(list);
      for (const r of list || []) {
        const get = f => jsonPath(r, f);
        rows.push({ code: j.codeConst || get(j.code), v: readValue(get, j.value), u: unitOf(get, j),
          d: j.rowDate ? parseDate(get(j.rowDate), j.dateFmt) : null });
      }
      if (j.date) listDate = parseDate(jsonPath(data, j.date), j.dateFmt);
    } else throw new Error('unknown spec');

    // код и значение проверяются до выбора даты: служебная строка (у Riksbank
    // SEKETT = 1 с сегодняшней датой) не должна выбрать «самый свежий лист»
    const spec2 = spec.xml || spec.json;
    const cre = spec2.codeRe && new RegExp(spec2.codeRe);
    const good = [];
    for (const r of rows) {
      let code = r.code == null ? '' : String(r.code).trim();
      if (cre) { const m = code.match(cre); code = m ? m[1] : ''; }   // SEKUSDPMI → USD
      code = code.toUpperCase();
      if (/^[A-Z]{3}$/.test(code) && r.v > 0 && r.u > 0 && Number.isFinite(r.v) && Number.isFinite(r.u)) good.push({ ...r, code });
    }
    // у строк своя дата: берём только самый свежий лист, выбывшие валюты отбрасываем
    const rowDates = good.map(r => r.d).filter(Boolean).sort();
    const top = rowDates.at(-1);
    if (top) listDate = listDate || top;
    const rates = {};
    for (const r of good) if (!top || !r.d || r.d === top) rates[r.code] = [r.v, r.u];
    if (!listDate) throw new Error('no date');
    if (Object.keys(rates).length < 1) throw new Error('no rates');
    return { date: listDate, rates, inv: !!spec.inv };
  }

  // Сколько местной валюты за 1 единицу code (у местной — 1)
  function localPerOne(list, cur, code) {
    if (code === cur) return 1;
    const r = list.rates[code];
    if (!r) return null;
    return list.inv ? 1 / (r[0] / r[1]) : r[0] / r[1];
  }

  // адрес источника на сегодня по поясу банка; {1} — найденное предварительным запросом
  function fillUrl(tpl, bank, now, found) {
    const today = zoned(now, bank.tz).date;
    // {ws:…}/{we:…} — первый и последний день недели (вс–сб), как у таможни Японии
    const ws = addDays(today, -(dow(today) % 7));
    return tpl.replace(/\{d:([^}]+)\}/g, (_, f) => fmtDate(today, f))
      .replace(/\{ws:([^}]+)\}/g, (_, f) => fmtDate(ws, f)).replace(/\{we:([^}]+)\}/g, (_, f) => fmtDate(addDays(ws, 6), f))
      .replace('{1}', found ?? '');
  }

  // Действует ли лист сегодня: не из будущего и не старше ожидаемого
  // Последний день, когда лист действует, у курсов на срок (не на день):
  // month — до конца месяца; week — 7 дней; fortnight — до следующего листа
  // (обычно 2 недели); quarter — лист на конец квартала действует весь
  // следующий квартал, поправка внутри квартала — до его конца. У дневных — null.
  function validTo(bank, date) {
    const [y, m] = date.split('-').map(Number);
    const endOfMonth = (yy, mm) => { const d = new Date(Date.UTC(yy, mm, 0)); return d.toISOString().slice(0, 10); };
    switch (bank.period) {
      case 'month': return endOfMonth(y, m);
      case 'week': return addDays(date, 6);
      case 'fortnight': return addDays(date, 16);
      case 'quarter': {
        const qEnd = mm => Math.ceil(mm / 3) * 3;
        const isQEnd = date === endOfMonth(y, qEnd(m)) && m === qEnd(m);
        const em = isQEnd ? qEnd(m) + 3 : qEnd(m);
        return em > 12 ? endOfMonth(y + 1, em - 12) : endOfMonth(y, em);
      }
      default: return null;
    }
  }

  function isCurrent(bank, list, now) {
    const today = zoned(now, bank.tz).date;
    const to = validTo(bank, list.date);
    if (to) return list.date <= today && today <= to;
    return list.date <= today && list.date >= expectedMin(bank, now);
  }

  // Лист с сервера принимаем только целым по форме: строки «код → [значение, единиц]»
  // из двух конечных положительных чисел; кривые строки отбрасываем, пустой лист — ошибка.
  function sane(list) {
    const rates = {};
    for (const [c, r] of Object.entries((list && list.rates) || {}))
      if (/^[A-Z]{3}$/.test(c) && Array.isArray(r) && r.length === 2 &&
          r.every(x => typeof x === 'number' && Number.isFinite(x) && x > 0)) rates[c] = r;
    if (!Object.keys(rates).length || !/^\d{4}-\d\d-\d\d$/.test((list && list.date) || '')) throw new Error('bad list');
    return { ...list, rates, inv: !!list.inv };
  }

  // Источники, которые запрашивает сам клиент: первые два подходящих платформе.
  // where: 'web' (только с CORS) или 'app'.
  const clientSources = (bank, where) => bank.src.filter(s => s[where]).slice(0, 2);

  // Получить действующий курс банка: два источника с клиента, потом наш сервер.
  // fetchText(url, источник) → Promise<string> (кодировка — источник.enc); server(bankId) → Promise<лист в нашем формате>.
  async function load(bank, where, fetchText, server, now = new Date()) {
    let stale = null;
    for (const s of clientSources(bank, where)) {
      try {
        let found;
        if (s.pre) {
          const m = (await fetchText(fillUrl(s.pre.url, bank, now), s)).match(new RegExp(s.pre.re));
          if (!m) throw new Error('pre: not found');
          found = m[1];
        }
        const list = extract(s, await fetchText(fillUrl(s.url, bank, now, found), s));
        if (isCurrent(bank, list, now)) return { ...list, src: s.id, current: true };
        if (!stale || list.date > stale.date) stale = { ...list, src: s.id };
      } catch (e) { /* следующий источник */ }
    }
    try {
      const list = sane(await server(bank.id));
      // сервер видит несколько источников: если он недавно проверял и новее листа
      // нет нигде (праздник), его лист и есть действующий
      const fresh = list.checked && (now - new Date(list.checked)) < 3 * 3600e3;
      if (isCurrent(bank, list, now) || (fresh && list.date <= zoned(now, bank.tz).date))
        return { ...list, src: 'server', current: true };
      if (!stale || list.date > stale.date) stale = { ...list, src: 'server' };
    } catch (e) { /* без сервера */ }
    if (stale) return { ...stale, current: false };
    throw new Error('no rates');
  }

  const api = { sane, parseXml, parseDate, fmtDate, zoned, expectedMin, validTo, num, extract, localPerOne, fillUrl, isCurrent,
    clientSources, load, addDays, dow };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.FxCb = api;
})(this);
