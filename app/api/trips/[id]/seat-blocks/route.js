import { NextResponse } from 'next/server';
import { requireStaff } from '@/lib/auth';
import { createSupabaseAdminClient } from '@/lib/supabase-admin';
import { seatBlockErrorMessage } from '@/lib/seat-blocks';

// POST { seat_number, blocked: boolean, reason? } — takes one seat off sale
// (or puts it back) for every leg of this trip's physical run, on every
// platform. Admins only, like the sales limit.
export async function POST(request, { params }) {
  const auth = await requireStaff();
  if (auth.error) return NextResponse.json({ error: auth.error }, { status: auth.status });
  if (auth.profile.role !== 'admin') {
    return NextResponse.json({ error: 'Apenas administradores podem bloquear assentos.' }, { status: 403 });
  }

  const { id } = await params;
  const body = await request.json().catch(() => ({}));
  const seatNumber = Number(body?.seat_number);
  if (!Number.isInteger(seatNumber) || seatNumber < 1) {
    return NextResponse.json({ error: 'Assento inválido.' }, { status: 400 });
  }
  if (typeof body?.blocked !== 'boolean') {
    return NextResponse.json({ error: 'Indique se o assento deve ficar bloqueado.' }, { status: 400 });
  }
  const reason = typeof body?.reason === 'string' ? body.reason.trim().slice(0, 200) : '';

  const supabase = createSupabaseAdminClient({ actorUserId: auth.user.id, actorRole: auth.profile.role });
  const { data, error } = await supabase.rpc('set_trip_seat_block', {
    p_trip_id: id,
    p_seat_number: seatNumber,
    p_blocked: body.blocked,
    p_reason: reason || null,
    p_actor_user_id: auth.user.id,
  });

  if (error) {
    const status = ['22023', 'P0002'].includes(error.code)
      ? 400
      : ['23505', '55P03'].includes(error.code)
        ? 409
        : ['PGRST202', '42883'].includes(error.code)
          ? 503
          : 500;
    return NextResponse.json({ error: seatBlockErrorMessage(error, seatNumber) }, { status });
  }

  return NextResponse.json({ success: true, result: data });
}
