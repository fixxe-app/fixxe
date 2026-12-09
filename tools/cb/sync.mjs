#!/usr/bin/env node
// Каталог центробанков для приложений: tools/cb/banks.json → веб, Android, iOS.
// Без «srv» (источники только для сервера) — клиенту они не нужны.
// Плюс словарь поиска cb-search.json в формате search-data.json (тот же поиск,
// что у валют): названия страны на всех языках приложения, коды страны, банк,
// местные названия (aliases.json); у ЕЦБ — все страны, где ходит евро.
// Нужен JDK 17 (коды стран из 3 букв): node tools/cb/sync.mjs
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../..');
const S = createRequire(import.meta.url)(path.join(ROOT, 'web/search.js'));
const cat = JSON.parse(fs.readFileSync(path.join(ROOT, 'tools/cb/banks.json'), 'utf8'));
const aliases = JSON.parse(fs.readFileSync(path.join(ROOT, 'tools/cb/aliases.json'), 'utf8'));
const places = JSON.parse(fs.readFileSync(path.join(ROOT, 'tools/search/places.json'), 'utf8'));   // tools/search/gen-places.mjs

const java = process.env.JAVA_HOME ? path.join(process.env.JAVA_HOME, 'bin/java') :
  fs.existsSync('/opt/homebrew/opt/openjdk@17/bin/java') ? '/opt/homebrew/opt/openjdk@17/bin/java' : 'java';
const regions = JSON.parse(execFileSync(java, [path.join(ROOT, 'tools/search/Regions.java')], { encoding: 'utf8' }));
const out = { v: cat.v, banks: cat.banks.map(({ srv, ...b }) => b) };
// банк на несколько стран (BCEAO, ECCB): страны — все, где ходит его валюта; клиенту они нужны,
// чтобы выбрать банк по умолчанию по региону телефона (Кот-д'Ивуар → BCEAO)
const zone = b => Object.keys(regions).filter(r => regions[r][0] === b.cur).sort();
for (const b of out.banks) if (b.multi) b.countries = zone(b);
const json = JSON.stringify(out) + '\n';
for (const f of ['web/cb-banks.json', 'app/src/main/assets/cb-banks.json', 'ios/FIXXE/Resources/cb-banks.json'])
  fs.writeFileSync(path.join(ROOT, f), json);

// --- словарь поиска ---
const ctx = {};
vm.runInNewContext(fs.readFileSync(path.join(ROOT, 'web/currency-data.js'), 'utf8') + ';this.LANGUAGES=LANGUAGES;', ctx);
// русское написание раньше прочих кириллических: из одинаково подходящих подсказкой станет первое
const LANGS = [...new Set(['en', 'ru', ...ctx.LANGUAGES.map(([t]) => t), 'sr-Latn', 'sr-Cyrl', 'zh-Hant'])];
const rn = Object.fromEntries(LANGS.map(L => [L, new Intl.DisplayNames([L], { type: 'region', fallback: 'none' })]));
const a3 = r => (regions[r] || [])[1] || '';
const safe = f => { try { return f(); } catch { return undefined; } };
// ключ в словаре — id без дефиса: поиск сравнивает запрос с ним как с «кодом»
const key = id => id.replace(/-/g, '').toUpperCase();
const data = { v: 1, popular: ['ecb', 'cbr', 'nbs', 'nbp', 'nbu', 'tcmb', 'tcmb-buy', 'nbk', 'nbg', 'boi'].map(key), c: {} };
for (const b of out.banks) {
  const countries = b.id === 'ecb' ? zone({ cur: 'EUR' }) : b.multi ? b.countries : [b.country];
  const terms = [], seen = new Set();
  const add = s => { if (!s) return; const k = S.skel(s) + (/[Ѐ-ӿ]/.test(s) ? '|c' : ''); if (!k || seen.has(k)) return; seen.add(k); terms.push(s); };
  // своё название страны (у Македонии — без «Северной») — и в поиске первым
  const en = (b.names && b.names.en) || safe(() => rn.en.of(b.country)) || b.name;
  add(en);
  for (const v of Object.values(b.names || {})) add(v);
  for (const r of countries) for (const L of LANGS) add(safe(() => rn[L].of(r)));
  for (const r of countries) for (const t of places[r] || []) add(t);   // «UK», «London», «Dubai»
  add(b.short); add(b.name); add(b.cur);
  for (const a of aliases[b.id] || []) add(a);
  data.c[key(b.id)] = { n: en, t: terms,
    k: countries.map(r => [r, a3(r), (r === b.country && b.names && b.names.en) || safe(() => rn.en.of(r)) || r]).filter(x => x[0] !== 'EU') };
}
const sj = JSON.stringify(data) + '\n';
for (const f of ['web/cb-search.json', 'app/src/main/assets/cb-search.json', 'ios/FIXXE/Resources/cb-search.json'])
  fs.writeFileSync(path.join(ROOT, f), sj);
console.log(`${out.banks.length} банков, ${Math.round(json.length / 1024)} КБ; словарь поиска ${Math.round(sj.length / 1024)} КБ → web, Android, iOS`);
