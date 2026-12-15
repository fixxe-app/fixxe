#!/usr/bin/env python3
"""Черновик события App Store (In-App Event) из event.yaml и двух картинок рядом.

    tools/app-event.py store-assets/promo/event-widgets          # создать или обновить
    tools/app-event.py store-assets/promo/event-widgets --check  # только сверить
    tools/app-event.py store-assets/promo/event-widgets --attach # положить в заявку к версии

Повторный запуск правит тот же черновик (ищет по reference_name) и догружает
недостающие картинки. На ревью сам НЕ отправляет: --attach кладёт событие в открытую заявку,
а отправит её ship-ios.sh вместе с версией. Запускать интерпретатором appstore-ops
с TESTFLIGHT_OPS_PROFILE — как tools/asc_release.py.
"""
import pathlib, sys, time, urllib.request

import yaml

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from asc_release import APP, req

LIMITS = {"name": 30, "shortDescription": 50, "longDescription": 120}
MEDIA = {"EVENT_CARD": "event-card.png", "EVENT_DETAILS_PAGE": "event-details.png"}


def call(method, path, body=None):
    r = req(method, path, body)
    if "err" in r:
        sys.exit(f"✗ {method} {path}: {r['err']} {r['body'][:900]}")
    return r


def texts(cfg):
    out = {}
    for locales, *t in cfg["texts"].values():
        for loc in locales:
            if loc in out:
                sys.exit(f"✗ локаль {loc} дважды")
            out[loc] = dict(zip(LIMITS, t))
            for (k, m), s in zip(LIMITS.items(), t):
                if not 0 < len(s) <= m:
                    sys.exit(f"✗ {loc} {k}: {len(s)} знаков, можно {m}")
    return out


def find_event(cfg):
    for e in call("GET", f"/v1/apps/{APP}/appEvents?limit=50")["data"]:
        if e["attributes"]["referenceName"] == cfg["reference_name"]:
            return e


def localizations(eid):
    return {x["attributes"]["locale"]: x for x in
            call("GET", f"/v1/appEvents/{eid}/localizations?limit=50")["data"]}


def shots(lid):
    return call("GET", f"/v1/appEventLocalizations/{lid}/appEventScreenshots?limit=10")["data"]


def upload(lid, kind, path):
    data = path.read_bytes()
    s = call("POST", "/v1/appEventScreenshots", {"data": {
        "type": "appEventScreenshots",
        "attributes": {"fileName": path.name, "fileSize": len(data), "appEventAssetType": kind},
        "relationships": {"appEventLocalization": {"data": {"type": "appEventLocalizations", "id": lid}}}}})["data"]
    for op in s["attributes"]["uploadOperations"]:
        rq = urllib.request.Request(op["url"], method=op["method"], data=data[op["offset"]:op["offset"] + op["length"]],
                                    headers={h["name"]: h["value"] for h in op["requestHeaders"]})
        urllib.request.urlopen(rq, timeout=180).read()
    call("PATCH", f"/v1/appEventScreenshots/{s['id']}", {"data": {
        "type": "appEventScreenshots", "id": s["id"], "attributes": {"uploaded": True}}})


def state(shot):
    return ((shot["attributes"].get("assetDeliveryState") or {}).get("state"))


def sync(d, cfg, want):
    ev = find_event(cfg)
    if ev and ev["attributes"]["eventState"] not in ("DRAFT", "REJECTED"):
        sys.exit(f"✗ событие уже {ev['attributes']['eventState']} — не трогаю")
    terr = [t["id"] for t in call("GET", "/v1/territories?limit=200")["data"]]
    attrs = {"referenceName": cfg["reference_name"], "badge": cfg["badge"], "priority": cfg["priority"],
             "purpose": cfg["purpose"], "purchaseRequirement": cfg["purchase"], "primaryLocale": cfg["primary_locale"],
             "territorySchedules": [{"territories": terr, "publishStart": cfg["publish_start"],
                                     "eventStart": cfg["start"], "eventEnd": cfg["end"]}]}
    if cfg.get("deep_link"):
        attrs["deepLink"] = cfg["deep_link"]
    if ev:
        call("PATCH", f"/v1/appEvents/{ev['id']}", {"data": {"type": "appEvents", "id": ev["id"], "attributes": attrs}})
    else:
        ev = call("POST", "/v1/appEvents", {"data": {"type": "appEvents", "attributes": attrs,
                  "relationships": {"app": {"data": {"type": "apps", "id": APP}}}}})["data"]
    print(f"→ событие {ev['id']}, стран: {len(terr)}")
    have = localizations(ev["id"])
    for loc, t in want.items():
        if loc in have:
            call("PATCH", f"/v1/appEventLocalizations/{have[loc]['id']}", {"data": {
                "type": "appEventLocalizations", "id": have[loc]["id"], "attributes": t}})
            lid = have[loc]["id"]
        else:
            lid = call("POST", "/v1/appEventLocalizations", {"data": {
                "type": "appEventLocalizations", "attributes": {"locale": loc, **t},
                "relationships": {"appEvent": {"data": {"type": "appEvents", "id": ev["id"]}}}}})["data"]["id"]
        old = {s["attributes"]["appEventAssetType"]: s for s in shots(lid)}
        for kind, name in MEDIA.items():
            p, s = d / name, old.get(kind)
            if s and state(s) != "FAILED" and s["attributes"]["fileSize"] == p.stat().st_size:
                continue
            if s:
                call("DELETE", f"/v1/appEventScreenshots/{s['id']}")
            upload(lid, kind, p)
        print(f"  {loc}", flush=True)


def check(cfg, want):
    ev = find_event(cfg) or sys.exit("✗ события нет")
    for _ in range(30):
        have, bad, wait = localizations(ev["id"]), [], 0
        for loc, t in want.items():
            if loc not in have:
                bad.append(f"{loc}: нет"); continue
            if any(have[loc]["attributes"].get(k) != v for k, v in t.items()):
                bad.append(f"{loc}: текст не совпадает")
            st = {s["attributes"]["appEventAssetType"]: state(s) for s in shots(have[loc]["id"])}
            for k in MEDIA:
                if st.get(k) != "COMPLETE":
                    wait += st.get(k) in ("AWAITING_UPLOAD", "UPLOAD_COMPLETE")
                    bad.append(f"{loc}: {k} {st.get(k)}")
        if not wait:
            break
        time.sleep(10)
    a = find_event(cfg)["attributes"]
    print({k: a.get(k) for k in ("referenceName", "eventState", "badge", "priority", "purpose", "purchaseRequirement",
                                 "primaryLocale", "deepLink")})
    for s in a["territorySchedules"] or []:
        print(f"  стран {len(s['territories'])}: показ с {s['publishStart']}, {s['eventStart']} — {s['eventEnd']}")
    if bad:
        sys.exit("✗ " + "; ".join(bad))
    print(f"✓ локалей {len(want)}, тексты совпадают, картинки обработаны")


def attach(cfg):
    ev = find_event(cfg)
    if ev["attributes"]["eventState"] == "READY_FOR_REVIEW":
        print("✓ событие уже в заявке"); return
    subs = call("GET", f"/v1/reviewSubmissions?filter[app]={APP}&filter[platform]=IOS&limit=20")["data"]
    ready = [s for s in subs if s["attributes"]["state"] == "READY_FOR_REVIEW"]
    sid = ready[0]["id"] if ready else call("POST", "/v1/reviewSubmissions", {"data": {
        "type": "reviewSubmissions", "attributes": {"platform": "IOS"},
        "relationships": {"app": {"data": {"type": "apps", "id": APP}}}}})["data"]["id"]
    call("POST", "/v1/reviewSubmissionItems", {"data": {"type": "reviewSubmissionItems", "relationships": {
        "reviewSubmission": {"data": {"type": "reviewSubmissions", "id": sid}},
        "appEvent": {"data": {"type": "appEvents", "id": ev["id"]}}}}})
    print(f"✓ событие в заявке {sid} (ещё не отправлена)")


if __name__ == "__main__":
    d = pathlib.Path(sys.argv[1])
    cfg = yaml.safe_load((d / "event.yaml").read_text())
    want = texts(cfg)
    if "--check" not in sys.argv and "--attach" not in sys.argv:
        sync(d, cfg, want)
    check(cfg, want)
    if "--attach" in sys.argv:
        attach(cfg)
