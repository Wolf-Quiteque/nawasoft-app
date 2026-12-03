/**
 * Seats taken off sale for one departure (public.trip_blocked_seats,
 * nawasoft-pwa/supabase/migrations/20261203_trip_blocked_seats.sql).
 *
 * The database enforces the block on every platform (sales, online holds,
 * rebooking) and reports the seat as taken in get_trip_seat_availability.
 * This file is only what NAWASOFT needs to show and manage it. A block is
 * stored on one leg's trip_id and covers the whole run (every leg of the
 * same bus whose time overlaps), so callers pass all of the run's trip ids.
 */

// PostgREST: relation/function not in the schema cache; Postgres: undefined
// table/function. Seen only before the migration is applied — treat it as
// "no seats are blocked" so the app keeps working.
const MISSING_CODES = new Set(['PGRST205', 'PGRST202', '42P01', '42883']);

export function isMissingSeatBlocks(error) {
  return Boolean(error && MISSING_CODES.has(error.code));
}

/** seat number -> block row ({ trip_id, seat_number, reason, created_at }). */
export function blocksBySeat(rows) {
  const map = new Map();
  for (const row of rows || []) {
    const seat = Number(row?.seat_number);
    if (Number.isInteger(seat) && !map.has(seat)) map.set(seat, row);
  }
  return map;
}

export async function loadBlockedSeats(supabase, tripIds) {
  const ids = [...new Set((tripIds || []).filter(Boolean))];
  if (!ids.length) return new Map();
  const { data, error } = await supabase
    .from('trip_blocked_seats')
    .select('trip_id, seat_number, reason, created_at')
    .in('trip_id', ids);
  if (error) {
    if (isMissingSeatBlocks(error)) return new Map();
    throw error;
  }
  return blocksBySeat(data);
}

/** Blocked seats that nobody holds a ticket for: these are the ones that lower the free count. */
export function blockedFreeSeatCount(blocked, occupiedSeatNumbers) {
  const occupied = new Set([...(occupiedSeatNumbers || [])].map(Number));
  let count = 0;
  for (const seat of blocked.keys()) if (!occupied.has(seat)) count += 1;
  return count;
}

/** Portuguese message for an error from set_trip_seat_block. */
export function seatBlockErrorMessage(error, seatNumber) {
  const message = error?.message || '';
  if (isMissingSeatBlocks(error)) {
    return 'O bloqueio de assentos ainda não está ativo na base de dados.';
  }
  if (error?.code === '23505') return `O assento ${seatNumber} já tem um passageiro nesta viagem.`;
  if (error?.code === '55P03') {
    return `O assento ${seatNumber} está a ser reservado online neste momento. Tente daqui a alguns minutos.`;
  }
  if (error?.code === 'P0002') return 'Viagem não encontrada.';
  if (/co-pilot/i.test(message)) return `O assento ${seatNumber} é do copiloto e nunca é vendido.`;
  if (/does not exist on this bus/i.test(message)) return `O assento ${seatNumber} não existe neste autocarro.`;
  if (/Only a scheduled trip/i.test(message)) return 'Só é possível bloquear assentos numa viagem agendada.';
  return message || 'Falha ao atualizar o assento.';
}
