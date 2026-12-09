#!/usr/bin/env node
// Разговорные названия стран, столицы и крупные города на языках приложения —
// для поиска валют и центробанков («UK», «England», «Англия», «London», «Dubai»).
// Источник — Wikidata (CC0), выгружается один раз; результат лежит в репозитории:
//   node tools/search/gen-places.mjs   → tools/search/places.json
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../..');
const OUT = path.join(ROOT, 'tools/search/places.json');
// языки приложения в обозначениях Wikidata (сербская латиница — sr-el)
const LANGS = ['en', 'ru', 'sr', 'sr-el', 'hr', 'bs', 'mk', 'bg', 'sl', 'cs', 'sk', 'pl', 'de', 'nl', 'da', 'nb', 'sv',
  'fi', 'et', 'lv', 'lt', 'fr', 'es', 'pt', 'it', 'ro', 'hu', 'el', 'sq', 'tr', 'ka', 'ar', 'he', 'fa', 'hi', 'th',
  'vi', 'id', 'ja', 'ko', 'zh', 'zh-hant'];
const IN = LANGS.map(l => `"${l}"`).join(',');
// разговорные названия стран — только английские и русские: на остальных языках
// Wikidata даёт в основном длинные официальные формы, они только засоряют поиск
const IN_ALT = '"en","ru"';
// короткие сокращения — только известные; прочие («AS», «BD», «VB») путаются с кодами стран
const SHORT = new Set(['UK', 'USA', 'UAE', 'DRC', 'PRC', 'ROC', 'KSA', 'RSA', 'США', 'ОАЭ', 'РФ', 'ЮАР', 'КНР', 'ДРК']);
// исторические и шуточные названия, которые только сбивают поиск
const DROP = new Set(['Choson', 'Silla', 'Merica', 'Murica', 'US of A', 'US of America', 'САСШ']);
// части страны, которых нет среди её названий в Wikidata
const EXTRA = { GB: ['England', 'Scotland', 'Wales', 'Northern Ireland', 'Англия', 'Шотландия', 'Уэльс', 'Северная Ирландия'] };

async function sparql(q) {
  const r = await fetch('https://query.wikidata.org/sparql?format=json&query=' + encodeURIComponent(q),
    { headers: { 'User-Agent': 'FIXXE-search-builder/1 (https://fixxe.app)', Accept: 'application/sparql-results+json' } });
  if (!r.ok) throw new Error('Wikidata ' + r.status);
  return (await r.json()).results.bindings.map(b => Object.fromEntries(Object.entries(b).map(([k, v]) => [k, v.value])));
}
// текущие страны и территории с кодом ISO 3166-1 (у распавшихся есть P576)
const COUNTRY = `?c wdt:P297 ?iso . FILTER NOT EXISTS { ?c wdt:P576 ?end }`;
const [alts, caps, cities] = await Promise.all([
  sparql(`SELECT ?iso ?t WHERE { ${COUNTRY} ?c skos:altLabel ?t . FILTER(LANG(?t) IN (${IN_ALT})) }`),
  sparql(`SELECT ?iso ?t WHERE { ${COUNTRY} ?c wdt:P36 ?x . ?x rdfs:label ?t . FILTER(LANG(?t) IN (${IN})) }`),
  // города от 2 млн жителей: столица не всегда самый известный город (Дубай, Стамбул, Сидней)
  sparql(`SELECT ?iso ?x ?p ?t WHERE { ${COUNTRY} VALUES ?type { wd:Q1637706 wd:Q1549591 wd:Q515 } ?x wdt:P17 ?c ; wdt:P31 ?type ; wdt:P1082 ?p . FILTER(?p >= 2000000)
          ?x rdfs:label ?t . FILTER(LANG(?t) IN (${IN})) }`),
]);

// Мусор в альтернативных названиях: цифры, скобки, эмодзи, исторические длинные формы.
// Короткие сокращения оставляем только заглавными латинскими: UK, UAE, USA, DRC.
const ok = t => t.length <= 30 && !/[\d()\[\]/:;,"«»'.]/.test(t) && !/\p{Extended_Pictographic}/u.test(t) &&
  (t.length > 3 || SHORT.has(t)) && !/ [A-Z] /.test(t);
// из городов — не больше пяти самых больших на страну (в Китае их иначе тысячи)
const top = {};
for (const { iso, x, p } of cities) (top[iso] ||= new Map()).set(x, Math.max(+p, top[iso].get(x) || 0));
const keep = new Set(Object.values(top).flatMap(m => [...m].sort((a, b) => b[1] - a[1]).slice(0, 5).map(([x]) => x)));
cities.splice(0, cities.length, ...cities.filter(c => keep.has(c.x)));
const places = {};
for (const [iso, ts] of Object.entries(EXTRA)) for (const t of ts) alts.push({ iso, t });
for (const { iso, t: raw } of [...alts, ...caps, ...cities]) {
  const t = raw.trim().replace(/^the /, '');   // «the UK» → «UK»
  if (!/^[A-Z]{2}$/.test(iso) || !ok(t) || DROP.has(t) || /^Greater /.test(t)) continue;   // «Greater Buenos Aires» мешал «Great Britain»
  (places[iso] ||= new Set()).add(t);
}
const out = Object.fromEntries(Object.keys(places).sort().map(k => [k, [...places[k]].sort()]));
fs.writeFileSync(OUT, JSON.stringify({ _: 'node tools/search/gen-places.mjs — Wikidata: разговорные названия стран (en, ru), столицы и города от 2 млн', ...out }, null, 0) + '\n');
console.log(`стран ${Object.keys(out).length}, названий ${Object.values(out).reduce((a, b) => a + b.length, 0)}, ${Math.round(fs.statSync(OUT).size / 1024)} КБ`);
