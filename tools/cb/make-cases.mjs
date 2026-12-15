#!/usr/bin/env node
// Общие проверки курса центробанка для трёх платформ: ответы источников из
// tools/cb/fixtures, ожидаемые даты и курсы — по web/cb.js (эталону).
// Ключевые значения сверены с официальными листами вручную (см. CHECKED).
//   node tools/cb/make-cases.mjs   → tools/cb/cases.json
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../..');
const CB = createRequire(import.meta.url)(path.join(ROOT, 'web/cb.js'));
const cat = JSON.parse(fs.readFileSync(path.join(ROOT, 'tools/cb/banks.json'), 'utf8'));
const FX = path.join(ROOT, 'tools/cb/fixtures');
const bank = id => cat.banks.find(b => b.id === id);
const spec = (b, s) => [...bank(b).src, ...(bank(b).srv || [])].find(x => x.id === s);
const text = (f, enc) => new TextDecoder(enc || 'utf-8').decode(fs.readFileSync(path.join(FX, f)));

const MAP = [['ecb.xml','ecb','ecb'],['lv.xml','ecb','bank.lv'],['nbs.xml','nbs','nbs'],['resenje.json','nbs','kurs.resenje'],
  ['cbr.xml','cbr','cbr'],['cbrj.json','cbr','cbr-xml-latest'],['nbp.json','nbp','nbp-api'],['nbp.xml','nbp','nbp-static'],
  ['cnb.json','cnb','cnb-api'],['bnr.xml','bnr','bnr'],['nbu.json','nbu','nbu'],['nbu2.json','nbu','nbu-site'],['nbrb.json','nbrb','nbrb'],
  ['nbg.json','nbg','nbg'],['nbk2.xml','nbk','nbk-date'],['nbk.xml','nbk','nbk-rss'],['tcmb.xml','tcmb','tcmb'],['tcmb.xml','tcmb-buy','tcmb'],
  ['boi.json','boi','boi'],['cbu.json','cbu','cbu-json'],['cbu.xml','cbu','cbu-xml'],['bnm.xml','bnm','bnm'],['nbrm.json','nbrm','nbrm'],
  ['cbbh.json','cbbh','cbbh-json'],['cbbh.xml','cbbh','cbbh-xml'],['nbt.xml','nbt','nbt'],['dn.xml','dn','dn'],['rb.json','rb','riksbank'],
  ['mnb.xml','mnb','mnb-soap'],['cba.xml','cba','cba-soap'],
  ['hmrc.json','hmrc','hmrc-api'],['bazg.xml','bazg','bazg'],['bcra.json','bcra','bcra'],
  ['bluelytics.json','blue','bluelytics'],['ambito-blue.json','blue','ambito'],
  ['bluelytics.json','blue-buy','bluelytics'],['ambito-blue.json','blue-buy','ambito'],
  ['bluelytics.json','blue-sell','bluelytics'],['ambito-blue.json','blue-sell','ambito']];
// значения, сверенные с официальными листами 08.12.2026 (местной валюты за 1 единицу)
const CHECKED = { nbs: { USD: 108.1902, EUR: 117.646 }, cbr: { USD: 83.2502, JPY: 0.517822 }, dn: { EUR: 7.4734 },
  ecb: { USD: 1 / 1.0865 }, 'tcmb-buy': { USD: 50.955 }, tcmb: { USD: (50.955 + 51.0468) / 2 }, cba: { USD: 358.94 },
  hmrc: { USD: 1 / 1.3158 }, bazg: { USD: 0.86169, JPY: 0.0053725 }, bcra: { USD: 1621 },
  // dólar blue 11.12.2026: покупка 1660, продажа 1680 (Ámbito, Bluelytics) — середина
  // «вы покупаете песо» — обменник покупает ваши доллары (compra), «продаёте песо» — продаёт доллары (venta)
  blue: { USD: 1670 }, 'blue-buy': { USD: 1660 }, 'blue-sell': { USD: 1680 } };

const extract = [];
for (const [file, b, s] of MAP) {
  const sp = spec(b, s), list = CB.extract(sp, text(file, sp.enc));
  const codes = Object.keys(list.rates);
  const pick = ['USD', 'EUR', 'JPY', 'GBP', 'CHF', 'IDR', 'KRW'].filter(c => codes.includes(c)).slice(0, 4);
  const check = Object.fromEntries(pick.map(c => [c, CB.localPerOne(list, bank(b).cur, c)]));
  for (const [c, v] of Object.entries(CHECKED[b] || {}))
    if (Math.abs(check[c] / v - 1) > 1e-12) throw new Error(`${b} ${c}: ${check[c]} ≠ официальным ${v}`);
  extract.push({ bank: b, src: s, file, date: list.date, count: codes.length, check });
}

const NOW = ['2026-12-05T12:00:00Z', '2026-12-06T12:00:00Z', '2026-12-07T05:00:00Z', '2026-12-07T09:00:00Z',
  '2026-12-08T06:00:00Z', '2026-12-08T08:00:00Z', '2026-12-08T14:00:00Z', '2026-12-08T16:00:00Z', '2026-12-08T20:00:00Z', '2026-12-08T22:30:00Z'];
const dates = [];
for (const b of ['cbr', 'nbs', 'ecb', 'nbg', 'nbt', 'nbu', 'boi', 'bcb', 'cbbh'])
  for (const now of NOW) dates.push({ bank: b, now, today: CB.zoned(new Date(now), bank(b).tz).date, expectedMin: CB.expectedMin(bank(b), new Date(now)) });

// курсы на срок: до какого дня действует лист и действует ли он «сейчас»
const valid = [];
for (const [b, date] of [['hmrc', '2026-12-01'], ['hmrc', '2026-02-01'], ['ust', '2026-09-30'], ['ust', '2026-10-15'],
    ['ust', '2026-12-31'], ['jpc', '2026-12-06'], ['cbic', '2026-12-04'], ['nbs', '2026-12-08']])
  valid.push({ bank: b, date, to: CB.validTo(bank(b), date) });
for (const [b, date, now] of [['hmrc', '2026-12-01', '2026-12-31T20:00:00Z'], ['hmrc', '2026-12-01', '2027-01-01T10:00:00Z'],
    ['ust', '2026-09-30', '2026-11-15T10:00:00Z'], ['ust', '2026-09-30', '2027-01-02T10:00:00Z'], ['jpc', '2026-12-06', '2026-12-12T10:00:00Z'],
    ['jpc', '2026-12-06', '2026-12-13T10:00:00Z'],
    // BAZG: пятничный лист действует сб–пн и датирован субботой; в понедельник утром он ещё действующий
    ['bazg', '2026-12-12', '2026-12-14T06:00:00Z'], ['bazg', '2026-12-12', '2026-12-15T06:00:00Z'],
    ['bazg', '2026-12-15', '2026-12-15T06:00:00Z']])
  valid.push({ bank: b, date, now, current: CB.isCurrent(bank(b), { date }, new Date(now)) });

const urls = [];
for (const [b, s] of [['cbr','cbr'],['nbu','nbu'],['cbu','cbu-json'],['nbrm','nbrm'],['cbbh','cbbh-json'],['cnb','cnb-api'],['hmrc','hmrc-api']])
  for (const now of ['2026-12-08T22:30:00Z', '2026-12-31T23:30:00Z'])
    urls.push({ bank: b, src: s, now, url: CB.fillUrl(spec(b, s).url, bank(b), new Date(now)) });

// Цепочка: ответы по точным адресам; адреса нет в списке — источник «не ответил»
const load = [];
async function scenario(name, b, now, files, serverFile) {
  const responses = {};
  for (const [s, file, pre] of files) {
    const sp = spec(b, s), d = new Date(now);
    if (sp.pre) {
      responses[CB.fillUrl(sp.pre.url, bank(b), d)] = pre;
      const found = text(pre).match(new RegExp(sp.pre.re))[1];
      responses[CB.fillUrl(sp.url, bank(b), d, found)] = file;
    } else responses[CB.fillUrl(sp.url, bank(b), d)] = file;
  }
  const fetchText = async (url, s) => { const f = responses[url]; if (!f) throw new Error('нет ответа'); return text(f, s && s.enc); };
  const server = async () => { if (!serverFile) throw new Error('нет сервера'); return JSON.parse(text(serverFile)); };
  let r;
  try { const l = await CB.load(bank(b), 'app', fetchText, server, new Date(now)); r = { date: l.date, src: l.src, current: l.current, n: Object.keys(l.rates).length }; }
  catch (e) { r = { error: true }; }
  load.push({ name, bank: b, now, responses, server: serverFile || null, expect: r });
}
const srv = JSON.parse(text('server.json'));
const after = h => new Date(Date.parse(srv.checked) + h * 3600e3).toISOString();
await scenario('первый источник', 'nbs', '2026-12-08T12:00:00Z', [['nbs', 'nbs.xml', 'nbs-page.html'], ['kurs.resenje', 'resenje.json']]);
await scenario('первый молчит — второй', 'nbs', '2026-12-08T12:00:00Z', [['kurs.resenje', 'resenje.json']]);
await scenario('лист вчерашний — сервер', 'nbs', '2026-12-09T12:00:00Z', [['nbs', 'nbs.xml', 'nbs-page.html']], 'server.json');
await scenario('оба молчат — сервер подтвердил недавно', 'tcmb-buy', after(1), [], 'server.json');
await scenario('всё старое — устаревший', 'tcmb-buy', after(24 * 5), [], 'server.json');
await scenario('ничего нет', 'tcmb-buy', after(1), [], null);
// праздник: нового листа нет нигде, сервер час назад это подтвердил — вчерашний действует
await scenario('праздник — сервер подтвердил', 'tcmb-buy', '2026-12-09T14:00:00Z', [], 'server-holiday.json');
// кривые строки с сервера отбрасываются (одно число, ноль, минус, строка), остальное — в дело
await scenario('сервер прислал кривые строки', 'tcmb-buy', after(1), [], 'server-bad.json');
await scenario('у сервера только кривые строки', 'tcmb-buy', after(1), [], 'server-junk.json');
await scenario('праздник, но сервер давно не проверял', 'tcmb-buy', '2026-12-09T18:00:00Z', [], 'server-holiday.json');

// Поиск банка в окне выбора (тот же движок, что поиск валют, словарь web/cb-search.json)
const SRCH = createRequire(import.meta.url)(path.join(ROOT, 'web/search.js'));
const sdata = JSON.parse(fs.readFileSync(path.join(ROOT, 'web/cb-search.json'), 'utf8'));
const sidx = SRCH.build(sdata), skeys = Object.keys(sdata.c).sort();
const WANT = { 'tur': 'TCMB', 'türk': 'TCMB', 'Турция': 'TCMB', 'merkez': 'TCMB', 'черногория': 'ECB', 'montenegro': 'ECB',
  'MNE': 'ECB', 'DE': 'ECB', 'srb': 'NBS', 'срб': 'NBS', 'србија': 'NBS', 'цб рф': 'CBR', 'kazakstan': 'NBK', 'izrail': 'BOI', 'еврозона': 'ECB',
  'UK': 'HMRC', 'great': 'HMRC', 'London': 'HMRC', 'Англия': 'HMRC', 'Dublin': 'ECB', 'Kyiv': 'NBU', 'Москва': 'CBR', 'Istanbul': 'TCMB' };
const search = [];
for (const [q, first] of Object.entries(WANT)) {
  const r = SRCH.search(sidx, q, skeys);
  if (r[0]?.code !== first) throw new Error(`поиск «${q}»: первым ${r[0]?.code}, ждали ${first}`);
  search.push({ q, first, hint: r[0].hint ?? null });
}
fs.writeFileSync(path.join(ROOT, 'tools/cb/cases.json'), JSON.stringify({ extract, dates, valid, urls, load, search }, null, 1) + '\n');
console.log(`разбор ${extract.length}, даты ${dates.length}, адреса ${urls.length}, цепочка ${load.length}`);
console.log(load.map(l => `  ${l.name}: ${JSON.stringify(l.expect)}`).join('\n'));
