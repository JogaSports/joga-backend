-- =============================================================================
-- Joga Sports · 07 · Wiring the app (round 1)
--
--   1. Sign-up credit: a setting that gives every new account wallet credit.
--      0 by default (production). Staging sets it to 2000 (£20) so testers
--      can book, cancel and get refunds without card payments.
--   2. Booking fee per city, in the city's currency. Nairobi and Tbilisi
--      amounts are placeholders until the PO decides how money works there.
--   3. The wallet holds pounds, so it only pays for UK games, and only UK
--      games are refunded to it. Same rule as the app.
--   4. game_players_for(): the players on many games in one call, for lists.
--   5. my_results(): the signed-in player's completed games, newest first.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Sign-up credit
-- -----------------------------------------------------------------------------
alter table public.app_settings
  add column signup_credit_pence integer not null default 0 check (signup_credit_pence between 0 and 10000);

comment on column public.app_settings.signup_credit_pence is
  'Wallet credit (pence) for every new account. Keep 0 in production; staging uses 2000 for testing.';

create or replace function private.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_meta     jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_full     text := coalesce(v_meta ->> 'full_name', v_meta ->> 'name', '');
  v_first    text := coalesce(nullif(v_meta ->> 'first_name', ''), split_part(v_full, ' ', 1), '');
  v_last     text := coalesce(
                       nullif(v_meta ->> 'last_name', ''),
                       nullif(trim(substr(v_full, char_length(split_part(v_full, ' ', 1)) + 1)), ''),
                       '');
  v_city     text := (select id from public.cities where id = v_meta ->> 'city_id');
  v_referrer uuid;
  v_credit   integer := (private.settings()).signup_credit_pence;
begin
  insert into public.profiles (id, first_name, last_name, city_id, referral_code)
  values (
    new.id,
    left(v_first, 50),
    left(v_last, 50),
    v_city,
    private.new_referral_code(coalesce(nullif(v_first, ''), split_part(new.email, '@', 1)))
  );

  if v_credit > 0 then
    insert into public.wallet_ledger (player_id, type, amount_pence, label)
    values (new.id, 'adjustment', v_credit, 'Welcome credit (test account)');
  end if;

  if nullif(v_meta ->> 'referral_code', '') is not null then
    select id into v_referrer
    from public.profiles
    where referral_code = upper(v_meta ->> 'referral_code')
      and id <> new.id;

    if v_referrer is not null then
      update public.profiles set referred_by = v_referrer where id = new.id;
      insert into public.referrals (referred_id, referrer_id) values (new.id, v_referrer);
      insert into public.wallet_ledger (player_id, type, amount_pence, label)
      values (new.id, 'referral', (private.settings()).referral_reward_pence, 'Welcome credit · referral');
    end if;
  end if;

  return new;
end;
$$;

-- -----------------------------------------------------------------------------
-- 2. Booking fee per city (minor units of the city's currency)
-- -----------------------------------------------------------------------------
alter table public.cities
  add column booking_fee_minor integer not null default 100 check (booking_fee_minor >= 0);

update public.cities set booking_fee_minor = 100   where currency = 'GBP';
update public.cities set booking_fee_minor = 10000 where id = 'nairobi';  -- KSh 100, placeholder
update public.cities set booking_fee_minor = 200   where id = 'tbilisi';  -- 2 GEL, placeholder

comment on column public.cities.booking_fee_minor is
  'Booking fee in the city''s currency (minor units). Nairobi and Tbilisi are placeholders.';

-- Is this game in a city whose currency is pounds (so the wallet applies)?
create or replace function private.game_uses_wallet(p_game uuid)
returns boolean
language sql
stable
set search_path = ''
as $$
  select c.currency = 'GBP'
  from public.games g
  join public.venues v on v.id = g.venue_id
  join public.cities c on c.id = v.city_id
  where g.id = p_game;
$$;

create or replace function private.game_fee(p_game uuid)
returns integer
language sql
stable
set search_path = ''
as $$
  select c.booking_fee_minor
  from public.games g
  join public.venues v on v.id = g.venue_id
  join public.cities c on c.id = v.city_id
  where g.id = p_game;
$$;

-- -----------------------------------------------------------------------------
-- 3. Quotes, bookings and refunds: per-city fee; wallet for UK games only
-- -----------------------------------------------------------------------------
create or replace function private.quote(p_player uuid, p_game uuid, p_use_wallet boolean)
returns public.booking_quote
language plpgsql
stable
set search_path = ''
as $$
declare
  q       public.booking_quote;
  v_price integer;
begin
  select price_pence into v_price from public.games where id = p_game;
  if not found then
    raise exception 'game_not_found' using errcode = 'P0002', detail = 'This game no longer exists.';
  end if;

  q.is_member := private.is_member(p_player);
  q.game_pence := v_price;
  q.fee_pence := case when q.is_member then 0 else private.game_fee(p_game) end;
  q.subtotal_pence := q.game_pence + q.fee_pence;
  q.wallet_available_pence := case
    when private.game_uses_wallet(p_game) then greatest(private.wallet_balance(p_player), 0)
    else 0
  end;
  q.wallet_applied_pence := case
    when p_use_wallet then least(q.wallet_available_pence, q.subtotal_pence)
    else 0
  end;
  q.total_pence := q.subtotal_pence - q.wallet_applied_pence;
  return q;
end;
$$;

create or replace function private.refund_to_wallet(p_booking public.bookings, p_label text)
returns void
language plpgsql
set search_path = ''
as $$
begin
  -- The game price is refunded; the booking fee is not. Only UK games go
  -- back to the wallet (it holds pounds). Card refunds for other cities
  -- will be handled by the payment provider once payments are decided.
  if p_booking.price_pence > 0 and private.game_uses_wallet(p_booking.game_id) then
    insert into public.wallet_ledger (player_id, type, amount_pence, label, game_id, booking_id)
    values (p_booking.player_id, 'refund', p_booking.price_pence, p_label, p_booking.game_id, p_booking.id);
  end if;
  update public.bookings set refunded_at = now() where id = p_booking.id;
end;
$$;

create or replace function private.confirm_booking(
  p_hold           uuid,
  p_player         uuid,
  p_wallet_pence   integer,
  p_card_pence     integer,
  p_payment_intent text
)
returns public.bookings
language plpgsql
set search_path = ''
as $$
declare
  v_hold    public.space_holds;
  v_game    public.games;
  v_venue   text;
  v_fee     integer;
  v_booking public.bookings;
  v_pending public.bookings;
begin
  select * into v_hold
  from public.space_holds
  where id = p_hold and player_id = p_player
  for update;
  if not found then
    raise exception 'hold_not_found' using errcode = 'P0002',
      detail = 'Your hold on this space has ended. Please try again.';
  end if;

  -- Lock the game so concurrent bookings are serialised.
  select * into v_game from public.games where id = v_hold.game_id for update;
  if v_game.status <> 'scheduled' or v_game.starts_at <= now() then
    raise exception 'game_not_bookable' using detail = 'This game can no longer be booked.';
  end if;

  -- A lapsed hold is still honoured if there's room.
  if v_hold.expires_at <= now()
     and private.taken_spaces(v_game.id, p_player) >= v_game.capacity then
    raise exception 'game_full' using detail = 'Sorry, the last space has just gone.';
  end if;

  if exists (select 1 from public.bookings
             where game_id = v_game.id and player_id = p_player and status = 'confirmed') then
    raise exception 'already_booked' using detail = 'You are already booked on this game.';
  end if;

  v_fee := case when private.is_member(p_player) then 0 else private.game_fee(v_game.id) end;

  if p_wallet_pence < 0 or p_card_pence < 0
     or p_wallet_pence + p_card_pence <> v_game.price_pence + v_fee then
    raise exception 'amount_mismatch' using detail = 'The price changed. Please try again.';
  end if;

  if p_wallet_pence > 0 and not private.game_uses_wallet(v_game.id) then
    raise exception 'wallet_not_accepted' using detail = 'Wallet credit can only be used for UK games for now.';
  end if;

  if p_wallet_pence > private.wallet_balance(p_player) then
    raise exception 'insufficient_wallet' using detail = 'Not enough wallet credit.';
  end if;

  insert into public.bookings (
    game_id, player_id, price_pence, fee_pence, wallet_pence, card_pence, stripe_payment_intent_id
  )
  values (v_game.id, p_player, v_game.price_pence, v_fee, p_wallet_pence, p_card_pence, p_payment_intent)
  returning * into v_booking;

  select name into v_venue from public.venues where id = v_game.venue_id;

  if p_wallet_pence > 0 then
    insert into public.wallet_ledger (player_id, type, amount_pence, label, game_id, booking_id)
    values (p_player, 'booking', -p_wallet_pence, 'Game booking · ' || v_venue, v_game.id, v_booking.id);
  end if;

  delete from public.space_holds where id = v_hold.id;
  delete from public.waitlist where game_id = v_game.id and player_id = p_player;

  -- The space someone gave up late has now been filled: refund them.
  select * into v_pending
  from public.bookings
  where game_id = v_game.id
    and status = 'cancelled'
    and refund_if_filled
    and refunded_at is null
  order by cancelled_at
  limit 1
  for update skip locked;
  if found then
    perform private.refund_to_wallet(v_pending, 'Refund · space filled at ' || v_venue);
  end if;

  return v_booking;
end;
$$;

-- -----------------------------------------------------------------------------
-- 4. Players on many games at once (for Find, Home and My Games lists)
-- -----------------------------------------------------------------------------
create or replace function public.game_players_for(p_games uuid[])
returns table (game_id uuid, player_id uuid, first_name text, last_initial text, avatar_url text)
language sql
stable
security definer
set search_path = ''
as $$
  select b.game_id, p.id, p.first_name, left(p.last_name, 1), p.avatar_url
  from public.bookings b
  join public.profiles p on p.id = b.player_id
  where b.game_id = any (p_games[1:200])
    and b.status = 'confirmed'
    and (select auth.uid()) is not null
  order by b.game_id, b.created_at;
$$;

comment on function public.game_players_for(uuid[]) is
  'Booked players for up to 200 games in one call. Public profile fields only.';

-- -----------------------------------------------------------------------------
-- 5. The signed-in player's completed games
-- -----------------------------------------------------------------------------
create or replace function public.my_results(p_limit integer default 20)
returns table (
  game_id     uuid,
  starts_at   timestamptz,
  venue_name  text,
  city_id     text,
  format      public.game_format,
  team        public.team,
  my_score    integer,
  their_score integer,
  goals       integer,
  assists     integer,
  potm        boolean
)
language sql
stable
security definer
set search_path = ''
as $$
  select g.id, g.starts_at, v.name, v.city_id, g.format, ml.team,
         case ml.team when 'white' then mr.white_score else mr.orange_score end,
         case ml.team when 'white' then mr.orange_score else mr.white_score end,
         ml.goals, ml.assists,
         coalesce(mr.potm_id = ml.player_id, false)
  from public.match_lines ml
  join public.match_results mr on mr.game_id = ml.game_id
  join public.games g on g.id = ml.game_id
  join public.venues v on v.id = g.venue_id
  where ml.player_id = (select auth.uid())
    and ml.attended
  order by g.starts_at desc
  limit least(greatest(p_limit, 1), 100);
$$;

-- -----------------------------------------------------------------------------
-- Grants: signed-in users only
-- -----------------------------------------------------------------------------
revoke all on function private.game_uses_wallet(uuid), private.game_fee(uuid) from public, anon, authenticated;

revoke execute on function public.game_players_for(uuid[]) from public, anon;
revoke execute on function public.my_results(integer) from public, anon;
grant execute on function public.game_players_for(uuid[]) to authenticated, service_role;
grant execute on function public.my_results(integer) to authenticated, service_role;
