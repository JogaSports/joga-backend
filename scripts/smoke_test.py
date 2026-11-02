#!/usr/bin/env python3
"""
Joga backend smoke test. Read-only: it never creates, changes or deletes data.

Checks a Supabase project (local or hosted) is ready for the app:
  1. Auth is up, and which sign-in providers are switched on
  2. The latest migrations are applied (launch cities, every app function)
  3. Signed-out visitors are kept out of player data
  4. The Joga+ webhook is deployed and has its secret
  5. Signed in as a test player, every screen's data loads

Usage
  Local (after `supabase start`), signs in as the seeded ray@joga.demo:
    python3 scripts/smoke_test.py http://127.0.0.1:54321 <publishable key>

  Hosted (staging or prod), signed-out checks only:
    python3 scripts/smoke_test.py https://<ref>.supabase.co <publishable key>

  Hosted, plus signed-in checks with a test account you created in the app
  (or Supabase -> Authentication -> Users -> Add user, "auto confirm" ticked):
    python3 scripts/smoke_test.py https://<ref>.supabase.co <publishable key> \
      --email you+test@example.com --password '...'

Only ever pass the PUBLISHABLE key, never the secret key.
"""

import argparse
import json
import sys
import urllib.error
import urllib.request

LAUNCH_CITIES = ["bristol", "london", "cardiff", "nairobi", "tbilisi"]

# Every function the app calls, with arguments of the right names and types.
# Signed out, each should answer "permission denied" (it exists but is for
# signed-in players). "Not found" means a migration hasn't been pushed.
ZERO = "00000000-0000-0000-0000-000000000000"
FUNCTIONS = {
    "recommended_games": {"p_limit": 1},
    "my_upcoming_games": {},
    "game_players": {"p_game": ZERO},
    "game_players_for": {"p_games": [ZERO]},
    "my_results": {"p_limit": 1},
    "booked_count": {"p_game": ZERO},
    "booking_quote": {"p_game": ZERO},
    "hold_space": {"p_game": ZERO},
    "confirm_booking_with_wallet": {"p_hold": ZERO},
    "cancel_booking": {"p_game": ZERO},
    "join_waitlist": {"p_game": ZERO},
    "leave_waitlist": {"p_game": ZERO},
    "submit_match": {"p_game": ZERO, "p_lines": [], "p_potm": None},
    "is_member": {},
    "is_admin": {},
    "player_stats": {"p_player": ZERO, "p_period": "season"},
    "my_form": {"p_limit": 1},
    "my_streak": {},
    "use_streak_freeze": {},
    "my_member_stats": {},
    "my_reliability": {},
    "delete_my_account": {},
    "leaderboard": {"p_city": "london", "p_metric": "goals"},
    "admin_games": {},
    "complete_profile": {"p_first_name": "x", "p_last_name": "x", "p_city": "london",
                         "p_position": "winger", "p_foot": "left"},
    "report_player": {"p_player": ZERO, "p_reason": "other"},
    "block_player": {"p_player": ZERO},
    "unblock_player": {"p_player": ZERO},
    "my_blocked_players": {},
    "impact_dashboard": {"p_period": "season"},
}

# ---------------------------------------------------------------------------

passed = failed = warned = 0


def ok(msg):
    global passed
    passed += 1
    print(f"  \033[32m✓\033[0m {msg}")


def bad(msg, fix=""):
    global failed
    failed += 1
    print(f"  \033[31m✗ {msg}\033[0m")
    if fix:
        print(f"      → {fix}")


def warn(msg):
    global warned
    warned += 1
    print(f"  \033[33m! {msg}\033[0m")


def section(title):
    print(f"\n\033[1m{title}\033[0m")


class Client:
    def __init__(self, url, key):
        self.url = url.rstrip("/")
        self.key = key
        self.token = None

    def call(self, method, path, body=None):
        headers = {"apikey": self.key, "Content-Type": "application/json"}
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.url + path, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                return r.status, _json(r.read())
        except urllib.error.HTTPError as e:
            return e.code, _json(e.read())
        except urllib.error.URLError as e:
            return 0, {"message": str(e.reason)}

    def rpc(self, name, args=None):
        return self.call("POST", f"/rest/v1/rpc/{name}", args or {})


def _json(raw):
    try:
        return json.loads(raw or b"null")
    except ValueError:
        return {"message": raw[:200].decode(errors="replace")}


def message(body):
    if isinstance(body, dict):
        return (body.get("message") or body.get("msg") or body.get("error_description")
                or body.get("error") or json.dumps(body)[:150])
    return str(body)[:150]


# ---------------------------------------------------------------------------

def check_auth(c):
    section("1. Auth")
    status, body = c.call("GET", "/auth/v1/health")
    if status == 0:
        bad(f"Can't reach {c.url}: {message(body)}",
            "Check the URL. Locally, run `supabase start` first.")
        return False
    if status != 200:
        bad(f"Auth health check returned {status}: {message(body)}",
            "Check you passed the project's publishable key.")
        return False
    ok("Auth is up")

    status, s = c.call("GET", "/auth/v1/settings")
    if status != 200 or not isinstance(s, dict):
        warn(f"Couldn't read auth settings ({status})")
        return True
    ext = s.get("external", {})
    on = [p for p in ("email", "apple", "google", "phone") if ext.get(p)]
    print(f"    Sign-in providers on: {', '.join(on) or 'none'}")
    if not ext.get("email"):
        bad("Email sign-in is off", "Authentication → Sign In / Providers → Email → enable.")
    if s.get("mailer_autoconfirm"):
        warn("Confirm email is OFF: new accounts don't need the 6-digit code "
             "(fine locally; turn it on in hosted projects)")
    else:
        ok("Confirm email is on")
    for p in ("apple", "google"):
        if not ext.get(p):
            warn(f"{p.title()} sign-in is off (setup guide step {'4' if p == 'apple' else '5'})")
    if ext.get("phone"):
        warn("Phone sign-in is on; the app doesn't use it and SMS costs money")
    if ext.get("anonymous_users") or s.get("anonymous_users"):
        bad("Anonymous sign-ins are on", "Authentication → Sign In / Providers → turn off anonymous sign-ins.")
    return True


def check_schema(c):
    section("2. Database is up to date")
    status, rows = c.call("GET", "/rest/v1/cities?select=id,timezone,currency&is_live=eq.true&order=sort_order")
    if status != 200:
        if "timezone" in message(rows) or "sort_order" in message(rows):
            bad("Cities have no timezone/currency yet: the launch-cities migration isn't applied",
                "Push migrations: run the Deploy workflow (or `supabase db push`).")
        else:
            bad(f"Couldn't read cities ({status}): {message(rows)}")
    else:
        ids = [r["id"] for r in rows]
        if ids == LAUNCH_CITIES:
            ok("Launch cities: " + ", ".join(f"{r['id']} ({r['currency']})" for r in rows))
        else:
            bad(f"Cities are {ids}, expected {LAUNCH_CITIES}",
                "Push the latest migrations (Deploy workflow).")

    missing = []
    for name, args in FUNCTIONS.items():
        status, body = c.rpc(name, args)
        code = body.get("code") if isinstance(body, dict) else None
        if status == 404 and code == "PGRST202":
            missing.append(name)
    if missing:
        bad(f"{len(missing)} function(s) missing: {', '.join(missing)}",
            "Push the latest migrations (Deploy workflow).")
    else:
        ok(f"All {len(FUNCTIONS)} app functions exist")


def check_security(c):
    section("3. Signed-out visitors are kept out")
    status, body = c.call("GET", "/rest/v1/game_listing?select=id&limit=1")
    if status in (401, 403):
        ok("Game listings need a signed-in player")
    else:
        bad(f"Signed-out request to game_listing returned {status}", "Check migration 03 security grants.")

    for table in ("bookings", "wallet_ledger", "reports"):
        status, body = c.call("GET", f"/rest/v1/{table}?select=*&limit=1")
        if status in (401, 403) or (status == 200 and body == []):
            ok(f"{table}: nothing visible signed out")
        else:
            bad(f"Signed-out request to {table} returned {status} with data", "Check row-level security.")

    status, body = c.rpc("hold_space", {"p_game": ZERO})
    if status in (401, 403):
        ok("Booking functions refuse signed-out callers")
    elif status != 404:
        bad(f"hold_space signed out returned {status}: {message(body)}")


def check_functions(c, local):
    section("4. Edge functions")
    status, body = c.call("POST", "/functions/v1/revenuecat-webhook", {})
    if local and status != 401:
        warn(f"Joga+ webhook isn't running locally ({status}). To test it on your Mac: put "
             "REVENUECAT_WEBHOOK_AUTH=test in supabase/functions/.env, then run "
             "`supabase functions serve --env-file supabase/functions/.env` in another terminal")
    elif status == 401:
        ok("Joga+ webhook (revenuecat-webhook) is deployed and has its secret")
    elif status == 404:
        bad("Joga+ webhook isn't deployed",
            "Run the Deploy workflow (or `supabase functions deploy revenuecat-webhook`). "
            "Locally, `supabase start` serves it automatically.")
    elif status >= 500 or status == 0:
        bad(f"Joga+ webhook is deployed but failing ({status})",
            "Set its secret: supabase secrets set --project-ref <ref> REVENUECAT_WEBHOOK_AUTH=<random>. "
            "Locally: put it in supabase/functions/.env and restart.")
    else:
        warn(f"Joga+ webhook returned {status}: {message(body)}")

    for fn in ("create-payment", "stripe-webhook"):
        status, _ = c.call("POST", f"/functions/v1/{fn}", {})
        if local and status != 404:
            print(f"    {fn}: edge functions aren't running on this Mac ({status}); nothing to check")
        elif status == 404:
            print(f"    {fn}: not deployed (expected while payments are on hold)")
        else:
            print(f"    {fn}: answering ({status}). It's meant to be off until payments are decided")


def check_signed_in(c, email, password):
    section(f"5. Signed in as {email}")
    status, body = c.call("POST", "/auth/v1/token?grant_type=password",
                          {"email": email, "password": password})
    if status != 200 or "access_token" not in body:
        bad(f"Sign-in failed ({status}): {message(body)}",
            "Check the email and password, and that the account is confirmed.")
        return
    c.token = body["access_token"]
    uid = body["user"]["id"]
    ok("Signed in")

    status, prof = c.call("GET", f"/rest/v1/profiles?select=first_name,city_id,role,age_confirmed_at&id=eq.{uid}")
    if status == 200 and prof:
        p = prof[0]
        ok(f"Profile exists: {p['first_name'] or '(no name)'}, {p['city_id'] or 'no city'}, {p['role']}")
        if not p.get("age_confirmed_at"):
            warn("Profile set-up not finished (the app would show the set-up screens)")
        role = p["role"]
    else:
        bad(f"No profile for this user ({status})", "The sign-up trigger should create one; check migration 02.")
        role = "player"

    status, games = c.call("GET", "/rest/v1/game_listing?select=id,city_id,timezone,currency,price_pence"
                                  "&status=eq.scheduled&order=starts_at&limit=200")
    if status == 200:
        if games:
            cities = sorted({g["city_id"] for g in games})
            ok(f"Find: {len(games)} upcoming game(s) in {', '.join(cities)}")
        else:
            warn("Find: no upcoming games yet. Add venues and games (setup guide step 9)")
    else:
        bad(f"Find: game listing failed ({status}): {message(games)}")
        games = []

    calls = [
        ("Home: recommended games", "recommended_games", {"p_limit": 3}),
        ("Home / My Games: upcoming", "my_upcoming_games", {}),
        ("Stats: season totals", "player_stats", {"p_player": uid, "p_period": "season"}),
        ("Stats: form", "my_form", {"p_limit": 10}),
        ("Stats: deeper stats", "my_member_stats", {}),
        ("Streak", "my_streak", {}),
        ("Profile: reliability", "my_reliability", {}),
        ("Profile: Joga+ status", "is_member", {}),
        ("Settings: blocked players", "my_blocked_players", {}),
        ("My Games: completed games", "my_results", {"p_limit": 20}),
    ]
    if games:
        calls.append(("Checkout: price breakdown", "booking_quote", {"p_game": games[0]["id"]}))
        calls.append(("Game: who's playing", "game_players", {"p_game": games[0]["id"]}))
        calls.append(("Find: players on every card (one call)", "game_players_for",
                      {"p_games": [g["id"] for g in games[:50]]}))
    for label, fn, args in calls:
        status, body = c.rpc(fn, args)
        if status == 200:
            ok(label)
        else:
            bad(f"{label}: {fn} returned {status}: {message(body)}")

    status, ledger = c.call("GET", f"/rest/v1/wallet_ledger?select=amount_pence&player_id=eq.{uid}")
    if status == 200:
        balance = sum(r["amount_pence"] for r in ledger)
        ok(f"Wallet: £{balance / 100:.2f}")
    else:
        bad(f"Wallet failed to load ({status}): {message(ledger)}")

    lb_ok = all(c.rpc("leaderboard", {"p_city": city, "p_metric": "goals"})[0] == 200
                for city in LAUNCH_CITIES)
    if lb_ok:
        ok("Leaderboards load for all five cities")
    else:
        bad("A city leaderboard failed to load")

    status, body = c.rpc("impact_dashboard", {"p_period": "season"})
    if role == "admin":
        if status == 200:
            ok("Impact dashboard loads (admin)")
        else:
            bad(f"Impact dashboard failed for an admin ({status}): {message(body)}")
    else:
        if status in (401, 403) and "admins_only" in message(body):
            ok("Impact dashboard is refused for a player (admins only)")
        else:
            bad(f"Impact dashboard should be admins only; got {status}")


def main():
    ap = argparse.ArgumentParser(description="Read-only smoke test for the Joga Supabase backend.")
    ap.add_argument("url", help="Project URL, e.g. http://127.0.0.1:54321 or https://<ref>.supabase.co")
    ap.add_argument("key", help="The project's PUBLISHABLE key (never the secret key)")
    ap.add_argument("--email", help="Test account to sign in with")
    ap.add_argument("--password", help="Test account password")
    a = ap.parse_args()

    if a.key.startswith("sb_secret_") or a.key.startswith("service_role"):
        sys.exit("That's the SECRET key. Use the publishable key (sb_publishable_...).")

    local = "127.0.0.1" in a.url or "localhost" in a.url
    email, password = a.email, a.password
    if local and not email:
        email, password = "ray@joga.demo", "joga-demo-2026"

    print(f"Joga backend smoke test: {a.url}")
    c = Client(a.url, a.key)
    if not check_auth(c):
        print("\nStopped: can't reach the project.")
        sys.exit(1)
    check_schema(c)
    check_security(c)
    check_functions(c, local)
    if email and password:
        check_signed_in(c, email, password)
    else:
        section("5. Signed-in checks")
        print("    Skipped. Add --email and --password for a test account to run them.")

    print(f"\n\033[1m{passed} passed, {warned} warning(s), {failed} failed\033[0m")
    if failed == 0:
        print("Ready for the app." if warned == 0 else "Ready for the app; read the warnings above.")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
