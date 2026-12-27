// Telegram delivers each message of the group here (see 20260101000011_telegram_recording.sql for how it is switched
// on). The secret in the header proves it is Telegram; the database checks it on every call, and is where the rules are.
import { createClient } from "@supabase/supabase-js";
import { handleUpdate, Refused, Unreachable, type Deps, type Update } from "@/lib/telegram/bot";
import { readPhoto } from "@/lib/telegram/read";

/** Reading a photo takes several seconds, and longer when it has to be tried again. */
export const maxDuration = 60;

const TYPES: Record<string, string> = { jpg: "image/jpeg", png: "image/png", webp: "image/webp", heic: "image/heic", pdf: "application/pdf" };

function deps(url: string, anonKey: string): Deps {
  const db = createClient(url, anonKey, { auth: { persistSession: false, autoRefreshToken: false } });
  // Overridable only so the end-to-end tests can stand in for Telegram.
  const base = process.env.TELEGRAM_API_BASE ?? "https://api.telegram.org";
  const telegram: Deps["telegram"] = async (token, method, body) => {
    let j;
    try {
      const r = await fetch(`${base}/bot${token}/${method}`, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body), cache: "no-store" });
      j = await r.json();
    } catch { throw new Unreachable("Telegram did not answer"); }
    // Not worth stopping for: a card that has not changed, or a button pressed too long ago.
    if (!j.ok) { console.error(`telegram ${method}: ${j.description}`); return null; }
    return j.result;
  };
  const download = async (token: string, fileId: string) => {
    const f = await telegram<{ file_path?: string }>(token, "getFile", { file_id: fileId });
    const r = f?.file_path ? await fetch(`${base}/file/bot${token}/${f.file_path}`, { cache: "no-store" }).catch(() => null) : null;
    return r?.ok ? r.arrayBuffer() : null;
  };
  return {
    telegram,
    ...(process.env.ANTHROPIC_API_KEY ? { read: async (token, file, books) => {
      const data = await download(token, file.id);
      return data && readPhoto(data, file.ext, books);
    } } satisfies Pick<Deps, "read"> : {}),
    rpc: async (name, args) => {
      const { data, error, status } = await db.rpc(name, args);
      if (!error) return data;
      if (!status || status >= 500) throw new Unreachable(`${name}: ${error.message}`);
      // P0001 is a refusal written for people; anything else is for the log.
      if (error.code !== "P0001") console.error(`${name}: ${error.code} ${error.message}`);
      throw new Refused(error.code === "P0001" ? error.message : "Something went wrong and this was not recorded. Please add it in the app.");
    },
    store: async (token, fileId, path) => {
      const failed = new Refused("The photo could not be saved, so nothing is recorded yet. Please press Save again.");
      const data = await download(token, fileId);
      if (!data) throw failed;
      const { error } = await db.storage.from("receipts").upload(path, data, { contentType: TYPES[path.split(".").pop() ?? ""] ?? "image/jpeg" });
      // Already there: an earlier Save stored the photo and stopped before the entry.
      if (error && !/exists|duplicate/i.test(error.message)) { console.error(`photo: ${error.message}`); throw failed; }
    },
  };
}

export async function POST(req: Request) {
  const key = req.headers.get("x-telegram-bot-api-secret-token") ?? "";
  if (!/^[0-9a-f]{64}$/.test(key)) return Response.json({ ok: false }, { status: 401 });
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL, anon = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY;
  if (!url || !anon) return Response.json({ ok: false }, { status: 500 });
  try {
    await handleUpdate((await req.json()) as Update, key, deps(url, anon));
  } catch (e) {
    console.error("telegram webhook:", e instanceof Error ? e.message : e);
    // Telegram sends it again later, which is only useful if something was unreachable.
    if (e instanceof Unreachable) return Response.json({ ok: false }, { status: 503 });
  }
  return Response.json({ ok: true });
}
