// node --test booking/tests/messages.test.ts   (Node 22.18+ runs TypeScript directly)
import { test } from "node:test";
import assert from "node:assert/strict";
import { formatTime, formatWhen, messagesFor, reminderFor, type Reservation, type Restaurant } from "../supabase/functions/_shared/messages.ts";

const r: Restaurant = { name: "Tera Crispy Chicken", phone: "0393 003 461", momo_number: "0393 003 461", timezone: "Africa/Kampala" };
const base: Reservation = {
  code: "K7P2QX", status: "confirmed", source: "web", party_size: 4,
  starts_at: "2026-12-05T16:00:00Z", // 7:00pm in Kampala
  guest_name: "Aisha", guest_phone: "+256772000001",
  deposit_ugx: 0, deposit_status: "none", hold_expires_at: null,
};
const url = "https://teracrispychicken.com/book/";

test("formats Kampala time", () => {
  assert.equal(formatTime(base.starts_at, r.timezone), "7:00pm");
  assert.equal(formatWhen(base.starts_at, r.timezone), "Sat 5 Dec 7:00pm");
});

test("new confirmed booking texts guest and restaurant", () => {
  const m = messagesFor(base, null, r, url);
  assert.equal(m.length, 2);
  assert.equal(m[0].to, "+256772000001");
  assert.match(m[0].message, /table for 4 people confirmed, Sat 5 Dec 7:00pm\. Code K7P2QX/);
  assert.match(m[0].message, /\?code=K7P2QX$/);
  assert.ok(m[0].message.length <= 160, `guest SMS is ${m[0].message.length} chars`);
  assert.equal(m[1].to, "0393 003 461");
  assert.match(m[1].message, /^New booking K7P2QX: Aisha, 4 people/);
});

test("deposit hold explains how to pay", () => {
  const rec = { ...base, status: "pending", party_size: 10, deposit_ugx: 20000, deposit_status: "due", hold_expires_at: "2026-12-01T10:30:00Z" };
  const [guest, staff] = messagesFor(rec, null, r, url);
  assert.match(guest.message, /held until 1:30pm/);
  assert.match(guest.message, /Send UGX 20,000 MoMo to 0393 003 461, reference K7P2QX/);
  assert.match(staff.message, /Deposit UGX 20,000 due/);
});

test("status changes", () => {
  const pending = { ...base, status: "pending" };
  assert.match(messagesFor(base, pending, r, url)[0].message, /deposit received/);
  assert.match(messagesFor({ ...base, status: "cancelled" }, base, r, url)[0].message, /K7P2QX for Sat 5 Dec 7:00pm is cancelled/);
  assert.match(messagesFor({ ...pending, status: "expired" }, pending, r, url)[0].message, /table was released/);
  assert.equal(messagesFor({ ...base, status: "seated" }, base, r, url).length, 0, "no SMS when seated");
  assert.equal(messagesFor(base, base, r, url).length, 0, "no SMS when status unchanged");
});

test("walk-ins and phone-less bookings stay quiet", () => {
  assert.equal(messagesFor({ ...base, source: "walk_in", status: "seated", guest_phone: null }, null, r, url).length, 0);
  const m = messagesFor({ ...base, source: "phone", guest_phone: null }, null, r, url);
  assert.equal(m.length, 0, "staff-entered booking without phone sends nothing");
});

test("reminder", () => {
  const s = reminderFor(base, r, url)!;
  assert.match(s.message, /^Reminder: Tera Crispy Chicken, today 7:00pm, 4 people/);
  assert.equal(reminderFor({ ...base, guest_phone: null }, r, url), null);
});
