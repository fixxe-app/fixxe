#!/usr/bin/env bash
#
# Smoke-тест Android перед выпуском: ловит поломки, которые не видно в сборке.
#
# Главная причина его существования: в 1.57 защита от частых нажатий отсекала
# самый первый запрос, приложение навсегда застревало на «Загрузка…», и
# ни один этап выпуска этого не заметил.
#
# Проверяет на живом эмуляторе, с чистыми данными (как у нового пользователя):
#   1. холодный старт загружает курсы и показывает их на экране — ровно 1 запрос
#   2. 12 быстрых нажатий «обновить» не дают ни одного лишнего запроса
#   3. после паузы кнопка «обновить» снова работает
#   4. без сети приложение считает по кэшу и честно пишет «офлайн»
#   5. свёрнутое приложение не ходит за курсами: автообновление в фоне стоит
#   6. клавиатуру можно убрать: клавишей «Готово», тапом по пустому месту,
#      значком в шапке — и при этом активная строка не меняется
#   7. после клавиатуры список встаёт на место
#   8. тап по любому месту карточки открывает ввод
#   9. поправка к курсу: полоса и метки на экране, курс пересчитан, переходы
#      между строками не двигают суммы, окно настройки, сброс через 4 часа —
#      и шаги 6–8 ещё раз, уже с включённой поправкой
#  10. введённая сумма после закрытия: по сроку из настроек (12 ч по умолчанию,
#      24 ч, «всегда», «пока приложение открыто»)
#  11. «Добавить валюту» с открытой клавиатурой: прокруткой видна последняя строка
#  13. курс центробанка: банк и дата в строке статуса, курс как у банка, валюта не из листа — с пометкой
#  12. поиск валют: страна с подсказкой «почему нашлась», неверная раскладка, названия
#
set -euo pipefail
cd "$(dirname "$0")/.."

: "${ANDROID_HOME:=$HOME/android-sdk}"
: "${JAVA_HOME:=/opt/homebrew/opt/openjdk@17}"
export ANDROID_HOME JAVA_HOME
export PATH="$JAVA_HOME/bin:$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$PATH"

PKG=com.karpinity.fixxe
ACT=$PKG/com.example.currencyconverter.MainActivity
TAG=FIXXE_FETCH
WORK=$(mktemp -d)
# Что бы ни случилось, сеть на эмуляторе возвращаем: иначе после упавшего
# прогона все следующие падали бы уже на первом шаге.
net_on() { adb shell svc wifi enable >/dev/null 2>&1; adb shell svc data enable >/dev/null 2>&1; true; }
# шаг 11 укорачивает экран — тоже возвращаем
trap 'net_on; adb shell wm size reset >/dev/null 2>&1; rm -rf "$WORK"' EXIT
fail() {
  echo "✗ $*" >&2
  echo "  что на экране:" >&2
  grep -o 'text="[^"]\+"' "$WORK/ui.txt" 2>/dev/null | head -8 | sed 's/^/    /' >&2 || true
  echo "  запросов в логе: $(fetches)" >&2
  exit 1
}

# Эмулятор запускать с -no-snapshot-save (или с «холодной загрузкой» в настройках
# AVD): иначе при каждом выходе он пишет снимок памяти для быстрого старта —
# 2,5 ГБ на диске, которые тестам не нужны: холодная загрузка занимает ~45 с.
command -v adb >/dev/null || fail "adb не найден (ANDROID_HOME=$ANDROID_HOME)"
# У каждой команды adb — предел времени. Если эмулятор закроется посреди
# прогона, adb ждёт его вечно, и вместе с тестом навсегда повис бы release.sh.
ADB_BIN=$(command -v adb)
adb() { perl -e 'alarm shift; exec @ARGV' 90 "$ADB_BIN" "$@"; }
adb devices | grep -q "device$" || fail "нет запущенного эмулятора/устройства: запусти, например, 'emulator -avd fixxe -no-snapshot-save &'"

# Свежезагруженный эмулятор иногда показывает «не отвечает» от системного
# Digital Wellbeing — окно перекрывает приложение, и тест падал не из-за нас
# (выпуски 1.62 и 1.64). На тестовом эмуляторе это приложение не нужно.
# Чужое окно ANR закрываем; если не отвечает сама FIXXE — тест падает как надо.
adb shell pm disable-user --user 0 com.google.android.apps.wellbeing >/dev/null 2>&1 || true
clear_foreign_anr() {
  local w; w=$(adb shell dumpsys window 2>/dev/null | grep -m1 mCurrentFocus || true)
  case "$w" in
    *"Not Responding: $PKG"*) ;;
    *"Not Responding: "*)
      pkg=$(echo "$w" | sed -E 's/.*Not Responding: ([^}]+)}.*/\1/')
      echo "  (закрываю зависшее системное приложение $pkg)"
      adb shell am force-stop "$pkg" >/dev/null 2>&1 || true
      adb shell input keyevent KEYCODE_BACK >/dev/null 2>&1 || true; sleep 2 ;;
  esac
}
clear_foreign_anr
echo "→ собираю debug"
./gradlew assembleDebug -q
adb install -r app/build/outputs/apk/debug/app-debug.apk >/dev/null
# Снимок экрана и логов кладём в файлы и ищем уже по ним. Через конвейер
# нельзя: grep -q закрывает его на первом совпадении, adb получает SIGPIPE,
# и pipefail объявляет упавшей проверку, которая на самом деле нашла текст.
# grep -c при нуле совпадений печатает «0» и выходит с ошибкой — `|| echo 0`
# допечатывал второй ноль, и в счётчике оказывалось «0⏎0».
fetches() { adb logcat -d -s "$TAG" > "$WORK/log.txt" 2>/dev/null || true
            local n; n=$(grep -c "rates fetch" "$WORK/log.txt" 2>/dev/null || true)
            echo "${n:-0}"; }
# Дамп через файл на устройстве: вывод в /dev/tty иногда приходит пустым.
screen()  { adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || true
            adb shell cat /sdcard/ui.xml 2>/dev/null | tr '>' '\n' > "$WORK/ui.txt" || true; }
onscreen() { grep -q "$1" "$WORK/ui.txt" 2>/dev/null; }
wake()    { adb shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
            adb shell wm dismiss-keyguard >/dev/null 2>&1 || true; }

steps_basic() {
# ── 1. холодный старт: ни кэша, ни настроек ────────────────────────────────
echo "→ 1/13 холодный старт"
adb shell pm clear $PKG >/dev/null
adb logcat -c
wake
adb shell am start -n $ACT >/dev/null
for i in $(seq 1 25); do
  sleep 1
  screen
  onscreen "1 EUR = " && break
done
onscreen "1 EUR = " || fail "курсы не появились за 25 с после чистой установки (экран застрял на загрузке?)"
# Чтение журнала через adb изредка возвращается пустым — ждём, пока запрос
# в нём появится, а затем убеждаемся, что он так и остался единственным.
n=0
for i in $(seq 1 10); do n=$(fetches); [ "$n" -ge 1 ] && break; sleep 1; done
sleep 2; n=$(fetches)
[ "$n" -eq 1 ] || fail "холодный старт сделал $n запросов вместо одного"
echo "  ✓ курсы на экране, запросов: 1"

# ── 2. частые нажатия не должны долбить API ────────────────────────────────
echo "→ 2/13 защита от частых нажатий"
screen
BTN=$(grep -o 'resource-id="[^"]*btnRefresh"[^$]*bounds="\[[0-9]*,[0-9]*\]\[[0-9]*,[0-9]*\]"' "$WORK/ui.txt" | grep -o 'bounds="\[[0-9]*,[0-9]*\]\[[0-9]*,[0-9]*\]"' | head -1)
[ -n "$BTN" ] || fail "не нашёл кнопку «обновить» на экране"
read -r X1 Y1 X2 Y2 <<<"$(echo "$BTN" | grep -o '[0-9]\+' | paste -sd' ' -)"
TX=$(( (X1 + X2) / 2 )); TY=$(( (Y1 + Y2) / 2 ))
# Тротлинг считает 10 секунд от последнего запроса. Чтобы проверка не
# зависела от того, сколько прошло со старта и как быстро отвечает adb:
# ждём, пока окно точно закроется, первым нажатием открываем новое (оно
# законно даёт ровно один запрос), а остальные 11 шлём одной командой —
# они обязаны уложиться в окно и не дать ни одного.
sleep 11
base=$(fetches)
adb shell input tap $TX $TY; sleep 1
opened=$(fetches)
[ "$opened" -eq $((base + 1)) ] || fail "нажатие после паузы дало $((opened-base)) запросов вместо одного"
t0=$SECONDS
adb shell "for i in 1 2 3 4 5 6 7 8 9 10 11; do input tap $TX $TY; done"
spent=$(( SECONDS - t0 ))
[ "$spent" -lt 9 ] || fail "11 нажатий заняли ${spent} с — дольше окна тротлинга, проверка была бы нечестной"
sleep 3
after=$(fetches)
[ "$after" -eq "$opened" ] || fail "11 быстрых нажатий дали $((after-opened)) лишних запросов — тротлинг не работает"
echo "  ✓ 1 нажатие → 1 запрос, следующие 11 за ${spent} с → 0 лишних"

# ── 3. но кнопка не должна умирать насовсем ────────────────────────────────
echo "→ 3/13 кнопка жива после паузы"
sleep 11
adb shell input tap $TX $TY
sleep 6
[ "$(fetches)" -gt "$after" ] || fail "после паузы кнопка «обновить» не сработала — запрос не ушёл"
echo "  ✓ после паузы запрос уходит"

# ── 4. без сети работаем по кэшу ───────────────────────────────────────────
echo "→ 4/13 поведение без сети"
adb shell svc wifi disable; adb shell svc data disable
# Убеждаемся, что сеть действительно пропала: если команда не сработала,
# приложение возьмёт свежие курсы, и проверка «работает по кэшу» прошла бы зря.
for i in $(seq 1 10); do
  adb shell ping -c1 -W1 8.8.8.8 >/dev/null 2>&1 || break
  sleep 1
done
adb shell ping -c1 -W1 8.8.8.8 >/dev/null 2>&1 && fail "не удалось отключить сеть на эмуляторе"
adb shell am force-stop $PKG; wake; adb shell am start -n $ACT >/dev/null
sleep 10
screen
offline_ok=0; onscreen "1 EUR = " && onscreen "Offline" && offline_ok=1
net_on
[ "$offline_ok" -eq 1 ] || fail "без сети приложение не показало курсы из кэша с пометкой «Offline»"
echo "  ✓ без сети считает по кэшу и пишет «Offline»"

echo "→ 5/13 в фоне автообновление стоит"
# Ждём запись в журнале с опросом, а не фиксированной паузой: медленному
# эмулятору иногда не хватало трёх секунд, и тест падал через раз.
wait_log() {   # wait_log <текст> <файл>
  for i in $(seq 1 15); do
    adb logcat -d -s "$TAG" > "$2" 2>/dev/null || true
    grep -q "$1" "$2" && return 0
    sleep 1
  done
  return 1
}
adb logcat -c
adb shell input keyevent KEYCODE_HOME
wait_log "auto-refresh off" "$WORK/bg.txt" \
  || fail "после сворачивания автообновление не остановилось — свёрнутое приложение продолжало бы ходить в сеть"
adb logcat -c
wake; adb shell am start -n $ACT >/dev/null
wait_log "auto-refresh on" "$WORK/fg.txt" || fail "после возврата автообновление не включилось"
echo "  ✓ свернули — остановилось, вернули — включилось"
}
# SMOKE_FROM=N — начать с шага N (при отладке самого теста): 6 — с клавиатуры,
# 9 — только поправка. Шаги 1–5 идут подряд на одном запуске и не делятся.
from() { [ "${SMOKE_FROM:-1}" -le "$1" ]; }
if from 5; then steps_basic; fi

# ── общее для шагов 6–9 ────────────────────────────────────────────────────
# Настройки кладём в приложение файлом — как будто их выбрал пользователь.
# launch_with <валюты> [строки настроек…]: чистые данные, настройки, запуск, курсы на экране.
ADJ=""            # дополнительные строки настроек: пусто — без поправки
ADJ_ON='    <int name="adjust_pct_x100" value="150" />
    <boolean name="adjust_keep" value="true" />'
put_prefs() {
  local cur=$1; shift
  { printf '%s\n' "<?xml version='1.0' encoding='utf-8' standalone='yes' ?>" "<map>" \
      "    <string name=\"currencies\">$cur</string>" '    <boolean name="lang_initialized" value="true" />'
    for line in "$@"; do if [ -n "$line" ]; then printf '%s\n' "$line"; fi; done
    echo "</map>"; } > "$WORK/prefs.xml"
  adb push "$WORK/prefs.xml" /data/local/tmp/fixxe-prefs.xml >/dev/null 2>&1; adb shell chmod 644 /data/local/tmp/fixxe-prefs.xml
  adb shell "run-as $PKG sh -c 'mkdir -p shared_prefs && cp /data/local/tmp/fixxe-prefs.xml shared_prefs/axe_prefs.xml'"
}
launch_with() {
  adb shell am force-stop $PKG; adb shell pm clear $PKG >/dev/null
  put_prefs "$@"
  wake; adb shell am start -n $ACT >/dev/null
  # Ждём и строку статуса: курсы в строках появляются чуть раньше, чем вверху
  # сменяется «Загрузка…», и шаг 9 запоминал как «рыночный» именно её.
  for i in $(seq 1 25); do sleep 1; screen; onscreen "1 EUR = " && loaded && break; done
  onscreen "1 EUR = " || fail "курсы не загрузились"
  loaded || fail "курсы на экране, а строка статуса так и не сменилась: $(txt 'id/tvStatus')"
}
kb_shown() { adb shell dumpsys input_method > "$WORK/ime.txt" 2>/dev/null || true; grep -q "mInputShown=true" "$WORK/ime.txt"; }
bounds() { grep "$1" "$WORK/ui.txt" | sed -n "${2:-1}p" | grep -o 'bounds="\[[0-9]*,[0-9]*\]\[[0-9]*,[0-9]*\]"' | grep -o '[0-9]\+' | paste -sd' ' -; }
tap_on() {   # tap_on <что искать на экране> [какое по счёту]
  local a b c d; read -r a b c d <<<"$(bounds "$1" "${2:-1}")"
  [ -n "${d:-}" ] || fail "на экране нет «$1»"
  adb shell input tap $(( (a+c)/2 )) $(( (b+d)/2 ))
}
# текст элемента: txt <что искать> [какое по счёту]
# (нет такого элемента — пустая строка, а не молчаливый выход по set -e)
txt() { grep "$1" "$WORK/ui.txt" | sed -n "${2:-1}p" | grep -o ' text="[^"]*"' | head -1 | sed 's/^ text="//; s/"$//' || true; }
# первая часть строки статуса, до « · »: «Рыночный курс» или «Курсы с поправкой»
# строка статуса готова: в ней « · время», а не «Загрузка…»
loaded() { txt 'id/tvStatus' | grep -q '·'; }
status_label() { txt 'id/tvStatus' | perl -CS -Mutf8 -pe 's/[\s\x{00A0}]*·.*//' ; }
amounts() { grep 'id/etAmount' "$WORK/ui.txt" | grep -o 'text="[^"]*"' | paste -sd' ' -; }
# С поправкой: полоса на месте и ни одна сумма не сдвинулась
adj_intact() {   # $1 — после чего
  [ -n "$ADJ" ] || return 0
  screen
  onscreen 'id/adjustBanner' || fail "$1: пропала полоса «Курсы с поправкой»"
  [ "$(amounts)" = "$AMOUNTS0" ] || fail "$1: суммы изменились сами (было: $AMOUNTS0; стало: $(amounts))"
}

step_keyboard() {
# В эмуляторе включена аппаратная клавиатура (hw.keyboard=yes): стоит нажать
# клавишу на клавиатуре Mac, и Android прячет экранную — шаг проверял бы
# пустоту. Просим показывать экранную и при подключённой физической.
adb shell settings put secure show_ime_with_hard_keyboard 1
# Три валюты, чтобы под списком было пустое место и при открытой клавиатуре;
# с поправкой — две: полоса «Курсы с поправкой» занимает место одной строки
if [ -z "$ADJ" ]; then launch_with EUR,USD,RSD; else launch_with EUR,USD "$ADJ"; fi
AMOUNTS0=$(amounts)
screen; read -r x1 y1 x2 y2 <<<"$(bounds etAmount 2)"; UX=$(( (x1+x2)/2 )); UY=$(( (y1+y2)/2 ))
open_usd() { adb shell input tap $UX $UY; sleep 1.5; kb_shown || fail "клавиатура не открылась по тапу на сумму"; }
still_usd() {
  screen
  if [ -z "$ADJ" ]; then
    grep -q 'text="1 USD = ' "$WORK/ui.txt" || fail "после закрытия клавиатуры активной стала другая строка"
  else
    # С поправкой тап строку базой не делает: курсы по-прежнему от EUR, суммы
    # те же, а курсор после закрытия клавиатуры не должен остаться ни в одном поле.
    grep -q 'text="1 EUR = ' "$WORK/ui.txt" || fail "с поправкой тап по строке сменил базу без ввода"
    grep 'id/etAmount' "$WORK/ui.txt" | grep -q 'focused="true"' && fail "после закрытия клавиатуры курсор остался в поле"
    adj_intact "закрытие клавиатуры"
  fi
}
# «Готово». Без imeOptions на этом месте была «Далее», и она прыгала в соседнюю строку
open_usd; adb shell input keyevent KEYCODE_ENTER; sleep 1.5
kb_shown && fail "клавиша «Готово» не закрыла клавиатуру"
still_usd
# тап по пустому месту — между последней строкой и подвалом (не по самой клавиатуре!)
open_usd; screen
read -r _ _ _ RB <<<"$(bounds 'id/recyclerView')"
LB=$(grep 'etAmount' "$WORK/ui.txt" | grep -o '\]\[[0-9]*,[0-9]*\]' | grep -o ',[0-9]*' | tr -d , | sort -n | tail -1)
[ $(( RB - LB )) -gt 120 ] || fail "под списком нет пустого места для проверки (низ строки $LB, низ списка $RB)"
adb shell input tap $(( (x1+x2)/2 )) $(( (LB + 60 + RB) / 2 )); sleep 1.5
kb_shown && fail "тап по пустому месту не закрыл клавиатуру"
still_usd
# ЭКСПЕРИМЕНТ: значок в шапке (оставлять ли его — решает владелец)
open_usd; screen
B=$(bounds 'id/btnHideKeyboard'); [ -n "$B" ] || fail "при открытой клавиатуре нет значка «спрятать клавиатуру»"
read -r a b c d <<<"$B"; adb shell input tap $(( (a+c)/2 )) $(( (b+d)/2 )); sleep 1.5
kb_shown && fail "значок в шапке не закрыл клавиатуру"
screen; grep -q 'id/btnHideKeyboard' "$WORK/ui.txt" && fail "значок остался на экране после закрытия клавиатуры"
still_usd
}

step_list_restore() {
# Клавиатура прокручивает список, чтобы строка ввода была видна. После её
# закрытия список раньше так и оставался сдвинутым вверх. Валют много, чтобы
# нижнюю строку клавиатура точно накрывала и список был вынужден сдвинуться.
launch_with EUR,USD,RSD,GBP,CHF,JPY,CNY,TRY,GEL,ILS,PLN,CZK "$ADJ"
AMOUNTS0=$(amounts)
# «как стоит список» — код и место первой видимой строки
layout() { screen; grep 'id/tvCode' "$WORK/ui.txt" | head -1 | grep -oE '(text="[A-Z]+"|bounds="[^"]*")' | paste -sd' ' -; }
BEFORE=$(layout)
# нижняя целиком видимая строка ввода
LAST=$(grep 'id/etAmount' "$WORK/ui.txt" | grep -o 'bounds="\[[0-9]*,[0-9]*\]\[[0-9]*,[0-9]*\]"' | grep -o '[0-9]\+' | paste - - - - | tail -1)
read -r lx1 ly1 lx2 ly2 <<<"$LAST"
open_last() {
  adb shell input tap $(( (lx1+lx2)/2 )) $(( (ly1+ly2)/2 )); sleep 2
  kb_shown || fail "клавиатура не открылась по тапу на нижнюю сумму"
  [ "$(layout)" != "$BEFORE" ] || fail "клавиатура не сдвинула список — проверять нечего (строка не у низа?)"
}
back_in_place() {   # $1 — чем закрывали
  sleep 1.5; kb_shown && fail "$1: клавиатура не закрылась"
  NOW=$(layout)
  [ "$NOW" = "$BEFORE" ] || fail "$1: список остался сдвинутым (было: $BEFORE; стало: $NOW)"
  adj_intact "$1"
}
open_last; adb shell input keyevent KEYCODE_ENTER; back_in_place "«Готово»"
open_last; adb shell input keyevent KEYCODE_BACK;  back_in_place "системное «Назад»"
open_last; screen; read -r a b c d <<<"$(bounds 'id/btnHideKeyboard')"
adb shell input tap $(( (a+c)/2 )) $(( (b+d)/2 )); back_in_place "значок в шапке"
}

step_card_tap() {
# Тач-экран: целиться в само число незачем. Тап по названию валюты в
# неактивной строке должен сделать её активной, открыть клавиатуру и выделить
# число целиком — набранная цифра заменяет его, а не дописывается.
launch_with EUR,USD,RSD "$ADJ"
AMOUNTS0=$(amounts)
read -r a b c d <<<"$(bounds 'id/tvName' 3)"
[ -n "$d" ] || fail "нет названия третьей валюты на экране"
adb shell input tap $(( (a+c)/2 )) $(( (b+d)/2 )); sleep 1.5
kb_shown || fail "тап по названию валюты не открыл клавиатуру"
screen
if [ -z "$ADJ" ]; then
  onscreen 'text="1 RSD = ' || fail "тап по названию RSD не сделал её строку активной"
else
  # с поправкой курсор переходит, а база и суммы остаются: числа не должны
  # меняться от одного касания
  onscreen 'text="1 EUR = ' || fail "с поправкой тап по строке сменил базу без ввода"
  [ "$(amounts)" = "$AMOUNTS0" ] || fail "с поправкой тап по строке изменил суммы (было: $AMOUNTS0; стало: $(amounts))"
fi
adb shell input text 5; sleep 1; screen
T=$(grep 'id/etAmount' "$WORK/ui.txt" | sed -n 3p | grep -o 'text="[^"]*"')
[ "$T" = 'text="5"' ] || fail "после тапа по карточке число не выделено целиком: ввод «5» дал $T"
# ввод делает строку базой в любом режиме
onscreen 'text="1 RSD = ' || fail "ввод в строке RSD не сделал её базой"
adb shell input keyevent KEYCODE_BACK
}

if from 6; then
echo "→ 6/13 клавиатура убирается"
step_keyboard
echo "  ✓ «Готово», тап по пустому месту и значок в шапке закрывают клавиатуру; активная строка не меняется"
fi

if from 7; then
echo "→ 7/13 после клавиатуры список встаёт на место"
step_list_restore
echo "  ✓ после «Готово», «Назад» и значка в шапке список стоит как до клавиатуры"
fi

if from 8; then
echo "→ 8/13 тап по любому месту карточки открывает ввод"
step_card_tap
echo "  ✓ тап по названию валюты: строка активна, клавиатура открыта, число выделено целиком"
fi

if from 9; then
echo "→ 9/13 поправка к курсу"
# Проверки не зависят от языка: в шагах 6–9 язык приложения — язык эмулятора,
# поэтому элементы ищем по идентификаторам, а тексты сравниваем между собой.
usd_rate() { grep -o 'text="1 EUR = [0-9.]* USD"' "$WORK/ui.txt" | grep -o '[0-9]\+\.[0-9]\+' | head -1 || true; }
badges() { local n; n=$(grep -c 'id/tvAdjustBadge' "$WORK/ui.txt" || true); echo "${n:-0}"; }
# как экран выглядит без поправки
launch_with EUR,USD,RSD
PLAIN_USD=$(usd_rate); PLAIN_INFO=$(status_label)
[ -n "$PLAIN_USD" ] && [ -n "$PLAIN_INFO" ] || fail "не прочитал курс и строку статуса без поправки"
onscreen 'id/adjustBanner' && fail "поправка выключена, а полоса «Курсы с поправкой» на экране"
[ "$(badges)" -eq 0 ] || fail "поправка выключена, а метки «%» на экране"
# Время берём с устройства: срок сброса приложение считает по своим часам.
NOW_MS=$(( $(adb shell date +%s | tr -d '\r') * 1000 ))
FIVE_H_AGO=$(( NOW_MS - 5 * 3600 * 1000 ))
ADJ_FRESH="    <int name=\"adjust_pct_x100\" value=\"150\" />
    <long name=\"adjust_left_at\" value=\"$NOW_MS\" />"
launch_with EUR,USD,RSD "$ADJ_FRESH"
# на экране видно, что курсы пересчитаны, но не видно, на сколько
onscreen 'id/adjustBanner' || fail "поправка включена, а полосы «Курсы с поправкой» нет"
BANNER=$(txt 'id/tvAdjustBanner')
[ -n "$BANNER" ] || fail "в полосе нет текста"
[ "$(status_label)" = "$BANNER" ] || fail "строка статуса вверху не сменилась на «$BANNER»: $(txt 'id/tvStatus')"
grep -q '1[.,]5 *%' "$WORK/ui.txt" && fail "процент поправки показан на главном экране"
[ "$(badges)" -eq 2 ] || fail "метка «%» должна стоять у двух пересчитанных строк (кроме базовой), а их $(badges)"
ADJ_USD=$(usd_rate)
# курс живой и между запусками чуть сдвигается — допуск ±0,1 %
awk -v a="$ADJ_USD" -v p="$PLAIN_USD" 'BEGIN { r = a / p; exit !(r > 1.014 && r < 1.016) }' \
  || fail "курс с поправкой 1.5% — $ADJ_USD, без поправки был $PLAIN_USD: это не +1.5%"
# переходы между строками без ввода не меняют ни одной суммы
A0=$(amounts)
for n in 2 3 1 2 3 2; do tap_on 'id/etAmount' $n; sleep 1; done
kb_shown || fail "тап по сумме не открыл клавиатуру"
screen
[ "$(amounts)" = "$A0" ] || fail "переходы между строками сдвинули суммы (было: $A0; стало: $(amounts))"
onscreen 'text="1 EUR = ' || fail "переход на строку сменил базу без ввода"
# ввод в строке делает базой её: теперь пересчитаны остальные
adb shell input text 7; sleep 1; screen
T=$(txt 'id/etAmount' 2)
[ "$T" = "7" ] || fail "ввод «7» в строке USD дал «$T»"
onscreen 'text="1 USD = ' || fail "ввод в строке USD не сделал её базой"
[ "$(badges)" -eq 2 ] || fail "после ввода метка «%» стоит не у двух строк"
[ "$(txt 'id/etAmount' 1)" != "$(echo "$A0" | grep -o 'text="[^"]*"' | head -1 | sed 's/^text="//; s/"$//')" ] \
  || fail "после ввода в USD сумма в EUR не пересчиталась"
adb shell input keyevent KEYCODE_BACK; sleep 1
# полоса ведёт в настройку; выбор значения окно не закрывает
screen; tap_on 'id/adjustBanner'; sleep 1.5; screen
onscreen 'id/cbAdjustKeep' || fail "нажатие на полосу не открыло настройку поправки"
onscreen 'id/adjustAbout' || fail "в окне поправки нет короткой справки"
tap_on 'text="+3%"'; sleep 1; screen
onscreen 'id/cbAdjustKeep' || fail "выбор значения закрыл окно — до «Действует постоянно» не добраться"
tap_on 'id/button1'; sleep 1
# пункт в настройках — последний, под линией, с выбранным значением
screen; tap_on 'id/btnSettings'; sleep 1.5; screen
[ "$(grep -c 'id/tvValue' "$WORK/ui.txt")" -eq 8 ] || fail "в окне настроек не 8 пунктов"
case "$(txt 'id/tvValue' 8)" in
  *"+3%"*) ;;
  *) fail "в настройках пункт поправки не последний или без значения +3% (последний: $(txt 'id/tvValue' 8))" ;;
esac
tap_on 'id/tvLabel' 8; sleep 1.5; screen
onscreen 'id/cbAdjustKeep' || fail "пункт настроек не открыл окно поправки"
# своё значение: набрать и подтвердить клавишей «Готово»
tap_on 'id/etAdjustCustom'; sleep 1.5
adb shell input text 2.25; adb shell input keyevent KEYCODE_ENTER; sleep 1.5
screen; tap_on 'id/button1'; sleep 1.5; screen
# открывали из настроек — «Закрыть» в поправке возвращает в настройки
onscreen 'id/tvValue' || fail "окно поправки, открытое из настроек, закрылось на главный экран, а не в настройки"
case "$(txt 'id/tvValue' 8)" in
  *"+2.25%"*) ;;
  *) fail "своё значение 2.25 не применилось (пункт настроек: $(txt 'id/tvValue' 8))" ;;
esac
tap_on 'id/tvLabel' 8; sleep 1.5; screen
[ "$(txt 'id/etAdjustCustom')" = "2.25" ] || fail "окно поправки не показывает своё значение 2.25: «$(txt 'id/etAdjustCustom')»"
tap_on 'class="android.widget.RadioButton"' 1; sleep 1   # первая строка — «Выкл.»
tap_on 'id/button1'; sleep 1.5; screen
onscreen 'id/tvValue' || fail "после поправки не вернулись в настройки"
tap_on 'android:id/button2'; sleep 1; screen   # «Закрыть» в настройках
onscreen 'id/adjustBanner' && fail "поправку выключили, а полоса осталась"
[ "$(status_label)" = "$PLAIN_INFO" ] || fail "поправку выключили, а строка статуса не вернулась к «$PLAIN_INFO»: $(txt 'id/tvStatus')"
[ "$(badges)" -eq 0 ] || fail "поправку выключили, а метки «%» остались"
# «Действует постоянно»: и через 5 часов поправка на месте
launch_with EUR,USD,RSD '    <int name="adjust_pct_x100" value="150" />' '    <boolean name="adjust_keep" value="true" />' \
  "    <long name=\"adjust_left_at\" value=\"$FIVE_H_AGO\" />"
onscreen 'id/adjustBanner' || fail "закреплённая поправка сбросилась после перерыва"
# не закреплена и 5 часов не пользовались — сброс, и не молча. Сообщение
# висит 8 секунд: на загруженной машине его можно не успеть ни увидеть, ни нажать,
# поэтому до трёх попыток на всё вместе. Поломка не пройдёт ни в одной.
seen=0; undone=0
for attempt in 1 2 3; do
  adb shell am force-stop $PKG; adb shell pm clear $PKG >/dev/null
  put_prefs EUR,USD,RSD '    <int name="adjust_pct_x100" value="150" />' "    <long name=\"adjust_left_at\" value=\"$FIVE_H_AGO\" />"
  wake; adb shell am start -n $ACT >/dev/null
  shown=0
  for i in 1 2 3 4; do
    screen
    if onscreen 'id/btnAdjustUndo'; then seen=1; shown=1; break; fi
  done
  [ "$shown" -eq 1 ] || continue
  onscreen 'id/adjustBanner' && fail "поправка просрочена на 5 часов, но не сбросилась"
  tap_on 'id/btnAdjustUndo'; sleep 1; screen
  if onscreen 'id/adjustBanner'; then undone=1; break; fi
done
[ "$seen" -eq 1 ] || fail "поправка просрочена, а сообщения о сбросе с «Вернуть» на экране не было"
[ "$undone" -eq 1 ] || fail "«Вернуть» не вернуло поправку"
onscreen 'id/btnAdjustUndo' && fail "после «Вернуть» сообщение о сбросе осталось"
echo "  ✓ полоса и метки на экране, процент скрыт; курс +1.5%; переходы суммы не двигают, ввод меняет базу; настройка, «постоянно», сброс с «Вернуть»"
# Округление сумм: третий пункт настроек. 100 EUR в долларах по курсу на экране —
# вверх и к ближайшему; сравниваем с расчётом от того же курса.
launch_with EUR,USD,RSD
R=$(usd_rate)
# сумма EUR подобрана так, чтобы в долларах вышло ≈100.3: вверх — 101, к ближайшему — 100.
# На «круглой» сумме оба способа могли бы совпасть, и проверка ничего бы не ловила.
EUR_IN=$(awk -v r="$R" 'BEGIN { printf "%.2f", 100.3 / r }')
UP=101; NEAR=100
tap_on 'id/etAmount' 1; sleep 1; adb shell input text "$EUR_IN"; adb shell input keyevent KEYCODE_BACK; sleep 1; screen
[ "$(txt 'id/etAmount' 2)" = "$UP" ] || fail "округление вверх: $EUR_IN EUR по курсу $R — ждали $UP USD, на экране $(txt 'id/etAmount' 2)"
tap_on 'id/btnSettings'; sleep 1.5; screen
tap_on 'id/tvLabel' 3; sleep 1.5; screen
onscreen 'class="android.widget.CheckedTextView"' || fail "третий пункт настроек не открыл выбор округления"
tap_on 'android:id/text1' 2; sleep 1.5; screen
onscreen 'id/tvValue' || fail "выбор округления не вернул в настройки"
onscreen 'id/setAbout' || fail "внизу настроек нет ссылки «О приложении»"
onscreen 'id/setPrivacy' || fail "внизу настроек нет ссылки на Privacy"
# «Назад» в окне выбора тоже возвращает в настройки, а не на главный экран
tap_on 'id/tvLabel' 1; sleep 1.5; screen
onscreen 'class="android.widget.CheckedTextView"' || fail "первый пункт настроек не открыл выбор оформления"
tap_on 'android:id/button2'; sleep 1.5; screen
onscreen 'id/tvValue' || fail "«Назад» в окне выбора закрыло настройки, а не вернуло в них"
tap_on 'android:id/button2'; sleep 1; screen   # «Закрыть» в настройках
[ "$(txt 'id/etAmount' 2)" = "$NEAR" ] || fail "округление к ближайшему: ждали $NEAR USD, на экране $(txt 'id/etAmount' 2)"
echo "  ✓ округление: вверх — $UP, к ближайшему — $NEAR (курс $R); «Назад» и выбор возвращают в настройки"
# всё, что проверено в шагах 6–8, — ещё раз с включённой поправкой
ADJ=$ADJ_ON
step_keyboard;     echo "  ✓ с поправкой: клавиатура убирается, суммы и полоса на месте"
step_list_restore; echo "  ✓ с поправкой: после клавиатуры список встаёт на место"
step_card_tap;     echo "  ✓ с поправкой: тап по карточке открывает ввод и не двигает суммы"
ADJ=""
fi

if from 10; then
echo "→ 10/13 сумма после закрытия приложения"
# start_wait <что ждать на экране>: запуск без очистки данных
start_wait() {
  wake; adb shell am start -n $ACT >/dev/null
  for i in $(seq 1 25); do sleep 1; screen; onscreen "$1" && break; done
  onscreen "$1" || { adb shell "run-as $PKG cat shared_prefs/axe_prefs.xml" | grep -E "saved_|adjust_left|amount_memory" >&2; adb logcat -b events -d | grep -E "wm_on_(stop|paused)_called.*MainActivity" >&2; fail "после запуска на экране нет «$1»"; }
}
# launch_saved <что ждать> <валюты> [строки настроек…]: чистые данные, настройки, запуск
launch_saved() { local want=$1; shift; adb shell am force-stop $PKG; adb shell pm clear $PKG >/dev/null; put_prefs "$@"; start_wait "$want"; }
# Свернуть (тут сумма записывается) и убить процесс — как смахнуть из «Недавних».
# Ждём настоящего onStop (там пишется сумма), а не фиксированную паузу: на медленном
# эмуляторе он приходил через 1,8 с, и убитый через 1,5 с процесс ничего не сохранял.
kill_app() {
  adb logcat -b events -c
  adb shell input keyevent KEYCODE_HOME
  for i in $(seq 1 40); do
    adb logcat -b events -d | grep -q 'wm_on_stop_called.*MainActivity' && break; sleep 0.25
  done
  adb logcat -b events -d | grep -q 'wm_on_stop_called.*MainActivity' || fail "после «Домой» приложение так и не остановилось за 10 с"
  sleep 0.3; adb shell am force-stop $PKG
}
# По умолчанию — 12 часов: набрали в USD, закрыли, открыли — 50 USD на месте
launch_with EUR,USD,RSD
tap_on 'id/etAmount' 2; sleep 1; adb shell input text 50; adb shell input keyevent KEYCODE_BACK; sleep 1
kill_app; start_wait 'text="1 USD = '
[ "$(txt 'id/etAmount' 2)" = "50" ] || fail "после закрытия сумма не вернулась: в строке USD «$(txt 'id/etAmount' 2)», ждали 50"
# «Пока приложение открыто» — пятый пункт настроек, первый вариант: после закрытия снова 1 EUR
screen; tap_on 'id/btnSettings'; sleep 1.5; screen
tap_on 'id/tvLabel' 5; sleep 1.5; screen
onscreen 'class="android.widget.CheckedTextView"' || fail "пятый пункт настроек не открыл выбор «Помнить сумму»"
[ "$(grep -c 'class="android.widget.CheckedTextView"' "$WORK/ui.txt")" -eq 4 ] || fail "в «Помнить сумму» не 4 варианта"
SESSION_LABEL=$(txt 'android:id/text1' 1)
tap_on 'android:id/text1' 1; sleep 1.5; screen
onscreen 'id/tvValue' || fail "выбор «Помнить сумму» не вернул в настройки"
[ "$(txt 'id/tvValue' 5)" = "$SESSION_LABEL" ] || fail "пункт «Помнить сумму» показывает «$(txt 'id/tvValue' 5)», ждали «$SESSION_LABEL»"
tap_on 'android:id/button2'; sleep 1
kill_app; start_wait 'text="1 EUR = '
[ "$(txt 'id/etAmount' 1)" = "42" ] || fail "«Пока приложение открыто»: после закрытия в EUR «$(txt 'id/etAmount' 1)», ждали 42"
# Сроки — по часам устройства: сумма записана 11 / 13 часов / 30 дней назад
NOW_MS=$(( $(adb shell date +%s | tr -d '\r') * 1000 ))
ago() { echo "    <long name=\"adjust_left_at\" value=\"$(( NOW_MS - $1 * 3600 * 1000 ))\" />"; }
SAVED='    <string name="saved_code">USD</string>
    <string name="saved_amount">50.0</string>'
launch_saved 'text="1 USD = ' EUR,USD,RSD "$SAVED" "$(ago 11)"
[ "$(txt 'id/etAmount' 2)" = "50" ] || fail "12 часов, прошло 11: сумма не вернулась (USD «$(txt 'id/etAmount' 2)»)"
launch_saved 'text="1 EUR = ' EUR,USD,RSD "$SAVED" "$(ago 13)"
[ "$(txt 'id/etAmount' 1)" = "42" ] || fail "12 часов, прошло 13: сумма не сбросилась (EUR «$(txt 'id/etAmount' 1)»)"
launch_saved 'text="1 USD = ' EUR,USD,RSD "$SAVED" "$(ago 13)" '    <int name="amount_memory" value="2" />'
[ "$(txt 'id/etAmount' 2)" = "50" ] || fail "24 часа, прошло 13: сумма не вернулась (USD «$(txt 'id/etAmount' 2)»)"
launch_saved 'text="1 EUR = ' EUR,USD,RSD "$SAVED" "$(ago 25)" '    <int name="amount_memory" value="2" />'
[ "$(txt 'id/etAmount' 1)" = "42" ] || fail "24 часа, прошло 25: сумма не сбросилась (EUR «$(txt 'id/etAmount' 1)»)"
launch_saved 'text="1 USD = ' EUR,USD,RSD "$SAVED" "$(ago 720)" '    <int name="amount_memory" value="3" />'
[ "$(txt 'id/etAmount' 2)" = "50" ] || fail "«Всегда», прошло 30 дней: сумма не вернулась (USD «$(txt 'id/etAmount' 2)»)"
# валюты из сохранённой суммы больше нет в списке — обычный старт
launch_saved 'text="1 EUR = ' EUR,RSD "$SAVED" "$(ago 1)"
[ "$(txt 'id/etAmount' 1)" = "42" ] || fail "валюту суммы убрали из списка, а старт не с 42 EUR (EUR «$(txt 'id/etAmount' 1)»)"
echo "  ✓ 12 ч по умолчанию: сумма переживает закрытие, через 13 ч — снова 42; 24 ч и «Всегда» помнят; «Пока открыто» забывает"
fi

if from 11; then
echo "→ 11/13 «Добавить валюту» с клавиатурой: прокруткой видны все найденные"
# Экран как у невысокого телефона: при открытой клавиатуре на список остаётся
# ~1 строка (1700: у клавиатуры эмулятора появилась строка подсказок, и при 1600
# список сжимался меньше строки — прокручивать было нечего). Раньше у списка была постоянная высота, низ уходил под клавиатуру,
# и прокрутка не доставала до последних строк. По «rub» последняя — AWG
# (подстрока в «Aruba»): RUB, затем белорусские рубли, затем она.
adb shell wm size 1080x1700
launch_with EUR,USD
for try in 1 2 3; do
  screen; if onscreen 'id/etSearch'; then tap_on 'id/etSearch'; else tap_on 'id/btnAddCurrency'; fi
  for i in $(seq 1 10); do sleep 0.5; kb_shown && break; done
  kb_shown && break
done
kb_shown || fail "в «Добавить валюту» клавиатура не открылась"
adb shell input text rub; sleep 1.5; screen
read -r LX LT LR LB <<<"$(bounds 'id/listView')"
[ -n "${LB:-}" ] || fail "нет списка валют в окне"
seen=""
for i in $(seq 1 25); do
  # пустой экран (кадр без строк) — не ошибка: иначе set -e молча обрывал весь прогон
  screen; seen="$seen $(grep 'id/tvCode' "$WORK/ui.txt" | grep -o ' text="[A-Z0-9]*"' | cut -d'"' -f2 | tr '\n' ' ' || true)"
  echo "$seen" | grep -qw AWG && break
  adb shell input swipe $(( (LX+LR)/2 )) $(( LB - 8 )) $(( (LX+LR)/2 )) $(( LT + 8 )) 400
done
kb_shown || fail "клавиатура закрылась при прокрутке — проверка не про то"
echo "$seen" | grep -qw AWG || fail "при открытой клавиатуре прокруткой не дойти до последней строки AWG, видно:$(echo $seen | tr ' ' '\n' | awk '!a[$0]++' | paste -sd' ' -)"
read -r _ RT _ RB <<<"$(bounds 'text="AWG"')"
read -r _ CT _ _ <<<"$(bounds 'android:id/button2')"
[ "$RB" -le "$CT" ] || fail "строка AWG под кнопкой «Отмена»: низ $RB, кнопка с $CT"
adb shell input keyevent KEYCODE_BACK; adb shell input keyevent KEYCODE_BACK
adb shell wm size reset
echo "  ✓ экран 1080×1700, клавиатура открыта: по «rub» прокруткой видна последняя строка AWG, над кнопкой «Отмена»"
fi

if from 12; then
echo "→ 12/13 поиск валют: страна, неверная раскладка, названия из словаря"
# Сам алгоритм проверяет юнит-тест на общих случаях (tools/search/cases.json);
# здесь — что окно им пользуется и показывает подсказку «почему нашлась».
launch_with EUR,USD
for try in 1 2 3; do
  screen; if onscreen 'id/etSearch'; then tap_on 'id/etSearch'; else tap_on 'id/btnAddCurrency'; fi
  for i in $(seq 1 10); do sleep 0.5; kb_shown && break; done
  kb_shown && break
done
screen; onscreen 'id/etSearch' || fail "окно «Добавить валюту» не открылось"
# первая строка текста в дампе — по атрибуту text до resource-id
first_text() { screen; grep -o "text=\"[^\"]*\" resource-id=\"$PKG:id/$1\"" "$WORK/ui.txt" | head -1 | cut -d'"' -f2; }
clear_search() { adb shell input keyevent KEYCODE_MOVE_END; adb shell input keyevent $(printf 'KEYCODE_DEL %.0s' $(seq 1 12)); }
adb shell input text srb; sleep 1.5
[ "$(first_text tvCode)" = RSD ] || fail "по «srb» первой не RSD: $(first_text tvCode)"
[ "$(first_text tvWhy)" = "Serbia → RSD" ] || fail "по «srb» подсказка «$(first_text tvWhy)», ждали «Serbia → RSD»"
clear_search; adb shell input text lbyfh; sleep 1.5
[ "$(first_text tvCode)" = RSD ] || fail "по «lbyfh» (динар в латинской раскладке) первой не RSD: $(first_text tvCode)"
clear_search; adb shell input text bitcoin; sleep 1.5
[ "$(first_text tvCode)" = BTC ] && [ "$(first_text tvName)" = Bitcoin ] || fail "по «bitcoin» первой «$(first_text tvCode) $(first_text tvName)», ждали «BTC Bitcoin»"
# убрали клавиатуру — список снова во всю высоту (раньше оставался коротким, как под клавиатурой)
clear_search; adb shell input text '\$'; sleep 1.5; screen
read -r _ T1 _ B1 <<<"$(bounds 'id/listView')"
adb shell input keyevent KEYCODE_BACK; sleep 1.5
kb_shown && fail "клавиша «Назад» не убрала клавиатуру"
screen; onscreen 'id/etSearch' || fail "«Назад» закрыла окно вместо клавиатуры"
read -r _ T2 _ B2 <<<"$(bounds 'id/listView')"
[ $(( B2 - T2 )) -gt $(( (B1 - T1) * 3 / 2 )) ] || fail "клавиатуру убрали, а список не вырос: $(( B1 - T1 )) → $(( B2 - T2 )) px"
adb shell input keyevent KEYCODE_BACK
echo "  ✓ «srb» → RSD с подсказкой «Serbia → RSD», «lbyfh» → RSD, «bitcoin» → BTC Bitcoin; без клавиатуры список вырос $(( B1 - T1 )) → $(( B2 - T2 )) px"
fi

if from 13; then
echo "→ 13/13 курс центробанка: банк и дата вверху, курс как у банка, валюта не из листа помечена"
# Разбор источников проверяет юнит-тест на общих случаях (tools/cb/cases.json);
# здесь — что экран им пользуется. 7 — пункт «Курс центробанка» после шести источников.
adb shell am force-stop $PKG; adb shell pm clear $PKG >/dev/null
put_prefs RSD,EUR,USD,GEL '    <int name="rate_source" value="7" />' '    <string name="cb_bank">nbs</string>'
wake; adb shell am start -n $ACT >/dev/null
# проверки не зависят от языка: на эмуляторе приложение бывает и по-русски
for i in $(seq 1 30); do sleep 1; screen; txt 'id/tvStatus' | grep -q 'NBS' && onscreen 'text="1 USD = ' && onscreen '1 GEL = .* · ' && break; done
st=$(txt 'id/tvStatus')
echo "$st" | grep -qE 'NBS.*[0-9]' || fail "строка статуса не называет курс NBS с датой: «$st»"
USDLINE=$(grep -o 'text="1 USD = [^"]*"' "$WORK/ui.txt" | head -1 || true)
# как публикует банк: до 4 знаков без нулей в конце (109.7010 → 109.701); рыночный — ровно 2 (109.70)
echo "$USDLINE" | grep -qE '^text="1 USD = [0-9]+(\.[0-9]{0,3}[1-9])? RSD"$' || fail "строка USD не в виде курса НБС (к динару, до 4 знаков): $USDLINE"
onscreen '1 GEL = [0-9.]* RSD · [^"]*NBS' || fail "GEL нет в листе НБС — строка должна быть рыночной с пометкой: $(grep -o 'text="1 GEL[^"]*"' "$WORK/ui.txt" || true)"
echo "  ✓ «${st%%[[:space:]]}», ${USDLINE#text=}, GEL по рынку с пометкой"
fi

echo "✓ Android smoke пройден"
