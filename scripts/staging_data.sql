-- =============================================================================
-- Joga Sports · staging test data
--
-- Paste into Supabase (joga-STAGING only) → SQL Editor → Run.
-- Safe to run again: it skips venues and games that already exist.
--
-- What it does
--   1. Turns on £20 sign-up credit, so testers can book and cancel without
--      card payments, and gives £20 to accounts that already exist.
--   2. Adds two venues in each launch city (made-up names).
--   3. Adds games for the next 14 days in every city, on local time, with
--      your admin account as the organiser.
--
-- Before running: sign up in the app (or Authentication → Users → Add user),
-- then make that account admin:
--   update public.profiles set role = 'admin'
--   where id = (select id from auth.users where email = 'you@example.com');
--
-- NEVER run this on production.
-- =============================================================================

do $$
declare
  v_admin uuid;
  v_city  record;
  v_venue record;
  v_day   integer;
  v_local date;
  v_start timestamptz;
  v_count integer := 0;
begin
  select id into v_admin from public.profiles where role = 'admin' order by created_at limit 1;
  if v_admin is null then
    raise exception 'No admin yet. Sign up, then run: update public.profiles set role = ''admin'' where id = (select id from auth.users where email = ''you@example.com'');';
  end if;

  -- 1. Test credit -------------------------------------------------------------
  update public.app_settings set signup_credit_pence = 2000;

  insert into public.wallet_ledger (player_id, type, amount_pence, label)
  select p.id, 'adjustment', 2000, 'Welcome credit (test account)'
  from public.profiles p
  where not exists (select 1 from public.wallet_ledger w
                    where w.player_id = p.id and w.label = 'Welcome credit (test account)');

  -- 2. Venues ------------------------------------------------------------------
  insert into public.venues (name, city_id, address, surface, parking, facilities)
  select v.name, v.city_id, v.address, v.surface, v.parking, v.facilities::public.venue_facility[]
  from (values
    ('Ashton Park Astro',  'bristol', 'Blackmoors Lane, Bristol BS3',  'Astro · astros only',   'Free, on site',   '{floodlights,step_free,first_aid,parking}'),
    ('Eastville 3G',       'bristol', 'Eastville Park, Bristol BS5',   '3G · moulds or astros', 'Free, on site',   '{floodlights,changing_rooms,defibrillator,first_aid,parking}'),
    ('Shoreditch Cage',    'london',  'Shoreditch, London E2',         'Astro · astros only',   'Street parking',  '{floodlights,first_aid}'),
    ('Hackney Wick 3G',    'london',  'Hackney Wick, London E9',       '3G · moulds or astros', 'Pay and display', '{floodlights,changing_rooms,step_free,accessible_toilet,defibrillator,first_aid}'),
    ('Leckwith 3G',        'cardiff', 'Leckwith Close, Cardiff CF11',  '3G · moulds or astros', 'Free, on site',   '{floodlights,changing_rooms,step_free,defibrillator,first_aid,parking}'),
    ('Splott 3G',          'cardiff', 'Splott Road, Cardiff CF24',     '3G · moulds or astros', 'Pay and display', '{floodlights,changing_rooms,step_free,accessible_toilet,defibrillator,first_aid}'),
    ('Westlands Turf',     'nairobi', 'Westlands, Nairobi',            '3G · moulds or astros', 'Free, on site',   '{floodlights,changing_rooms,first_aid,parking}'),
    ('Kilimani 5s',        'nairobi', 'Kilimani, Nairobi',             'Astro · astros only',   'Street parking',  '{floodlights,first_aid}'),
    ('Vake Park Pitch',    'tbilisi', 'Vake, Tbilisi',                 '3G · moulds or astros', 'Free, on site',   '{floodlights,changing_rooms,step_free,defibrillator,first_aid,parking}'),
    ('Saburtalo Cage',     'tbilisi', 'Saburtalo, Tbilisi',            'Astro · astros only',   'Street parking',  '{floodlights,first_aid}')
  ) as v(name, city_id, address, surface, parking, facilities)
  where not exists (select 1 from public.venues x where x.name = v.name and x.city_id = v.city_id);

  -- 3. Games: next 14 days, on each city's clock ---------------------------------
  for v_city in
    select c.id, c.timezone,
           case c.currency when 'KES' then 50000 when 'GEL' then 1500 else 700 end as price,
           case c.currency when 'KES' then 400000 when 'GEL' then 12000 else 5500 end as cost
    from public.cities c where c.is_live
  loop
    for v_venue in
      select v.id, row_number() over (order by v.name) as n
      from public.venues v where v.city_id = v_city.id and v.is_active
    loop
      for v_day in 1 .. 14 loop
        v_local := (now() at time zone v_city.timezone)::date + v_day;

        -- Weeknights at 19:00 (first venue: Tue and Thu; second: Mon and Wed).
        if (v_venue.n = 1 and extract(isodow from v_local) in (2, 4))
           or (v_venue.n = 2 and extract(isodow from v_local) in (1, 3)) then
          v_start := (v_local + time '19:00') at time zone v_city.timezone;
          if not exists (select 1 from public.games where venue_id = v_venue.id and starts_at = v_start) then
            insert into public.games (format, venue_id, pitch, starts_at, tags, price_pence, venue_cost_pence, organiser_id)
            values (case when v_venue.n = 1 then 'five_a_side' else 'seven_a_side' end::public.game_format,
                    v_venue.id, 'Pitch 1', v_start, '{mixed}', v_city.price, v_city.cost, v_admin);
            v_count := v_count + 1;
          end if;
        end if;

        -- Saturday 11:00 inclusive session at the first venue.
        if v_venue.n = 1 and extract(isodow from v_local) = 6 then
          v_start := (v_local + time '11:00') at time zone v_city.timezone;
          if not exists (select 1 from public.games where venue_id = v_venue.id and starts_at = v_start) then
            insert into public.games (format, venue_id, pitch, starts_at, tags, price_pence, venue_cost_pence, organiser_id)
            values ('five_a_side', v_venue.id, 'Pitch 2', v_start,
                    case when extract(day from v_local)::integer % 2 = 0
                         then '{beginner,womens,casual}' else '{beginner,walking}' end::public.game_tag[],
                    (v_city.price * 0.7)::integer, v_city.cost, v_admin);
            v_count := v_count + 1;
          end if;
        end if;
      end loop;
    end loop;
  end loop;

  raise notice 'Staging data ready: % new games. £20 sign-up credit is on.', v_count;
end;
$$;

-- What's there now
select c.name as city, count(g.id) as upcoming_games
from public.cities c
left join public.venues v on v.city_id = c.id
left join public.games g on g.venue_id = v.id and g.status = 'scheduled' and g.starts_at > now()
where c.is_live
group by c.name, c.sort_order
order by c.sort_order;
