// Africa's Talking SMS (https://developers.africastalking.com/docs/sms/sending).
// Secrets: AT_USERNAME, AT_API_KEY, optional AT_SENDER_ID (registered alphanumeric sender).
// Use AT_USERNAME=sandbox while testing; messages then go to the AT simulator.

import type { Sms } from "./messages.ts";

export async function sendSms(sms: Sms): Promise<void> {
  const username = Deno.env.get("AT_USERNAME");
  const apiKey = Deno.env.get("AT_API_KEY");
  if (!username || !apiKey) {
    console.log("[sms:dry-run]", sms.to, sms.message);
    return;
  }
  const host = username === "sandbox" ? "api.sandbox.africastalking.com" : "api.africastalking.com";
  const body = new URLSearchParams({ username, to: toE164(sms.to), message: sms.message });
  const from = Deno.env.get("AT_SENDER_ID");
  if (from) body.set("from", from);

  const res = await fetch(`https://${host}/version1/messaging`, {
    method: "POST",
    headers: { apiKey, Accept: "application/json", "Content-Type": "application/x-www-form-urlencoded" },
    body,
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`Africa's Talking ${res.status}: ${text}`);
  console.log("[sms:sent]", sms.to, text);
}

/** Restaurant phones are stored as typed ("0393 003 461"); guests are already E.164. */
export function toE164(phone: string): string {
  const digits = phone.replace(/\D/g, "");
  if (phone.trim().startsWith("+")) return "+" + digits;
  if (/^0\d{9}$/.test(digits)) return "+256" + digits.slice(1);
  if (/^256\d{9}$/.test(digits)) return "+" + digits;
  return "+" + digits;
}
