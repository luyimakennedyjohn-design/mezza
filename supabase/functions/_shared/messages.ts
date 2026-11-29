// Pure SMS templates — no I/O, unit-tested in booking/tests/messages.test.ts.
// Keep each message under 160 characters where possible (one SMS segment).

export interface Reservation {
  code: string;
  status: string;
  source: string;
  party_size: number;
  starts_at: string;
  guest_name: string;
  guest_phone: string | null;
  deposit_ugx: number;
  deposit_status: string;
  hold_expires_at: string | null;
}

export interface Restaurant {
  name: string;
  phone: string | null;
  momo_number: string | null;
  timezone: string;
}

export interface Sms {
  to: string;
  message: string;
}

export function formatWhen(iso: string, timeZone: string): string {
  const d = new Date(iso);
  const day = new Intl.DateTimeFormat("en-GB", { timeZone, weekday: "short", day: "numeric", month: "short" }).format(d);
  return `${day} ${formatTime(iso, timeZone)}`;
}

export function formatTime(iso: string, timeZone: string): string {
  return new Intl.DateTimeFormat("en-US", { timeZone, hour: "numeric", minute: "2-digit", hour12: true })
    .format(new Date(iso)).replace(/\s?([AP])M$/i, (_m, p: string) => p.toLowerCase() + "m");
}

export function ugx(amount: number): string {
  return "UGX " + amount.toLocaleString("en-US");
}

const people = (n: number) => (n === 1 ? "1 person" : `${n} people`);

/**
 * Decide which SMS (if any) a reservation change should trigger.
 * `old` is null for inserts. `manageUrl` is the guest's manage-booking link.
 */
export function messagesFor(
  rec: Reservation,
  old: Reservation | null,
  r: Restaurant,
  manageUrl: string,
): Sms[] {
  const out: Sms[] = [];
  const when = formatWhen(rec.starts_at, r.timezone);
  const link = `${manageUrl}?code=${rec.code}`;
  const to = rec.guest_phone;
  const statusChanged = old !== null && old.status !== rec.status;

  // Walk-ins never get guest SMS.
  if (rec.source === "walk_in") return out;

  if (old === null) {
    if (to && rec.status === "confirmed") {
      out.push({ to, message: `${r.name}: table for ${people(rec.party_size)} confirmed, ${when}. Code ${rec.code}. Manage: ${link}` });
    } else if (to && rec.status === "pending" && rec.deposit_status === "due") {
      const until = rec.hold_expires_at ? formatTime(rec.hold_expires_at, r.timezone) : "soon";
      out.push({
        to,
        message: `${r.name}: table for ${people(rec.party_size)} held until ${until}, ${when}. ` +
          `Send ${ugx(rec.deposit_ugx)} MoMo to ${r.momo_number ?? r.phone}, reference ${rec.code}, to confirm.`,
      });
    }
    // Let the restaurant know about every new web booking.
    if (rec.source === "web" && r.phone) {
      const dep = rec.deposit_status === "due" ? ` Deposit ${ugx(rec.deposit_ugx)} due.` : "";
      out.push({ to: r.phone, message: `New booking ${rec.code}: ${rec.guest_name}, ${people(rec.party_size)}, ${when}.${dep}` });
    }
    return out;
  }

  if (!to || !statusChanged) return out;

  if (old.status === "pending" && rec.status === "confirmed") {
    out.push({ to, message: `${r.name}: deposit received, thank you! Table for ${people(rec.party_size)} confirmed, ${when}. Code ${rec.code}.` });
  } else if (rec.status === "cancelled") {
    out.push({ to, message: `${r.name}: booking ${rec.code} for ${when} is cancelled. Book again: ${manageUrl}` });
  } else if (rec.status === "expired") {
    out.push({ to, message: `${r.name}: we did not receive the deposit for ${rec.code}, so the table was released. Call ${r.phone} to rebook.` });
  }
  return out;
}

export function reminderFor(rec: Reservation, r: Restaurant, manageUrl: string): Sms | null {
  if (!rec.guest_phone) return null;
  return {
    to: rec.guest_phone,
    message: `Reminder: ${r.name}, today ${formatTime(rec.starts_at, r.timezone)}, ${people(rec.party_size)}. ` +
      `Can't make it? Cancel: ${manageUrl}?code=${rec.code}`,
  };
}
