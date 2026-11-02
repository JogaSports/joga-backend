begin;
create extension if not exists pgtap with schema extensions;
select plan(19);

-- ---- Sign-up credit -------------------------------------------------------------
select is((select signup_credit_pence from public.app_settings), 0,
  'sign-up credit is off by default (production)');

insert into auth.users (id, email, raw_user_meta_data)
values ('00000000-0000-4000-a000-000000000901', 'no.credit@joga.demo', '{}');
select is(
  (select coalesce(sum(amount_pence), 0)::integer from public.wallet_ledger
   where player_id = '00000000-0000-4000-a000-000000000901'),
  0, 'with the setting off, new accounts start with no credit'
);

update public.app_settings set signup_credit_pence = 2000;
insert into auth.users (id, email, raw_user_meta_data)
values ('00000000-0000-4000-a000-000000000902', 'tester@joga.demo', '{}');
select is(
  (select sum(amount_pence)::integer from public.wallet_ledger
   where player_id = '00000000-0000-4000-a000-000000000902'),
  2000, 'with staging''s setting, a new account gets £20 test credit'
);
select throws_ok(
  $$ update public.app_settings set signup_credit_pence = 50000 $$,
  '23514', null, 'sign-up credit is capped at £100'
);

-- ---- Fees per city; wallet for UK games only ------------------------------------------
select results_eq(
  $$ select id, booking_fee_minor from public.cities where is_live order by sort_order $$,
  $$ values ('bristol', 100), ('london', 100), ('cardiff', 100), ('nairobi', 10000), ('tbilisi', 200) $$,
  'each city has a booking fee in its own currency'
);

select tests.act_as(1);  -- Ray: £7.50 wallet
select results_eq(
  $$ select fee_pence, wallet_available_pence from public.booking_quote(tests.game_id(101)) $$,
  $$ values (100, 750) $$,
  'UK game: £1 fee, wallet credit available'
);
select results_eq(
  $$ select game_pence, fee_pence, wallet_available_pence, total_pence
     from public.booking_quote(tests.game_id(401)) $$,
  $$ values (50000, 10000, 0, 60000) $$,
  'Nairobi game: KSh fee, no wallet (it holds pounds)'
);

-- Paying for a Nairobi game with wallet credit is refused.
select tests.act_as_owner();
insert into public.space_holds (id, game_id, player_id, expires_at)
values ('40000000-0000-4000-a000-000000000001', tests.game_id(401), tests.user_id(1), now() + interval '5 minutes');
select throws_ok(
  $$ select private.confirm_booking('40000000-0000-4000-a000-000000000001', tests.user_id(1), 750, 59250, 'pi_x') $$,
  'wallet_not_accepted', 'wallet credit can''t pay for a Nairobi game'
);

-- A card-paid Nairobi booking cancelled early (3 days ahead) is not
-- refunded to the wallet.
insert into public.space_holds (id, game_id, player_id, expires_at)
values ('40000000-0000-4000-a000-000000000002', tests.game_id(402), tests.user_id(1), now() + interval '5 minutes');
select lives_ok(
  $$ select private.confirm_booking('40000000-0000-4000-a000-000000000002', tests.user_id(1), 0, 50000, 'pi_test_ke') $$,
  'a card-paid Nairobi booking goes through');
select tests.act_as(1);
select is(public.cancel_booking(tests.game_id(402)), 'refunded', 'Nairobi booking cancels with a refund');
select is(
  (select coalesce(sum(amount_pence), 0)::integer from public.wallet_ledger
   where player_id = tests.user_id(1) and game_id = tests.game_id(402)),
  0, 'but the refund doesn''t go into the pound wallet'
);

-- ---- Full UK journey with test credit: book, cancel, refund ---------------------------
select tests.act_as(902);  -- the £20 tester
select lives_ok($$ select public.hold_space(tests.game_id(102)) $$, 'tester holds a space in Cardiff');
select lives_ok(
  $$ select public.confirm_booking_with_wallet((select id from public.space_holds
       where player_id = tests.user_id(902) and game_id = tests.game_id(102))) $$,
  'tester books it with test credit'
);
select is(
  (select sum(amount_pence)::integer from public.wallet_ledger where player_id = tests.user_id(902)),
  2000 - 700, '£6 game + £1 fee taken from the £20'
);
select is(public.cancel_booking(tests.game_id(102)), 'refunded', 'tester cancels more than 24h ahead');
select is(
  (select sum(amount_pence)::integer from public.wallet_ledger where player_id = tests.user_id(902)),
  2000 - 100, 'game price refunded; the £1 fee isn''t'
);

-- ---- Players for many games; my results ----------------------------------------------
select tests.act_as(1);
select is(
  (select count(distinct game_id)::integer from public.game_players_for(
     array[tests.game_id(100), tests.game_id(101), tests.game_id(401)])),
  3, 'players for three games in one call'
);
select results_eq(
  $$ select count(*)::integer, max(starts_at) = (select max(starts_at) from public.my_results(100))
     from public.my_results(100) $$,
  $$ values (24, true) $$,
  'Ray''s 24 completed games, newest first'
);

reset role;
set local role anon;
select throws_ok($$ select * from public.game_players_for(array[tests.game_id(100)]) $$,
  '42501', null, 'signed-out visitors can''t list players');

select * from finish();
rollback;
