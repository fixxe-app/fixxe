#!/usr/bin/env node
// Каталог центробанков для приложений: tools/cb/banks.json → веб, Android, iOS.
// Без «srv» (источники только для сервера) — клиенту они не нужны.
import fs from 'node:fs';
import path from 'node:path';
const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../..');
const cat = JSON.parse(fs.readFileSync(path.join(ROOT, 'tools/cb/banks.json'), 'utf8'));
const out = { v: cat.v, banks: cat.banks.map(({ srv, ...b }) => b) };
const json = JSON.stringify(out) + '\n';
for (const f of ['web/cb-banks.json', 'app/src/main/assets/cb-banks.json', 'ios/FIXXE/Resources/cb-banks.json'])
  fs.writeFileSync(path.join(ROOT, f), json);
console.log(`${out.banks.length} банков, ${Math.round(json.length / 1024)} КБ → web, Android, iOS`);
