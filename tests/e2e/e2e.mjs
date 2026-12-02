// End-to-end: diner → applicant → admin → new owner sets up → diner books there → host seats.
// Run via tests/e2e/run.sh.
import { createRequire } from "node:module";
import assert from "node:assert/strict";
import { mkdir } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const { chromium, devices } = createRequire(import.meta.url)("playwright");
const BASE = process.env.BASE;
const shots = path.join(path.dirname(fileURLToPath(import.meta.url)), "screenshots");
await mkdir(shots, { recursive: true });
const step = (s) => console.log("  ✓ " + s);
const errors = [];
const browser = await chromium.launch();

async function context(device) {
  const ctx = await browser.newContext(device);
  await ctx.route(/fonts\.(googleapis|gstatic)\.com/, (r) => r.abort());
  return ctx;
}
async function page(ctx) {
  const p = await ctx.newPage();
  p.on("pageerror", (e) => errors.push(e.message));
  return p;
}
async function bookFirstFreeSlot(p, { party, name, tel }) {
  await p.locator("#partyChips .chip", { hasText: new RegExp(`^${party}$`) }).click();
  await p.locator("#dateChips .chip").nth(2).click();
  const slot = p.locator("#timeGrid .chip:not([disabled])").first();
  await slot.waitFor();
  const time = (await slot.textContent()).trim();
  await slot.click();
  await p.fill("#name", name);
  await p.fill("#phone", tel);
  await p.click("#bookBtn");
  await p.locator("#doneCard").waitFor();
  return { time, code: (await p.textContent("#doneCode")).trim() };
}
async function signIn(p, url, email) {
  await p.goto(url, { waitUntil: "domcontentloaded" });
  await p.fill("#email", email);
  await p.fill("#password", "test-password");
  await p.click("#loginBtn");
  await p.locator("#appView").waitFor();
}

try {
  // ------------------------------------------------------------ 1. diner finds Tera
  const phone = await context(devices["Pixel 5"]);
  const d = await page(phone);
  await d.goto(BASE + "/", { waitUntil: "domcontentloaded" });
  await d.locator(".rcard", { hasText: "Tera Crispy Chicken" }).waitFor();
  const man = await d.evaluate(async () => (await fetch(document.querySelector('link[rel=manifest]').href)).json());
  assert.equal(man.short_name, "Mezza");
  for (const ic of man.icons) assert.equal((await d.request.get(new URL(ic.src, BASE).href)).status(), 200, ic.src);
  await d.fill("#q", "sushi");
  await d.click("#searchForm button");
  await d.locator("#empty", { hasText: "No restaurants match" }).waitFor();
  await d.fill("#q", "chicken");
  await d.click("#searchForm button");
  await d.locator(".rcard", { hasText: "Tera" }).click();
  await d.waitForURL(/book\/\?r=tera-crispy-chicken/);
  await d.locator("#rName", { hasText: "Tera Crispy Chicken" }).waitFor();
  const tera = await bookFirstFreeSlot(d, { party: 2, name: "Aisha Namuli", tel: "0772 123 456" });
  assert.match(await d.textContent("#doneSummary"), /Tera Crispy Chicken/);
  step(`diner searches, opens Tera, books at ${tera.time} (code ${tera.code})`);

  // ------------------------------------------------------------ 2. restaurant applies
  const j = await page(phone);
  await j.goto(BASE + "/join/", { waitUntil: "domcontentloaded" });
  await j.fill("#rName", "Cafe Javas Kololo");
  await j.fill("#area", "Kololo");
  await j.fill("#cName", "Grace Atim");
  await j.fill("#phone", "0772 444 555");
  await j.fill("#email", "owner@javas.test");
  await j.fill("#msg", "About 20 tables, open 7am to 11pm");
  await j.click("#send");
  await j.locator("#done").waitFor();
  step("restaurant submits 'List your restaurant' form");

  // ------------------------------------------------------------ 3. admin creates it
  const laptop = await context({ viewport: { width: 1200, height: 900 } });
  const a = await page(laptop);
  await signIn(a, BASE + "/admin/", "owner@tera.test").catch(() => {});
  await a.locator("#loginError", { hasText: "isn't a Mezza admin" }).waitFor();
  await signIn(a, BASE + "/admin/", "admin@mezza.test");
  const app = a.locator("#apps .item", { hasText: "Cafe Javas Kololo" });
  await app.waitFor();
  await app.locator("button[data-fill]").click();
  assert.equal(await a.inputValue("#cSlug"), "cafe-javas-kololo");
  await a.fill("#cSlug", "cafe-javas");
  await a.click("#createForm button");
  await a.locator("#restaurants .item", { hasText: "Cafe Javas Kololo" }).waitFor();
  await app.locator("select").selectOption("approved");
  await a.locator("#apps .badge", { hasText: "approved" }).waitFor();
  await a.screenshot({ path: path.join(shots, "3-admin.png"), fullPage: true });
  step("admin sees application, creates 'cafe-javas' with Grace as owner");

  // Hidden until set up
  const d2 = await page(phone);
  await d2.goto(BASE + "/book/?r=cafe-javas", { waitUntil: "domcontentloaded" });
  await d2.locator("#bookForm .error", { hasText: "isn't taking online bookings" }).waitFor();
  step("new restaurant stays hidden from diners until published");

  // ------------------------------------------------------------ 4. owner sets up
  const tablet = await context(devices["iPad (gen 7) landscape"]);
  const o = await page(tablet);
  await signIn(o, BASE + "/host/", "owner@javas.test");
  assert.equal((await o.textContent("#rOnly")).trim(), "Cafe Javas Kololo");
  await o.click("#tabSettings");
  await o.waitForFunction(() => document.getElementById("pageLink").value !== "");
  assert.match(await o.inputValue("#pageLink"), /book\/\?r=cafe-javas$/);
  await o.fill("#dCuisine", "Cafe, Continental");
  await o.fill("#dDesc", "Coffee, brunch and burgers with a view of Kololo.");
  await o.fill("#dAddress", "Acacia Mall, Kololo");
  await o.selectOption("#dPrice", "2");
  await o.fill("#dPhone", "0772 444 555");
  await o.click("#detailsForm button");
  await o.locator(".toast", { hasText: "Details saved" }).waitFor();
  // Tables
  for (const [label, min, max] of [["A1", 1, 2], ["A2", 2, 4], ["B1", 4, 8]]) {
    await o.click("#addTable");
    const row = o.locator("#tablesBody tr").last();
    const inputs = row.locator("input");
    await inputs.nth(0).fill(label); await inputs.nth(1).fill(String(min)); await inputs.nth(2).fill(String(max));
    await row.locator("button[data-save]").click();
    await o.locator(".toast", { hasText: `Table ${label} saved` }).waitFor();
  }
  assert.equal(await o.locator("#tablesBody tr").count(), 3);
  // Hours: close Sundays, open earlier on weekdays
  const sun = o.locator('#hoursBody tr[data-d="0"] input');
  await sun.nth(0).uncheck();
  const mon = o.locator('#hoursBody tr[data-d="1"] input');
  await mon.nth(1).fill("07:00"); await mon.nth(2).fill("21:00");
  await o.click("#hoursForm button");
  await o.locator(".toast", { hasText: "Hours saved" }).waitFor();
  assert.equal(await o.locator('#hoursBody tr[data-d="0"] input').first().isChecked(), false);
  // Bad hours are caught
  await mon.nth(1).fill("22:00");
  await o.click("#hoursForm button");
  await o.locator("#hoursError", { hasText: "last seating must be after" }).waitFor();
  await mon.nth(1).fill("07:00");
  // Closed day + team
  await o.fill("#cDate", "2030-12-25");
  await o.fill("#cReason", "Christmas");
  await o.click("#closureForm button");
  await o.locator("#closuresList", { hasText: "Christmas" }).waitFor();
  await o.fill("#mEmail", "nobody@javas.test");
  await o.click("#memberForm button");
  await o.locator(".toast", { hasText: "No login exists" }).waitFor();
  await o.fill("#mEmail", "host@javas.test");
  await o.click("#memberForm button");
  await o.locator("#teamList", { hasText: "host@javas.test" }).waitFor();
  // Publish
  await o.check("#dPublished");
  await o.click("#detailsForm button");
  await o.locator("#pubBadge", { hasText: "Live on Mezza" }).waitFor();
  await o.screenshot({ path: path.join(shots, "4-settings.png"), fullPage: true });
  step("owner fills details, adds 3 tables, sets hours, closed day, host, publishes");

  // ------------------------------------------------------------ 5. diner books there
  await d.goto(BASE + "/", { waitUntil: "domcontentloaded" });
  await d.locator(".rcard", { hasText: "Cafe Javas" }).waitFor();
  assert.equal(await d.locator(".rcard").count(), 2);
  await d.locator("#areaChips .chip", { hasText: "Kololo" }).click();
  assert.equal(await d.locator(".rcard").count(), 1);
  await d.screenshot({ path: path.join(shots, "1-directory.png"), fullPage: true });
  await d.locator(".rcard", { hasText: "Cafe Javas" }).click();
  await d.locator("#rMeta", { hasText: "Cafe, Continental" }).waitFor();
  assert.equal(await d.locator("#partyChips .chip").count(), 12);
  const cj = await bookFirstFreeSlot(d, { party: 4, name: "Brian K", tel: "0701 222 333" });
  await d.screenshot({ path: path.join(shots, "2-booked.png"), fullPage: true });
  step(`directory shows both, area filter works, diner books Cafe Javas at ${cj.time}`);

  // Manage link without ?r=
  await d.goto(`${BASE}/book/?code=${cj.code}`, { waitUntil: "domcontentloaded" });
  await d.locator("#foundSummary", { hasText: "Cafe Javas Kololo" }).waitFor();
  step("SMS-style manage link works without the restaurant in the URL");

  // ------------------------------------------------------------ 6. host seats it
  const h = await page(tablet);
  await o.click("#logout");
  await signIn(h, BASE + "/host/", "host@javas.test");
  assert.equal(await h.isHidden("#tabSettings"), true, "hosts don't get Settings");
  await h.click("#nextDay"); await h.click("#nextDay");
  const row = h.locator(".bk", { hasText: "Brian K" });
  await row.waitFor();
  assert.equal(await h.locator(".bk", { hasText: "Aisha" }).count(), 0, "Tera's booking not visible to Cafe Javas host");
  await h.screenshot({ path: path.join(shots, "5a-host-whatsapp.png") });
  const wa = row.locator("a.wa");
  assert.equal((await wa.textContent()).trim(), "WhatsApp confirm");
  const waHref = await wa.getAttribute("href");
  assert.match(waHref, /^https:\/\/wa\.me\/256701222333\?text=/);
  const waText = decodeURIComponent(waHref.split("text=")[1]);
  assert.match(waText, /^Hi Brian, your table for 4 people at Cafe Javas Kololo is confirmed for .+ Booking code [A-Z2-9]{6}\. To view or cancel: http.+\/book\/\?code=/);
  await row.locator("button", { hasText: "Seat" }).click();
  await h.locator(".bk.seated", { hasText: "Brian K" }).waitFor();
  await h.screenshot({ path: path.join(shots, "5-host.png"), fullPage: true });
  step("Cafe Javas host sees only their booking, WhatsApp confirm link is correct, seats it (no Settings tab)");

  // Admin stats panel
  await a.goto(BASE + "/admin/", { waitUntil: "domcontentloaded" });
  await a.locator("#statsBody tr", { hasText: "Cafe Javas Kololo" }).waitFor();
  const cjRow = (await a.locator("#statsBody tr", { hasText: "Cafe Javas Kololo" }).innerText()).split(/\s+/);
  assert.ok(await a.locator("#statsBody tr", { hasText: "Tera Crispy Chicken" }).count() === 1);
  assert.match(await a.textContent("#kpis"), /Bookings/);
  assert.ok(await a.locator("#bars div").count() === 30, "30 day bars");
  await a.screenshot({ path: path.join(shots, "6-admin-stats.png"), fullPage: true });
  step(`admin stats panel shows bookings per restaurant (${cjRow.join(" ")})`);

  // Owner sees their own results in Settings
  const o2 = await page(await context(devices["iPad (gen 7) landscape"]));
  await signIn(o2, BASE + "/host/", "owner@javas.test");
  await o2.click("#tabSettings");
  await o2.locator("#ownStats .stat").first().waitFor();
  const own = await o2.textContent("#ownStats");
  assert.match(own, /^1Bookings4Guests1Booked online0%No-shows$/, own);
  assert.match(await o2.textContent("#ownNote"), /1 table booked online/);
  step("owner sees their own results in Settings: " + own);

  // Admin can switch between restaurants on the host screen
  await a.goto(BASE + "/host/", { waitUntil: "domcontentloaded" });
  await a.locator("#rPick").waitFor();
  assert.equal(await a.locator("#rPick option").count(), 2);
  step("admin can switch between all restaurants on the staff screen");

  // Forgot password → reset link → new password → sign in
  const fp = await page(await context(devices["Pixel 5"]));
  await fp.goto(BASE + "/host/", { waitUntil: "domcontentloaded" });
  await fp.click("#forgotLink");
  await fp.locator("#loginError", { hasText: "Type your email" }).waitFor();
  await fp.fill("#email", "host@javas.test");
  await fp.click("#forgotLink");
  await fp.locator("#forgotDone", { hasText: "reset link is on its way" }).waitFor();
  const rec = await (await fp.request.get(BASE + "/__test/last_recovery")).json();
  assert.equal(new URL(rec.redirect).pathname, "/reset/");
  await fp.goto(`${BASE}/reset/#access_token=${rec.id}&type=recovery`, { waitUntil: "domcontentloaded" });
  await fp.fill("#pw1", "short"); await fp.fill("#pw2", "short"); await fp.click("#save");
  await fp.locator("#err", { hasText: "at least 8" }).waitFor();
  await fp.fill("#pw1", "brand-new-pass"); await fp.fill("#pw2", "brand-new-pass-x"); await fp.click("#save");
  await fp.locator("#err", { hasText: "don't match" }).waitFor();
  await fp.fill("#pw2", "brand-new-pass"); await fp.click("#save");
  await fp.locator("#done").waitFor();
  await fp.goto(`${BASE}/reset/`, { waitUntil: "domcontentloaded" });
  await fp.locator("#bad").waitFor();
  await fp.goto(BASE + "/host/", { waitUntil: "domcontentloaded" });
  await fp.fill("#email", "host@javas.test"); await fp.fill("#password", "brand-new-pass"); await fp.click("#loginBtn");
  await fp.locator("#appView").waitFor();
  step("forgot password: reset link → new password → signs in with it");

  assert.deepEqual(errors, [], "no uncaught page errors");
  console.log("E2E TESTS PASSED — screenshots in " + shots);
} finally {
  await browser.close();
}
