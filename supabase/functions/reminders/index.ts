// Run every 15 minutes (pg_cron + pg_net, see booking/README.md).
// Texts guests ~2-3 hours before their booking, once.

import { reminderFor } from "../_shared/messages.ts";
import { sendSms } from "../_shared/sms.ts";
import { authorized, db, manageUrl } from "../_shared/db.ts";

const WINDOW_HOURS = 3;

Deno.serve(async (req) => {
  if (!authorized(req)) return new Response("unauthorized", { status: 401 });
  const client = db();
  const now = new Date();
  const until = new Date(now.getTime() + WINDOW_HOURS * 3600_000);

  const { data, error } = await client
    .from("reservations")
    .select("*, restaurants(name, phone, momo_number, timezone)")
    .eq("status", "confirmed")
    .neq("source", "walk_in")
    .is("reminder_sent_at", null)
    .not("guest_phone", "is", null)
    // Only remind bookings made well in advance (not ones made an hour ago).
    .lt("created_at", new Date(now.getTime() - WINDOW_HOURS * 3600_000).toISOString())
    .gt("starts_at", now.toISOString())
    .lte("starts_at", until.toISOString());
  if (error) return new Response(error.message, { status: 500 });

  let sent = 0;
  for (const row of data ?? []) {
    const sms = reminderFor(row, row.restaurants, manageUrl());
    if (!sms) continue;
    // Claim the row first so overlapping runs never double-send.
    const { data: claimed } = await client
      .from("reservations")
      .update({ reminder_sent_at: now.toISOString() })
      .eq("id", row.id)
      .is("reminder_sent_at", null)
      .select("id");
    if (!claimed?.length) continue;
    try {
      await sendSms(sms);
      sent++;
    } catch (e) {
      console.error(e);
      await client.from("reservations").update({ reminder_sent_at: null }).eq("id", row.id);
    }
  }
  return Response.json({ checked: data?.length ?? 0, sent });
});
