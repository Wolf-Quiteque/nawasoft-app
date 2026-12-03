-- Block a seat for one departure (2026-12-03).
--
-- NAWASOFT can take a seat off sale for a single physical run (one bus, one
-- departure): nobody can buy, hold or be rebooked onto it from any platform
-- (Sunmi, website, app, agents, NAWASOFT itself), and every seat map shows it
-- as taken. The block lives on one leg's trip_id and covers every leg of the
-- same bus whose time overlaps, the same way seats are shared.
--
-- Enforced where the co-pilot seat already is:
--   guard_seat_conflict          every ticket insert / seat move  (23514)
--   create_seat_hold             online holds                     ('Seat not available')
--   rebook_ticket                rebooking, incl. dry-run quotes  (REBOOK_SEAT_TAKEN)
--   get_trip_seat_availability   every seat map + available count
--   refresh_trip_run_availability trips.available_seats
-- A blocked seat lowers the seats shown as free, but is NOT counted against a
-- sales limit when a ticket is written: if it were, a run sold up to its
-- limit would start refusing the boarding scan (active -> used re-runs the
-- limit check).
--
-- Function bodies are the live production definitions with only the marked
-- additions.

begin;

create table if not exists public.trip_blocked_seats (
  id          uuid primary key default gen_random_uuid(),
  trip_id     uuid not null references public.trips(id) on delete cascade,
  seat_number integer not null check (seat_number >= 1),
  reason      text,
  blocked_by  uuid references public.profiles(id),
  created_at  timestamptz not null default now(),
  unique (trip_id, seat_number)
);
alter table public.trip_blocked_seats enable row level security;
revoke all on public.trip_blocked_seats from anon, authenticated;
grant select, insert, update, delete on public.trip_blocked_seats to service_role;

-- Seats blocked on any live leg that shares this trip's bus and time.
create or replace function public.trip_run_blocked_seats(p_trip_id uuid)
returns setof integer
language sql
stable
security definer
set search_path = public, pg_temp
as $function$
  select distinct b.seat_number
    from public.trips target
    join public.trips sibling
      on sibling.bus_id = target.bus_id
     and sibling.departure_time < target.arrival_time
     and target.departure_time < sibling.arrival_time
    join public.trip_blocked_seats b on b.trip_id = sibling.id
   where target.id = p_trip_id
     and sibling.status <> 'cancelled';
$function$;
revoke all on function public.trip_run_blocked_seats(uuid) from public, anon, authenticated;
grant execute on function public.trip_run_blocked_seats(uuid) to service_role;

CREATE OR REPLACE FUNCTION public.guard_seat_conflict()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_bus_id uuid;
  v_departure_time timestamptz;
  v_arrival_time timestamptz;
  v_effective_capacity integer;
  v_proposed_occupied integer;
BEGIN
  IF NEW.seat_number IS NULL OR NEW.status NOT IN ('active', 'pending', 'used') THEN
    RETURN NEW;
  END IF;

  IF NEW.seat_number = public.copilot_seat_number()
     AND (
       TG_OP = 'INSERT'
       OR OLD.seat_number IS DISTINCT FROM NEW.seat_number
       OR OLD.status NOT IN ('active', 'pending', 'used')
     )
  THEN
    RAISE EXCEPTION 'Seat % is reserved for the co-pilot and cannot be sold', NEW.seat_number
      USING ERRCODE = '23514';
  END IF;

  SELECT tr.bus_id, tr.departure_time, tr.arrival_time,
         public.trip_effective_sales_capacity(tr.id)
    INTO v_bus_id, v_departure_time, v_arrival_time, v_effective_capacity
  FROM public.trips tr
  WHERE tr.id = NEW.trip_id;

  IF v_bus_id IS NULL THEN
    RETURN NEW;
  END IF;

  -- A seat blocked in NAWASOFT for this departure (trip_blocked_seats) is not
  -- for sale on any platform. Like the co-pilot seat, only a new claim on it
  -- is refused, never a ticket that was already there.
  IF (
       TG_OP = 'INSERT'
       OR OLD.seat_number IS DISTINCT FROM NEW.seat_number
       OR OLD.trip_id IS DISTINCT FROM NEW.trip_id
       OR OLD.status NOT IN ('active', 'pending', 'used')
     )
     AND NEW.seat_number IN (SELECT public.trip_run_blocked_seats(NEW.trip_id))
  THEN
    RAISE EXCEPTION 'Seat % is blocked for this trip and cannot be sold', NEW.seat_number
      USING ERRCODE = '23514';
  END IF;

  PERFORM pg_advisory_xact_lock(
    hashtextextended(v_bus_id::text || ':' || NEW.seat_number::text, 0)
  );

  IF EXISTS (
    SELECT 1
    FROM public.tickets tk
    JOIN public.trips sibling ON sibling.id = tk.trip_id
    WHERE sibling.bus_id = v_bus_id
      AND sibling.departure_time < v_arrival_time
      AND v_departure_time < sibling.arrival_time
      AND tk.seat_number = NEW.seat_number
      AND tk.status IN ('active', 'pending', 'used')
      AND tk.id IS DISTINCT FROM NEW.id
  ) THEN
    RAISE EXCEPTION 'Seat already taken: seat % conflicts with an overlapping trip on this bus', NEW.seat_number
      USING ERRCODE = '23505';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('sales-cap:' || v_bus_id::text, 0));

  SELECT COUNT(DISTINCT occupied.seat_number)::integer
    INTO v_proposed_occupied
  FROM (
    SELECT tk.seat_number
    FROM public.tickets tk
    JOIN public.trips sibling ON sibling.id = tk.trip_id
    WHERE sibling.bus_id = v_bus_id
      AND sibling.departure_time < v_arrival_time
      AND v_departure_time < sibling.arrival_time
      AND tk.status IN ('active', 'pending', 'used')
      AND tk.id IS DISTINCT FROM NEW.id
      AND tk.seat_number <> public.copilot_seat_number()

    UNION

    SELECT hold.seat_number
    FROM public.online_bookings hold
    JOIN public.trips sibling ON sibling.id = hold.trip_id
    WHERE sibling.bus_id = v_bus_id
      AND sibling.departure_time < v_arrival_time
      AND v_departure_time < sibling.arrival_time
      AND hold.expires_at > now()
      AND hold.seat_number <> public.copilot_seat_number()
      -- Converting the passenger's own hold to a ticket must not count twice.
      AND NOT (
        hold.passenger_id IS NOT DISTINCT FROM NEW.passenger_id
        AND hold.seat_number = NEW.seat_number
      )

    UNION

    SELECT NEW.seat_number
  ) occupied;

  IF v_proposed_occupied > v_effective_capacity THEN
    RAISE EXCEPTION 'Trip sales limit reached (% tickets)', v_effective_capacity
      USING ERRCODE = 'P0001',
            HINT = 'Increase or remove the sales limit in the admin trip screen.';
  END IF;

  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.create_seat_hold(p_trip_id uuid, p_passenger_id uuid, p_seat_number integer, p_hold_duration_minutes integer DEFAULT 15)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$DECLARE
  v_hold_id uuid;
  v_bus_id uuid;
  v_departure_time timestamptz;
  v_arrival_time timestamptz;
  v_capacity integer;
  v_effective_capacity integer;
  v_occupied integer;
BEGIN
  SELECT tr.bus_id, tr.departure_time, tr.arrival_time, b.capacity,
         public.trip_effective_sales_capacity(tr.id)
    INTO v_bus_id, v_departure_time, v_arrival_time, v_capacity, v_effective_capacity
  FROM public.trips tr
  JOIN public.buses b ON b.id = tr.bus_id
  WHERE tr.id = p_trip_id;

  IF v_bus_id IS NULL THEN
    RAISE EXCEPTION 'Trip not found' USING ERRCODE = 'P0002';
  END IF;

  -- Seat 3 is the copilot seat: never sellable. All other seats 1..capacity are sellable.
  IF p_seat_number = public.copilot_seat_number()
     OR p_seat_number < 1
     OR p_seat_number > v_capacity THEN
    RAISE EXCEPTION 'Seat is outside the sellable passenger range'
      USING ERRCODE = '23514';
  END IF;

  PERFORM pg_advisory_xact_lock(
    hashtextextended(v_bus_id::text || ':' || p_seat_number::text, 0)
  );

  IF EXISTS (
    SELECT 1
    FROM public.tickets tk
    JOIN public.trips sibling ON sibling.id = tk.trip_id
    WHERE sibling.bus_id = v_bus_id
      AND sibling.departure_time < v_arrival_time
      AND v_departure_time < sibling.arrival_time
      AND tk.seat_number = p_seat_number
      AND tk.status IN ('active', 'pending', 'used')
  ) OR EXISTS (
    SELECT 1
    FROM public.online_bookings hold
    JOIN public.trips sibling ON sibling.id = hold.trip_id
    WHERE sibling.bus_id = v_bus_id
      AND sibling.departure_time < v_arrival_time
      AND v_departure_time < sibling.arrival_time
      AND hold.seat_number = p_seat_number
      AND hold.expires_at > now()
  ) OR p_seat_number IN (SELECT public.trip_run_blocked_seats(p_trip_id)) THEN
    RAISE EXCEPTION 'Seat not available' USING ERRCODE = '23505';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('sales-cap:' || v_bus_id::text, 0));

  SELECT COUNT(DISTINCT occupied.seat_number)::integer
    INTO v_occupied
  FROM (
    SELECT tk.seat_number
    FROM public.tickets tk
    JOIN public.trips sibling ON sibling.id = tk.trip_id
    WHERE sibling.bus_id = v_bus_id
      AND sibling.departure_time < v_arrival_time
      AND v_departure_time < sibling.arrival_time
      AND tk.status IN ('active', 'pending', 'used')
      AND tk.seat_number <> public.copilot_seat_number()

    UNION

    SELECT hold.seat_number
    FROM public.online_bookings hold
    JOIN public.trips sibling ON sibling.id = hold.trip_id
    WHERE sibling.bus_id = v_bus_id
      AND sibling.departure_time < v_arrival_time
      AND v_departure_time < sibling.arrival_time
      AND hold.expires_at > now()
      AND hold.seat_number <> public.copilot_seat_number()
  ) occupied;

  IF v_occupied >= v_effective_capacity THEN
    RAISE EXCEPTION 'Trip sales limit reached (% tickets)', v_effective_capacity
      USING ERRCODE = 'P0001',
            HINT = 'Increase or remove the sales limit in the admin trip screen.';
  END IF;

  INSERT INTO public.online_bookings (trip_id, passenger_id, seat_number, expires_at)
  VALUES (
    p_trip_id,
    p_passenger_id,
    p_seat_number,
    now() + make_interval(mins => p_hold_duration_minutes)
  )
  RETURNING id INTO v_hold_id;

  RETURN v_hold_id;
END;$function$;

CREATE OR REPLACE FUNCTION public.get_trip_seat_availability(p_trip_ids uuid[])
 RETURNS TABLE(trip_id uuid, available_seats integer, occupied_seats integer[])
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH requested AS (
    SELECT DISTINCT
      tr.id AS trip_id,
      tr.bus_id,
      tr.departure_time,
      tr.arrival_time,
      public.trip_effective_sales_capacity(tr.id) AS effective_capacity
    FROM public.trips tr
    WHERE tr.id = ANY(COALESCE(p_trip_ids, ARRAY[]::uuid[]))
  ),
  occupied AS (
    SELECT req.trip_id, tk.seat_number
    FROM requested req
    JOIN public.trips sibling
      ON sibling.bus_id = req.bus_id
     AND sibling.departure_time < req.arrival_time
     AND req.departure_time < sibling.arrival_time
    JOIN public.tickets tk ON tk.trip_id = sibling.id
    WHERE tk.status IN ('active', 'pending', 'used')
      AND tk.seat_number <> public.copilot_seat_number()

    UNION

    SELECT req.trip_id, hold.seat_number
    FROM requested req
    JOIN public.trips sibling
      ON sibling.bus_id = req.bus_id
     AND sibling.departure_time < req.arrival_time
     AND req.departure_time < sibling.arrival_time
    JOIN public.online_bookings hold ON hold.trip_id = sibling.id
    WHERE hold.expires_at > now()
      AND hold.seat_number <> public.copilot_seat_number()

    UNION

    -- Seats blocked for this departure show as taken on every seat map.
    SELECT req.trip_id, blocked.seat_number
    FROM requested req
    CROSS JOIN LATERAL public.trip_run_blocked_seats(req.trip_id) AS blocked(seat_number)
  )
  SELECT
    req.trip_id,
    GREATEST(req.effective_capacity - COUNT(occupied.seat_number), 0)::integer,
    COALESCE(
      array_agg(occupied.seat_number ORDER BY occupied.seat_number)
        FILTER (WHERE occupied.seat_number IS NOT NULL),
      ARRAY[]::integer[]
    )
  FROM requested req
  LEFT JOIN occupied ON occupied.trip_id = req.trip_id
  GROUP BY req.trip_id, req.effective_capacity;
$function$;

CREATE OR REPLACE FUNCTION public.refresh_trip_run_availability(p_trip_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  update public.trips target
     set available_seats = greatest(public.trip_effective_sales_capacity(target.id) - (
           select count(*) from (
             select tk.seat_number
               from public.tickets tk
               join public.trips src on src.id = tk.trip_id
              where src.id in (select overlap.id from public.get_overlapping_trip_ids(target.id) overlap)
                and tk.status in ('active', 'pending', 'used')
                and tk.seat_number <> public.copilot_seat_number()
             union
             select blocked from public.trip_run_blocked_seats(target.id) blocked
           ) taken), 0)
   where target.id in (select overlap.id from public.get_overlapping_trip_ids(p_trip_id) overlap);
end;
$function$;

CREATE OR REPLACE FUNCTION public.set_trip_sales_capacity_limit(p_trip_id uuid, p_limit integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_bus_id uuid;
  v_departure_time timestamptz;
  v_arrival_time timestamptz;
  v_physical_capacity integer;
  v_occupied integer;
  v_affected_ids uuid[];
BEGIN
  SELECT tr.bus_id, tr.departure_time, tr.arrival_time,
         GREATEST(b.capacity - 1, 0)
    INTO v_bus_id, v_departure_time, v_arrival_time, v_physical_capacity
  FROM public.trips tr
  JOIN public.buses b ON b.id = tr.bus_id
  WHERE tr.id = p_trip_id
  FOR UPDATE OF tr;

  IF v_bus_id IS NULL THEN
    RAISE EXCEPTION 'Trip not found' USING ERRCODE = 'P0002';
  END IF;

  IF p_limit IS NOT NULL AND (p_limit < 0 OR p_limit > v_physical_capacity) THEN
    RAISE EXCEPTION 'Sales limit must be between 0 and %', v_physical_capacity
      USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('sales-cap:' || v_bus_id::text, 0));

  SELECT array_agg(sibling.id ORDER BY sibling.departure_time, sibling.id)
    INTO v_affected_ids
  FROM public.trips sibling
  WHERE sibling.bus_id = v_bus_id
    AND sibling.departure_time < v_arrival_time
    AND v_departure_time < sibling.arrival_time;

  SELECT COUNT(DISTINCT occupied.seat_number)::integer
    INTO v_occupied
  FROM (
    SELECT tk.seat_number
    FROM public.tickets tk
    WHERE tk.trip_id = ANY(v_affected_ids)
      AND tk.status IN ('active', 'pending', 'used')
      AND tk.seat_number <> public.copilot_seat_number()

    UNION

    SELECT hold.seat_number
    FROM public.online_bookings hold
    WHERE hold.trip_id = ANY(v_affected_ids)
      AND hold.expires_at > now()
      AND hold.seat_number <> public.copilot_seat_number()
  ) occupied;

  IF p_limit IS NOT NULL AND p_limit < v_occupied THEN
    RAISE EXCEPTION 'Sales limit cannot be below the % seats already sold or held', v_occupied
      USING ERRCODE = '22023';
  END IF;

  UPDATE public.trips
  SET sales_capacity_limit = p_limit,
      available_seats = GREATEST(
        COALESCE(p_limit, v_physical_capacity) - (
          SELECT COUNT(DISTINCT tk.seat_number)
          FROM public.tickets tk
          WHERE tk.trip_id = ANY(v_affected_ids)
            AND tk.status IN ('active', 'pending', 'used')
            AND tk.seat_number <> public.copilot_seat_number()
        ), 0)
  WHERE id = ANY(v_affected_ids);

  -- Recount with blocked seats, which the update above does not see.
  PERFORM public.refresh_trip_run_availability(p_trip_id);

  RETURN jsonb_build_object(
    'trip_id', p_trip_id,
    'sales_capacity_limit', p_limit,
    'physical_capacity', v_physical_capacity,
    'occupied_seats', v_occupied,
    'available_seats', GREATEST(COALESCE(p_limit, v_physical_capacity) - v_occupied, 0),
    'affected_trip_ids', v_affected_ids
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.rebook_ticket(p_ticket_id uuid, p_new_trip_id uuid, p_new_seat_number integer, p_channel text, p_actor_user_id uuid, p_idempotency_key text DEFAULT NULL::text, p_payment_method text DEFAULT NULL::text, p_waive_fee boolean DEFAULT false, p_waiver_reason text DEFAULT NULL::text, p_dry_run boolean DEFAULT false, p_force_pending boolean DEFAULT false)
 RETURNS TABLE(rebook_id uuid, status text, ticket_id uuid, ticket_number text, old_trip_id uuid, old_seat_number integer, new_trip_id uuid, new_seat_number integer, is_free boolean, rebooks_used integer, rebooks_allowed integer, fare_paid_kz numeric, new_fare_kz numeric, fee_percent numeric, fee_kz numeric, fare_difference_kz numeric, total_kz numeric, waived boolean, receipt_number text, expires_at timestamp with time zone, was_idempotent boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  s              public.rebooking_settings%rowtype;
  v_actor_role   text;
  v_ticket       record;
  v_old_trip     record;
  v_new_trip     record;
  v_capacity     integer;
  v_used         integer;
  v_free         boolean;
  v_fee          numeric(14,2) := 0;
  v_fee_pct      numeric(5,2)  := 0;
  v_fare_ref     numeric(14,2);
  v_new_fare     numeric(14,2);
  v_diff         numeric(14,2) := 0;
  v_total        numeric(14,2);
  v_existing     public.ticket_rebooking_fees%rowtype;
  v_id           uuid;
  v_hold_id      uuid;
  v_expires      timestamptz;
  v_pending      boolean := false;
begin
  select * into s from public.rebooking_settings where id = 1;

  if p_channel not in ('sunmi', 'nawasoft', 'website', 'admin') then
    raise exception 'REBOOK_BAD_CHANNEL' using errcode = '22023';
  end if;

  -- Replaying the same request returns the same result instead of a second move.
  if p_idempotency_key is not null then
    select * into v_existing from public.ticket_rebooking_fees where idempotency_key = p_idempotency_key;
    if found then
      if v_existing.ticket_id <> p_ticket_id or v_existing.new_trip_id <> p_new_trip_id
         or v_existing.new_seat_number <> p_new_seat_number then
        raise exception 'REBOOK_IDEMPOTENCY_CONFLICT' using errcode = '23505';
      end if;
      return query select v_existing.id, v_existing.status, v_existing.ticket_id, null::text,
        v_existing.old_trip_id, v_existing.old_seat_number, v_existing.new_trip_id, v_existing.new_seat_number,
        (v_existing.amount_kz = 0), null::integer, s.max_rebooks,
        v_existing.fare_paid_kz, v_existing.new_fare_kz, v_existing.percentage, v_existing.amount_kz,
        v_existing.fare_difference_kz, v_existing.total_kz, v_existing.waived,
        v_existing.receipt_number, v_existing.expires_at, true;
      return;
    end if;
  end if;

  -- Who is asking. The role is read here, never taken from the caller.
  select p.role into v_actor_role from public.profiles p where p.id = p_actor_user_id;
  if v_actor_role is null then raise exception 'REBOOK_UNKNOWN_ACTOR' using errcode = '42501'; end if;

  select t.*, tr.departure_time as trip_departure, tr.route_id as trip_route
    into v_ticket
    from public.tickets t join public.trips tr on tr.id = t.trip_id
   where t.id = p_ticket_id
   for update of t;
  if not found then raise exception 'REBOOK_TICKET_NOT_FOUND' using errcode = 'P0002'; end if;

  if p_channel in ('sunmi') and v_actor_role not in ('agent', 'admin') then
    raise exception 'REBOOK_NOT_STAFF' using errcode = '42501';
  end if;
  if p_channel in ('nawasoft', 'admin') and v_actor_role <> 'admin' then
    raise exception 'REBOOK_NOT_ADMIN' using errcode = '42501';
  end if;
  if p_channel = 'website' then
    if not s.customer_self_service_enabled then raise exception 'REBOOK_SELF_SERVICE_OFF' using errcode = '22023'; end if;
    if p_actor_user_id is distinct from v_ticket.passenger_id
       and p_actor_user_id is distinct from v_ticket.booked_by then
      raise exception 'REBOOK_NOT_YOUR_TICKET' using errcode = '42501';
    end if;
  end if;

  if v_ticket.status not in ('active', 'expired') then raise exception 'REBOOK_TICKET_NOT_ACTIVE' using errcode = 'P0001'; end if;
  if v_ticket.payment_status <> 'paid' then raise exception 'REBOOK_TICKET_NOT_PAID' using errcode = 'P0001'; end if;
  if exists (select 1 from public.ticket_scans sc where sc.ticket_id = p_ticket_id and sc.scan_type = 'boarding') then
    raise exception 'REBOOK_ALREADY_BOARDED' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.ticket_rebooking_fees f where f.ticket_id = p_ticket_id and f.status = 'pending_payment') then
    raise exception 'REBOOK_PAYMENT_PENDING' using errcode = 'P0001';
  end if;

  select count(*)::integer into v_used
    from public.ticket_rebooking_fees f
   where f.ticket_id = p_ticket_id and f.status = 'completed';
  if v_used >= s.max_rebooks then raise exception 'REBOOK_LIMIT_REACHED' using errcode = 'P0001'; end if;

  select tr.* into v_old_trip from public.trips tr where tr.id = v_ticket.trip_id;

  -- A missed bus can still be rebooked, with the multa, if never boarded.
  if v_old_trip.departure_time <= now() then
    if not s.allow_no_show then raise exception 'REBOOK_TRIP_DEPARTED' using errcode = 'P0001'; end if;
    if s.no_show_window_hours is not null
       and now() > v_old_trip.departure_time + make_interval(mins => (s.no_show_window_hours * 60)::int) then
      raise exception 'REBOOK_NO_SHOW_WINDOW_PASSED' using errcode = 'P0001';
    end if;
  end if;

  select tr.*, r.origin_city, r.destination_city, b.capacity, b.is_active
    into v_new_trip
    from public.trips tr
    join public.routes r on r.id = tr.route_id
    join public.buses b on b.id = tr.bus_id
   where tr.id = p_new_trip_id;
  if not found then raise exception 'REBOOK_NEW_TRIP_NOT_FOUND' using errcode = 'P0002'; end if;
  if p_new_trip_id = v_ticket.trip_id and p_new_seat_number = v_ticket.seat_number then
    raise exception 'REBOOK_SAME_TRIP_AND_SEAT' using errcode = '22023';
  end if;
  if v_new_trip.status <> 'scheduled' or v_new_trip.is_active is false then
    raise exception 'REBOOK_NEW_TRIP_UNAVAILABLE' using errcode = 'P0001';
  end if;
  if v_new_trip.departure_time < now() + make_interval(mins => s.min_minutes_before_new_departure) then
    raise exception 'REBOOK_NEW_TRIP_TOO_SOON' using errcode = 'P0001';
  end if;
  if v_new_trip.departure_time > now() + make_interval(days => s.max_days_ahead) then
    raise exception 'REBOOK_NEW_TRIP_TOO_FAR' using errcode = 'P0001';
  end if;
  if v_new_trip.company_id is distinct from v_old_trip.company_id then
    raise exception 'REBOOK_OTHER_COMPANY' using errcode = 'P0001';
  end if;
  -- Same journey only: a different route is a new ticket, not a rebook.
  if not exists (
    select 1 from public.routes r_old
     where r_old.id = v_old_trip.route_id
       and r_old.origin_city = v_new_trip.origin_city
       and r_old.destination_city = v_new_trip.destination_city) then
    raise exception 'REBOOK_DIFFERENT_ROUTE' using errcode = 'P0001';
  end if;

  v_capacity := coalesce(v_new_trip.capacity, 0);
  if p_new_seat_number is null or p_new_seat_number < 1 or p_new_seat_number > v_capacity
     or p_new_seat_number = public.copilot_seat_number() then
    raise exception 'REBOOK_BAD_SEAT' using errcode = '22023';
  end if;
  -- A seat blocked for that departure is refused the same way as a sold one.
  if p_new_seat_number in (select public.trip_run_blocked_seats(p_new_trip_id)) then
    raise exception 'REBOOK_SEAT_TAKEN' using errcode = 'P0001';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(v_new_trip.bus_id::text || ':' || p_new_seat_number::text, 0));
  if exists (
    select 1 from public.tickets tk
     where tk.trip_id in (select o.id from public.get_overlapping_trip_ids(p_new_trip_id) o)
       and tk.seat_number = p_new_seat_number
       and tk.status in ('active', 'pending', 'used')
       and tk.id <> p_ticket_id) then
    raise exception 'REBOOK_SEAT_TAKEN' using errcode = 'P0001';
  end if;
  if exists (
    select 1 from public.online_bookings h
     where h.trip_id in (select o.id from public.get_overlapping_trip_ids(p_new_trip_id) o)
       and h.seat_number = p_new_seat_number and h.expires_at > now()) then
    raise exception 'REBOOK_SEAT_HELD' using errcode = 'P0001';
  end if;

  -- Money, worked out here and never taken from the caller.
  v_free := (v_used < s.free_rebooks)
        and (now() <= v_old_trip.departure_time - make_interval(mins => (s.free_cutoff_hours * 60)::int));
  -- A fixed multa (rebooking_settings.fee_fixed_kz) wins over the percentage
  -- while it is set; null brings the percentage back. A ticket that cost
  -- nothing still owes no multa. The percentage recorded is what the fixed
  -- amount comes to on this fare, so screens that print "Multa N%" stay true.
  if v_free or coalesce(v_ticket.price_paid_usd, 0) <= 0 then
    v_fee_pct := 0;
    v_fee := 0;
  elsif s.fee_fixed_kz is not null then
    v_fee := s.fee_fixed_kz;
    v_fee_pct := least(100, round(s.fee_fixed_kz * 100 / v_ticket.price_paid_usd, 2));
  else
    v_fee_pct := s.fee_percent;
    v_fee := round(v_ticket.price_paid_usd * v_fee_pct / 100, 2);
  end if;

  if p_waive_fee then
    if v_actor_role <> 'admin' or p_channel = 'website' then raise exception 'REBOOK_WAIVER_NOT_ALLOWED' using errcode = '42501'; end if;
    if length(btrim(coalesce(p_waiver_reason, ''))) < 10 then raise exception 'REBOOK_WAIVER_REASON_REQUIRED' using errcode = '22023'; end if;
    v_fee := 0;
  end if;

  -- What the fare has cost so far, so a second rebook does not re-charge the
  -- difference already paid.
  v_fare_ref := coalesce(v_ticket.base_fare_kz, v_ticket.price_paid_usd, 0)
              + coalesce((select sum(f.fare_difference_kz) from public.ticket_rebooking_fees f
                           where f.ticket_id = p_ticket_id and f.status = 'completed'), 0);
  -- Measured on the price list the passenger bought on. A ticket bought online
  -- is compared with the online price wherever it is moved from: an admin or an
  -- agent moving it must never charge more than the customer would pay doing it
  -- themselves on the website. A counter ticket moved at the counter keeps the
  -- counter price.
  v_new_fare := case
    when p_channel = 'website' or v_ticket.booking_source = 'online'
      then coalesce(v_new_trip.online_price_kz, v_new_trip.price_usd)
    else v_new_trip.price_usd end;
  v_diff := greatest(coalesce(v_new_fare, 0) - v_fare_ref, 0);

  -- An admin's waiver forgives the whole charge, the fare difference included.
  -- It used to clear only the multa, so a passenger could not be moved for
  -- free onto a dearer departure by anyone.
  if p_waive_fee then v_diff := 0; end if;
  v_total := v_fee + v_diff;

  if not p_dry_run then
    if v_total > 0 then
      if p_channel = 'website' and coalesce(p_payment_method, 'referencia') <> 'referencia' then
        raise exception 'REBOOK_BAD_PAYMENT_METHOD' using errcode = '22023';
      end if;
      if p_channel <> 'website' and coalesce(p_payment_method, '') not in ('cash', 'tpa') then
        raise exception 'REBOOK_BAD_PAYMENT_METHOD' using errcode = '22023';
      end if;
    end if;
  end if;

  if p_dry_run then
    return query select null::uuid, 'quote'::text, p_ticket_id, v_ticket.ticket_number,
      v_ticket.trip_id, v_ticket.seat_number, p_new_trip_id, p_new_seat_number,
      v_free, v_used, s.max_rebooks,
      coalesce(v_ticket.price_paid_usd, 0), v_new_fare, v_fee_pct, v_fee, v_diff, v_total,
      coalesce(p_waive_fee, false), null::text, null::timestamptz, false;
    return;
  end if;

  v_pending := (p_channel = 'website' and (v_total > 0 or p_force_pending));
  if v_pending then
    v_expires := now() + make_interval(mins => s.customer_hold_minutes);
    insert into public.online_bookings (trip_id, passenger_id, seat_number, expires_at, temporary_hold_id)
    -- online_bookings.temporary_hold_id is UNIQUE, so the literal 'rebook' let
    -- only ONE unpaid rebook hold exist in the whole system: a second one --
    -- a group's second seat, or any other customer's -- failed on the unique
    -- constraint. Each hold gets its own id.
    values (p_new_trip_id, coalesce(v_ticket.passenger_id, p_actor_user_id), p_new_seat_number, v_expires,
            'rebook:' || gen_random_uuid()::text)
    returning id into v_hold_id;
  end if;

  insert into public.ticket_rebooking_fees (
    ticket_id, old_trip_id, new_trip_id, old_seat_number, new_seat_number,
    percentage, base_amount_kz, amount_kz, fare_paid_kz, new_fare_kz, fare_difference_kz, total_kz,
    payment_method, channel, actor_user_id, actor_role, collected_by,
    waived, waiver_reason, approved_by, idempotency_key, status, hold_id, expires_at, collected_at)
  values (
    p_ticket_id, v_ticket.trip_id, p_new_trip_id, v_ticket.seat_number, p_new_seat_number,
    v_fee_pct, coalesce(v_ticket.price_paid_usd, 0), v_fee, coalesce(v_ticket.price_paid_usd, 0),
    v_new_fare, v_diff, v_total,
    case when v_total > 0 then p_payment_method else null end,
    p_channel, p_actor_user_id, v_actor_role, p_actor_user_id,
    coalesce(p_waive_fee, false), nullif(btrim(coalesce(p_waiver_reason, '')), ''),
    case when p_waive_fee then p_actor_user_id end,
    p_idempotency_key,
    case when v_pending then 'pending_payment' else 'applying' end,
    v_hold_id, v_expires, now())
  returning id into v_id;

  if not v_pending then
    perform public._apply_rebook(v_id);
  end if;

  return query
    select f.id, f.status, f.ticket_id, v_ticket.ticket_number, f.old_trip_id, f.old_seat_number,
           f.new_trip_id, f.new_seat_number, v_free, v_used, s.max_rebooks,
           f.fare_paid_kz, f.new_fare_kz, f.percentage, f.amount_kz, f.fare_difference_kz, f.total_kz,
           f.waived, f.receipt_number, f.expires_at, false
      from public.ticket_rebooking_fees f where f.id = v_id;
end;
$function$;

-- Block (p_blocked = true) or unblock one seat for a trip's whole run.
-- Refuses a seat that is sold, being held online, the co-pilot seat, or out
-- of the bus's range. Service role only (NAWASOFT checks the admin role).
create or replace function public.set_trip_seat_block(
  p_trip_id uuid,
  p_seat_number integer,
  p_blocked boolean,
  p_reason text default null,
  p_actor_user_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_bus_id    uuid;
  v_departure timestamptz;
  v_arrival   timestamptz;
  v_status    text;
  v_capacity  integer;
  v_run       uuid[];
  v_reason    text := nullif(btrim(coalesce(p_reason, '')), '');
  v_seats     integer[];
begin
  select tr.bus_id, tr.departure_time, tr.arrival_time, tr.status, b.capacity
    into v_bus_id, v_departure, v_arrival, v_status, v_capacity
    from public.trips tr
    join public.buses b on b.id = tr.bus_id
   where tr.id = p_trip_id;
  if v_bus_id is null then
    raise exception 'Trip not found' using errcode = 'P0002';
  end if;
  if p_seat_number is null or p_seat_number < 1 or p_seat_number > v_capacity then
    raise exception 'Seat % does not exist on this bus (capacity %)', p_seat_number, v_capacity
      using errcode = '22023';
  end if;
  if p_seat_number = public.copilot_seat_number() then
    raise exception 'Seat % is the co-pilot seat and is never sold', p_seat_number using errcode = '22023';
  end if;

  -- Same lock as guard_seat_conflict, so a sale and a block cannot cross.
  perform pg_advisory_xact_lock(hashtextextended(v_bus_id::text || ':' || p_seat_number::text, 0));

  select array_agg(s.id) into v_run
    from public.trips s
   where s.bus_id = v_bus_id
     and s.departure_time < v_arrival
     and v_departure < s.arrival_time;

  if p_blocked then
    if v_status not in ('scheduled', 'boarding') then
      raise exception 'Only a scheduled trip can have seats blocked' using errcode = '22023';
    end if;
    if exists (select 1 from public.tickets tk
                where tk.trip_id = any (v_run) and tk.seat_number = p_seat_number
                  and tk.status in ('active', 'pending', 'used')) then
      raise exception 'Seat % already has a passenger on this trip', p_seat_number using errcode = '23505';
    end if;
    if exists (select 1 from public.online_bookings h
                where h.trip_id = any (v_run) and h.seat_number = p_seat_number
                  and h.expires_at > now()) then
      raise exception 'Seat % is being reserved online right now', p_seat_number using errcode = '55P03';
    end if;

    if exists (select 1 from public.trip_blocked_seats b
                where b.trip_id = any (v_run) and b.seat_number = p_seat_number) then
      update public.trip_blocked_seats
         set reason = coalesce(v_reason, reason), blocked_by = coalesce(p_actor_user_id, blocked_by)
       where trip_id = any (v_run) and seat_number = p_seat_number;
    else
      insert into public.trip_blocked_seats (trip_id, seat_number, reason, blocked_by)
      values (p_trip_id, p_seat_number, v_reason, p_actor_user_id);
    end if;
  else
    delete from public.trip_blocked_seats
     where trip_id = any (v_run) and seat_number = p_seat_number;
  end if;

  perform public.refresh_trip_run_availability(p_trip_id);

  select coalesce(array_agg(x order by x), '{}') into v_seats
    from public.trip_run_blocked_seats(p_trip_id) x;

  return jsonb_build_object(
    'trip_id', p_trip_id,
    'seat_number', p_seat_number,
    'blocked', p_blocked,
    'blocked_seats', to_jsonb(v_seats)
  );
end;
$function$;
revoke all on function public.set_trip_seat_block(uuid, integer, boolean, text, uuid) from public, anon, authenticated;
grant execute on function public.set_trip_seat_block(uuid, integer, boolean, text, uuid) to service_role;

commit;
