# joga-backend

Supabase backend for Joga Sports: accounts, games, booking, wallet, match
results, stats, streaks, rewards, player safety, impact numbers and Joga+
membership. Clients use the views and functions in `docs/API.md`.

## Status and priorities (Dec 2026)

- Staging only, no real users yet.
- The pitch demo, which doesn't use this backend, comes first. Next here:
  support for round 2 (match control, admin, impact, host), Apple and Google
  sign-in, payments.
- How bookings are paid is **undecided**. Keep the Stripe functions off and don't
  build on an assumed answer. Open questions: `docs/DECISIONS-NEEDED.md`.

## Stack

Supabase: Postgres 17, Auth, Realtime, pg_cron. Edge functions in TypeScript on
Deno 2. Tests in pgTAP. Needs the Supabase CLI, Docker and Deno.

## Layout

```
supabase/migrations/   Schema, functions, security, then dated changes
supabase/seed.sql      Local demo data (Ray, Dan, admin)
supabase/tests/        pgTAP tests
supabase/functions/    revenuecat-webhook (live); create-payment, stripe-webhook (off)
supabase/templates/    Auth emails
supabase/config.toml   Local project config
scripts/               smoke_test.py (read-only), staging_data.sql (staging only)
docs/                  API, DATA_MODEL, GO_LIVE, DECISIONS-NEEDED
```

## Commands

```bash
make start            # supabase start: applies migrations and seed
make reset            # rebuild the local database (wipes local data)
make test             # supabase test db
supabase test db supabase/tests/02_booking.test.sql   # one file
make lint             # database lint
make functions-check  # deno fmt, lint and type-check
make functions-serve  # needs supabase/functions/.env (copy .env.example)
make stop
python3 scripts/smoke_test.py http://127.0.0.1:54321 <publishable key>
```

Local Studio is on port 54323 and the email inbox on 54324. Demo logins are in
the README.

## Conventions

- Schema changes: `supabase migration new <name>`, then `make reset && make test`.
  Never edit a migration that has been deployed; add a new one.
- New table: enable RLS, add policies, revoke direct writes if functions own it,
  and add a test.
- New public function: `security definer`, `set search_path = ''`, fully
  qualified names, and check `auth.uid()`. Internal helpers go in `private`.
- Money, spaces and stats change only through functions, never direct writes.
- Errors: `raise exception 'code' using detail = 'Human sentence.'`, and add the
  code to `docs/API.md`.
- Prices and rules live in `app_settings`, `reward_rules` and `cities`, not in code.

## Git and deploys

- Work on a branch. Never commit, push, deploy, open or merge PRs: Richard does
  those. Give him the commands.
- **Merging to `main` deploys to staging** (migrations and `revenuecat-webhook`).
  Production deploys only by running the Deploy workflow by hand.
- `make deploy` pushes to whichever project is linked and deploys every function,
  Stripe included. Use the workflow instead.

## Gotchas

- `*_pence` columns hold the minor unit of the game's currency (GBP, KES or GEL).
  The wallet and rewards are pounds only, and the wallet pays for UK games only.
- `wallet_ledger` is append-only; the balance is the sum.
- Streak weeks run Monday to Sunday on UK time, in every city.
- New functions aren't callable by signed-out users unless granted.
- Never run `seed.sql` on a hosted project (known passwords), or
  `staging_data.sql` on production.
- Hosted auth settings and email templates are set in the dashboard, so changes
  to `config.toml` or `templates/` must be copied there by hand.
- Counts in `docs/GO_LIVE.md` (84 tests, six migrations) are out of date.
