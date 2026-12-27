#!/usr/bin/env python3
"""هل يعطي حساب API-Football بيانات الموسم الحالي للاعبين المغاربة؟

الاستعمال (Python 3.9+، دون أي مكتبات إضافية):
    API_FOOTBALL_KEY=... python3 check_api_football.py [--season 2026]

يستهلك نحو 8 طلبات من الحصة اليومية ويستغرق نحو دقيقة (حد الباقة المجانية 10 طلبات في الدقيقة).
رمز الخروج: 0 متاح، 1 غير متاح في هذه الباقة، 2 النتيجة غير محسومة.
"""
import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import date, timedelta

BASE_URL = "https://v3.football.api-sports.io"
PAUSE_SECONDS = 6.5
RECENT_DAYS = 45
PLAYERS = [("Achraf", "Hakimi"), ("Noussair", "Mazraoui"), ("Yassine", "Bounou")]


class PlanError(Exception):
    """الباقة لا تسمح بالطلب."""


class ApiError(Exception):
    """أي خطأ آخر: مفتاح، شبكة، حد السرعة."""


def make_client(key):
    def get(path, **params):
        url = f"{BASE_URL}/{path}?{urllib.parse.urlencode(params)}".rstrip("?")
        request = urllib.request.Request(url, headers={"x-apisports-key": key})
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                data = json.load(response)
        except urllib.error.HTTPError as error:
            raise ApiError(f"HTTP {error.code} من /{path}") from error
        except (OSError, ValueError) as error:
            raise ApiError(f"تعذر الاتصال بـ /{path}: {error}") from error
        finally:
            time.sleep(PAUSE_SECONDS)
        return check_errors(data)
    return get


def check_errors(data):
    """الخدمة تعيد الأخطاء داخل الجسم مع HTTP 200: قائمة فارغة عند النجاح، وقاموس عند الخطأ."""
    errors = data.get("errors")
    if errors:
        text = json.dumps(errors, ensure_ascii=False)
        if isinstance(errors, dict) and "plan" in errors:
            raise PlanError(text)
        raise ApiError(text)
    return data["response"]


def current_season(today):
    """الموسم يُسمى بسنة بدايته: 2026 يعني 2026/27."""
    return today.year if today.month >= 7 else today.year - 1


def find_player(get, first, last):
    for item in get("players/profiles", search=last):
        player = item["player"]
        if player.get("nationality") == "Morocco" and first.lower() in (player.get("firstname") or "").lower():
            return player["id"]
    return None


def played_stats(get, player_id, season):
    """إحصائيات اللاعب في المسابقات التي لعب فيها فعلًا، الأكثر دقائق أولًا."""
    response = get("players", id=player_id, season=season)
    stats = response[0]["statistics"] if response else []
    stats = [s for s in stats if s["games"].get("minutes")]
    return sorted(stats, key=lambda s: s["games"]["minutes"], reverse=True)


def check_recent_match(get, team_id, season, today):
    """هل توجد دقائق وتقييمات لآخر مباراة منتهية؟ يعيد (نجاح، وصف)."""
    fixtures = get("fixtures", team=team_id, season=season, status="FT",
                   **{"from": today - timedelta(days=RECENT_DAYS), "to": today})
    if not fixtures:
        return False, f"لا توجد مباريات منتهية في آخر {RECENT_DAYS} يومًا"
    last = max(fixtures, key=lambda f: f["fixture"]["date"])
    label = f'{last["teams"]["home"]["name"]} - {last["teams"]["away"]["name"]} ({last["fixture"]["date"][:10]})'
    games = [p["statistics"][0]["games"]
             for team in get("fixtures/players", fixture=last["fixture"]["id"])
             for p in team["players"]]
    minutes = sum(1 for g in games if g.get("minutes"))
    ratings = sum(1 for g in games if g.get("rating"))
    return bool(minutes and ratings), f"{label}: دقائق لـ {minutes} لاعبًا، وتقييم لـ {ratings}"


def run(get, season, today):
    account = get("status")
    if account:
        used, limit = account["requests"]["current"], account["requests"]["limit_day"]
        print(f'الباقة: {account["subscription"]["plan"]}، الاستهلاك اليوم: {used}/{limit}')
    print(f"الموسم المطلوب: {season}/{(season + 1) % 100:02d}\n")

    team_id, found = None, 0
    for first, last in PLAYERS:
        player_id = find_player(get, first, last)
        if player_id is None:
            print(f"؟ {first} {last}: لم يُعثر عليه")
            continue
        stats = played_stats(get, player_id, season)
        if not stats:
            print(f"؟ {first} {last}: لا دقائق مسجلة هذا الموسم")
            continue
        found += 1
        main = stats[0]
        team_id = team_id or main["team"]["id"]
        print(f'✓ {first} {last} (id {player_id}): {main["team"]["name"]}، {main["league"]["name"]}، '
              f'{main["games"]["minutes"]} دقيقة، تقييم {main["games"].get("rating") or "غير متوفر"}')

    if not found:
        print("\nالنتيجة: غير محسومة. لم تظهر بيانات لأي لاعب، دون رسالة منع من الباقة.")
        return 2
    ok, detail = check_recent_match(get, team_id, season, today)
    print(f'{"✓" if ok else "؟"} آخر مباراة: {detail}')
    if ok:
        print("\nالنتيجة: الموسم الحالي متاح، ومعه إحصائيات المباريات. يمكن بناء صفحات اللاعبين.")
        return 0
    print("\nالنتيجة: غير محسومة. أرقام الموسم متاحة، لكن إحصائيات المباراة الأخيرة ناقصة.")
    return 2


def main():
    today = date.today()
    parser = argparse.ArgumentParser(description="اختبار شمول API-Football للموسم الحالي")
    parser.add_argument("--season", type=int, default=current_season(today), help="سنة بداية الموسم")
    args = parser.parse_args()
    key = os.environ.get("API_FOOTBALL_KEY")
    if not key:
        print("ضع المفتاح في متغير البيئة API_FOOTBALL_KEY.", file=sys.stderr)
        return 2
    try:
        return run(make_client(key), args.season, today)
    except PlanError as error:
        print(f"\nالنتيجة: الموسم غير متاح في هذه الباقة.\nرسالة الخدمة: {error}")
        return 1
    except ApiError as error:
        print(f"\nالنتيجة: غير محسومة بسبب خطأ.\n{error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
