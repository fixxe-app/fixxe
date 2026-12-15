#!/usr/bin/env python3
"""Шаги выпуска iOS-версии, которых нет (или которые сломаны) в appstore-ops.

Запускается из tools/ship-ios.sh интерпретатором appstore-ops (в нём есть
cryptography). Ключ App Store Connect берётся из профиля testflight-ops,
путь к которому — в переменной TESTFLIGHT_OPS_PROFILE (ship-ios.sh берёт её
из .release.local); сам ключ в репозитории не хранится.

  asc_release.py state 1.65     — состояние версии в App Store (или NONE)
  asc_release.py finish 1.65    — проверить и отправить версию на ревью
  asc_release.py clear-shots 1.65 — убрать из версии все скриншоты
  asc_release.py adopt 1.68     — прошлая версия ещё не вышла: снять её с ревью
                                  и переименовать в 1.68
  asc_release.py has-build 1.68 — загружена ли сборка этой версии (код 0/1)
  asc_release.py unsubmit 1.69  — снять версию с ревью (станет редактируемой)
  asc_release.py whats-new 1.69 — записать «Что нового» из манифеста во все локали

adopt: Apple не даёт завести новую версию, пока прошлая не выпущена. Если
прошлая ещё ждёт ревью, заявку отменяем (версия становится DEVELOPER_REJECTED,
то есть снова редактируемой) и меняем ей номер. Дальше ship-ios.sh загружает
новую сборку, finish прикрепляет её вместо старой, тексты и кадры заменяются.

clear-shots: новая версия в App Store наследует скриншоты прошлой, а
`appstore-ops screenshots upload` только добавляет кадры. Без очистки на
витрине оказались бы и старые кадры, и новые.

finish:
  1. версия есть и к ней прикреплена сборка этой же версии;
  2. «Что нового» заполнено во ВСЕХ локалях и совпадает с манифестом —
     `metadata push` может оборваться на полпути (1.64), и тогда Apple отвечает
     на отправку только невнятным ENTITY_STATE_INVALID; а может не залить
     ничего, и тогда остались бы тексты прошлой версии (1.69);
  3. выпуск сразу после одобрения (AFTER_APPROVAL), без рекламного ID;
  4. отправка на ревью через reviewSubmissions — `appstore-ops submit`
     сломан (Apple убрала appAvailabilities); сразу после загрузки сборки
     Apple ещё обрабатывает материалы, поэтому — с повторами.
Код возврата 3 — пустые или старые «Что нового» (ship-ios.sh перезальёт тексты и
повторит), остальное ненулевое — ошибка.
"""
import base64, json, os, pathlib, re, sys, time, urllib.error, urllib.request

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, utils as asu

APP = "6815242016"   # FIXXE в App Store Connect (публичный id, он же в ссылке магазина)
CFG = pathlib.Path(os.environ.get("TESTFLIGHT_OPS_PROFILE") or sys.exit(
    "✗ задайте TESTFLIGHT_OPS_PROFILE — путь к профилю testflight-ops с ключом App Store Connect"))

_cfg = CFG.read_text()
_field = lambda k: re.search(rf"^{k}:\s*\"?([^\"\n]+)\"?", _cfg, re.M).group(1).strip()
_ISS, _KID = _field("asc_issuer_id"), _field("asc_key_id")
_KEY = serialization.load_pem_private_key(
    pathlib.Path(_field("asc_key_path")).expanduser().read_bytes(), password=None)


def _token():
    b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=")
    h = b64(json.dumps({"alg": "ES256", "kid": _KID, "typ": "JWT"}, separators=(",", ":")).encode())
    p = b64(json.dumps({"iss": _ISS, "exp": int(time.time()) + 900, "aud": "appstoreconnect-v1"},
                       separators=(",", ":")).encode())
    r, s = asu.decode_dss_signature(_KEY.sign(h + b"." + p, ec.ECDSA(hashes.SHA256())))
    return (h + b"." + p + b"." + b64(r.to_bytes(32, "big") + s.to_bytes(32, "big"))).decode()


def req(method, path, body=None):
    rq = urllib.request.Request("https://api.appstoreconnect.apple.com" + path, method=method,
                                headers={"Authorization": f"Bearer {_token()}", "Content-Type": "application/json"},
                                data=json.dumps(body).encode() if body else None)
    try:
        raw = urllib.request.urlopen(rq, timeout=60).read()
        return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        return {"err": e.code, "body": e.read().decode()}


def _manifest():
    import yaml
    return yaml.safe_load((pathlib.Path(__file__).resolve().parent.parent / "appstore/manifest.yaml").read_text())


def version(ver):
    vs = req("GET", f"/v1/apps/{APP}/appStoreVersions?filter[platform]=IOS&limit=10")["data"]
    return next((v for v in vs if v["attributes"]["versionString"] == ver), None)


PENDING = ("WAITING_FOR_REVIEW", "IN_REVIEW")
EDITABLE = ("PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY")


def _cancel_review(vid, label, state):
    """Снять версию с ревью и дождаться, пока она станет редактируемой (DEVELOPER_REJECTED)."""
    subs = req("GET", f"/v1/reviewSubmissions?filter[app]={APP}&filter[platform]=IOS&limit=20")["data"]
    sid = None
    for sub in subs:
        if sub["attributes"]["state"] not in ("WAITING_FOR_REVIEW", "IN_REVIEW", "UNRESOLVED_ISSUES"):
            continue
        items = req("GET", f"/v1/reviewSubmissions/{sub['id']}/items?include=appStoreVersion").get("data", [])
        if any(((i.get("relationships") or {}).get("appStoreVersion") or {}).get("data", {}).get("id") == vid
               for i in items):
            sid = sub["id"]; break
    if not sid:
        sys.exit(f"✗ {label} в состоянии {state}, но заявки на ревью с ней не нашёл")
    r = req("PATCH", f"/v1/reviewSubmissions/{sid}", {"data": {"type": "reviewSubmissions", "id": sid,
            "attributes": {"canceled": True}}})
    if "err" in r:
        sys.exit(f"✗ не удалось снять {label} с ревью: {r['body'][:300]}")
    print(f"  {label} снята с ревью, жду, пока станет редактируемой…")
    for _ in range(40):                        # до 10 минут
        state = req("GET", f"/v1/appStoreVersions/{vid}")["data"]["attributes"]["appStoreState"]
        if state in EDITABLE:
            return state
        time.sleep(15)
    sys.exit(f"✗ {label} так и не стала редактируемой: {state}")


def cmd_unsubmit(ver):
    v = version(ver) or sys.exit(f"✗ версии {ver} в App Store Connect нет")
    state = v["attributes"]["appStoreState"]
    if state not in PENDING:
        print(f"  {ver} в состоянии {state} — снимать с ревью нечего"); return
    print(f"✓ {ver} теперь {_cancel_review(v['id'], ver, state)}")


def cmd_adopt(ver):
    if version(ver):
        return
    vs = req("GET", f"/v1/apps/{APP}/appStoreVersions?filter[platform]=IOS&limit=10")["data"]
    old = next((v for v in vs if v["attributes"]["appStoreState"] in PENDING + EDITABLE), None)
    if not old:
        return
    oid, over, ost = old["id"], old["attributes"]["versionString"], old["attributes"]["appStoreState"]
    if ost in PENDING:
        ost = _cancel_review(oid, over, ost)
    r = req("PATCH", f"/v1/appStoreVersions/{oid}", {"data": {"type": "appStoreVersions", "id": oid,
            "attributes": {"versionString": ver}}})
    if "err" in r:
        sys.exit(f"✗ не удалось переименовать {over} в {ver}: {r['body'][:300]}")
    print(f"✓ невыпущенная {over} ({ost}) стала версией {ver}")


def _builds(ver):
    return req("GET", f"/v1/builds?filter[app]={APP}&filter[preReleaseVersion.version]={ver}"
                      f"&sort=-uploadedDate&limit=5").get("data", [])


def cmd_has_build(ver):
    sys.exit(0 if _builds(ver) else 1)


def cmd_state(ver):
    v = version(ver)
    print(v["attributes"]["appStoreState"] if v else "NONE")


def cmd_clear_shots(ver):
    v = version(ver) or sys.exit(f"✗ версии {ver} нет в App Store Connect")
    state = v["attributes"]["appStoreState"]
    if state not in ("PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED"):
        sys.exit(f"✗ версия {ver} в состоянии {state} — скриншоты менять нельзя")
    locs = req("GET", f"/v1/appStoreVersions/{v['id']}/appStoreVersionLocalizations?limit=50")["data"]
    gone = 0
    for loc in locs:
        sets = req("GET", f"/v1/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets?limit=50").get("data", [])
        for st in sets:
            shots = req("GET", f"/v1/appScreenshotSets/{st['id']}/appScreenshots?limit=50").get("data", [])
            for sh in shots:
                r = req("DELETE", f"/v1/appScreenshots/{sh['id']}")
                if r.get("err"): sys.exit(f"✗ не удалось удалить скриншот: {r['err']} {r['body'][:200]}")
                gone += 1
    print(f"✓ из версии {ver} убрано старых скриншотов: {gone}")


def cmd_whats_new(ver):
    """«Что нового» из манифеста — напрямую в локали версии. `metadata push`
    сначала пишет категории, и если Apple на этом зависает (1.69: таймаут),
    до текстов он не доходит вовсе."""
    v = version(ver) or sys.exit(f"✗ версии {ver} в App Store Connect нет")
    want = {k: (x.get("whats_new") or "").strip() for k, x in _manifest()["locales"].items()}
    locs = req("GET", f"/v1/appStoreVersions/{v['id']}/appStoreVersionLocalizations?limit=50")["data"]
    done = 0
    for loc in locs:
        text = want.get(loc["attributes"]["locale"])
        if not text or (loc["attributes"].get("whatsNew") or "").strip() == text:
            continue
        r = req("PATCH", f"/v1/appStoreVersionLocalizations/{loc['id']}", {"data": {
                "type": "appStoreVersionLocalizations", "id": loc["id"], "attributes": {"whatsNew": text}}})
        if "err" in r:
            sys.exit(f"✗ {loc['attributes']['locale']}: не записать «Что нового»: {r['body'][:300]}")
        done += 1
    print(f"  «Что нового» записано в {done} из {len(locs)} локалей (остальные уже совпадали)")


def cmd_finish(ver):
    v = version(ver)
    if not v:
        sys.exit(f"✗ версии {ver} в App Store Connect нет")
    vid = v["id"]
    state = v["attributes"]["appStoreState"]
    if state in ("WAITING_FOR_REVIEW", "IN_REVIEW", "READY_FOR_SALE", "PENDING_DEVELOPER_RELEASE"):
        print(f"✓ {ver} уже {state} — отправлять нечего"); return

    # 1. сборка прикреплена и она этой же версии. Версия, переименованная
    #    через adopt, ещё держит сборку прошлой — ставим свою, дождавшись,
    #    пока Apple её обработает.
    b = req("GET", f"/v1/appStoreVersions/{vid}/build")
    build = b.get("data")
    pre = req("GET", f"/v1/builds/{build['id']}/preReleaseVersion").get("data", {}) if build else {}
    bver = pre.get("attributes", {}).get("version")
    if bver != ver:
        for _ in range(60):                        # до 30 минут
            ok = [x for x in _builds(ver) if x["attributes"]["processingState"] == "VALID"]
            if ok:
                break
            print("  сборка ещё обрабатывается у Apple, жду…"); time.sleep(30)
        else:
            sys.exit(f"✗ сборки {ver} в состоянии VALID так и не появилось")
        r = req("PATCH", f"/v1/appStoreVersions/{vid}/relationships/build",
                {"data": {"type": "builds", "id": ok[0]["id"]}})
        if "err" in r:
            sys.exit(f"✗ не удалось прикрепить сборку {ver}: {r['body'][:300]}")
        build = req("GET", f"/v1/appStoreVersions/{vid}/build").get("data")
        bver = ver
        print(f"  прикреплена сборка {build['attributes']['version']} ({ver})")
    if not build:
        sys.exit(f"✗ к версии {ver} не прикреплена сборка")
    if bver != ver:
        sys.exit(f"✗ к версии {ver} прикреплена сборка версии {bver}")
    print(f"  сборка {build['attributes']['version']} ({bver}), {build['attributes']['processingState']}")

    # 2. «Что нового» во всех локалях
    #    и совпадает с манифестом: новая версия наследует тексты прошлой, и
    #    если заливка не прошла, на ревью ушли бы старые «Что нового» (1.69)
    locs = req("GET", f"/v1/appStoreVersions/{vid}/appStoreVersionLocalizations?limit=50")["data"]
    want = {k: (v.get("whats_new") or "").strip() for k, v in _manifest()["locales"].items()}
    got = {l["attributes"]["locale"]: (l["attributes"].get("whatsNew") or "").strip() for l in locs}
    empty = [k for k, v in got.items() if not v]
    stale = [k for k, v in got.items() if v and want.get(k) and v != want[k]]
    if empty or stale:
        if empty: print(f"✗ пустое «Что нового» в {len(empty)} из {len(locs)} локалей: {', '.join(empty)}")
        if stale: print(f"✗ «Что нового» не из манифеста (старое?) в {len(stale)} из {len(locs)} локалей: {', '.join(stale)}")
        sys.exit(3)
    print(f"  «Что нового» во всех {len(locs)} локалях — как в манифесте")

    # 3. выпуск сразу после одобрения
    r = req("PATCH", f"/v1/appStoreVersions/{vid}", {"data": {"type": "appStoreVersions", "id": vid,
            "attributes": {"releaseType": "AFTER_APPROVAL", "usesIdfa": False}}})
    if "err" in r:
        sys.exit(f"✗ не удалось выставить выпуск после одобрения: {r['body'][:300]}")

    # 4. отправка на ревью
    subs = req("GET", f"/v1/reviewSubmissions?filter[app]={APP}&filter[platform]=IOS&limit=20")["data"]
    ready = [s for s in subs if s["attributes"]["state"] == "READY_FOR_REVIEW"]
    # отклонённая версия остаётся в своей заявке (UNRESOLVED_ISSUES), в новую Apple
    # её не берёт — отправляем ту же заявку повторно (1.74 → 1.76)
    unresolved = [s for s in subs if s["attributes"]["state"] == "UNRESOLVED_ISSUES" and any(
        ((i.get("relationships") or {}).get("appStoreVersion") or {}).get("data", {}).get("id") == vid
        for i in req("GET", f"/v1/reviewSubmissions/{s['id']}/items?include=appStoreVersion").get("data", []))]
    if unresolved:
        sid = unresolved[0]["id"]
        # отклонённый пункт помечаем исправленным, иначе submitted=true даёт ENTITY_STATE_INVALID
        for i in req("GET", f"/v1/reviewSubmissions/{sid}/items")["data"]:
            if i["attributes"]["state"] == "REJECTED":
                r = req("PATCH", f"/v1/reviewSubmissionItems/{i['id']}", {"data": {
                        "type": "reviewSubmissionItems", "id": i["id"], "attributes": {"resolved": True}}})
                if "err" in r:
                    sys.exit(f"✗ не пометить замечание исправленным: {r['body'][:300]}")
    elif ready:
        sid = ready[0]["id"]
    else:
        r = req("POST", "/v1/reviewSubmissions", {"data": {"type": "reviewSubmissions",
                "attributes": {"platform": "IOS"}, "relationships": {"app": {"data": {"type": "apps", "id": APP}}}}})
        if "err" in r:
            sys.exit(f"✗ не создать заявку на ревью: {r['body'][:300]}")
        sid = r["data"]["id"]
    # в заявке может уже лежать событие App Store (tools/app-event.py --attach) — версия едет вместе с ним
    items = req("GET", f"/v1/reviewSubmissions/{sid}/items?include=appStoreVersion")["data"]
    if not any(((i.get("relationships") or {}).get("appStoreVersion") or {}).get("data") for i in items):
        for i in range(30):          # до 15 минут: Apple обрабатывает материалы
            r = req("POST", "/v1/reviewSubmissionItems", {"data": {"type": "reviewSubmissionItems",
                    "relationships": {"reviewSubmission": {"data": {"type": "reviewSubmissions", "id": sid}},
                                      "appStoreVersion": {"data": {"type": "appStoreVersions", "id": vid}}}}})
            if "err" not in r:
                break
            body = r["body"]
            if "ASSET_IN_POST_PROCESSING" not in body and i >= 3:
                # не «ещё обрабатывается» — показать, что именно не так
                details = re.findall(r'"detail" : "([^"]+)"', body)
                sys.exit("✗ Apple не принимает версию на ревью:\n  " + "\n  ".join(dict.fromkeys(details)))
            print("  Apple ещё обрабатывает материалы, жду…"); time.sleep(30)
        else:
            sys.exit("✗ за 15 минут Apple так и не приняла версию на ревью")
    r = req("PATCH", f"/v1/reviewSubmissions/{sid}", {"data": {"type": "reviewSubmissions", "id": sid,
            "attributes": {"submitted": True}}})
    if "err" in r:
        sys.exit(f"✗ не отправить заявку: {r['body'][:300]}")
    state = req("GET", f"/v1/appStoreVersions/{vid}")["data"]["attributes"]["appStoreState"]
    print(f"✓ {ver} отправлена на ревью: {state}; выйдет сама после одобрения")


if __name__ == "__main__":
    cmds = {"state": cmd_state, "finish": cmd_finish, "clear-shots": cmd_clear_shots,
            "adopt": cmd_adopt, "has-build": cmd_has_build, "unsubmit": cmd_unsubmit,
            "whats-new": cmd_whats_new}
    if len(sys.argv) != 3 or sys.argv[1] not in cmds:
        sys.exit(__doc__)
    cmds[sys.argv[1]](sys.argv[2])
