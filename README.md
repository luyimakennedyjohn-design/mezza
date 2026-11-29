# Mezza

Table bookings for restaurants in Uganda. Diners find a restaurant and book in seconds, with no account needed. Restaurants run their night from any phone or tablet. Mobile Money deposits for big groups cut down no-shows.

| Page | Who | What |
|---|---|---|
| `/` | Diners | Directory: search by name, cuisine or area |
| `/book/?r=<slug>` | Diners | Book a table at one restaurant; `?code=` opens "My booking" |
| `/join/` | Restaurants | "List your restaurant" application form |
| `/host/` | Restaurant staff | Bookings for the day (seat, no-show, walk-ins, phone bookings, deposits); **Settings** for owners/managers (details, booking rules, tables, hours, closed days, team) |
| `/admin/` | Mezza team | Applications, create restaurants, publish/feature them, jump into any restaurant |

The pages are plain static files (HTML, CSS and a little JavaScript), so any static host works: GitHub Pages, Netlify or Cloudflare Pages. The backend is **Supabase**: Postgres, auth and the REST API.

## How it's built

- **The database enforces the rules** (`supabase/migrations/`):
  - An exclusion constraint makes double-booking impossible, even under simultaneous requests.
  - Each booking takes the best-fit table.
  - Deposit holds expire on their own.
  - Row-level security keeps each restaurant's data separate.
  - Browsers only read through RLS; every change goes through a checked database function.
- **Roles:**
  - *Hosts* run bookings.
  - *Managers* also change settings.
  - *Owners* also add owners.
  - *Platform admins* (rows in `platform_admins`) can do everything, for every restaurant.
- **SMS** (optional): Supabase Edge Functions send texts through **Twilio** or **Africa's Talking**, whichever has secrets set (`supabase/functions/_shared/sms.ts` lists them). The `supabase/dashboard/` folder holds single-file copies for pasting into the dashboard editor (`npm run build:functions`).

## Setup

1. **Supabase.** In the SQL editor, run the files in `supabase/migrations/` in order. Then optionally run `supabase/seed.sql`, which holds the example restaurant. Both migrations are safe to re-run.
2. **Make yourself admin.** Go to Authentication → Add user, then run:
   ```sql
   insert into platform_admins (user_id) select id from auth.users where email = 'you@example.com';
   ```
   Also turn off public sign-ups (Authentication → Sign In / Providers → "Allow new users to sign up").
3. **Point the pages at your project.** Put your project URL and **publishable** key in `assets/config.js`. The publishable key is public by design.
4. **Host the files.** On GitHub, go to Settings → Pages → Deploy from branch `main` / root. Add a custom domain later.

### Onboarding a restaurant
1. The restaurant applies at `/join/`. The application shows up in `/admin/`.
2. Create the owner's login in Supabase (Authentication → Add user, with "Auto confirm" ticked).
3. In `/admin/`, tap **Use for "Add a restaurant"**, check the web address, and create it. It starts hidden.
4. The owner signs in at `/host/` and opens **Settings** to fill in details, tables and hours, then ticks **Show on Mezza**.

## Tests

```bash
npm install
npm run test:db    # booking rules, deposits, permissions, platform features, a 25-request race, re-runnable migration
npm run test:sms   # SMS wording
npm run test:e2e   # Playwright: diner → applicant → admin → owner setup → diner books → host seats
```
The tests need Postgres 15+ locally. `tests/e2e/server.mjs` is a test-only stand-in for Supabase's REST and auth APIs.

## Roadmap
- Automatic MoMo deposits through Flutterwave or Pesapal webhooks
- WhatsApp confirmations
- Combining tables for large groups
- Inviting staff by email from Settings, without the Supabase dashboard
- Pretty URLs (`/r/cafe-javas`), restaurant photos uploaded to Supabase Storage
- Billing for restaurants
