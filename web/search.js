// Поиск валют в окне «Добавить валюту». Такой же алгоритм — в Android (CurrencySearch.kt)
// и iOS (CurrencySearch.swift); общие проверки — tools/search/cases.json.
// Словарь search-data.json собирает tools/gen-search.mjs.
(function (root) {
  'use strict';

  const SPECIAL = { 'ß': 'ss', 'æ': 'ae', 'œ': 'oe', 'ø': 'o', 'ł': 'l', 'đ': 'd', 'ð': 'd', 'þ': 'th',
    'ı': 'i', 'ħ': 'h', 'ŧ': 't', 'ŋ': 'n', 'ʻ': '', 'ʼ': '' };
  // кириллица → латиница (русский, сербский, украинский, болгарский, македонский)
  const CYR = { 'а': 'a', 'б': 'b', 'в': 'v', 'г': 'g', 'ґ': 'g', 'д': 'd', 'ђ': 'dj', 'е': 'e', 'є': 'e',
    'ж': 'zh', 'з': 'z', 'ѕ': 'dz', 'и': 'i', 'і': 'i', 'ј': 'j', 'к': 'k', 'л': 'l', 'љ': 'lj', 'м': 'm',
    'н': 'n', 'њ': 'nj', 'о': 'o', 'п': 'p', 'р': 'r', 'с': 's', 'т': 't', 'ћ': 'c', 'у': 'u', 'ф': 'f',
    'х': 'h', 'ц': 'c', 'ч': 'ch', 'џ': 'dz', 'ш': 'sh', 'щ': 'sch', 'ъ': '', 'ы': 'y', 'ь': '', 'э': 'e',
    'ю': 'yu', 'я': 'ya' };
  const LAT_KEYS = "qwertyuiop[]asdfghjkl;'zxcvbnm,.`";
  const CYR_KEYS = 'йцукенгшщзхъфывапролджэячсмитьбюё';
  const LAYOUT = {};
  for (let i = 0; i < LAT_KEYS.length; i++) { LAYOUT[LAT_KEYS[i]] = CYR_KEYS[i]; LAYOUT[CYR_KEYS[i]] = LAT_KEYS[i]; }
  Object.assign(LAYOUT, { 'і': 's', 'ї': ']', 'є': "'" });   // украинская раскладка

  const CYR_RE = /[\u0400-\u04FF]/;
  const SEP = /[\p{P}\p{Z}\p{Cc}\p{Sk}\p{Sm}\p{So}]/u;

  // Регистр, диакритика, особые буквы, кириллица → латиница; знаки препинания → пробел
  function fold(s) {
    s = s.toLowerCase().normalize('NFD');
    let out = '';
    for (const ch of s) {
      if (/\p{M}/u.test(ch)) continue;
      const m = SPECIAL[ch] ?? CYR[ch];
      if (m !== undefined) out += m;
      else out += SEP.test(ch) ? ' ' : ch;
    }
    return out.split(' ').filter(Boolean).join(' ');
  }
  // Сравнимый вид: sh/zh/ch/kh/dj → одна буква, чтобы «шекель», «shekel» и «Šekel» совпали
  const skel = s => fold(s).replace(/sh|zh|ch|kh|dj/g, m => m === 'kh' ? 'h' : m[0]);
  const codeKey = s => fold(s).replace(/ /g, '').toUpperCase();
  const swapLayout = s => [...s.toLowerCase()].map(ch => LAYOUT[ch] ?? ch).join('');

  // Расстояние Дамерау — Левенштейна (смежная перестановка) не больше 1
  function within1(a, b) {
    const la = a.length, lb = b.length;
    if (Math.abs(la - lb) > 1) return false;
    let i = 0;
    while (i < la && i < lb && a[i] === b[i]) i++;
    if (i === la && i === lb) return true;
    if (la === lb) {
      if (a.slice(i + 1) === b.slice(i + 1)) return true;
      return i + 1 < la && a[i] === b[i + 1] && a[i + 1] === b[i] && a.slice(i + 2) === b.slice(i + 2);
    }
    return la > lb ? a.slice(i + 1) === b.slice(i) : a.slice(i) === b.slice(i + 1);
  }
  function fuzzyWord(q, w) {
    const n = q.length;
    if (w.length < Math.max(4, n - 1)) return false;   // «din» и прочие короткие слова — мимо
    return within1(q, w.slice(0, n)) || within1(q, w.slice(0, n + 1)) || within1(q, w.slice(0, n - 1));
  }
  // Длины — в UTF-16, как в Kotlin и Swift (utf16). Подстрока — с 3 знаков; в письменностях без пробелов (тайский, китайский, японский, корейский) — сразу
  const substrOk = q => q.length >= 3 || [...q].some(ch => ch.charCodeAt(0) >= 0x0E00);

  function build(data) {
    const pop = {};
    (data.popular || []).forEach((c, i) => pop[c] = i);
    const items = {};
    for (const [code, e] of Object.entries(data.c)) {
      const terms = e.t.map(orig => { const k = skel(orig); return { orig, k, sp: ' ' + k, words: k.split(' '), cyr: CYR_RE.test(orig) }; });
      items[code] = { code, name: e.n || '', nameKey: skel(e.n || ''), terms,
        countries: (e.k || []).map(([a2, a3, name]) => ({ a2, a3, name })) };
    }
    return { items, pop };
  }

  // Лучшее совпадение валюты с запросом: { rank, hint } или null.
  // 0 — код целиком, 1 — начало кода или код страны, 2 — название целиком,
  // 3 — начало слова, 4 — подстрока, 6 — одна опечатка
  function matchOne(it, q, qc, qCyr) {
    const C = it.code;
    if (qc) {
      if (C === qc) return { rank: 0 };
      if (C.startsWith(qc)) return { rank: 1 };
      for (const k of it.countries) if (k.a2 === qc || k.a3 === qc) return { rank: 1, hint: k.name };
    }
    if (!q) return null;
    let best = null;
    const sq = ' ' + q, sub = substrOk(q);
    for (const t of it.terms) {
      const r = t.k === q ? 2 : t.sp.includes(sq) ? 3 : (sub && t.k.includes(q)) ? 4 : 9;
      // при равенстве — написание той же азбукой, что и запрос: «srbija» → «Srbija», не «Србија»
      if (r < 9 && (!best || r < best.rank || (r === best.rank && t.cyr === qCyr && best.term.cyr !== qCyr))) best = { rank: r, term: t };
    }
    if (!best && qc.length >= 2 && C.includes(qc)) return { rank: 4 };
    if (!best && q.length >= 4 && !q.includes(' ')) {
      outer: for (const t of it.terms) for (const w of t.words) if (fuzzyWord(q, w)) { best = { rank: 6, term: t }; break outer; }
    }
    if (!best) return null;
    // название в строке и так объясняет находку
    const shown = best.term.k === it.nameKey || (' ' + it.nameKey).includes(sq) || (sub && it.nameKey.includes(q));
    return { rank: best.rank, hint: shown ? undefined : best.term.orig };
  }

  // валюта, которой нет в словаре, находится по коду
  const bare = code => ({ code, name: '', nameKey: '', terms: [], countries: [] });

  const LAYOUT_RANK = { 0: 5, 1: 5, 2: 5, 3: 7, 4: 8, 6: 9 };

  // Найденные коды по порядку: [{ code, hint }]; hint — почему нашлась (страна, другой язык, символ)
  function search(index, query, codes) {
    const raw = query.trim();
    if (!raw) return codes.map(code => ({ code }));
    const run = s => { const q = skel(s), qc = codeKey(s), qCyr = CYR_RE.test(s);
      return codes.map(c => matchOne(index.items[c] || bare(c), q, qc, qCyr)); };
    const found = run(raw);
    // Неверная раскладка (ЙЦУКЕН ↔ QWERTY) — только если сам запрос ничего толком не нашёл
    if (!found.some(m => m && m.rank <= 3)) {
      const alt = swapLayout(raw);
      if (alt !== raw.toLowerCase()) run(alt).forEach((m, i) => {
        if (!m) return;
        const r = LAYOUT_RANK[m.rank];
        if (!found[i] || r < found[i].rank) found[i] = { rank: r, hint: m.hint };
      });
    }
    const P = c => index.pop[c] ?? 1e6;
    return codes.map((code, i) => ({ code, m: found[i] })).filter(x => x.m)
      .sort((a, b) => a.m.rank - b.m.rank || P(a.code) - P(b.code) || (a.code < b.code ? -1 : a.code > b.code ? 1 : 0))
      .map(x => x.m.hint ? { code: x.code, hint: x.m.hint } : { code: x.code });
  }

  const api = { fold, skel, codeKey, swapLayout, within1, build, search };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.FxSearch = api;
})(this);
