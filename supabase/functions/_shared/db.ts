import { createClient } from "jsr:@supabase/supabase-js@2";

export const db = () =>
  createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });

export const manageUrl = () => Deno.env.get("BOOKING_PAGE_URL") ?? "https://luyimakennedyjohn-design.github.io/mezza/book/";

/** Constant-time-ish shared-secret check for webhook / cron callers. */
export function authorized(req: Request): boolean {
  const secret = Deno.env.get("WEBHOOK_SECRET");
  if (!secret) return false;
  const got = req.headers.get("x-webhook-secret") ?? "";
  if (got.length !== secret.length) return false;
  let diff = 0;
  for (let i = 0; i < got.length; i++) diff |= got.charCodeAt(i) ^ secret.charCodeAt(i);
  return diff === 0;
}
