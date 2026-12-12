#!/usr/bin/env node
// Живая проверка каталога центробанков: каждый источник каждого банка запрашивается
// и разбирается, курсы источников одного банка сверяются между собой.
//   node tools/cb/check.mjs [id ...]    — только эти банки
//   SAVE=dir node tools/cb/check.mjs    — сохранить сырые ответы (для разбора форматов)
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../..');
const CB = createRequire(import.meta.url)(path.join(ROOT, 'web/cb.js'));
const cat = JSON.parse(fs.readFileSync(process.env.CB_CATALOG || path.join(ROOT, 'tools/cb/banks.json'), 'utf8'));   // CB_CATALOG — проверить черновик каталога
const only = process.argv.slice(2);
const SAVE = process.env.SAVE;
const now = new Date();

async function get(url, enc, origin, s = {}) {
  const ctrl = new AbortController();
  const to = setTimeout(() => ctrl.abort(), 20000);
  try {
    const r = await fetch(url, { signal: ctrl.signal, method: s.post ? 'POST' : 'GET', body: s.post,
      // как сервер-сборщик: часть сайтов (Ámbito) отвечает 403 на User-Agent «node»
      headers: { 'User-Agent': 'FIXXE-rates/1 (+https://fixxe.app)', ...(s.headers || {}), ...(origin ? { Origin: 'https://fixxe.app' } : {}) } });
    if (!r.ok) throw new Error('HTTP ' + r.status);
    const cors = r.headers.get('access-control-allow-origin');
    const buf = await r.arrayBuffer();
    return { text: new TextDecoder(enc || 'utf-8').decode(buf), cors };
  } finally { clearTimeout(to); }
}

let bad = 0;
for (const bank of cat.banks) {
  if (only.length && !only.includes(bank.id)) continue;
  const res = [];
  for (const s of [...bank.src, ...(bank.srv || [])]) {
    const t0 = Date.now();
    try {
      let found;
      if (s.pre) {
        const p = await get(CB.fillUrl(s.pre.url, bank, now), s.enc, s.web);
        const m = p.text.match(new RegExp(s.pre.re));
        if (!m) throw new Error('pre: no match');
        found = m[1];
      }
      const url = CB.fillUrl(s.url, bank, now, found);
      const { text, cors } = await get(url, s.enc, s.web, s);
      if (SAVE) fs.writeFileSync(path.join(SAVE, `${bank.id}-${s.id}.txt`), text);
      const list = CB.extract(s, text);
      if (s.web && cors !== '*' && cors !== 'https://fixxe.app') throw new Error(`web, но CORS=${cors}`);
      res.push({ s, list });
      console.log(`  ${bank.id.padEnd(9)} ${s.id.padEnd(14)} ${list.date} ${String(Object.keys(list.rates).length).padStart(3)} вал.  ` +
        `${CB.isCurrent(bank, list, now) ? 'действует' : 'УСТАРЕЛ (ждём ≥ ' + CB.expectedMin(bank, now) + ')'}  ${Date.now() - t0} мс`);
    } catch (e) {
      bad++;
      console.log(`  ${bank.id.padEnd(9)} ${s.id.padEnd(14)} ✗ ${e.message}`);
    }
  }
  // источники одного банка за одну дату обязаны давать одни и те же курсы
  for (let i = 1; i < res.length; i++) {
    const a = res[0], b = res[i];
    if (a.list.date !== b.list.date) { console.log(`    ≠ даты: ${a.s.id} ${a.list.date} / ${b.s.id} ${b.list.date}`); continue; }
    const diff = [];
    for (const c of Object.keys(a.list.rates)) {
      const x = CB.localPerOne(a.list, bank.cur, c), y = CB.localPerOne(b.list, bank.cur, c);
      if (y != null && Math.abs(x / y - 1) > 1e-9) diff.push(`${c} ${x} ≠ ${y}`);
    }
    if (diff.length) { bad++; console.log(`    ✗ ${a.s.id} vs ${b.s.id}: ${diff.slice(0, 4).join('; ')}`); }
    else console.log(`    = ${a.s.id} и ${b.s.id} совпадают`);
  }
}
process.exit(bad ? 1 : 0);
