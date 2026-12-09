#!/usr/bin/env node
// Словарь поиска валют для всех трёх платформ: названия валют и стран на языках
// приложения (CLDR из ICU в Node), символы, коды стран (JDK), названия криптовалют
// (Coinbase), ручные дополнения из tools/search/extra.json. Нужны сеть и JDK 17:
//   node tools/gen-search.mjs
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';

const ROOT = path.dirname(path.dirname(new URL(import.meta.url).pathname));
const S = createRequire(import.meta.url)(path.join(ROOT, 'web/search.js'));
const OUT = ['web/search-data.json', 'app/src/main/assets/search-data.json', 'ios/FIXXE/Resources/search-data.json'];

const ctx = {};
vm.runInNewContext(fs.readFileSync(path.join(ROOT, 'web/currency-data.js'), 'utf8') +
  ';this.NAMES=NAMES;this.SYMBOLS=SYMBOLS;this.LANGUAGES=LANGUAGES;', ctx);
const extra = JSON.parse(fs.readFileSync(path.join(ROOT, 'tools/search/extra.json'), 'utf8'));
const places = JSON.parse(fs.readFileSync(path.join(ROOT, 'tools/search/places.json'), 'utf8'));   // tools/search/gen-places.mjs
const LANGS = [...ctx.LANGUAGES.map(([tag]) => tag), 'sr-Latn', 'sr-Cyrl', 'zh-Hant'];

const get = async url => { const r = await fetch(url); if (!r.ok) throw new Error(`${url}: ${r.status}`); return r.json(); };
const [er, fa, fr, faNames, cb] = await Promise.all([
  get('https://open.er-api.com/v6/latest/EUR'),
  get('https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@latest/v1/currencies/eur.json'),
  get('https://api.frankfurter.dev/v1/currencies'),
  get('https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@latest/v1/currencies.json'),
  get('https://api.coinbase.com/v2/currencies/crypto'),
]);
const cbNames = Object.fromEntries(cb.data.map(x => [x.code, x.name]));
const codes = [...new Set([...Object.keys(er.rates), ...Object.keys(fa.eur).map(c => c.toUpperCase()),
  ...Object.keys(fr), ...Intl.supportedValuesOf('currency')])].sort();
if (codes.length < 300) throw new Error(`мало валют: ${codes.length}`);

const java = process.env.JAVA_HOME ? path.join(process.env.JAVA_HOME, 'bin/java') :
  fs.existsSync('/opt/homebrew/opt/openjdk@17/bin/java') ? '/opt/homebrew/opt/openjdk@17/bin/java' : 'java';
const regions = { ...JSON.parse(execFileSync(java, [path.join(ROOT, 'tools/search/Regions.java')], { encoding: 'utf8' })),
  ...extra.regions };

const safe = f => { try { return f(); } catch { return undefined; } };
const dn = {}, rn = {};
for (const L of ['en', ...LANGS]) {
  dn[L] = new Intl.DisplayNames([L], { type: 'currency', fallback: 'none' });
  rn[L] = new Intl.DisplayNames([L], { type: 'region', fallback: 'none' });
}
const part = (L, c, display, n) => safe(() => new Intl.NumberFormat(L, { style: 'currency', currency: c, currencyDisplay: display })
  .formatToParts(n).find(p => p.type === 'currency')?.value);

const data = { v: 1, popular: extra.popular, c: {} };
let total = 0;
for (const c of codes) {
  let en = ctx.NAMES[c] || extra.names[c] || safe(() => dn.en.of(c)) || cbNames[c] || faNames[c.toLowerCase()] || '';
  if (en && S.codeKey(en) === c) en = '';   // «ORDI ORDI» в строке ни к чему
  const terms = [], seen = new Set();
  const add = (s, symbol) => {
    if (!s) return;
    const k = S.skel(s) + (/[\u0400-\u04FF]/.test(s) ? '|c' : '');   // «Србија» и «Srbija» — оба, для подсказки
    if (!k || S.codeKey(s) === c || seen.has(k)) return;
    if (symbol && (/^[a-z]$/i.test(s) || /^[A-Z]{3}$/.test(s))) return;   // «L», «R», «AED» — не символы для поиска
    seen.add(k); terms.push(s);
  };
  add(en);
  for (const L of ['en', ...LANGS]) {
    add(safe(() => dn[L].of(c)));
    for (const n of [1, 2, 5, 1.5]) add(part(L, c, 'name', n));
    add(part(L, c, 'symbol', 1), true); add(part(L, c, 'narrowSymbol', 1), true);
  }
  add(ctx.SYMBOLS[c], true);
  for (const a of extra.aliases[c] || []) add(a);
  const countries = [];
  for (const [r, [cur, a3]] of Object.entries(regions)) {
    if (cur !== c) continue;
    countries.push([r, a3, rn.en.of(r) || r]);
    for (const L of ['en', ...LANGS]) add(rn[L].of(r));
  }
  // разговорные названия стран, столицы и крупные города: «UK», «London», «Dubai»
  for (const [r] of countries) for (const t of places[r] || []) add(t);
  if (!en && terms.length === 0 && countries.length === 0) continue;
  const e = { n: en, t: terms };
  if (countries.length) e.k = countries;
  data.c[c] = e;
  total += terms.length;
}

const json = JSON.stringify(data);
for (const f of OUT) fs.writeFileSync(path.join(ROOT, f), json + '\n');
console.log(`валют ${Object.keys(data.c).length}, терминов ${total}, ${Math.round(json.length / 1024)} КБ`);
console.log(OUT.map(f => '-> ' + f).join('\n'));
