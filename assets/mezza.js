// Shared helpers for every Mezza page: Supabase REST/Auth calls, session, time zones, UI bits.
(function () {
  "use strict";
  const CFG = window.MEZZA_CONFIG || {};
  const $ = (id) => document.getElementById(id);
  const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const ugx = (n) => "UGX " + Number(n || 0).toLocaleString("en-US");
  const show = (el, on) => { el.hidden = !on; };

  const ERRORS = {
    slot_unavailable: "Sorry, that time isn't available any more. Please pick another time.",
    invalid_phone: "Please enter a valid phone number, e.g. 0772 123 456.",
    invalid_name: "Please enter a name (at least 2 characters).",
    invalid_contact: "Please enter your name.",
    invalid_email: "That email address doesn't look right.",
    too_many_bookings: "You already have several upcoming bookings with this number. Please call the restaurant.",
    too_many_requests: "We've already received your details. We'll be in touch soon.",
    party_size_out_of_range: "For a group this size please call the restaurant.",
    date_out_of_range: "Please choose a date within the booking window.",
    not_found: "We couldn't find that.",
    cannot_cancel: "This booking can no longer be cancelled online. Please call the restaurant.",
    restaurant_not_found: "This restaurant isn't taking online bookings right now.",
    invalid_transition: "That change isn't allowed for this booking any more.",
    forbidden: "Your account doesn't have permission to do that.",
    user_not_found: "No login exists for that email yet. Create it first in Supabase (Authentication → Add user).",
    slug_taken: "That web address is already used by another restaurant.",
    invalid_slug: "The web address can only use lowercase letters, numbers and dashes.",
    duplicate_label: "Another table already has that name.",
    invalid_seats: "Check the seats: minimum must be at least 1 and not more than the maximum.",
    invalid_label: "Please give the table a short name.",
    invalid_shifts: "Check the opening hours: last seating must be after first seating.",
    invalid_image_url: "The photo link must start with https://",
    cannot_remove_self: "You can't remove yourself.",
    invalid_role: "Pick a role: owner, manager or host.",
    "Invalid login credentials": "Wrong email or password.",
    session_expired: "Your session expired. Please sign in again.",
  };
  function friendly(err) {
    const msg = String((err && err.message) || err);
    // Longest match first: "restaurant_not_found" must win over "not_found".
    const key = Object.keys(ERRORS).sort((a, b) => b.length - a.length).find((k) => msg.includes(k));
    return key ? ERRORS[key] : "Something went wrong. Please check your connection and try again.";
  }

  // ---------- Session (staff/admin only; guests never sign in) ----------
  let session = JSON.parse(localStorage.getItem("mezzaSession") || "null");
  function saveSession(s) {
    session = { access_token: s.access_token, refresh_token: s.refresh_token, expires_at: Date.now() + (s.expires_in || 3600) * 1000 };
    localStorage.setItem("mezzaSession", JSON.stringify(session));
  }
  function clearSession() { session = null; localStorage.removeItem("mezzaSession"); }
  async function ensureFresh() {
    if (!session || Date.now() < session.expires_at - 60000) return;
    try {
      saveSession(await call("/auth/v1/token?grant_type=refresh_token", { method: "POST", body: { refresh_token: session.refresh_token }, auth: false }));
    } catch (e) { clearSession(); throw new Error("session_expired"); }
  }

  // ---------- Supabase REST ----------
  async function call(path, { method = "GET", body, auth = true } = {}) {
    if (auth && session) await ensureFresh();
    const headers = { apikey: CFG.supabaseKey, "Content-Type": "application/json" };
    // Publishable keys (sb_publishable_…) go in apikey only; legacy anon keys are JWTs.
    if (auth && session) headers.Authorization = `Bearer ${session.access_token}`;
    else if (String(CFG.supabaseKey).startsWith("eyJ")) headers.Authorization = `Bearer ${CFG.supabaseKey}`;
    const res = await fetch(CFG.supabaseUrl + path, { method, headers, body: body ? JSON.stringify(body) : undefined });
    const data = await res.json().catch(() => null);
    if (res.status === 401 && auth && session) { clearSession(); throw new Error("session_expired"); }
    if (!res.ok) throw new Error((data && (data.message || data.error_description || data.msg)) || res.statusText);
    return data;
  }
  const rpc = (fn, args = {}, opts = {}) => call(`/rest/v1/rpc/${fn}`, { method: "POST", body: args, ...opts });
  const select = (path) => call(`/rest/v1/${path}`);
  async function signIn(email, password) {
    saveSession(await call("/auth/v1/token?grant_type=password", { method: "POST", auth: false, body: { email: email.trim(), password } }));
  }
  // Password reset: Supabase emails a link that returns to /reset/ with a one-time recovery token.
  async function requestReset(email) {
    const back = new URL("/reset/", location.origin).href;
    await call(`/auth/v1/recover?redirect_to=${encodeURIComponent(back)}`, { method: "POST", auth: false, body: { email: email.trim() } });
  }
  async function setNewPassword(recoveryToken, password) {
    const headers = { apikey: CFG.supabaseKey, "Content-Type": "application/json", Authorization: `Bearer ${recoveryToken}` };
    const res = await fetch(CFG.supabaseUrl + "/auth/v1/user", { method: "PUT", headers, body: JSON.stringify({ password }) });
    const data = await res.json().catch(() => null);
    if (!res.ok) throw new Error((data && (data.msg || data.message || data.error_description)) || res.statusText);
  }
  // After a successful sign-in, ask the browser to save the login. Chrome/Android support
  // PasswordCredential; Safari offers "Save Password?" when a submitted form is followed by a
  // page load, so we reload into the signed-in screen (the session survives in localStorage).
  async function rememberLogin(email, password) {
    try { if (window.PasswordCredential) await navigator.credentials.store(new PasswordCredential({ id: email.trim(), password, name: email.trim() })); }
    catch (e) { /* saving is optional */ }
    location.replace(location.pathname + location.search);
  }
  function signOut() { if (session) call("/auth/v1/logout", { method: "POST" }).catch(() => {}); clearSession(); }

  // ---------- Time (always in the restaurant's zone) ----------
  const localDate = (tz, d = new Date()) => new Intl.DateTimeFormat("en-CA", { timeZone: tz }).format(d);
  const fmtTime = (tz, iso) => new Intl.DateTimeFormat("en-US", { timeZone: tz, hour: "numeric", minute: "2-digit" }).format(new Date(iso));
  const addDays = (date, n) => { const d = new Date(date + "T12:00:00Z"); d.setUTCDate(d.getUTCDate() + n); return d.toISOString().slice(0, 10); };
  function offsetFor(tz, date) {
    const name = new Intl.DateTimeFormat("en-US", { timeZone: tz, timeZoneName: "longOffset" })
      .formatToParts(new Date(date + "T12:00:00Z")).find((p) => p.type === "timeZoneName").value;
    const m = name.match(/GMT([+-]\d{2}):?(\d{2})?/); return m ? `${m[1]}:${m[2] || "00"}` : "+00:00";
  }
  const localToIso = (tz, date, time) => new Date(`${date}T${time}:00${offsetFor(tz, date)}`).toISOString();
  const telHref = (p) => "tel:" + String(p || "").replace(/[^\d+]/g, "").replace(/^0/, "+256");
  // Typical spend per person, in Uganda shillings.
  const PRICE = { 1: "Under UGX 20k", 2: "UGX 20k–50k", 3: "UGX 50k–100k", 4: "Over UGX 100k" };
  const price = (n) => (PRICE[n] ? esc(PRICE[n]) + " per person" : "");

  function toast(msg) {
    document.querySelectorAll(".toast").forEach((x) => x.remove());
    const t = document.createElement("div"); t.className = "toast"; t.textContent = msg; document.body.appendChild(t);
    setTimeout(() => t.remove(), 2800);
  }
  const configured = () => CFG.supabaseUrl && !CFG.supabaseUrl.includes("YOUR-PROJECT") && CFG.supabaseKey && !CFG.supabaseKey.startsWith("YOUR-");

  window.Mezza = { CFG, $, esc, ugx, show, friendly, call, rpc, select, signIn, signOut, rememberLogin, requestReset, setNewPassword, hasSession: () => !!session,
                   localDate, fmtTime, addDays, localToIso, telHref, price, toast, configured };
})();
