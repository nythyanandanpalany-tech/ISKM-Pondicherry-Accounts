// The conversation in the group. For each payment someone posts, the bot answers with one card, asks for whatever is
// missing with buttons, and makes the entry when Save is pressed. All state is in telegram_drafts, so nothing is lost
// between messages. The network (Telegram, the database, photo storage) comes in through `Deps`, which is what the
// tests replace.
import { MODES } from "../types";
import { guessHead, parseCorrection, parseMessage, type Books, type Fields } from "./parse";
import type { Reading } from "./read";

/** The database refused, with a sentence fit to show. */
export class Refused extends Error {}
/** Nothing answered: worth Telegram delivering the message again. */
export class Unreachable extends Error {}

export type Deps = {
  rpc: <T>(name: string, args: Record<string, unknown>) => Promise<T>;
  telegram: <T>(token: string, method: string, body: Record<string, unknown>) => Promise<T | null>;
  /** Copy a file from Telegram into the photo store. */
  store: (token: string, fileId: string, path: string) => Promise<void>;
  /** Read a bill or payment from its photo; null when it could not be read. Absent when no reading service is set up. */
  read?: (token: string, file: File, books: Books) => Promise<Reading | null>;
};

type User = { id: number; is_bot?: boolean; first_name?: string; last_name?: string; username?: string };
type Message = {
  message_id: number; from?: User; chat: { id: number; type: string }; text?: string; caption?: string; media_group_id?: string;
  photo?: { file_id: string; width: number; height: number; file_size?: number }[];
  document?: { file_id: string; mime_type?: string; file_size?: number };
  reply_to_message?: { message_id: number; from?: User }; migrate_to_chat_id?: number;
};
export type Update = { update_id: number; message?: Message; callback_query?: { id: string; from: User; data?: string; message?: Message } };

type File = { id: string; ext: string };
export type Draft = Required<{ [K in keyof Fields]: Fields[K] | null }> & {
  id: number; status: "open" | "saved" | "cancelled"; media_group: string | null; bot_message_id: number | null; message_id: number;
  bill_file: File | null; proof_file: File | null; bill_path: string | null; proof_path: string | null;
  head: string | null; bank: string | null; poster: string | null; same_as: string | null; voucher?: string | null;
};
type Session = Books & { token: string; user: string | null; told: boolean; currency: string; last: Draft | null };
type Menu = "head" | "mode" | "bank" | "date" | null;
type Button = { text: string; callback_data: string };

/** The photo store refuses anything larger. */
const MAX_FILE = 3 * 1024 * 1024;
const FILE_TYPES: Record<string, string> = { "image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "image/heic": "heic", "application/pdf": "pdf" };

const dmy = (d: string) => d.split("-").reverse().join("/");
const daysBefore = (d: string, n: number) => new Date(Date.parse(`${d}T00:00:00Z`) - n * 86400e3).toISOString().slice(0, 10);
const rows = (b: Button[], per = 2) => b.reduce<Button[][]>((a, x, i) => { if (i % per) a[a.length - 1].push(x); else a.push([x]); return a; }, []);

/** What still has to be answered, in the order the bot asks. How it was paid comes before the head: donations are split by it. */
function missing(d: Draft, s: Session): "amount" | Exclude<Menu, null | "date"> | null {
  if (!d.amount) return "amount";
  if (!d.payment_mode) return "mode";
  if (!d.category_id) return "head";
  if (d.payment_mode !== "Cash" && !d.bank_account_id && s.banks.length) return "bank";
  return null;
}

export function card(d: Draft, s: Session, menu: Menu = null): { text: string; reply_markup: { inline_keyboard: Button[][] } } {
  const money = d.amount ? `${s.currency}${Number(d.amount).toLocaleString("en-IN", { maximumFractionDigits: 2 })}` : "amount?";
  const photos = [d.bill_file && "bill", d.proof_file && "payment screenshot"].filter(Boolean).join(" and ");
  const facts = [
    `Head: ${d.head ?? "?"}`,
    `${d.type === "income" ? "Received by" : "Paid by"}: ${d.payment_mode ?? "?"}${d.bank ? ` · ${d.bank}` : ""}`,
    `Date: ${dmy(d.entry_date!)}`,
    d.person_name && `${d.type === "income" ? "From" : "Who paid"}: ${d.person_name}`,
    d.reference_no && `Ref: ${d.reference_no}`,
    d.note && `Note: ${d.note}`,
    photos && `Photo: ${photos}`,
  ].filter(Boolean).join("\n");
  const title = `${d.type === "income" ? "Income" : "Expense"} ${money}`;
  const plain = (text: string) => ({ text, reply_markup: { inline_keyboard: [] } });
  if (d.status === "saved") return plain(`✅ Saved${d.voucher ? ` as ${d.voucher}` : ""}\n${title}\n${facts}\nBy: ${d.poster ?? ""}`);
  if (d.status === "cancelled") return plain(`✖ Not recorded: ${title}`);

  const b = (text: string, action: string, arg = ""): Button => ({ text, callback_data: `${action}:${d.id}${arg && `:${arg}`}` });
  const need = missing(d, s);
  const show = menu ?? (need === "amount" ? null : need);
  const ask = show === "head" ? (d.type === "income" ? "Which income head?" : "Which head?")
    : show === "mode" ? "How was it paid?"
    : show === "bank" ? "Which bank account?"
    : show === "date" ? "Which date? For any other, reply with it, like 24/12."
    : need === "amount" ? "How much? Reply to this message with the amount." : "Correct? Press Save, or reply to this message with a change.";
  const same = d.same_as && `⚠️ This may already be recorded: ${d.same_as}`;
  const text = [title, facts, same, `\n${ask}`].filter(Boolean).join("\n");

  const cancel = b("✖ Cancel", "x");
  if (show) {
    const options = show === "head" ? s.heads.filter((h) => h.kind === d.type).map((h) => b(h.name, "h", h.id))
      : show === "mode" ? MODES.map((m) => b(m, "m", m))
      : show === "bank" ? s.banks.map((x) => b(x.name, "b", x.id))
      : ["Today", "Yesterday", "2 days ago"].map((t, i) => b(t, "d", daysBefore(s.today, i)));
    // Telegram allows 100 buttons on a message.
    return { text, reply_markup: { inline_keyboard: [...rows(options.slice(0, 90)), [b(d.type === "income" ? "It is an expense" : "It is income", "t"), ...(need && need === show ? [] : [b("‹ Back", "v")]), cancel]] } };
  }
  const change = [b("Head", "H"), b("Paid by", "M"), ...(d.payment_mode && d.payment_mode !== "Cash" && s.banks.length > 1 ? [b("Bank", "B")] : []), b("Date", "D"),
    b(d.type === "income" ? "It is an expense" : "It is income", "t"),
    ...(d.bill_file && !d.proof_file ? [b("Photo is the payment", "p")] : d.proof_file && !d.bill_file ? [b("Photo is the bill", "p")] : [])];
  return { text, reply_markup: { inline_keyboard: need ? [...rows(change, 3), [cancel]] : [[b("✅ Save", "s")], ...rows(change, 3), [cancel]] } };
}

function fileOf(m: Message): File | "too big" | null {
  if (m.photo?.length) {
    // Telegram offers several sizes; about 1280 px reads a bill well and keeps the photo store small.
    const ok = m.photo.filter((p) => Math.max(p.width, p.height) <= 1600);
    const best = (ok.length ? ok : m.photo).reduce((a, p) => (p.width * p.height > a.width * a.height ? p : a));
    return { id: best.file_id, ext: "jpg" };
  }
  const ext = FILE_TYPES[m.document?.mime_type ?? ""];
  if (!m.document || !ext) return null;
  return (m.document.file_size ?? 0) > MAX_FILE ? "too big" : { id: m.document.file_id, ext };
}
const nameOf = (u: User) => [u.first_name, u.last_name].filter(Boolean).join(" ") || u.username || "Someone";
/** Where the next photo goes: the bill first, then the payment screenshot. */
const place = (d: Draft, file: File) => (!d.bill_file ? { bill_file: file } : !d.proof_file ? { proof_file: file } : null);

/** Whether this photo is the other half of the last payment: the bill of a typed one, or the payment for a bill. */
function belongs(last: Draft, r: Reading | null, sameAlbum: boolean, album: boolean): boolean {
  if (last.status !== "open" || !last.amount) return false;
  const same = r?.fields.amount === last.amount;
  if (!last.bill_file && !last.proof_file) return !album && (!r?.fields.amount || same);
  if (!sameAlbum || !same) return false;
  return (r!.kind === "payment" ? !last.proof_file : !last.bill_file) && (!r!.fields.entry_date || r!.fields.entry_date === last.entry_date);
}

export async function handleUpdate(u: Update, key: string, deps: Deps): Promise<void> {
  if (u.callback_query) return pressed(u.callback_query, key, deps);
  if (u.message) return posted(u.message, key, deps);
}

/** The payment as written, with the gaps filled from the photo. */
function written(f: Fields, seen: Reading | null): Fields {
  const own = Object.fromEntries(Object.entries(f).filter(([, v]) => v !== undefined)) as Fields;
  if (!seen) return own;
  const { category_id, item_id, ...rest } = seen.fields;
  // Words without an amount count as an expense by default, so there the photo knows better.
  const type = own.amount || own.type ? own.type ?? "expense" : seen.fields.type;
  const head = own.category_id || type !== seen.fields.type ? {} : { category_id, item_id };
  return JSON.parse(JSON.stringify({ ...rest, ...head, ...own, type }));
}

async function posted(m: Message, key: string, { rpc, telegram, read }: Deps) {
  if (m.migrate_to_chat_id) return void (await rpc("tg_group_moved", { p_key: key, p_from: m.chat.id, p_to: m.migrate_to_chat_id }));
  const file = fileOf(m), text = (m.text ?? m.caption ?? "").trim();
  if (!m.from || m.from.is_bot || m.chat.type === "private" || (!file && !text) || text.startsWith("/")) return;
  const s = await rpc<Session | null>("tg_session", { p_key: key, p_chat: m.chat.id, p_tg_user: m.from.id, p_name: nameOf(m.from) });
  if (!s) return;
  const me = m.from.id;
  const say = (t: string) => telegram(s.token, "sendMessage", { chat_id: m.chat.id, text: t, reply_parameters: { message_id: m.message_id, allow_sending_without_reply: true } });
  const set = (id: number, p: object) => rpc<Draft>("tg_draft_set", { p_key: key, p_tg_user: me, p_id: id, p });
  const refresh = (d: Draft) => d.bot_message_id && telegram(s.token, "editMessageText", { chat_id: m.chat.id, message_id: d.bot_message_id, ...card(d, s) });

  if (!s.user) {
    // Say so once, and only to someone who seems to be reporting a payment.
    const none: Books = { heads: [], items: [], banks: [], people: [], today: s.today };
    if (s.told || !parseMessage(text, none, !!file).length) return;
    await say(`Hare Krishna 🙏 ${nameOf(m.from)}, I cannot record this yet. An owner or admin has to allow you first: in the app, Daily report → Recording from the group.`);
    return void (await rpc("tg_told", { p_key: key, p_tg_user: me }));
  }

  try {
    if (file === "too big") return void (await say("That file is over 3 MB. Please send it as a photo instead."));

    if (m.reply_to_message?.from?.is_bot) {
      const d = await rpc<Draft | null>("tg_draft_get", { p_key: key, p_tg_user: me, p_bot_message: m.reply_to_message.message_id });
      if (d) {
        if (d.status !== "open") return void (await say(d.status === "saved" ? "That one is already saved. An owner or admin can change it in the app." : "That one was cancelled. Please post it again."));
        const spot = file ? place(d, file) : {};
        if (!spot) return void (await say("That entry already has a bill and a payment screenshot."));
        return void (await refresh(await set(d.id, { ...(text ? parseCorrection(text, s, !!d.note) : {}), ...spot })));
      }
    }

    const last = s.last, album = m.media_group_id ?? null;
    const waiting = last?.status === "open" ? last : null;
    const found = parseMessage(text, s, !!file);
    let seen: Reading | null = null;
    if (file && read) {
      seen = await read(s.token, file, s);
      if (seen?.kind === "none" && !found.length) return;   // a photo of the deities, not of a bill
      if (!found.length && last && belongs(last, seen, !!album && last.media_group === album, !!album))
        return void (await refresh(await set(last.id, seen?.kind === "payment" ? { proof_file: file } : { bill_file: file })));
    } else {
      // Without reading, the other photos of an album belong to its first one: they arrive as messages of their own.
      if (last && album && last.media_group === album) {
        const spot = file && last.status === "open" && place(last, file);
        if (spot) await refresh(await set(last.id, spot));
        return;
      }
      // "Vegetables 500", then its bill; or the bill, then "Vegetables 500".
      if (file && !text && waiting?.amount && !waiting.bill_file && !album) return void (await refresh(await set(waiting.id, { bill_file: file })));
    }
    if (!file && waiting && !waiting.amount) {
      const [f, more] = found.length ? found : parseMessage(text, s, true);
      if (f && !more) return void (await refresh(await set(waiting.id, f)));
    }
    // What someone wrote counts for more than what was read from the photo.
    const drafts: Fields[] = found.length ? (seen ? [written(found[0], seen)] : found)
      : file ? [written({ ...parseCorrection(text, s, false), note: text || undefined }, seen)] : [];
    const hint = !file || !read || found.length ? "" : !seen?.fields.amount ? "I could not read the amount in this photo.\n" : !seen.fields.entry_date ? "I could not read a date, so I put today.\n" : "";
    const spot = file && (seen?.kind === "payment" ? { proof_file: file } : { bill_file: file });
    for (const [line, f] of drafts.entries()) {
      const d = await rpc<Draft | null>("tg_draft_new", { p_key: key, p_tg_user: me, p_message: m.message_id, p_line: line, p_media_group: album });
      if (!d) continue;   // Telegram delivered this message twice
      if (f.payment_mode && f.payment_mode !== "Cash" && !f.bank_account_id && s.banks.length === 1) f.bank_account_id = s.banks[0].id;
      const c = card(await set(d.id, { ...f, ...spot }), s);
      const sent = await telegram<{ message_id: number }>(s.token, "sendMessage", { chat_id: m.chat.id, ...c, text: hint + c.text, reply_parameters: { message_id: m.message_id, allow_sending_without_reply: true } });
      if (sent) await set(d.id, { bot_message_id: sent.message_id });
    }
  } catch (e) {
    if (!(e instanceof Refused)) throw e;
    await say(e.message);
  }
}

async function pressed(q: NonNullable<Update["callback_query"]>, key: string, { rpc, telegram, store }: Deps) {
  const m = q.message;
  const [action, idText, ...rest] = (q.data ?? "").split(":");
  const id = Number(idText), arg = rest.join(":");
  if (!m || !Number.isSafeInteger(id)) return;
  const s = await rpc<Session | null>("tg_session", { p_key: key, p_chat: m.chat.id, p_tg_user: q.from.id, p_name: nameOf(q.from) });
  if (!s) return;
  const answer = (text?: string) => telegram(s.token, "answerCallbackQuery", { callback_query_id: q.id, ...(text ? { text: text.slice(0, 200), show_alert: true } : {}) });
  if (!s.user) return void (await answer("You are not allowed to record yet. An owner or admin can allow you in the app."));

  const who = { p_key: key, p_tg_user: q.from.id, p_id: id };
  const set = (p: object) => rpc<Draft>("tg_draft_set", { ...who, p });
  try {
    let d = await rpc<Draft>("tg_draft_get", who);
    let menu: Menu = null;
    if (d.status === "open") {
      if (action === "H") menu = "head";
      else if (action === "M") menu = "mode";
      else if (action === "B") menu = "bank";
      else if (action === "D") menu = "date";
      else if (action === "h") d = await set({ category_id: arg });
      else if (action === "b") d = await set({ bank_account_id: arg });
      else if (action === "d") d = await set({ entry_date: arg });
      else if (action === "m") {
        // Knowing how it was paid may settle the head (donations in cash / in bank) and, with one bank, the bank.
        const head = d.category_id ? {} : guessHead(d.note ?? "", s, d.type!, arg);
        d = await set({ payment_mode: arg, ...head, ...(arg !== "Cash" && s.banks.length === 1 ? { bank_account_id: s.banks[0].id } : {}) });
      } else if (action === "t") {
        const type = d.type === "income" ? "expense" : "income";
        d = await set({ type, category_id: null, item_id: null, ...guessHead(d.note ?? "", s, type, d.payment_mode ?? undefined) });
      } else if (action === "p") d = await set({ bill_file: d.proof_file, proof_file: d.bill_file });
      else if (action === "x") d = await rpc<Draft>("tg_draft_cancel", who);
      else if (action === "s") {
        d = await rpc<Draft>("tg_draft_paths", who);
        if (d.bill_file && d.bill_path) await store(s.token, d.bill_file.id, d.bill_path);
        if (d.proof_file && d.proof_path) await store(s.token, d.proof_file.id, d.proof_path);
        d = await rpc<Draft>("tg_draft_save", who);
      }
    } else if (d.status === "saved") d = await rpc<Draft>("tg_draft_save", who);   // pressed twice: show the voucher again
    await telegram(s.token, "editMessageText", { chat_id: m.chat.id, message_id: m.message_id, ...card(d, s, menu) });
    await answer();
  } catch (e) {
    if (!(e instanceof Refused)) throw e;
    await answer(e.message);
  }
}
