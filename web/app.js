'use strict';
const APP_VERSION = '1.81';

/* ---------- Persistence ---------- */
const store = {
  get(k, d){ try{ const v = localStorage.getItem('fixe.'+k); return v===null?d:JSON.parse(v);}catch(e){return d;} },
  set(k, v){ try{ localStorage.setItem('fixe.'+k, JSON.stringify(v)); }catch(e){} },
  del(k){ try{ localStorage.removeItem('fixe.'+k); }catch(e){} }
};

/* ---------- State ---------- */
let displayCurrencies = (()=>{
  const raw = store.get('currencies', DEFAULT_CURRENCIES.slice());
  const uniq = [...new Set(raw)];
  if (uniq.length !== raw.length) store.set('currencies', uniq); // чистим сохранённые дубли
  return uniq;
})();
let decimalPlaces = store.get('decimals', 0);
// округление сумм: true — вверх (показанной суммы точно хватит), false — к ближайшему
let roundUp = store.get('round_up', true);
// разделитель разрядов: 0 — нет, 1 — пробел, 2 — запятая
let grouping = store.get('grouping', 0);
// оформление: 0 — как в системе, 1 — светлое, 2 — тёмное
let theme = store.get('theme', 0);
let sourceMode = store.get('source', 0);          // 0=auto, 1..N — номер в SOURCES
// До 1.65 источников было три: 1 — ExchangeRate-API, 2 — F.A., 3 — Frankfurter.
// Теперь перед ними встали Coinbase и FXRatesAPI, и сохранённый выбор сдвигается
// на два — один раз, иначе у выбравшего «F.A.» молча включился бы FXRatesAPI.
function migrateSource(mode, ver){ return (ver < 2 && mode >= 1 && mode <= 3) ? mode + 2 : mode; }
{
  const ver = store.get('source_v', 1);
  if (ver < 2){ sourceMode = migrateSource(sourceMode, ver); store.set('source', sourceMode); store.set('source_v', 2); }
}
// null = ничего не выбрано → английский (дефолт всех платформ);
// 'system' = автоопределение по языку устройства
const SYSTEM_LANG = 'system';
let lang = store.get('lang', null);
let allRates = {};
// Курс центробанка — пункт после всех источников; какой банк — отдельно
let cbBankId = store.get('cb_bank', null);
let cbInfo = store.get('rates', null)?.cb || null;   // {id, date, current} показанного курса
let activeCurrency = displayCurrencies[0] || 'EUR';
// Стартовая сумма — не 1: единица читается как надпись «курс», а не как поле для ввода
const START_AMOUNT = 42;
let activeAmount = START_AMOUNT;
// Базовая строка — та, в которой последний раз ввели число; activeAmount — её
// сумма, все остальные считаются от неё. Без поправки это всегда строка с
// курсором (activeCurrency). С поправкой переход на другую строку базу не
// меняет: иначе процент прибавлялся бы при каждом переходе и числа уползали бы сами.
let baseCurrency = activeCurrency;

/* ---------- Поправка к курсу ---------- */
// Процент со знаком, на который изменены все пересчитанные суммы и строки
// курса: +1.5 — «заплачу больше», −1.5 — «получу меньше», 0 — выключено.
// Так сразу виден результат с учётом комиссии банка, маржи или потерь на переводе.
const ADJUST_RESET_MS = 4*60*60*1000;   // столько поправка живёт без использования
function clampAdjust(p){
  p = +p;
  return Number.isFinite(p) ? Math.min(99.99, Math.max(-99.99, Math.round(p*100)/100)) : 0;
}
// «+1.5%», «−2%»: знак всегда явный, минус настоящий (U+2212), разделитель — точка
function adjustLabel(p){
  p = clampAdjust(p);
  return (p < 0 ? '\u2212' : '+') + Math.abs(p).toFixed(2).replace(/\.?0+$/, '') + '%';
}
// Пора ли сбросить: не закреплена и приложением не пользовались дольше срока.
// Привязка ко времени, а не к «следующему запуску»: вкладка и установленное
// приложение живут неделями. Часы ушли назад — тоже сбрасываем: безопасное
// состояние — рыночный курс.
function shouldResetAdjust(pct, keep, leftAt, now){
  if (!pct || keep) return false;
  return now - leftAt > ADJUST_RESET_MS || now < leftAt;
}
let adjustPct = clampAdjust(store.get('adjust_pct', 0));
let adjustKeep = !!store.get('adjust_keep', false);
let adjustResetFrom = null;       // поправку только что сбросили: прежний процент — для «Вернуть»
const adjusted = () => adjustPct !== 0;
const adjustFactor = () => 1 + adjustPct/100;
const isAdjusted = code => adjusted() && code !== baseCurrency;   // все строки, кроме базовой
// Вкладка уходит с экрана — отсюда считаются сроки поправки и суммы; здесь же
// записывается сумма (как есть, без округления: 1.1239 вернётся 1.1239).
function markUsed(){
  store.set('adjust_left_at', Date.now());
  if (amountMemory !== MEMORY_SESSION && activeAmount > 0){
    store.set('saved_code', baseCurrency); store.set('saved_amount', activeAmount);
  } else forgetAmount();
}
function resetAdjustIfExpired(now){
  if (!shouldResetAdjust(adjustPct, adjustKeep, store.get('adjust_left_at', 0), now ?? Date.now())) return false;
  adjustResetFrom = adjustPct; adjustPct = 0; store.set('adjust_pct', 0);
  activeCurrency = baseCurrency;
  return true;
}
const adjustResetAtStart = resetAdjustIfExpired();   // давно не открывали — курсы снова рыночные

/* ---------- Сколько помнить введённую сумму ---------- */
// Выбор в настройках, так же на Android и iPhone. Сумма и строка, где её
// набрали, записываются, когда вкладка уходит с экрана; срок — от этого момента.
//   0 — пока приложение открыто: перезагрузили или закрыли — снова 1;
//   1, 2 — 12 / 24 часа: после перерыва дольше срока снова 1, даже без перезагрузки;
//   3 — всегда, пока сумму не поменяют.
// «Снова 1» — как при первом запуске: 1 в первой валюте списка.
const MEMORY_SESSION = 0, MEMORY_FOREVER = 3;
const MEMORY_KEYS = ['amount_memory_session', 'amount_memory_12h', 'amount_memory_24h', 'amount_memory_forever'];
const memoryLimit = mode => mode === 1 ? 12*60*60*1000 : mode === 2 ? 24*60*60*1000 : null;
// Возврат после перерыва: вышел ли срок. Часы ушли назад — тоже сброс.
function amountExpired(mode, leftAt, now){
  const l = memoryLimit(mode);
  return l !== null && (now - leftAt > l || now < leftAt);
}
// Холодный запуск: вернуть ли сумму, записанную при уходе с экрана в leftAt.
function restoreOnLaunch(mode, leftAt, now){
  return mode === MEMORY_FOREVER || (memoryLimit(mode) !== null && !amountExpired(mode, leftAt, now));
}
let amountMemory = Math.min(3, Math.max(0, +store.get('amount_memory', 1) || 0));
function forgetAmount(){ store.del('saved_code'); store.del('saved_amount'); }
function restoreAmount(now){
  if (!restoreOnLaunch(amountMemory, store.get('adjust_left_at', 0), now ?? Date.now())) return;
  const code = store.get('saved_code', null), amount = +store.get('saved_amount', 0);
  if (!displayCurrencies.includes(code) || !(amount > 0) || !Number.isFinite(amount)) return;
  activeCurrency = baseCurrency = code; activeAmount = amount;
}
restoreAmount();
// true — сбросили: экран нужно перерисовать
function resetAmountIfExpired(now){
  if (!amountExpired(amountMemory, store.get('adjust_left_at', 0), now ?? Date.now())) return false;
  const first = displayCurrencies[0];
  if (!first || (baseCurrency === first && activeCurrency === first && activeAmount === START_AMOUNT)) return false;
  activeCurrency = baseCurrency = first; activeAmount = START_AMOUNT;
  return true;
}
let currentSource = '';
let lastUpdated = '';
let fromCache = false;   // данные из кэша (сеть недоступна)
let stale = false;       // кэшу больше суток — курсы могли устареть
const CACHE_AGE_MS = 24*60*60*1000;

/* ---------- i18n ---------- */
function resolveLang(){
  if (lang && lang !== SYSTEM_LANG && I18N[lang]) return lang;
  if (lang === SYSTEM_LANG){
    const cands = (navigator.languages || [navigator.language || 'en']);
    for (const l of cands){
      const base = (l||'').toLowerCase().split('-')[0];
      if (I18N[base]) return base;
    }
  }
  return 'en'; // по умолчанию и при неизвестном языке устройства — English
}
function t(key, ...args){
  const L = resolveLang();
  let s = (I18N[L] && I18N[L][key]) || I18N.en[key] || key;
  s = s.replace(/%(\d+)\$[sd]/g, (_,n)=> args[+n-1] !== undefined ? args[+n-1] : '');
  return s;
}
function applyDir(){
  const L = resolveLang();
  document.documentElement.lang = L;
  document.documentElement.dir = RTL_LANGS.includes(L) ? 'rtl' : 'ltr';
  linkAbout();
}
// страница About — на том же языке, что и приложение
function aboutHref(){ return 'about/?lang=' + resolveLang() + themeParam('&'); }
// Тема, выбранная в приложении, — и на About, Privacy, Terms (они на другом сайте могут не знать о ней)
function themeParam(sep){ return theme === 1 ? sep + 'theme=light' : theme === 2 ? sep + 'theme=dark' : ''; }
const PRIVACY_URL = 'privacy.html';
// Надпись FIXXE и значок в шапке ведут на About
function linkAbout(){
  for (const id of ['brandAbout', 'logoAbout']){
    const a = document.getElementById(id);
    if (a) { a.href = aboutHref(); a.title = t('about_link'); }
  }
}

/* ---------- Currency helpers ---------- */
const esc = s => String(s).replace(/[&<>"']/g, ch=> ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'})[ch]);
const cName = c => NAMES[c] || c;
// название рядом с кодом: пусто, если названия нет (иначе дубль «BTC  BTC»)
const cDisplayName = c => NAMES[c] || searchIndex?.items[c]?.name || '';

// Словарь поиска (названия и страны на всех языках) — ~130 КБ, грузится, когда открывают окно «Добавить валюту»
let searchIndex = null, searchLoading = null;
function loadSearch(){
  return searchLoading ||= fetch('search-data.json?v=2').then(r=> r.json())
    .then(d=> { searchIndex = FxSearch.build(d); }).catch(()=> { searchLoading = null; });
}
const cFlag = c => FLAGS[c] || '🌐';
const cSym  = c => SYMBOLS[c] || c;

function fmtRate(r){
  if (r >= 10000) return r.toFixed(0);
  if (r >= 100)   return r.toFixed(2);
  if (r >= 1)     return r.toFixed(4);
  return r.toFixed(6);
}
// Умное округление вверх: выбранная точность — минимум, но если она искажает
// абсолютное значение больше чем на TOL (2%), добавляем знаки (мелкие валюты
// не превращаются в «1»).
function fmtAmount(v, up = roundUp){
  const n = decimalPlaces;
  if (v <= 0) return n===0 ? '0' : (0).toFixed(n);
  const TOL = 0.02;
  // вверх — показанная сумма не меньше настоящей; иначе к ближайшему.
  // Если точность искажает сумму больше чем на 2%, добавляем знаки.
  const rnd = d => { const f = Math.pow(10, d); return up ? Math.ceil(v*f - 1e-9)/f : Math.round(v*f)/f; };
  let d = n;
  while (d < 8 && Math.abs(rnd(d) - v) > TOL*v) d++;
  const r = rnd(d);
  return groupDigits(d===0 ? String(Math.round(r)) : r.toFixed(d));
}
// Группируем только целую часть. В поле, которое сейчас редактируют,
// группировки нет — она мешала бы набору и прыгала бы под курсором.
function applyTheme(){
  const root = document.documentElement;
  if (theme === 1)      root.setAttribute('data-theme','light');
  else if (theme === 2) root.setAttribute('data-theme','dark');
  else                  root.removeAttribute('data-theme');   // решает система
  // строка состояния браузера под цвет шапки
  const dark = theme===2 || (theme===0 && matchMedia('(prefers-color-scheme: dark)').matches);
  let meta = document.querySelector('meta[name="theme-color"]');
  if (!meta){ meta = document.createElement('meta'); meta.name='theme-color'; document.head.appendChild(meta); }
  meta.content = dark ? '#1E1E1E' : '#FFFFFF';
  linkAbout();
}

// Название источника не должно рваться переносом посередине
// («ExchangeRate-» / «API»): дефис в нём делаем неразрывным.
const nbHyphen = s => String(s).replace(/-/g, '\u2011');
// Короткое имя источника для строки статуса: в шапке мало места, и полное
// «ExchangeRate-API» вытесняет дату — строка обрывается многоточием. В
// настройках, где источник выбирают, имена остаются полными.
const shortSource = s => nbHyphen(({
  'FXRatesAPI':        'FXR-API',
  'ExchangeRate-API':  'ER-API',
  'Frankfurter (ECB)': 'Fra.ECB',
}[s]) || s);
// строка не должна начинаться с разделителя «·» — привязываем его к слову слева
const tidy = s => String(s).replace(/ · /g, '\u00A0· ');

function groupDigits(text){
  if (!grouping) return text;
  const sep = grouping===1 ? '\u00A0' : ',';   // неразрывный пробел, чтобы число не рвалось
  const dot = text.indexOf('.');
  const intPart = dot>=0 ? text.slice(0,dot) : text;
  const rest    = dot>=0 ? text.slice(dot)   : '';
  if (intPart.length <= 3) return text;
  return intPart.replace(/\B(?=(\d{3})+(?!\d))/g, sep) + rest;
}

// Разбор суммы. Те же правила на всех трёх платформах.
// Десятичный знак на цифровой клавиатуре зависит от региона: в России,
// Сербии, Германии это запятая. Поэтому запятую нельзя слепо считать
// разделителем разрядов, даже если он выбран, — иначе «1,5» молча станет 15.
//  - есть и точка, и запятая — десятичный знак тот, что правее;
//  - один знак встречается несколько раз — это разряды;
//  - одна запятая — десятичная, кроме случая, когда выбрана группировка
//    запятой и за ней ровно группы по три цифры («1,500» = 1500);
//  - пробелы и неразрывные пробелы — всегда разряды.
function parseAmount(s){
  let t = String(s).replace(/[\s  ]/g, '');
  const dot = t.lastIndexOf('.'), comma = t.lastIndexOf(',');
  if (dot >= 0 && comma >= 0){
    t = comma > dot ? t.replace(/\./g,'').replace(',', '.') : t.replace(/,/g,'');
  } else if (comma >= 0){
    const many = (t.match(/,/g) || []).length > 1;
    const thousands = grouping===2 && /^\d{1,3}(,\d{3})+$/.test(t);
    t = (many || thousands) ? t.replace(/,/g,'') : t.replace(',', '.');
  } else if ((t.match(/\./g) || []).length > 1){
    t = t.replace(/\./g,'');
  }
  const v = Number(t);
  return Number.isFinite(v) ? v : 0;
}

/* ---------- Rate sources (fallback chain) ---------- */
// Любой запрос к источнику: таймаут до заголовков ответа, тело не больше 2 МБ
// (по Content-Length — до чтения, по факту — после).
const NET_MAX = 2 << 20;
async function getText(url, ms = 8000, enc = 'utf-8'){
  const ctrl = new AbortController();
  const to = setTimeout(()=>ctrl.abort(), ms);
  try{
    const r = await fetch(url, {signal:ctrl.signal, cache:'no-store'});
    clearTimeout(to);
    if (!r.ok) throw new Error('HTTP '+r.status);
    if (+r.headers.get('content-length') > NET_MAX){ ctrl.abort(); throw new Error('too big'); }
    const buf = await r.arrayBuffer();
    if (buf.byteLength > NET_MAX) throw new Error('too big');
    return new TextDecoder(enc).decode(buf);
  } finally { clearTimeout(to); }
}
const getJson = async (url, ms) => JSON.parse(await getText(url, ms));
// Coinbase и FXRatesAPI отдают курсы строками и вперемешку с мусором: «0.8899»
// → число; нули, отрицательные и нечисловые значения отбрасываем.
const numRates = o => {
  const out = {};
  for (const k in o){ const v = +o[k]; if (v > 0 && Number.isFinite(v)) out[k.toUpperCase()] = v; }
  return out;
};
// Порядок = приоритет в режиме «Авто». Первые два — живые (обновляются раз в
// минуту и идут вплотную к среднерыночному курсу), остальные три обновляются
// раз в сутки и остаются запасными. Wise здесь нет: его адрес не разрешает
// запросы из браузера (CORS), он есть только в приложениях Android и iOS.
const SOURCES = [
  { name:'Coinbase', urls:['https://api.coinbase.com/v2/exchange-rates?currency=EUR'],
    parse:j => numRates(j.data.rates) },
  { name:'FXRatesAPI', urls:['https://api.fxratesapi.com/latest?base=EUR'],
    parse:j => { if(j.success!==true) throw 0; return numRates(j.rates); } },
  { name:'ExchangeRate-API', urls:['https://open.er-api.com/v6/latest/EUR'],
    parse:j => { if(j.result!=='success') throw 0; return numRates(j.rates); } },
  { name:'F.A.', urls:[
      'https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@latest/v1/currencies/eur.json',
      'https://latest.currency-api.pages.dev/v1/currencies/eur.json'],
    parse:j => numRates(j.eur) },
  // v2, курс ЕЦБ: [{date, base, quote, rate}]; v1 у Frankfurter устарел
  { name:'Frankfurter (ECB)', urls:['https://api.frankfurter.dev/v2/providers/ecb/rates?base=EUR'],
    parse:j => { const o={}; for (const x of j) o[x.quote]=x.rate; return { EUR:1, ...numRates(o) }; } },
];

// Метаданные источников для UI (индекс+1 = sourceMode при принудительном выборе)
const SOURCE_META = [
  { name:'Coinbase',         short:'Coinbase', color:'#5E35B1', site:'https://www.coinbase.com' },
  { name:'FXRatesAPI',       short:'FXRates',  color:'#00796B', site:'https://fxratesapi.com' },
  // подпись со ссылкой — условие бесплатного тарифа ExchangeRate-API
  { name:'ExchangeRate-API', short:'er-api', color:'#1565C0', site:'https://www.exchangerate-api.com', credit:true },
  { name:'F.A.',             short:'F.A.',   color:'#43A047', site:'https://github.com/fawazahmed0/exchange-api' },
  { name:'Frankfurter (ECB)',short:'ECB',    color:'#FB8C00', site:'https://frankfurter.dev' },
];
// Подпись в подвале — чьи курсы сейчас на экране. Пока курсов нет — прежняя.
// Подпись внизу — только у ExchangeRate-API: дословная и со ссылкой, это условие
// их бесплатного тарифа. У остальных источников подписи нет, их имя — вверху.
function attribution(){
  if (cbInfo) return null;   // у курса ЦБ источник назван в настройках и в окне ⓘ
  const m = SOURCE_META.find(s => s.name === currentSource);
  return m && m.credit ? { text: t('attribution'), href: m.site } : null;
}
// Наборы кодов валют по каждому источнику (какая валюта где есть)
let sourceCodes = { 'Coinbase':null, 'FXRatesAPI':null, 'ExchangeRate-API':null, 'F.A.':null, 'Frankfurter (ECB)':null };

// Списки кодов меняются редко: держим их сутки, грузим одним запросом на всех
// желающих, после неудачи пробуем снова не раньше чем через 10 минут.
const CODES_KEEP_MS = 24*3600e3, CODES_RETRY_MS = 10*60e3;
let codesLoading = null, codesTriedAt = 0;
function loadSourceCodes(){
  const c = store.get('source_codes', null);
  if (c && Date.now() - c.at < CODES_KEEP_MS && c.codes){
    for (const k in c.codes) sourceCodes[k] = c.codes[k] && new Set(c.codes[k]);
    return Promise.resolve();
  }
  if (codesLoading) return codesLoading;
  if (Date.now() - codesTriedAt < CODES_RETRY_MS) return Promise.resolve();
  codesTriedAt = Date.now();
  return codesLoading = loadSourceCodesNet().finally(()=>{
    codesLoading = null;
    // без F.A. набор не запоминаем; если не ответил другой источник — живёт 10 минут, а не сутки
    const full = Object.values(sourceCodes).every(Boolean);
    if (sourceCodes['F.A.']) store.set('source_codes', { at: full ? Date.now() : Date.now() - CODES_KEEP_MS + CODES_RETRY_MS,
      codes: Object.fromEntries(Object.entries(sourceCodes).map(([k, v]) => [k, v ? [...v] : null])) });
  });
}
async function loadSourceCodesNet(){
  const j = async (u,f)=>{ try{ return f(await getJson(u)); } catch(e){ return null; } };
  const up = d => Object.keys(d).map(k=>k.toUpperCase());
  const [cb,fx,a,b,c] = await Promise.all([
    j('https://api.coinbase.com/v2/exchange-rates?currency=EUR', d=> up(d.data.rates)),
    j('https://api.fxratesapi.com/latest?base=EUR', d=> d.success===true ? up(d.rates) : null),
    j('https://open.er-api.com/v6/latest/EUR', d=> d.result==='success'? Object.keys(d.rates):null),
    j('https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@latest/v1/currencies.json', d=> Object.keys(d).map(k=>k.toUpperCase()))
      .then(x=> x || j('https://latest.currency-api.pages.dev/v1/currencies.json', d=> Object.keys(d).map(k=>k.toUpperCase()))),
    j('https://api.frankfurter.dev/v2/providers/ecb/rates?base=EUR', d=> [...d.map(x => x.quote),'EUR']),
  ]);
  if (a) sourceCodes['ExchangeRate-API'] = new Set(a);
  if (b) sourceCodes['F.A.'] = new Set(b);
  if (c) sourceCodes['Frankfurter (ECB)'] = new Set(c);
  // Coinbase отдаёт 600+ кодов, большей частью мелкие крипто-токены, для
  // которых у нас нет ни названий, ни значков. В списке «Добавить валюту» от
  // живых источников остаётся только то, что знают справочные: список не
  // разбухает безымянными строками.
  const known = new Set([...(a||[]), ...(b||[]), ...(c||[])]);
  const keep = arr => known.size ? arr.filter(x => known.has(x)) : arr;
  if (cb) sourceCodes['Coinbase'] = new Set(keep(cb));
  if (fx) sourceCodes['FXRatesAPI'] = new Set(keep(fx));
}

// В каких источниках есть код (массив индексов SOURCE_META)
function sourcesWith(code){
  const out=[];
  SOURCE_META.forEach((s,i)=>{ if (sourceCodes[s.name] && sourceCodes[s.name].has(code)) out.push(i); });
  return out;
}

/* ---------- Курс центробанка ---------- */
// Официальный курс, действующий сегодня: два источника запрашивает сам браузер,
// третий — наш сборщик (server/cb-rates). Рыночными курсами не подменяется.
const CB_MODE = SOURCES.length + 1;
// rates.fixxe.app is FIXXE's private backend. Using it from any other app, website,
// script or service, for any purpose, is prohibited; only the official FIXXE apps may call it.
const CB_SERVER = 'https://rates.fixxe.app/cb/';
let cbCatalog = null;
async function loadCbCatalog(){
  if (!cbCatalog){ const r = await fetch('cb-banks.json?v=4'); cbCatalog = (await r.json()).banks; }
  return cbCatalog;
}
// Поиск банка тем же движком, что поиск валют (search.js): страна на любом из
// языков приложения, код страны, местные названия банка, опечатки, раскладка
let cbSearchIndex = null;
async function loadCbSearch(){
  if (!cbSearchIndex){ const r = await fetch('cb-search.json?v=2'); cbSearchIndex = FxSearch.build(await r.json()); }
  return cbSearchIndex;
}
const cbKey = id => id.replace(/-/g, '').toUpperCase();
const cbFetchText = (url, s) => getText(url, 8000, (s && s.enc) || 'utf-8');
// банк по умолчанию — страны из языка браузера, иначе ЕЦБ
function cbDefault(banks){
  const regions = (navigator.languages || [navigator.language]).map(l => (l.split('-')[1] || '').toUpperCase());
  // у банка на несколько стран (BCEAO, ECCB) — список countries
  for (const r of regions){ const b = banks.find(x => (x.country === r || (x.countries || []).includes(r)) && x.variant !== 'buying' && !(x.variant || '').startsWith('informal')); if (b) return b; }
  return banks.find(b => b.id === 'ecb');
}
// «8 дек.» — дата курса на языке интерфейса
function cbDay(iso){
  try { return new Intl.DateTimeFormat(resolveLang(), {day:'numeric', month:'short', timeZone:'UTC'}).format(new Date(iso + 'T12:00:00Z')); }
  catch(e){ return iso; }
}
const cbSelected = () => cbBank(cbBankId) || (cbCatalog && cbDefault(cbCatalog));
const cbBank = id => (cbCatalog || []).find(b => b.id === id);
// «TCMB (покупка)», «ESTV (налоговый)»: у некоторых стран несколько вариантов курса
const cbShort = b => b ? b.short + (b.variant ? ` (${t('cb_variant_' + b.variant)})` : '') : '';
// «8 дек.» у дневного курса, «1 дек. – 31 дек.» у курса на срок (месяц, неделя, квартал)
function cbPeriod(id, date){
  const b = cbBank(id), to = b && FxCb.validTo(b, date);
  return to ? `${cbDay(date)} – ${cbDay(to)}` : cbDay(date);
}
// Курс ЦБ меняется раз в день: пока запомненный лист действует, источники не
// трогаем вовсе (иначе каждый пользователь дёргал бы сайт банка раз в полчаса).
// Новый запрос — когда по расписанию банка пора выйти следующему листу, или
// запомненному больше 12 часов. После неудачи — растущая пауза; счётчик неудач
// хранится на диске по каждому банку, так что перезагрузка и новые вкладки его не сбрасывают.
const CB_KEEP_MS = 12*3600e3, CB_MIN_MS = 60e3, CB_BACKOFF = [2, 5, 15, 30].map(m => m*60e3);
async function cbList(bank){
  const now = new Date(), key = 'cb_cache_' + bank.id, tryKey = 'cb_try_' + bank.id;
  const c = store.get(key, null);
  const age = c ? now - c.at : Infinity;
  // по расписанию лист ещё действует, или сервер недавно подтвердил, что новее нет (праздник)
  if (c && age < CB_KEEP_MS && (FxCb.isCurrent(bank, c.list, now) || (c.list.current && age < 3600e3))) return c.list;
  // обновить не вышло — запомненный лист, но «действует» считаем заново: отметка при нём с прошлой
  // загрузки. Подтверждённый недавно действует и без расписания (праздник)
  const kept = () => ({ ...c.list, current: FxCb.isCurrent(bank, c.list, now) || (c.list.current && age < 3 * 3600e3) });
  const tr = store.get(tryKey, { n: 0, at: 0 });
  const wait = tr.n ? CB_BACKOFF[Math.min(tr.n, CB_BACKOFF.length) - 1] : (c ? CB_MIN_MS : 0);
  if (now - tr.at < wait){ if (c) return kept(); throw new Error('backoff'); }   // не чаще, чем можно
  store.set(tryKey, { n: tr.n, at: +now });
  try {
    const list = await FxCb.load(bank, 'web', cbFetchText, async id => JSON.parse(await cbFetchText(CB_SERVER + id + '.json')));
    store.set(tryKey, { n: list.current ? 0 : tr.n + 1, at: +now });
    store.set(key, { list, at: list.current || !c ? +now : c.at });
    return list;
  } catch (e) {
    store.set(tryKey, { n: tr.n + 1, at: +now });
    if (c) return kept();
    throw e;
  }
}
async function fetchCb(){
  const banks = await loadCbCatalog();
  const bank = cbBank(cbBankId) || cbDefault(banks);
  const list = await cbList(bank);
  // как у остальных источников: сколько единиц валюты за единицу опорной (тут — местной)
  const rates = { [bank.cur]: 1 };
  for (const c of Object.keys(list.rates)) rates[c] = 1 / FxCb.localPerOne(list, bank.cur, c);
  // Валют, которых нет в листе банка, — по рыночному курсу (обычная цепочка «Авто»),
  // через местную валюту банка; в строке помечено, что это не курс ЦБ.
  const market = [];
  if (displayCurrencies.some(c => rates[c] === undefined)) {
    try {
      const m = await fetchMarket(SOURCES);
      const base = m.rates[bank.cur];
      if (base) for (const c of Object.keys(m.rates)) if (rates[c] === undefined) { rates[c] = m.rates[c] / base; market.push(c); }
    } catch (e) { /* без рыночных — такие строки останутся без суммы */ }
  }
  // raw — курсы как их публикует банк, для строки «100 JPY = 51.7822 RUB»
  return { rates, source: 'cb:' + bank.id,
    cb: { id: bank.id, date: list.date, current: list.current, cur: bank.cur, inv: list.inv, raw: list.rates, market } };
}

async function fetchRates(){
  if (sourceMode === CB_MODE) return fetchCb();
  return fetchMarket((sourceMode>=1 && sourceMode<=SOURCES.length)
    ? [SOURCES[sourceMode-1], ...SOURCES.filter((_,i)=>i!==sourceMode-1)]
    : SOURCES);
}
async function fetchMarket(ordered){
  let lastErr;
  for (const src of ordered){
    for (const url of src.urls){
      try{
        const rates = src.parse(await getJson(url));
        if (Object.keys(rates).length < 2) throw new Error('too few');
        return { rates, source:src.name };
      }catch(e){ lastErr = e; }
    }
  }
  throw lastErr || new Error('no sources');
}

// Время курса для строки вверху: сегодня — только часы и минуты, иначе ещё день
// и месяц. Год не нужен: курсам старше суток строка всё равно говорит, что устарели.
function fmtTime(d){
  const pad = n => String(n).padStart(2,'0');
  const hm = `${pad(d.getHours())}:${pad(d.getMinutes())}`;
  if (d.toDateString() === new Date().toDateString()) return hm;
  let day;
  try { day = new Intl.DateTimeFormat(resolveLang(), {day:'numeric', month:'short'}).format(d); }
  catch(e){ day = `${d.getDate()} ${['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'][d.getMonth()]}`; }
  return `${day} ${hm}`;
}

// Курсы держим в кэше: без сети приложение всё равно считает,
// а если кэшу больше суток — интерфейс об этом предупреждает.
function cacheRates(rates, source, cb){
  store.set('rates', { rates, source, at: Date.now(), cb: cb || null });
}
function showCached(){
  const c = store.get('rates', null);
  if (!c || !c.rates || !Object.keys(c.rates).length) return false;
  allRates = c.rates; currentSource = c.source || ''; cbInfo = c.cb || null;
  lastUpdated = fmtTime(new Date(c.at));
  fromCache = true;
  stale = Date.now() - c.at > CACHE_AGE_MS;
  return true;
}

// Курсы обновляются раз в сутки: чаще раза в 10 секунд дёргать API незачем,
// а повторные нажатия во время запроса просто игнорируем.
let refreshing = false, lastFetchAt = 0;
const MIN_FETCH_INTERVAL = 10000;

let pendingForce = false;   // попросили принудительно, пока шёл запрос
const FORCE_GAP = 2000; let forceTimer = 0;

// После обновления курсов список строится заново, и поле, в котором
// человек как раз печатал, теряло фокус: клавиатура закрывалась посреди ввода.
function renderKeepingFocus(){
  const el = document.activeElement;
  const code = el && el.classList && el.classList.contains('amount')
             ? el.closest('.card')?.dataset.code : null;
  render();
  if (!code) return;
  const again = document.querySelector(`.card[data-code="${code}"] .amount`);
  if (!again) return;
  again.focus({preventScroll: true});
  const n = again.value.length; again.setSelectionRange(n, n);   // курсор в конец, не выделение
}

async function refresh(force){
  // пока запрос идёт, повторные нажатия игнорируем — но принудительный
  // не выбрасываем: его ответ нужен с новым источником
  if (refreshing){ if (force) pendingForce = true; return; }
  const since = Date.now() - lastFetchAt;
  if (!force && since < MIN_FETCH_INTERVAL) return;
  // принудительный (смена источника или банка) — тоже не чаще раза в 2 с: последний догонит
  if (force && since < FORCE_GAP){ clearTimeout(forceTimer); forceTimer = setTimeout(()=>refresh(true), FORCE_GAP - since); return; }
  refreshing = true; lastFetchAt = Date.now();
  $('#btnRefresh').classList.add('loading');
  setStatus(t('loading'));
  try{
    const { rates, source, cb } = await fetchRates();
    allRates = rates; currentSource = source; cbInfo = cb || null;
    lastUpdated = fmtTime(new Date());
    fromCache = false; stale = false;
    cacheRates(rates, source, cb);
    renderKeepingFocus();
  }catch(e){
    // сеть недоступна — считаем по последним известным курсам
    if (showCached()) renderKeepingFocus();
    else setStatus('⚠ ' + t('network_error'));
  }finally{
    refreshing = false;
    $('#btnRefresh').classList.remove('loading');
    if (pendingForce){ pendingForce = false; refresh(true); }
  }
}

/* ---------- Rendering ---------- */
const $ = s => document.querySelector(s);
const listEl = () => $('#list');

const ICON_INFO = '<svg viewBox="0 0 24 24" class="line info" aria-hidden="true"><path d="M21 12A9 9 0 1 1 3 12A9 9 0 1 1 21 12ZM12 16.5V11M12 7.6V7.5"/></svg>';
// текст статуса и значок «i»: строка нажимается и открывает пояснение о курсах
function setStatus(txt){
  const el = $('#status'); el.textContent = txt;
  if (lastUpdated) el.insertAdjacentHTML('beforeend', '\u00A0' + ICON_INFO);
}

// Иконки Material вместо символов «✕» и «⠿»: экранный диктор читал их как
// «знак умножения» и «шрифт Брайля», а рисовались они по-разному в каждом шрифте.
const ICON_CLOSE = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M19 6.41 17.59 5 12 10.59 6.41 5 5 6.41 10.59 12 5 17.59 6.41 19 12 13.41 17.59 19 19 17.59 13.41 12z"/></svg>';
const ICON_DRAG  = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M11 18a2 2 0 1 1-4 0 2 2 0 0 1 4 0zM9 10a2 2 0 1 0 0 4 2 2 0 0 0 0-4zm0-6a2 2 0 1 0 0 4 2 2 0 0 0 0-4zm6 4a2 2 0 1 0 0-4 2 2 0 0 0 0 4zm0 2a2 2 0 1 0 0 4 2 2 0 0 0 0-4zm0 6a2 2 0 1 0 0 4 2 2 0 0 0 0-4z"/></svg>';

function render(){
  applyDir();
  // Защита от дублей: чистим список и сохраняем, если что-то повторилось
  const uniq = [...new Set(displayCurrencies)];
  if (uniq.length !== displayCurrencies.length){ displayCurrencies = uniq; store.set('currencies', displayCurrencies); }
  // static labels
  $('#btnClear').textContent = t('clear');
  $('#btnAddText').textContent = t('add_currency');
  drawAdjustStrip();
  { const a = attribution(), el = $('#attribution');
    el.hidden = !a;
    if (a){ el.textContent = a.text; if (a.href) el.href = a.href; else el.removeAttribute('href'); } }
  if (lastUpdated){
    // ExchangeRate-API вверху не называем: у него своя подпись внизу
    const src = currentSource === 'ExchangeRate-API' ? '' : shortSource(currentSource);
    // у строк «офлайн» и «устарели» источник последний, после « · »
    const noSrc = x => src ? x : x.replace(/\s*·\s*$/, '');
    const el = $('#status');
    el.classList.toggle('adj', adjusted() && !stale && !fromCache);
    if (cbInfo){
      // у курса ЦБ важна дата, с которой он действует, а не время загрузки
      const day = cbPeriod(cbInfo.id, cbInfo.date), name = cbShort(cbBank(cbInfo.id)) || cbInfo.id.toUpperCase();
      const old = !cbInfo.current;
      setStatus(tidy(t(old ? 'cb_rate_old' : 'cb_rate_on', name, day) + (fromCache ? ' · ' + t('offline_short') : '')));
      el.style.color = old ? 'var(--stale)' : fromCache ? 'var(--offline)' : '';
    } else if (stale){
      setStatus(tidy(noSrc(t('rates_stale', lastUpdated, src))));
      el.style.color = 'var(--stale)';      // устаревшие курсы — заметно
    } else if (fromCache){
      setStatus(tidy(noSrc(t('rates_offline', lastUpdated, src))));
      el.style.color = 'var(--offline)';
    } else {
      // с поправкой курсы уже не рыночные — строка говорит правду
      setStatus(tidy([t(adjusted() ? 'adjusted_rates' : 'market_rate'), lastUpdated, src].filter(Boolean).join(' · ')));
      el.style.color = '';
    }
  }

  const list = listEl();
  list.innerHTML = '';
  if (Object.keys(allRates).length === 0) return;

  const pivot = allRates[baseCurrency] ? baseCurrency : 'EUR';
  const pivotRate = allRates[pivot] || 1;

  // в листе центробанка валюты может не быть: строка остаётся, суммы нет
  if (cbInfo && allRates[baseCurrency] === undefined){
    const first = displayCurrencies.find(c => allRates[c] !== undefined);
    if (first) baseCurrency = activeCurrency = first;
  }
  displayCurrencies.forEach(code => {
    const rInEur = allRates[code];
    if (rInEur === undefined && cbInfo){ list.appendChild(unlistedCard(code)); return; }
    if (rInEur === undefined) return;
    const converted = amountIn(code);
    const isActive = code === activeCurrency;

    const card = document.createElement('div');
    card.className = 'card' + (isActive?' active':'') + (cbInfo && cbInfo.market && cbInfo.market.includes(code) ? ' foreign' : '');
    card.dataset.code = code;

    // У активной строки подписи нет: курс валюты к себе самой равен единице
    // и ничего не сообщает, а что в ней вводят — видно по рамке.
    const rateText = rateTextFor(code, pivot, pivotRate);

    const r1 = document.createElement('div'); r1.className='row1';
    r1.innerHTML =
      `<button class="del" data-code="${code}" aria-label="${t('delete')}">${ICON_CLOSE}</button>`+
      `<span class="flag">${cFlag(code)}</span>`+
      `<span class="code">${code}</span>`+
      `<span class="spacer"></span>`+
      `<span class="sym">${cSym(code)}</span>`+
      `<input class="amount" inputmode="decimal" value="${fmtAmount(converted)}" placeholder="0">`+
      `<button class="handle" data-code="${code}" aria-label="${t('reorder')}" title="${t('reorder')}">${ICON_DRAG}</button>`;

    const r2 = document.createElement('div'); r2.className='row2';
    r2.innerHTML = `<span class="name">${cDisplayName(code)}</span><span class="rate">${rateText}</span>`;

    card.appendChild(r1); card.appendChild(r2);
    markRate(card, r2.querySelector('.rate'), code, rateText);

    const input = r1.querySelector('.amount');
    if (!isActive) input.value = fmtAmount(converted);
    input.addEventListener('focus', ()=>{
      // Сумму берём по текущему состоянию, а не из замыкания: `converted`
      // посчитан при создании строки и с тех пор мог устареть — recompute()
      // обновляет только показанное значение. Из-за этого клик по строке
      // пересчитывал всё от давно неактуального числа.
      // Без поправки строка с курсором сразу становится базой — как было
      // всегда. С поправкой база остаётся прежней, пока в этой строке не
      // наберут число: суммы при переходах не меняются.
      if (!adjusted()){
        activeAmount = amountIn(code);   // считаем ДО смены базы
        baseCurrency = code;
      }
      activeCurrency = code; input.select();
      markActive(code);
      // Клавиатура выезжает не мгновенно: подтягиваем строку, когда список
      // уже ужался, иначе прокрутка посчитается по старой высоте.
      setTimeout(()=>card.scrollIntoView({block:'center', behavior:'smooth'}), 320);
    });
    input.addEventListener('input', ()=>{
      activeCurrency = code; baseCurrency = code;      // настоящий ввод: эта строка теперь база
      activeAmount = parseAmount(input.value);
      recompute();
    });
    r1.querySelector('.del').addEventListener('click', e=>{ e.stopPropagation(); confirmDelete(code); });
    attachDrag(r1.querySelector('.handle'), card);

    list.appendChild(card);
    fitAmount(input);   // мерить можно только в документе
  });
}

// Строка валюты, которой нет в листе центробанка: без суммы, с пояснением
function unlistedCard(code){
  const card = document.createElement('div');
  card.className = 'card unlisted'; card.dataset.code = code;
  const b = cbBank(cbInfo.id);
  card.innerHTML =
    `<div class="row1"><button class="del" data-code="${code}" aria-label="${t('delete')}">${ICON_CLOSE}</button>`+
    `<span class="flag">${cFlag(code)}</span><span class="code">${code}</span><span class="spacer"></span>`+
    `<span class="sym">${cSym(code)}</span><input class="amount" value="—" disabled aria-disabled="true">`+
    `<button class="handle" data-code="${code}" aria-label="${t('reorder')}" title="${t('reorder')}">${ICON_DRAG}</button></div>`+
    `<div class="row2"><span class="name">${cDisplayName(code)}</span><span class="rate">${t('cb_not_listed', b ? b.short : '')}</span></div>`;
  card.querySelector('.del').addEventListener('click', e=>{ e.stopPropagation(); confirmDelete(code); });
  attachDrag(card.querySelector('.handle'), card);
  return card;
}

// Длинная сумма («150 000 000») уменьшается, а не обрезается. Пока число
// влезает — обычный размер; не влезает — шрифт меньше ровно настолько, чтобы
// влезло, но не меньше половины. Правило то же, что на Android и iOS.
const AMOUNT_MIN_FACTOR = 0.5;
function amountFitSize(base, widthAtBase, available){
  if (widthAtBase <= available || widthAtBase <= 0 || available <= 0) return base;
  return Math.max(base * AMOUNT_MIN_FACTOR, base * available / widthAtBase);
}
function fitAmount(input){
  input.style.fontSize = '';                        // мерить при обычном размере
  const room = input.clientWidth;
  const wide = input.scrollWidth;                   // ширина числа целиком
  if (wide <= room) return;
  const base = parseFloat(getComputedStyle(input).fontSize);
  let size = amountFitSize(base, wide, room - 2);   // 2 px — под курсор
  input.style.fontSize = size + 'px';
  // ширина текста не строго пропорциональна размеру: добрать, если не влезло
  for (let i = 0; i < 3 && input.scrollWidth > room && size > base * AMOUNT_MIN_FACTOR; i++){
    size = Math.max(base * AMOUNT_MIN_FACTOR, size * (room - 2) / input.scrollWidth);
    input.style.fontSize = size + 'px';
  }
}
// Поле суммы гибкое: окно сузили (поворот, разделение экрана) — поле стало
// уже, и суммы надо подогнать заново, иначе длинная обрежется.
{
  let pending = false;
  window.addEventListener('resize', ()=>{
    if (pending) return;
    pending = true;
    setTimeout(()=>{ pending = false; document.querySelectorAll('.card .amount').forEach(fitAmount); }, 50);
  });
}

// Экранная клавиатура на телефоне.
//
// #app прибит к окну (position:fixed), а окно при выезде клавиатуры не
// меняется — поэтому клавиатура просто накрывает нижние строки, включая ту,
// в которую сейчас вводят сумму. visualViewport знает настоящую видимую
// высоту, по ней и сжимаем контейнер; список внутри него ужимается сам.
if (window.visualViewport){
  const vv = window.visualViewport;
  const app = document.getElementById('app');
  const fit = ()=>{
    // Масштаб — это не клавиатура: при увеличении пальцами видимая область
    // тоже становится меньше, и без этой проверки окно ужималось бы вдвое.
    const rs = document.documentElement.style;
    if (Math.abs(vv.scale - 1) > 0.01){ app.style.top = app.style.bottom = ''; rs.removeProperty('--vv-top'); rs.removeProperty('--vv-bottom'); return; }
    const hidden = Math.max(0, window.innerHeight - vv.height - vv.offsetTop);
    rs.setProperty('--vv-top', vv.offsetTop + 'px');      // окна (.overlay) — тоже над клавиатурой
    rs.setProperty('--vv-bottom', hidden + 'px');
    // iOS Safari при выезде клавиатуры ещё и сдвигает видимую область вниз
    // (offsetTop > 0) — без верхнего отступа шапка уезжала бы за край.
    app.style.top    = vv.offsetTop > 0 ? vv.offsetTop + 'px' : '';
    app.style.bottom = hidden > 0 ? hidden + 'px' : '';
  };
  vv.addEventListener('resize', fit);
  vv.addEventListener('scroll', fit);
  fit();
}

// Сколько сейчас в указанной валюте — по текущей активной сумме.
// Считается из курсов, а не из того, что написано в поле: показанное
// значение округлено, и перенос его в расчёт сдвигал бы суммы при каждом
// переключении строк.
function amountIn(code){
  if (code === baseCurrency) return activeAmount;       // у базовой — ровно то, что ввели
  const rate = allRates[baseCurrency] || 1;
  const inEur = rate ? activeAmount / rate : 0;
  return inEur * (allRates[code] ?? 0) * adjustFactor();
}
// Строка курса под суммой. С поправкой — помечается и для экранного диктора.
function rateTextFor(code, pivot, pivotRate){
  // курс ЦБ показываем так, как его публикует банк: к местной валюте, его единицами и знаками
  if (cbInfo && cbInfo.raw && !adjusted()){
    const r = cbInfo.raw[code];
    if (code === cbInfo.cur) return '';
    if (!r){
      if (!allRates[code] || !allRates[cbInfo.cur]) return '';
      const b = cbBank(cbInfo.id);
      return `1 ${code} = ${fmtRate(allRates[cbInfo.cur] / allRates[code])} ${cbInfo.cur} · ${t('cb_market_note', b ? b.short : '')}`;
    }
    return cbInfo.inv ? `1 ${cbInfo.cur} = ${r[0]} ${code}` : `${r[1]} ${code} = ${r[0]} ${cbInfo.cur}`;
  }
  return (code === pivot) ? '' : `1 ${pivot} = ${fmtRate(allRates[code]/pivotRate*adjustFactor())} ${code}`;
}
function markRate(card, rate, code, text){
  const adj = isAdjusted(code);
  card.classList.toggle('adj', adj);
  if (adj && text) rate.setAttribute('aria-label', `${t('adjusted_short')}: ${text}`);
  else rate.removeAttribute('aria-label');
}

// Update only amounts (не трогаем поле в фокусе) — при вводе
function recompute(){
  const pivot = allRates[baseCurrency] ? baseCurrency : 'EUR';
  const pivotRate = allRates[pivot] || 1;
  document.querySelectorAll('.card').forEach(card=>{
    const code = card.dataset.code;
    const rInEur = allRates[code]; if(rInEur===undefined) return;
    const conv = amountIn(code);
    const input = card.querySelector('.amount');
    if (document.activeElement !== input) input.value = fmtAmount(conv);
    fitAmount(input);
    const rate = card.querySelector('.rate');
    const text = rateTextFor(code, pivot, pivotRate);
    rate.textContent = text;
    markRate(card, rate, code, text);
    card.classList.toggle('active', code===activeCurrency);
  });
}
function markActive(code){
  document.querySelectorAll('.card').forEach(c=> c.classList.toggle('active', c.dataset.code===code));
  recompute();
}

/* ---------- Drag reorder (pointer-based) ---------- */
function attachDrag(handle, card){
  handle.addEventListener('pointerdown', e=>{
    e.preventDefault();
    const list = listEl();
    card.classList.add('dragging');
    const move = ev=>{
      const cards = [...list.querySelectorAll('.card:not(.dragging)')];
      const after = cards.find(c=>{
        const r = c.getBoundingClientRect();
        return ev.clientY < r.top + r.height/2;
      });
      if (after) list.insertBefore(card, after); else list.appendChild(card);
    };
    const up = ()=>{
      card.classList.remove('dragging');
      document.removeEventListener('pointermove', move);
      document.removeEventListener('pointerup', up);
      displayCurrencies = [...list.querySelectorAll('.card')].map(c=>c.dataset.code);
      store.set('currencies', displayCurrencies);
    };
    document.addEventListener('pointermove', move);
    document.addEventListener('pointerup', up);
  });
}

/* ---------- Modals ---------- */
// Окно выбора, открытое из настроек: «Назад», выбор значения и тап мимо окна
// возвращают в настройки, а не на главный экран.
let backToSettings = false;
function closeModal(){
  if (backToSettings){ backToSettings = false; showSettings(); return; }
  $('#modal-root').innerHTML='';
}
function modal(html){
  const root = $('#modal-root');
  root.innerHTML = `<div class="overlay">${html}</div>`;
  root.querySelector('.overlay').addEventListener('click', e=>{ if(e.target.classList.contains('overlay')) closeModal(); });
  return root.querySelector('.modal');
}

function confirmDelete(code){
  if (displayCurrencies.length <= 2) return;
  modal(`<div class="modal">
    <h3>${t('delete_currency_title')}</h3>
    <div class="msg">${t('delete_currency_msg', code, cName(code))}</div>
    <div class="actions"><button data-x>${t('cancel')}</button><button data-ok>${t('delete')}</button></div>
  </div>`);
  $('#modal-root [data-x]').onclick = closeModal;
  $('#modal-root [data-ok]').onclick = ()=>{
    displayCurrencies = displayCurrencies.filter(c=>c!==code);
    if (baseCurrency===code){
      // Удалили базовую строку: базой становится первая — с той суммой, что
      // в ней показана. Сумму переводим, а не переносим как есть: иначе
      // 1000 JPY после удаления JPY становились 1000 EUR.
      const next = displayCurrencies[0];
      activeAmount = amountIn(next);
      baseCurrency = next; activeCurrency = next;
    } else if (activeCurrency===code){
      activeCurrency = baseCurrency;     // удалили строку с курсором, база цела
    }
    store.set('currencies', displayCurrencies); closeModal(); render();
  };
}

function confirmClear(){
  modal(`<div class="modal">
    <h3>${t('clear_confirm_title')}</h3>
    <div class="msg">${t('clear_confirm_msg')}</div>
    <div class="actions"><button data-x>${t('cancel')}</button><button data-ok>${t('clear')}</button></div>
  </div>`);
  $('#modal-root [data-x]').onclick = closeModal;
  $('#modal-root [data-ok]').onclick = ()=>{ closeModal(); clearAll(); };
}

function clearAll(){
  baseCurrency = activeCurrency;
  activeAmount = 0;
  if(document.activeElement) document.activeElement.blur();
  recompute();      // нули во всех строках и метки поправки — от новой базы
  document.querySelectorAll('.card').forEach(c=> c.classList.remove('active'));
}

function showAdd(){
  let filter = 'all';   // 'all' | 0 | 1 | 2 (индекс источника)
  const m = modal(`<div class="modal pick-modal">
    <div class="search-box">🔍<input id="psearch" placeholder="${t('search_hint')}"></div>
    <div class="src-filter" id="chips"></div>
    <div class="pick-list" id="picks"></div>
    <div class="actions"><button data-x>${t('cancel')}</button></div>
  </div>`);
  const chips = m.querySelector('#chips');
  const picks = m.querySelector('#picks');
  const inp   = m.querySelector('#psearch');

  const allCodes = ()=>{
    const u = new Set(Object.keys(allRates));
    SOURCE_META.forEach(s=>{ const set=sourceCodes[s.name]; if(set) set.forEach(c=>u.add(c)); });
    return [...u].sort();
  };

  const drawChips = ()=>{
    const mk = (key,label,color,on)=>
      `<button class="chip${on?' on':''}" data-f="${key}" style="${on&&color?`background:${color}`:''}">`+
      `${color?`<span class="cdot" style="background:${on?'#fff':color}"></span>`:''}${label}</button>`;
    chips.innerHTML = mk('all', t('filter_all'), '', filter==='all') +
      SOURCE_META.map((s,i)=> mk(String(i), s.short, s.color, filter===i)).join('');
    chips.querySelectorAll('.chip').forEach(b=> b.onclick=()=>{
      const f=b.dataset.f; filter = f==='all'?'all':(+f);
      drawChips(); draw(inp.value.trim().toLowerCase());
    });
  };

  const draw = q=>{
    let list = allCodes();
    if (filter!=='all'){ const set=sourceCodes[SOURCE_META[filter].name]; list = list.filter(c=> set && set.has(c)); }
    let found = list.map(code=> ({code}));
    if (q && searchIndex) found = FxSearch.search(searchIndex, q, list);
    else if (q) found = list.filter(c=> c.toLowerCase().includes(q) || cName(c).toLowerCase().includes(q)).map(code=> ({code}));
    picks.innerHTML = found.map(({code: c, hint})=>{
      const added = displayCurrencies.includes(c);
      const inActive = allRates[c]!==undefined;
      const dots = sourcesWith(c).map(i=>`<span class="dot" style="background:${SOURCE_META[i].color}" title="${SOURCE_META[i].short}"></span>`).join('');
      return `<div class="pick-row${added?' added':''}${(!inActive&&!added)?' unavail':''}" data-code="${c}">`+
        `<span class="pf">${cFlag(c)}</span><span class="pc">${c}</span>`+
        `<span class="pn">${esc(cDisplayName(c))}${hint?`<small class="why">${esc(hint)} → ${c}</small>`:''}</span>`+
        `<span class="src-dots">${dots}</span>`+
        `${added?'<span class="added-tag" title="'+t('already_added')+'">✓</span>':''}</div>`;
    }).join('');
    picks.querySelectorAll('.pick-row:not(.added)').forEach(row=> row.onclick=()=>{
      const c=row.dataset.code;
      if (allRates[c]!==undefined){          // есть в активном источнике — добавляем сразу
        displayCurrencies.push(c); store.set('currencies', displayCurrencies); closeModal(); render();
      } else {                               // есть только в другом — предлагаем переключиться
        const srcs = sourcesWith(c);
        if (srcs.length) confirmSwitch(c, srcs[0]);
      }
    });
  };

  drawChips(); draw('');
  if (!searchIndex) loadSearch().then(()=> { if (searchIndex) draw(inp.value.trim().toLowerCase()); });
  // если списки источников ещё не загрузились — подтянуть и перерисовать
  if (!Object.values(sourceCodes).every(Boolean)) loadSourceCodes().then(()=>{ drawChips(); draw(inp.value.trim().toLowerCase()); });
  inp.addEventListener('input', ()=> draw(inp.value.trim().toLowerCase()));
  m.querySelector('[data-x]').onclick = closeModal;
  setTimeout(()=>inp.focus(), 50);
}

function confirmSwitch(code, srcIdx){
  const s = SOURCE_META[srcIdx];
  const m = modal(`<div class="modal">
    <h3>${t('switch_source_title')}</h3>
    <div class="msg">${t('switch_source_msg', code, s.name)}</div>
    <div class="actions"><button data-x>${t('back')}</button><button data-ok>${t('switch_and_add')}</button></div>
  </div>`);
  m.querySelector('[data-x]').onclick = showAdd;   // назад к списку
  m.querySelector('[data-ok]').onclick = ()=>{
    sourceMode = srcIdx+1; store.set('source', sourceMode);
    if(!displayCurrencies.includes(code)){ displayCurrencies.push(code); store.set('currencies', displayCurrencies); }
    closeModal(); refresh(true);
  };
}

function showInfo(){
  // с поправкой справка начинается с предупреждения; здесь процент уместен
  const adj = adjusted()
    ? `<div class="adjust-info"><span class="pct" aria-hidden="true">%</span><div>${t('adjust_info', `<span dir="ltr">${adjustLabel(adjustPct)}</span>`)}`+
      `<br><button class="link" data-adj>${t('adjust_title')}</button></div></div>`
    : '';
  modal(`<div class="modal">
    <h3>${t('source_info_title')}</h3>
    ${adj}
    <div class="msg">${cbInfo && cbBank(cbInfo.id) ? t('cb_info', cbBank(cbInfo.id).name, cbPeriod(cbInfo.id, cbInfo.date)) : t('source_info_message')}</div>
    <div class="actions"><button data-x>${t('ok')}</button></div>
  </div>`);
  $('#modal-root [data-x]').onclick = closeModal;
  const change = $('#modal-root [data-adj]'); if (change) change.onclick = showAdjust;
}

function sourceOptions(){ return [t('source_auto'), ...SOURCE_META.map(s => s.name), t('source_cb')]; }
// в настройках у пункта ЦБ видно, какой банк выбран
function sourceLabel(){
  if (sourceMode === CB_MODE){ const b = cbSelected(); return t('source_cb') + (b ? ' · ' + cbShort(b) : ''); }
  return sourceOptions()[Math.min(Math.max(sourceMode,0),SOURCES.length)];
}

const ICON_CHEV = '<svg viewBox="0 0 24 24" class="line chev" aria-hidden="true"><path d="M9.5 6L15.5 12L9.5 18"/></svg>';
// Настройки — одно окно на всех платформах: название слева, значение справа.
// Поправка к курсу — отдельно, под линией, последней и цветом сумм с поправкой.
// Внизу мелко — номер версии (нажатие копирует) и APK для Android без Google Play.
function showSettings(){
  const dec = decimalPlaces===0 ? t('precision_value_int') : t('precision_value_n', decimalPlaces);
  const src = sourceLabel();
  const grp = groupingOptions()[Math.min(Math.max(grouping,0),2)];
  const thm = themeOptions()[Math.min(Math.max(theme,0),2)];
  const langLabel = (lang && lang !== SYSTEM_LANG)
    ? (LANGUAGES.find(l=>l[0]===lang)?.[1]||lang)
    : (lang === SYSTEM_LANG ? t('language_system') : (LANGUAGES.find(l=>l[0]==='en')?.[1]||'English'));
  const adj = adjusted() ? `<span dir="ltr">${adjustLabel(adjustPct)}</span>` : t('adjust_off');
  const row = (k, label, value, cls='', tip='') =>
    `<button class="set-row ${cls}" data-k="${k}"${tip?` title="${tip.replace(/"/g,"&quot;")}"`:''}><span class="k">${label}</span><span class="v">${value}</span>${ICON_CHEV}</button>`;
  const m = modal(`<div class="modal settings">
    <h3>${t('settings')}</h3>
    <div class="list-choice">
      ${row('theme', t('theme_title'), thm)}
      ${row('precision', t('precision_title'), dec)}
      ${row('rounding', t('rounding_title'), t(roundUp ? 'rounding_up' : 'rounding_nearest'))}
      ${row('grouping', t('grouping_title'), grp)}
      ${row('memory', t('amount_memory_title'), t(MEMORY_KEYS[amountMemory]))}
      ${row('source', t('source_title'), src)}
      ${sourceMode === CB_MODE && cbSelected() ? `<p class="set-note">${t('cb_source', cbSelected().name)}</p>` : ''}
      ${row('language', t('language_title'), langLabel)}
      <hr class="set-sep">
      ${row('adjust', t('adjust_title'), adj, 'adj', t('adjust_about'))}
      <div class="set-foot"><button class="set-ver" data-ver>${t('version_label', APP_VERSION)}</button>
        <a class="set-apk" href="FIXXE.apk" download>Android APK</a>
        <a class="set-apk set-about" href="${aboutHref()}">${t('about_link')}</a>
        <a class="set-apk set-privacy" href="${PRIVACY_URL + themeParam('?')}" target="_blank" rel="noopener">${t('privacy_link')}</a></div>
    </div>
    <div class="actions"><button data-x>${t('close')}</button></div>
  </div>`);
  m.querySelector('[data-x]').onclick = closeModal;
  const open = { theme:showTheme, precision:showPrecision, rounding:showRounding, grouping:showGrouping, memory:showMemory,
                 source:showSource, language:showLanguage, adjust:showAdjust };
  m.querySelectorAll('.set-row').forEach(b => b.onclick = () => { backToSettings = true; open[b.dataset.k](); });
  const ver = m.querySelector('[data-ver]');
  ver.onclick = () => {
    const done = () => { ver.textContent = t('copied'); setTimeout(() => { ver.textContent = t('version_label', APP_VERSION); }, 1500); };
    try { navigator.clipboard.writeText('FIXXE ' + APP_VERSION).then(done, () => {}); } catch(e){}
  };
}

// Округление сумм: вверх (как было всегда) или к ближайшему. Под каждым
// вариантом — пример на текущем курсе двух первых валют списка.
function showRounding(){
  const [a = 'EUR', b = 'USD'] = displayCurrencies.filter(c => allRates[c]);
  // пример — первая сумма от 100, на которой способы дают разное: при «круглом»
  // курсе на 100 оба показали бы одно и то же число
  const conv = n => allRates[a] && allRates[b] ? n * allRates[b] / allRates[a] : null;
  let base = 100;
  for (let n = 100; n < 200; n++){ const v = conv(n); if (v !== null && fmtAmount(v, true) !== fmtAmount(v, false)){ base = n; break; } }
  const exact = conv(base);
  const ex = up => exact === null ? '' : `<small dir="ltr">${base} ${a} → ${fmtAmount(exact, up)} ${b}</small>`;
  const opts = [[true, 'rounding_up'], [false, 'rounding_nearest']];
  const m = modal(`<div class="modal">
    <h3>${t('rounding_title')}</h3>
    <div class="list-choice">${opts.map(([up, k], i) => `<button class="choice two ${up===roundUp?'sel':''}" data-i="${i}"><span class="radio">${up===roundUp?'◉':'○'}</span><span>${t(k)}${ex(up)}</span></button>`).join('')}
      <p class="hint">${t('rounding_hint')}</p></div>
    <div class="actions"><button data-x>${t('back')}</button></div>
  </div>`);
  m.querySelector('[data-x]').onclick = closeModal;
  m.querySelectorAll('.choice').forEach(btn => btn.onclick = () => {
    roundUp = opts[+btn.dataset.i][0]; store.set('round_up', roundUp); closeModal(); render();
  });
}

/* ---------- Поправка к курсу: полоса, окно настройки, сброс ---------- */
// Полоса под строкой бренда. Пока поправка включена, закрыть её нельзя:
// человек не должен принять пересчитанный курс за рыночный. Сам процент здесь
// не показывается. После автоматического сброса на этом месте — сообщение
// с «Вернуть»: менять цифры молча нельзя.
function drawAdjustStrip(){
  const b = $('#adjustBanner'), n = $('#adjustNotice');
  b.hidden = !adjusted();
  $('#adjustBannerText').textContent = t('adjusted_rates');
  n.hidden = adjusted() || adjustResetFrom === null;
  $('#adjustNoticeText').textContent = t('adjust_reset_notice');
  $('#adjustUndo').textContent = t('adjust_undo');
}
function setAdjust(p){
  p = clampAdjust(p); adjustResetFrom = null;
  if (p !== adjustPct){
    activeCurrency = baseCurrency;     // курсор — на базовую строку: её число не пересчитано
    adjustPct = p; store.set('adjust_pct', p);
    markUsed();                        // 4 часа считаются от последнего использования
  }
  render();
}
function noticeAdjustReset(){
  const from = adjustResetFrom; render();
  setTimeout(()=>{ if (adjustResetFrom === from){ adjustResetFrom = null; drawAdjustStrip(); } }, 8000);
}
const ADJUST_PRESETS = [0.5, 1, 1.5, 2, 3, 5];
// Окно не закрывается по выбору строки, как остальные: иначе до галочки
// «Действует постоянно» было бы не добраться.
function showAdjust(){
  let neg = adjustPct < 0;
  const draw = ()=>{
    const a = Math.abs(adjustPct), custom = a !== 0 && !ADJUST_PRESETS.includes(a);
    const radio = on => `<span class="radio">${on?'◉':'○'}</span>`;
    const m = modal(`<div class="modal adjust-modal">
      <h3>${t('adjust_title')}${adjusted()?` <span class="adj-value" dir="ltr">${adjustLabel(adjustPct)}</span>`:''}</h3>
      <p class="hint adjust-about">${t('adjust_about')}</p>
      <div class="sign" role="group"><button data-sign="+" class="${neg?'':'on'}" aria-pressed="${!neg}">+</button>`+
      `<button data-sign="-" class="${neg?'on':''}" aria-pressed="${neg}">\u2212</button></div>
      <div class="list-choice">
        <button class="choice ${!adjusted()?'sel':''}" data-p="0">${radio(!adjusted())}${t('adjust_off')}</button>
        ${ADJUST_PRESETS.map(p=>`<button class="choice ${a===p?'sel':''}" data-p="${p}">${radio(a===p)}<span dir="ltr">${adjustLabel(neg?-p:p)}</span></button>`).join('')}
        <label class="choice custom ${custom?'sel':''}">${radio(custom)}<span>${t('adjust_custom')}</span>`+
        `<input id="adjustCustom" inputmode="decimal" placeholder="0.00" value="${custom?a:''}" aria-label="${t('adjust_custom')}"><span>%</span></label>
      </div>
      <label class="keep"><input type="checkbox" id="adjustKeep" ${adjustKeep?'checked':''}><span>${t('adjust_keep')}</span></label>
      <div class="hint">${t('adjust_keep_hint')}</div>
      <div class="actions"><button data-x>${t('close')}</button></div>
    </div>`);
    m.querySelector('[data-x]').onclick = closeModal;
    m.querySelectorAll('[data-sign]').forEach(b=> b.onclick = ()=>{
      neg = b.dataset.sign === '-';
      if (adjusted()) setAdjust(neg ? -Math.abs(adjustPct) : Math.abs(adjustPct));
      draw();
    });
    m.querySelectorAll('[data-p]').forEach(b=> b.onclick = ()=>{ const p = +b.dataset.p; setAdjust(neg ? -p : p); draw(); });
    const inp = m.querySelector('#adjustCustom');
    inp.addEventListener('change', ()=>{ const v = parseAmount(inp.value); if (v > 0){ setAdjust(neg ? -v : v); draw(); } });
    m.querySelector('#adjustKeep').onchange = e=>{ adjustKeep = e.target.checked; store.set('adjust_keep', adjustKeep); };
  };
  draw();
}

function choiceList(title, items, checkedIdx, onPick, hint){
  const m = modal(`<div class="modal">
    <h3>${title}</h3>
    <div class="list-choice">${items.map((it,i)=>`<button class="choice ${i===checkedIdx?'sel':''}" data-i="${i}"><span class="radio">${i===checkedIdx?'◉':'○'}</span>${it}</button>`).join('')}${hint ? `<p class="hint">${hint}</p>` : ''}</div>
    <div class="actions"><button data-x>${t('back')}</button></div>
  </div>`);
  m.querySelector('[data-x]').onclick = closeModal;
  m.querySelectorAll('.choice').forEach(b=> b.onclick=()=>{ onPick(+b.dataset.i); });
}

function showPrecision(){
  const opts=[t('prec_0'),t('prec_1'),t('prec_2'),t('prec_4')]; const vals=[0,1,2,4];
  choiceList(t('precision_title'), opts, vals.indexOf(decimalPlaces), i=>{
    decimalPlaces = vals[i]; store.set('decimals', decimalPlaces); closeModal(); render();
  });
}
function themeOptions(){ return [t('theme_system'), t('theme_light'), t('theme_dark')]; }

function showTheme(){
  choiceList(t('theme_title'), themeOptions(), theme, i=>{
    theme = i; store.set('theme', theme); applyTheme(); closeModal(); render();
  });
}
function groupingOptions(){ return [t('group_none'), t('group_space'), t('group_comma')]; }

function showGrouping(){
  choiceList(t('grouping_title'), groupingOptions(), grouping, i=>{
    grouping = i; store.set('grouping', grouping); closeModal(); render();
  });
}
// Сколько помнить введённую сумму; под вариантами — что будет потом
function showMemory(){
  choiceList(t('amount_memory_title'), MEMORY_KEYS.map(k => t(k)), amountMemory, i=>{
    amountMemory = i; store.set('amount_memory', i);
    if (i === MEMORY_SESSION) forgetAmount();      // «не помнить» — и прежнюю не хранить
    closeModal();
  }, t('amount_memory_hint'));
}
function showSource(){
  choiceList(t('source_title'), sourceOptions(), sourceMode, i=>{
    if (i === CB_MODE){ showCbPicker(); return; }
    sourceMode = i; store.set('source', sourceMode); closeModal(); refresh(true);
  });
}
// Выбор центробанка: страна на языке интерфейса, банк, поиск по обоим
async function showCbPicker(){
  const banks = await loadCbCatalog();
  let names;
  try { names = new Intl.DisplayNames([resolveLang()], {type:'region'}); } catch(e){ names = null; }
  // своё название, если задано в каталоге (Македония — без «Северной»), иначе из справочника стран
  const country = b => (b.names && b.names[resolveLang()]) || (names && names.of(b.country)) || b.country;
  const sec = b => b.variant === 'buying' || (b.variant || '').startsWith('informal');
  const sorted = banks.slice().sort((a,b)=> country(a).localeCompare(country(b), resolveLang()) || sec(a) - sec(b));
  const sel = (cbBank(cbBankId) || cbDefault(banks)).id;
  // Вид — как у «Добавить валюту»: поиск сверху, строки «флаг · код валюты · страна»,
  // под страной — банк; выбранный отмечен галочкой, как уже добавленная валюта
  const m = modal(`<div class="modal pick-modal cb-pick">
    <div class="search-box">🔍<input class="search" placeholder="${t('cb_choose_title', new Set(banks.map(b => b.country)).size)}" autocomplete="off"></div>
    <div class="pick-list cb-list"></div>
    <div class="actions"><button data-x>${t('back')}</button></div>
  </div>`);
  const listBox = m.querySelector('.cb-list'), inp = m.querySelector('.search');
  const idx = await loadCbSearch().catch(()=>null);
  const byKey = Object.fromEntries(banks.map(b => [cbKey(b.id), b]));
  const draw = ()=>{
    const q = inp.value.trim();
    // без запроса — по алфавиту стран; с запросом — по совпадению, с подсказкой «почему нашлось»
    const found = !q ? sorted.map(b => ({ b }))
      : idx ? FxSearch.search(idx, q, sorted.map(b => cbKey(b.id))).map(x => ({ b: byKey[x.code], hint: x.hint })).filter(x => x.b)
      : sorted.filter(b => [country(b), b.short, b.name, b.cur].some(x => x.toLowerCase().includes(q.toLowerCase()))).map(b => ({ b }));
    listBox.innerHTML = found.map(({ b, hint }) => {
      // подсказка не нужна, если и так видно: страна в строке совпадает с найденным
      const why = hint && FxSearch.skel(hint) !== FxSearch.skel(country(b)) ? `<small class="why">${esc(hint)} → ${b.short}</small>` : '';
      return `<div class="pick-row${b.id===sel?' sel':''}" data-id="${b.id}">`+
        `<span class="pf">${cFlag(b.cur)}</span><span class="pc">${b.cur}</span>`+
        `<span class="pn"><span class="cb-country">${esc(country(b))}</span><small class="cb-bank">${esc(cbShort(b))}</small>${why}</span>`+
        `${b.id===sel?'<span class="added-tag">✓</span>':''}</div>`; }).join('');
    listBox.querySelectorAll('.pick-row').forEach(x => x.onclick = ()=>{
      cbBankId = x.dataset.id; store.set('cb_bank', cbBankId);
      sourceMode = CB_MODE; store.set('source', sourceMode);
      closeModal(); refresh(true);
    });
  };
  inp.addEventListener('input', draw);
  m.querySelector('[data-x]').onclick = showSource;
  draw();
  listBox.querySelector('.sel')?.scrollIntoView({block:'center'});   // выбранный банк сразу на виду
  setTimeout(()=>inp.focus({preventScroll:true}), 50);
}
function showLanguage(){
  const items = [t('language_system'), ...LANGUAGES.map(l=>l[1])];
  // ничего не выбрано → отмечен English, а не «системный»
  const effective = lang || 'en';
  const checked = effective === SYSTEM_LANG ? 0 : (LANGUAGES.findIndex(l=>l[0]===effective)+1);
  choiceList(t('language_title'), items, checked<0?0:checked, i=>{
    lang = i===0 ? SYSTEM_LANG : LANGUAGES[i-1][0];
    store.set('lang', lang); closeModal(); render();
  });
}

/* ---------- Wire up ---------- */
$('#btnRefresh').onclick = () => refresh();
$('#btnClear').onclick = confirmClear;
$('#btnAdd').onclick = showAdd;
$('#status').onclick = () => { if (lastUpdated) showInfo(); };
$('#adjustBanner').onclick = showAdjust;
$('#adjustUndo').onclick = ()=>{ if (adjustResetFrom !== null) setAdjust(adjustResetFrom); };
$('#btnSettings').onclick = showSettings;

applyTheme();
// при режиме «как в системе» следим за сменой системной темы на лету
matchMedia('(prefers-color-scheme: dark)').addEventListener('change', ()=>{ if (theme===0) applyTheme(); });

render();
showCached() && render();   // мгновенный старт с последними известными курсами
refresh();
loadSourceCodes();   // подтягиваем списки валют всех источников (для значков в поиске)
if (sourceMode === CB_MODE || cbInfo) loadCbCatalog().then(render).catch(()=>{});
setInterval(() => { if (!document.hidden) refresh(); }, 30*60*1000);   // скрытая вкладка не ходит в сеть
document.addEventListener('visibilitychange', ()=>{
  if (document.hidden){ markUsed(); return; }      // отсюда считаются 4 часа до сброса поправки
  if (resetAdjustIfExpired()) noticeAdjustReset();
  if (resetAmountIfExpired()){ document.activeElement?.blur?.(); render(); }   // и сумма снова 1, если так выбрано
  refresh();
});
window.addEventListener('pagehide', markUsed);
if (adjustResetAtStart) noticeAdjustReset();

/* ---------- PWA ---------- */
if ('serviceWorker' in navigator){
  window.addEventListener('load', ()=> navigator.serviceWorker.register('sw.js').catch(()=>{}));
}
