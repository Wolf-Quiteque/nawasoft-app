// Seats blocked for one departure (trip_blocked_seats), added 2026-12-03 so
// an admin can keep e.g. seat 4 off sale on a single Sunday run.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  blocksBySeat,
  blockedFreeSeatCount,
  isMissingSeatBlocks,
  seatBlockErrorMessage,
} from '../lib/seat-blocks.js';

test('a seat blocked on two legs of the same run counts once', () => {
  const map = blocksBySeat([
    { trip_id: 'leg-luanda', seat_number: 4, reason: 'Reservado' },
    { trip_id: 'leg-sumbe', seat_number: '4', reason: null },
    { trip_id: 'leg-luanda', seat_number: 7 },
  ]);
  assert.deepEqual([...map.keys()].sort(), [4, 7]);
  assert.equal(map.get(4).reason, 'Reservado');
});

test('only blocked seats without a ticket lower the free count', () => {
  const blocked = blocksBySeat([{ seat_number: 4 }, { seat_number: 9 }]);
  assert.equal(blockedFreeSeatCount(blocked, [1, 2, 9]), 1);
  assert.equal(blockedFreeSeatCount(blocked, []), 2);
  assert.equal(blockedFreeSeatCount(new Map(), [4]), 0);
});

test('before the migration is applied the feature reads as "nothing blocked"', () => {
  assert.equal(isMissingSeatBlocks({ code: 'PGRST205' }), true);
  assert.equal(isMissingSeatBlocks({ code: '42P01' }), true);
  assert.equal(isMissingSeatBlocks({ code: '23505' }), false);
  assert.equal(isMissingSeatBlocks(null), false);
});

test('database refusals reach the admin in Portuguese', () => {
  assert.match(seatBlockErrorMessage({ code: '23505', message: 'Seat 6 already has a passenger' }, 6), /já tem um passageiro/);
  assert.match(seatBlockErrorMessage({ code: '55P03', message: '' }, 4), /reservado online/);
  assert.match(seatBlockErrorMessage({ code: '22023', message: 'Seat 3 is the co-pilot seat and is never sold' }, 3), /copiloto/);
  assert.match(seatBlockErrorMessage({ code: 'PGRST202', message: '' }, 4), /ainda não está ativo/);
});
