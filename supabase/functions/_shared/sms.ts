// Sends SMS through Twilio or Africa's Talking, whichever has secrets set
// (Twilio wins if both). With neither, messages are only logged ("dry run").
//
// Twilio  (https://www.twilio.com/docs/messaging/api/message-resource#create-a-message-resource)
//   TWILIO_ACCOUNT_SID, TWILIO_AUTH_TOKEN, and either TWILIO_FROM (a Twilio number in
//   +E.164, or an approved alphanumeric sender ID such as MEZZA) or TWILIO_MESSAGING_SERVICE_SID.
// Africa's Talking  (https://developers.africastalking.com/docs/sms/sending)
//   AT_USERNAME, AT_API_KEY, optional AT_SENDER_ID. Use AT_USERNAME=sandbox while testing.

import type { Sms } from "./messages.ts";

export async function sendSms(sms: Sms): Promise<void> {
  const to = toE164(sms.to);
  if (Deno.env.get("TWILIO_ACCOUNT_SID") && Deno.env.get("TWILIO_AUTH_TOKEN")) return sendTwilio(to, sms.message);
  if (Deno.env.get("AT_USERNAME") && Deno.env.get("AT_API_KEY")) return sendAfricasTalking(to, sms.message);
  console.log("[sms:dry-run]", to, sms.message);
}

async function sendTwilio(to: string, message: string): Promise<void> {
  const sid = Deno.env.get("TWILIO_ACCOUNT_SID")!;
  const token = Deno.env.get("TWILIO_AUTH_TOKEN")!;
  const body = new URLSearchParams({ To: to, Body: message });
  const service = Deno.env.get("TWILIO_MESSAGING_SERVICE_SID");
  const from = Deno.env.get("TWILIO_FROM");
  if (service) body.set("MessagingServiceSid", service);
  else if (from) body.set("From", from);
  else throw new Error("Twilio: set TWILIO_FROM or TWILIO_MESSAGING_SERVICE_SID");

  const res = await fetch(`https://api.twilio.com/2010-04-01/Accounts/${sid}/Messages.json`, {
    method: "POST",
    headers: { Authorization: "Basic " + btoa(`${sid}:${token}`), "Content-Type": "application/x-www-form-urlencoded" },
    body,
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`Twilio ${res.status}: ${text}`);
  console.log("[sms:sent:twilio]", to, JSON.parse(text).sid);
}

async function sendAfricasTalking(to: string, message: string): Promise<void> {
  const username = Deno.env.get("AT_USERNAME")!;
  const apiKey = Deno.env.get("AT_API_KEY")!;
  const host = username === "sandbox" ? "api.sandbox.africastalking.com" : "api.africastalking.com";
  const body = new URLSearchParams({ username, to, message });
  const from = Deno.env.get("AT_SENDER_ID");
  if (from) body.set("from", from);
  const res = await fetch(`https://${host}/version1/messaging`, {
    method: "POST",
    headers: { apiKey, Accept: "application/json", "Content-Type": "application/x-www-form-urlencoded" },
    body,
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`Africa's Talking ${res.status}: ${text}`);
  console.log("[sms:sent:africastalking]", to, text);
}

/** Restaurant phones are stored as typed ("0393 003 461"); guests are already E.164. */
export function toE164(phone: string): string {
  const digits = phone.replace(/\D/g, "");
  if (phone.trim().startsWith("+")) return "+" + digits;
  if (/^0\d{9}$/.test(digits)) return "+256" + digits.slice(1);
  if (/^256\d{9}$/.test(digits)) return "+" + digits;
  return "+" + digits;
}
