#!/usr/bin/env bash
#
# Smoke-тест iOS перед выпуском: гоняет тесты на симуляторе.
#
#   RatesLoadTests (UI) — холодный запуск обязан показать курсы, а кнопка
#     «обновить» обязана пережить частые нажатия и остаться живой.
#   AmountMemoryUITests (UI) — введённая сумма после закрытия: 12 ч по
#     умолчанию, 24 ч, «всегда», «пока приложение открыто».
#   SearchUITests (UI) — «Добавить валюту» ищет по словарю: страна с подсказкой,
#     неверная раскладка, названия криптовалют.
#   CbRateUITests (UI) — курс центробанка: банк и дата в строке статуса, курс как у банка;
#   FIXXETests (юнит) — переключение строк не сдвигает суммы; поиск валют на
#     общих проверках tools/search/cases.json. Это ловит баг,
#     который проявлялся только на Mac: там UI-тесты Apple не запускает,
#     поэтому поведение Mac воспроизведено прямо в тесте модели.
#
#   smoke-ios.sh         — собрать и прогнать
#   smoke-ios.sh build   — только собрать тесты (симулятор не нужен; release.sh
#                          делает это параллельно с вебом и загрузкой эмулятора)
#   smoke-ios.sh test    — только прогнать собранное
set -euo pipefail
cd "$(dirname "$0")/../ios"
MODE="${1:-all}"
DD="$HOME/Library/Developer/Xcode/DerivedData/fixxe-smoke"

SIM="${SIM:-iPhone 17 Pro}"
fail() { echo "✗ $*" >&2; exit 1; }

command -v xcodebuild >/dev/null || fail "нет xcodebuild"

UDID=$(xcrun simctl list devices available | grep -F "    $SIM (" | head -1 | grep -oE '[0-9A-F-]{36}')
[ -n "$UDID" ] || fail "нет симулятора «$SIM»"
TESTS=(-only-testing:FIXXEUITests/RatesLoadTests -only-testing:FIXXEUITests/AmountMemoryUITests
       -only-testing:FIXXEUITests/SearchUITests -only-testing:FIXXEUITests/CbRateUITests -only-testing:FIXXETests)
LOG=$(mktemp -t smoke-ios)

if [ "$MODE" != test ]; then
  command -v xcodegen >/dev/null && xcodegen generate --quiet
  echo "→ собираю тесты iOS"
  xcodebuild build-for-testing -scheme FIXXE -destination "platform=iOS Simulator,id=$UDID" \
    -derivedDataPath "$DD" > "$LOG" 2>&1 || { grep -E ": error:" "$LOG" | head -20; fail "тесты iOS не собрались (лог: $LOG)"; }
  [ "$MODE" = build ] && { rm -f "$LOG"; echo "✓ тесты iOS собраны"; exit 0; }
fi

# Чистое состояние — как у нового пользователя, без кэша курсов. Удаляем
# приложение именно с того симулятора, на котором пойдут тесты: «booted» мог
# оказаться другим, и тогда тесты брали старые сохранённые курсы — ровно так
# прошла бы незамеченной поломка 1.57, при которой курсы вообще не грузились.
xcrun simctl boot "$UDID" >/dev/null 2>&1 || true          # уже запущен — не ошибка
# bootstatus иногда виснет навсегда, хотя симулятор уже Booted (так release.sh простоял 9 ч):
# ждём не дольше 5 минут, потом верим списку устройств
if ! perl -e 'alarm shift; exec @ARGV' 300 xcrun simctl bootstatus "$UDID" -b >/dev/null 2>&1; then
  xcrun simctl list devices | grep -F "($UDID)" | grep -q '(Booted)' || fail "симулятор «$SIM» не загрузился"
fi
if xcrun simctl get_app_container "$UDID" com.karpinity.fixxe >/dev/null 2>&1; then
  xcrun simctl uninstall "$UDID" com.karpinity.fixxe || fail "не удалось удалить приложение с «$SIM»"
fi

echo "→ тесты на «$SIM»"
set +e
xcodebuild test-without-building -scheme FIXXE -destination "platform=iOS Simulator,id=$UDID" \
  -derivedDataPath "$DD" "${TESTS[@]}" > "$LOG" 2>&1
code=$?
# -quiet прятал, какой тест упал и почему — печатаем именно это
grep -E "error: -\[|: error:|Test Case.*failed" "$LOG" | cut -c1-300 | head -20
set -e
[ "$code" -eq 0 ] || fail "тесты iOS не прошли (полный лог: $LOG)"
rm -f "$LOG"
echo "✓ iOS smoke пройден"
