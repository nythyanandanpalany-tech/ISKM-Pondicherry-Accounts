// Photos of bills: what is kept of a reading, and what the bot does with it in the group. The reading service and
// Telegram are stand-ins; the rules in the database have their own tests.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readPhoto, toReading } from "../telegram/read.ts";
import { handleUpdate } from "../telegram/bot.ts";

const books = {
  today: "2026-12-27", banks: [], people: [], items: [],
  heads: [["veg", "Vegetables & Annadanam", "expense"], ["trav", "Travel", "expense"], ["other", "Other", "expense"], ["don", "Donation", "income"]].map(([id, name, kind]) => ({ id, name, kind })),
};
const raw = (x) => ({ kind: "bill", direction: "expense", amount: null, date: null, payment_mode: null, head: null, shop: null, what: null, reference: null, ...x });

test("a reading keeps only what makes sense here", () => {
  assert.deepEqual(toReading(raw({ amount: 585, date: "2026-12-23", head: "vegetables & annadanam", shop: "Varunkumar Veg", what: "Vegetables" }), books),
    { kind: "bill", fields: { type: "expense", note: "Vegetables, Varunkumar Veg", amount: 585, entry_date: "2026-12-23", category_id: "veg" } });
  const f = (x) => toReading(raw(x), books).fields;
  for (const date of ["2027-01-02", "2020-12-23", "2026-02-31", "23/12/26"]) assert.equal(f({ date }).entry_date, undefined, date);
  for (const amount of [0, -5, null, 1e12]) assert.equal(f({ amount }).amount, undefined, String(amount));
  assert.equal(f({ head: "Donation" }).category_id, undefined, "an income head on an expense");
  assert.equal(f({ head: "Made up", what: "Petrol" }).category_id, "trav", "falls back to the wording rules");
  assert.deepEqual(toReading(raw({ kind: "none", amount: 500 }), books), { kind: "none", fields: {} });
  assert.deepEqual(f({ direction: "income", amount: 1300, payment_mode: "UPI", shop: "Penumarthi Syamala", head: "Donation", reference: "635047809810" }),
    { type: "income", note: "Penumarthi Syamala", payment_mode: "UPI", amount: 1300, person_name: "Penumarthi Syamala", reference_no: "635047809810", category_id: "don" });
});

test("anything but a finished answer counts as not read", async () => {
  const client = (reply) => ({ beta: { messages: { create: async (p) => (typeof reply === "function" ? reply(p) : reply) } } });
  const answer = (stop_reason, text) => ({ stop_reason, content: [{ type: "thinking", thinking: "" }, { type: "text", text }] });
  const go = (reply, ext = "jpg") => readPhoto(new Uint8Array([1, 2]).buffer, ext, books, client(reply));
  const silent = console.error; console.error = () => {};
  try {
    assert.equal((await go(answer("end_turn", JSON.stringify(raw({ amount: 170 }))))).fields.amount, 170);
    for (const stop of ["refusal", "max_tokens", "schema_enforcement_failed"]) assert.equal(await go(answer(stop, "{")), null, stop);
    assert.equal(await go(answer("end_turn", "{")), null);
    assert.equal(await go(() => { throw new Error("down"); }), null);
    assert.equal(await go(() => assert.fail("not sent"), "heic"), null);
    let sent; await go((p) => { sent = p; return answer("end_turn", JSON.stringify(raw({}))); }, "pdf");
    assert.equal(sent.messages[0].content[0].type, "document");
  } finally { console.error = silent; }
});

/** A group with a bot that sees `photos`: file id -> reading (null: unreadable). */
function group(photos) {
  const drafts = [], cards = new Map(); let n = 1000;
  const show = (d) => ({ ...d, head: books.heads.find((h) => h.id === d.category_id)?.name ?? null, bank: null, poster: "Prabhu", same_as: null });
  const rpc = async (name, a) => {
    if (name === "tg_session") return { ...books, token: "T", user: "u", told: true, currency: "₹", last: drafts.length ? show(drafts.at(-1)) : null };
    if (name === "tg_draft_new") {
      const d = { id: drafts.length + 1, status: "open", type: "expense", entry_date: books.today, message_id: a.p_message, media_group: a.p_media_group };
      drafts.push(d); return show(d);
    }
    if (name === "tg_draft_set") return show(Object.assign(drafts.find((d) => d.id === a.p_id), a.p));
    assert.fail(name);
  };
  const deps = {
    rpc, store: async () => {},
    telegram: async (_t, method, b) => { const id = method === "sendMessage" ? ++n : b.message_id; cards.set(id, b.text); return { message_id: id }; },
    ...(photos ? { read: async (_t, file) => photos[file.id] } : {}),
  };
  let id = 0;
  const post = (m) => handleUpdate({ update_id: ++id, message: { message_id: id, from: { id: 1, first_name: "P" }, chat: { id: -1, type: "supergroup" }, ...m } }, "k", deps);
  return { drafts, cards, say: (text) => post({ text }), photo: (file, more) => post({ photo: [{ file_id: file, width: 900, height: 1200 }], ...more }) };
}
const seen = (kind, amount, entry_date, more) => ({ kind, fields: { type: "expense", ...(amount && { amount }), ...(entry_date && { entry_date }), ...more } });

test("an album of different bills makes one card each, with its own photo", async () => {
  const g = group({ a: seen("bill", 585, "2026-12-23", { category_id: "veg" }), b: seen("bill", 252, "2026-12-23"), c: seen("payment", 125, "2026-12-18", { payment_mode: "UPI" }) });
  for (const f of ["a", "b", "c"]) await g.photo(f, { media_group_id: "g" });
  assert.deepEqual(g.drafts.map((d) => [d.amount, d.entry_date, d.bill_file?.id, d.proof_file?.id]),
    [[585, "2026-12-23", "a", undefined], [252, "2026-12-23", "b", undefined], [125, "2026-12-18", undefined, "c"]]);
  assert.equal(g.cards.size, 3);
});

test("a bill and the payment for it are one entry; a payment of the same amount on another day is not", async () => {
  const g = group({ bill: seen("bill", 6000, "2026-12-23"), pay: seen("payment", 6000, "2026-12-23"), old: seen("payment", 6000, "2026-12-18") });
  await g.photo("bill", { media_group_id: "g" }); await g.photo("pay", { media_group_id: "g" }); await g.photo("old", { media_group_id: "g" });
  assert.deepEqual(g.drafts.map((d) => [d.bill_file?.id, d.proof_file?.id]), [["bill", "pay"], [undefined, "old"]]);
});

test("two bills of the same amount stay two entries", async () => {
  const g = group({ a: seen("bill", 200, "2026-12-23"), b: seen("bill", 200, "2026-12-23") });
  await g.photo("a", { media_group_id: "g" }); await g.photo("b", { media_group_id: "g" });
  assert.equal(g.drafts.length, 2);
});

test("a typed payment, then its bill; a different bill is its own", async () => {
  const g = group({ its: seen("bill", 500, "2026-12-27"), blurred: null, another: seen("bill", 90) });
  await g.say("Vegetables 500 cash"); await g.photo("its");
  assert.deepEqual([g.drafts.length, g.drafts[0].bill_file.id, g.drafts[0].amount], [1, "its", 500]);
  await g.say("Petrol 300 cash"); await g.photo("another");
  assert.deepEqual([g.drafts.length, g.drafts[2].amount], [3, 90]);
  await g.say("Petrol 400 cash"); await g.photo("blurred");
  assert.deepEqual([g.drafts.length, g.drafts[3].bill_file.id], [4, "blurred"]);
});

test("what is written under a photo wins, and the photo fills the gaps", async () => {
  const g = group({ a: seen("bill", 585, "2026-12-23", { category_id: "other", note: "x" }) });
  await g.photo("a", { caption: "Petrol 580 cash" });
  const { amount, entry_date, category_id, payment_mode, note } = g.drafts[0];
  assert.deepEqual({ amount, entry_date, category_id, payment_mode, note }, { amount: 580, entry_date: "2026-12-23", category_id: "trav", payment_mode: "Cash", note: "Petrol 580 cash" });
});

test("a photo that cannot be read is asked about, and a photo that is no bill is left alone", async () => {
  const g = group({ blurred: null, deity: { kind: "none", fields: {} }, undated: seen("bill", 70) });
  await g.photo("deity"); assert.equal(g.cards.size, 0);
  await g.photo("undated"); assert.match([...g.cards.values()][0], /^I could not read a date, so I put today\.\nExpense ₹70/);
  await g.photo("blurred", { media_group_id: "g" }); assert.match([...g.cards.values()][1], /^I could not read the amount in this photo\.\nExpense amount\?/);
  await g.say("Petrol 300 cash");
  assert.deepEqual([g.drafts.length, g.drafts[1].amount, g.drafts[1].bill_file.id], [2, 300, "blurred"]);
});

test("without a reading service an album is still one entry", async () => {
  const g = group(null);
  await g.photo("a", { caption: "Petrol 900 cash", media_group_id: "g" }); await g.photo("b", { media_group_id: "g" });
  assert.deepEqual(g.drafts.map((d) => [d.bill_file.id, d.proof_file.id]), [["a", "b"]]);
});
