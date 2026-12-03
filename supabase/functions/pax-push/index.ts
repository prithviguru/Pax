// Pax notifications, sent from Supabase straight to the phones (Web Push), no Claude involved.
//
// Deploy: Supabase dashboard > Edge Functions > Deploy a new function > Via editor, name it
// "pax-push", paste this file, deploy, then in the function's Details turn OFF "Enforce JWT
// verification" (the Sunday timer has no user to sign in as; this file checks callers itself).
//
// Jobs (POST JSON {job: ...}):
//   key     a signed-in phone asks for the public key it needs to turn notifications on
//   test    a signed-in phone asks for a test notification for {person}
//   sunday  the timer in supabase/push.sql (header x-pax-cron): anyone who hasn't finished
//           picking next week's dinners gets a reminder. Only acts during 5pm New York time
//           unless {force: true}.
import webpush from "npm:web-push@3.6.7";
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2.49.4";

const APP = "https://prithviguru.github.io/Pax/";
const DAY: Record<string, string> = { mon: "Monday", tue: "Tuesday", wed: "Wednesday", thu: "Thursday", fri: "Friday", sat: "Saturday", sun: "Sunday" };
const SLOTS = Object.keys(DAY);
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-pax-cron",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

type Push = { title: string; body: string; url?: string; tag?: string };
type Sub = { endpoint: string; household_id: string; person: string; subscription: webpush.PushSubscription };

export function makeHandler(db: SupabaseClient, push: typeof webpush, now = () => new Date()) {
  async function secret(key: string) {
    const { data, error } = await db.from("pax_secrets").select("value").eq("key", key).maybeSingle();
    if (error) throw error;
    return data?.value ?? null;
  }
  // The function's signing keys, made the first time it runs and kept in pax_secrets.
  async function vapid() {
    let v = await secret("vapid");
    if (!v) {
      const k = push.generateVAPIDKeys();
      await db.from("pax_secrets").upsert({ key: "vapid", value: { publicKey: k.publicKey, privateKey: k.privateKey } }, { onConflict: "key", ignoreDuplicates: true });
      v = await secret("vapid"); // another run may have made them first
    }
    push.setVapidDetails(APP, v.publicKey, v.privateKey);
    return v as { publicKey: string; privateKey: string };
  }
  async function send(subs: Sub[], msg: Push) {
    await vapid();
    let sent = 0;
    for (const s of subs) {
      try {
        await push.sendNotification(s.subscription, JSON.stringify(msg), { TTL: 6 * 3600, urgency: "high" });
        sent++;
        await db.from("push_subscriptions").update({ last_sent_at: now().toISOString() }).eq("endpoint", s.endpoint);
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode;
        // 404/410: the phone turned notifications off or the address expired. Forget it.
        if (code === 404 || code === 410) await db.from("push_subscriptions").delete().eq("endpoint", s.endpoint);
        else console.error("push failed", code, (e as Error).message);
      }
    }
    return sent;
  }
  // Who's calling, from the phone's own sign-in, and which household it's in.
  async function caller(req: Request) {
    const token = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
    if (!token) return null;
    const { data, error } = await db.auth.getUser(token);
    if (error || !data.user) return null;
    const { data: m } = await db.from("household_members").select("household_id").eq("user_id", data.user.id).maybeSingle();
    return m ? { user: data.user.id, household: m.household_id as string } : null;
  }
  // New York's date and hour, whatever the server's time zone.
  function newYork() {
    const parts = Object.fromEntries(new Intl.DateTimeFormat("en-US", { timeZone: "America/New_York", year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", hourCycle: "h23", weekday: "short" })
      .formatToParts(now()).map(p => [p.type, p.value]));
    return { date: `${parts.year}-${parts.month}-${parts.day}`, hour: Number(parts.hour), weekday: parts.weekday };
  }
  const addDays = (iso: string, n: number) => { const d = new Date(iso + "T12:00:00Z"); d.setUTCDate(d.getUTCDate() + n); return d.toISOString().slice(0, 10); };
  const listDays = (slots: string[]) => {
    const names = slots.map(s => DAY[s] || s);
    const joined = names.length > 1 ? names.slice(0, -1).join(", ") + " and " + names[names.length - 1] : names[0];
    return `${joined}'s dinner${names.length > 1 ? "s" : ""}`;
  };

  // Sunday: for every household, nudge each cook who hasn't finished next week's picks.
  async function sunday(force: boolean) {
    const ny = newYork();
    if (!force && !(ny.weekday === "Sun" && ny.hour === 17)) return { skipped: `not 5pm Sunday in New York (${ny.weekday} ${ny.hour}:00)` };
    // The coming Monday: tomorrow on a Sunday (forced runs on other days look at next week too).
    const monday = addDays(ny.date, 7 - SLOTS.indexOf(ny.weekday.slice(0, 3).toLowerCase()));
    const { data: decks, error } = await db.from("docs").select("household_id,data").eq("path", `decks/${monday}`);
    if (error) throw error;
    const report: Record<string, unknown>[] = [];
    for (const d of decks || []) {
      const people = (d.data?.people || {}) as Record<string, { nights?: string[]; cards?: unknown[] }>;
      for (const [person, p] of Object.entries(people)) {
        const nights = (p.nights || []).filter(n => SLOTS.includes(n));
        if (!nights.length || !(p.cards || []).length) continue;
        const { data: pk } = await db.from("docs").select("data").eq("household_id", d.household_id).eq("path", `decks/${monday}/picks/${person}`).maybeSingle();
        if (pk?.data?.done) continue;
        const { data: subs } = await db.from("push_subscriptions").select("endpoint,household_id,person,subscription").eq("household_id", d.household_id).eq("person", person);
        const sent = await send((subs || []) as Sub[], {
          title: "Pick next week's dinners",
          body: `${listDays(nights)} by 9pm tonight. Anything still open then gets Pax's top picks.`,
          url: APP, tag: `picks-${monday}`,
        });
        report.push({ household: d.household_id, person, nights, sent });
      }
    }
    return { monday, reminded: report };
  }

  return async function handle(req: Request): Promise<Response> {
    if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
    if (req.method !== "POST") return json({ error: "POST only" }, 405);
    let body: Record<string, unknown> = {};
    try { body = await req.json(); } catch (_) { /* empty body */ }
    try {
      if (body.job === "sunday") {
        const cron = await secret("cron");
        if (!cron || req.headers.get("x-pax-cron") !== cron) return json({ error: "not the timer" }, 401);
        return json(await sunday(body.force === true));
      }
      const who = await caller(req);
      if (!who) return json({ error: "Sign in to Pax first." }, 401);
      if (body.job === "key") return json({ publicKey: (await vapid()).publicKey });
      if (body.job === "test") {
        const person = String(body.person || "").toLowerCase();
        const { data: subs } = await db.from("push_subscriptions").select("endpoint,household_id,person,subscription").eq("household_id", who.household).eq("person", person);
        const sent = await send((subs || []) as Sub[], { title: "Pax notifications are on", body: "You'll get a nudge on Sundays if next week's dinners aren't picked yet.", url: APP, tag: "test" });
        return json({ sent });
      }
      return json({ error: "unknown job" }, 400);
    } catch (e) {
      console.error(e);
      return json({ error: (e as Error).message || String(e) }, 500);
    }
  };
}

if (import.meta.main) {
  // Supabase provides these. Newer projects may only have the new-style secret keys.
  const url = Deno.env.get("SUPABASE_URL")!;
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || Object.values(JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}"))[0] as string;
  const db = createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
  Deno.serve(makeHandler(db, webpush));
}
