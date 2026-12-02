// TEST FIXTURE ONLY. A tiny stand-in for the slice of Supabase (PostgREST + Auth)
// that the Mezza pages use, so they can be driven against the real schema.
// It applies the same role + JWT-subject switching Supabase does, so row-level
// security and grants are exercised for real. Never deploy this.
import http from "node:http";
import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import pg from "pg";

const port = Number(process.argv[2] || 54321);
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const pool = new pg.Pool({ max: 5 });
const KEY = "sb_publishable_test";      // publishable-style key: sent in `apikey` only
const PASSWORD = "test-password";
const changed = new Map();   // user id -> new password set via the reset page
export const recoveries = [];

const SETOF = new Set(["get_availability", "list_restaurants", "my_restaurants", "staff_set_shifts", "staff_list_members"]);
const TYPES = { ".html": "text/html; charset=utf-8", ".js": "text/javascript", ".css": "text/css", ".png": "image/png", ".jpg": "image/jpeg" };

// Read endpoints the pages call. Selects return every column (pages pick what they need);
// reservations embed their table label like PostgREST's `dining_tables(label)`.
const RESOURCES = {
  restaurants: { sql: "select * from restaurants t", cols: ["id", "slug", "name"] },
  dining_tables: { sql: "select * from dining_tables t", cols: ["restaurant_id", "is_active", "max_seats", "label"] },
  shifts: { sql: "select * from shifts t", cols: ["restaurant_id", "day_of_week", "first_seating"] },
  closures: { sql: "select * from closures t", cols: ["restaurant_id", "closed_on"] },
  restaurant_applications: { sql: "select * from restaurant_applications t", cols: ["created_at", "status"] },
  reservations: {
    sql: `select t.*, (select json_build_object('label', d.label) from dining_tables d where d.id = t.table_id) as dining_tables
            from reservations t`,
    cols: ["restaurant_id", "starts_at", "created_at", "status"],
  },
};
const OPS = { eq: "=", gte: ">=", lt: "<", gt: ">", lte: "<=" };

async function asRole(token, fn) {
  const client = await pool.connect();
  try {
    await client.query("begin");
    const anon = !token;
    await client.query(`set local role ${anon ? "anon" : "authenticated"}`);
    await client.query("select set_config('request.jwt.claim.sub', $1, true)", [anon ? "" : token]);
    const out = await fn(client);
    await client.query("commit");
    return out;
  } catch (e) {
    await client.query("rollback").catch(() => {});
    throw e;
  } finally {
    client.release();
  }
}

function send(res, status, body) {
  res.writeHead(status, { "Content-Type": "application/json" });
  res.end(body === undefined ? "" : JSON.stringify(body));
}

async function readJson(req) {
  let s = "";
  for await (const c of req) s += c;
  return s ? JSON.parse(s) : {};
}

async function handle(req, res) {
  const url = new URL(req.url, "http://x");
  if (url.pathname.startsWith("/rest/") || url.pathname.startsWith("/auth/")) {
    if (req.headers.apikey !== KEY) return send(res, 401, { message: "Invalid API key" });
    if (req.headers.authorization === `Bearer ${KEY}`) return send(res, 401, { message: "publishable key sent as JWT" });
  }
  const token = (req.headers.authorization || "").replace(/^Bearer /, "");

  if (url.pathname === "/assets/config.js") {
    res.writeHead(200, { "Content-Type": "text/javascript" });
    return res.end(`window.MEZZA_CONFIG={supabaseUrl:"http://127.0.0.1:${port}",supabaseKey:"${KEY}"};`);
  }

  // ---- Auth ----
  if (url.pathname === "/auth/v1/token" && req.method === "POST") {
    const body = await readJson(req);
    let id;
    if (url.searchParams.get("grant_type") === "password") {
      const { rows } = await pool.query("select id from auth.users where email = $1", [body.email]);
      if (!rows.length || body.password !== (changed.get(rows[0].id) || PASSWORD)) return send(res, 400, { error_description: "Invalid login credentials" });
      id = rows[0].id;
    } else {
      id = body.refresh_token;
    }
    return send(res, 200, { access_token: id, refresh_token: id, expires_in: 3600, token_type: "bearer" });
  }
  if (url.pathname === "/auth/v1/logout") return send(res, 204);
  if (url.pathname === "/auth/v1/recover" && req.method === "POST") {
    const body = await readJson(req);
    const { rows } = await pool.query("select id from auth.users where email = $1", [body.email]);
    if (rows.length) recoveries.push({ id: rows[0].id, redirect: url.searchParams.get("redirect_to") });
    return send(res, 200, {});
  }
  if (url.pathname === "/__test/last_recovery") return send(res, 200, recoveries[recoveries.length - 1] || null);
  if (url.pathname === "/auth/v1/user" && req.method === "PUT") {
    const body = await readJson(req);
    const { rows } = await pool.query("select id from auth.users where id::text = $1", [token]);
    if (!rows.length) return send(res, 401, { msg: "invalid JWT" });
    changed.set(rows[0].id, body.password);
    return send(res, 200, { id: rows[0].id });
  }

  // ---- RPC ----
  const rpc = url.pathname.match(/^\/rest\/v1\/rpc\/(\w+)$/);
  if (rpc && req.method === "POST") {
    const fn = rpc[1];
    const args = await readJson(req);
    const names = Object.keys(args);
    const call = `public.${fn}(${names.map((n, i) => `${n} => $${i + 1}`).join(", ")})`;
    const sql = SETOF.has(fn) ? `select coalesce(json_agg(t), '[]'::json) as r from ${call} t` : `select to_json(${call}) as r`;
    const values = names.map((n) => (args[n] !== null && typeof args[n] === "object" ? JSON.stringify(args[n]) : args[n]));
    try {
      const out = await asRole(token, (c) => c.query(sql, values));
      return send(res, 200, out.rows[0].r);
    } catch (e) {
      return send(res, e.code === "42501" ? 403 : 400, { message: e.message, code: e.code });
    }
  }

  // ---- Table reads ----
  const tbl = url.pathname.match(/^\/rest\/v1\/(\w+)$/);
  if (tbl && req.method === "GET" && RESOURCES[tbl[1]]) {
    const r = RESOURCES[tbl[1]];
    const where = [], params = [];
    let order = "", page = "";
    for (const [k, v] of url.searchParams) {
      if (k === "select") continue;
      if (k === "limit" || k === "offset") { page += ` ${k} ${parseInt(v, 10) || 0}`; continue; }
      if (k === "order") {
        order = " order by " + v.split(",").map((part) => {
          const [c, dir] = part.split(".");
          if (!r.cols.includes(c)) throw new Error("bad order " + c);
          return `t.${c}${dir === "desc" ? " desc" : ""}`;
        }).join(", ");
        continue;
      }
      const [op, ...rest] = v.split(".");
      if (!r.cols.includes(k) || !OPS[op]) return send(res, 400, { message: `unsupported filter ${k}=${v}` });
      params.push(rest.join("."));
      where.push(`t.${k} ${OPS[op]} $${params.length}`);
    }
    const sql = `select coalesce(json_agg(q), '[]'::json) as r from (${r.sql}${where.length ? " where " + where.join(" and ") : ""}${order}${page}) q`;
    try {
      const out = await asRole(token, (c) => c.query(sql, params));
      return send(res, 200, out.rows[0].r);
    } catch (e) {
      return send(res, e.code === "42501" ? 403 : 400, { message: e.message, code: e.code });
    }
  }

  // ---- Static site ----
  let file = path.normalize(path.join(root, decodeURIComponent(url.pathname)));
  if (!file.startsWith(root)) return send(res, 403, {});
  if (url.pathname.endsWith("/")) file = path.join(file, "index.html");
  try {
    const data = await readFile(file);
    res.writeHead(200, { "Content-Type": TYPES[path.extname(file)] || "application/octet-stream" });
    res.end(data);
  } catch {
    send(res, 404, { message: "not found" });
  }
}

http.createServer((req, res) => handle(req, res).catch((e) => send(res, 500, { message: e.message }))).listen(port, "127.0.0.1");
console.log(`test server on http://127.0.0.1:${port}`);
