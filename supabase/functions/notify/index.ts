// Called by a Supabase Database Webhook on INSERT/UPDATE of public.reservations.
// Sends confirmation / deposit / cancellation SMS. See booking/README.md for setup.

import { messagesFor, type Reservation } from "../_shared/messages.ts";
import { sendSms } from "../_shared/sms.ts";
import { authorized, db, manageUrl } from "../_shared/db.ts";

interface WebhookPayload {
  type: "INSERT" | "UPDATE" | "DELETE";
  table: string;
  record: Reservation & { restaurant_id: string };
  old_record: Reservation | null;
}

Deno.serve(async (req) => {
  if (!authorized(req)) return new Response("unauthorized", { status: 401 });
  const payload = (await req.json()) as WebhookPayload;
  if (payload.table !== "reservations" || payload.type === "DELETE") return new Response("ignored");

  const { data: restaurant, error } = await db()
    .from("restaurants")
    .select("name, phone, momo_number, timezone")
    .eq("id", payload.record.restaurant_id)
    .single();
  if (error || !restaurant) return new Response("restaurant not found", { status: 404 });

  const old = payload.type === "INSERT" ? null : payload.old_record;
  const messages = messagesFor(payload.record, old, restaurant, manageUrl());
  const results = await Promise.allSettled(messages.map(sendSms));
  const failed = results.filter((r) => r.status === "rejected");
  failed.forEach((f) => console.error((f as PromiseRejectedResult).reason));
  return Response.json({ sent: messages.length - failed.length, failed: failed.length });
});
