// Reading payments out of group messages, and the cards the bot answers with.
import { test } from "node:test";
import assert from "node:assert/strict";
import { parseMessage, parseCorrection } from "../telegram/parse.ts";
import { card } from "../telegram/bot.ts";

const H = (id, name, kind = "expense") => ({ id, name, kind });
const books = {
  today: "2026-12-26",
  heads: [
    H("cash", "Donations – received in cash", "income"), H("bank", "Donations – received in bank", "income"), H("sale", "Sale of books", "income"),
    H("anna", "Annadanam"), H("pbooks", "Purchase of books"), H("cow", "Gaushala"), H("fest", "Festival"), H("elec", "Fees, electricity & other charges"),
    H("trav", "Travelling"), H("puja", "Deity & Puja"), H("med", "Medical"), H("off", "Office"), H("misc", "Miscellaneous"), H("allow", "Allowance (staff / devotees)"),
  ],
  items: [{ id: "i-gas", name: "Gas", category_id: "anna" }],
  banks: [{ id: "uj", name: "Ujjivan Small Finance Bank" }, { id: "idfc", name: "IDFC FIRST" }],
  people: ["Ramesh", "Ajay Prabhu"],
};
const one = (t, photo) => { const r = parseMessage(t, books, photo); assert.equal(r.length, 1, `${t} -> ${JSON.stringify(r)}`); return r[0]; };
const is = (t, want, photo) => { const f = { ...one(t, photo) }; delete f.note; assert.deepEqual(f, want, t); };

test("everyday expense messages", () => {
  is("Vegetables 500 gpay", { type: "expense", amount: 500, payment_mode: "UPI", category_id: "anna" });
  is("Paid Rs.1,250/- for flowers in cash", { type: "expense", amount: 1250, payment_mode: "Cash", category_id: "puja" });
  is("₹ 350.50 auto fare", { type: "expense", amount: 350.5, category_id: "trav" });
  is("EB bill 4,320 paid via Ujjivan neft", { type: "expense", amount: 4320, payment_mode: "Bank Transfer", category_id: "elec", bank_account_id: "uj" });
  is("Bought 25 kg rice 1500 cash", { type: "expense", amount: 1500, payment_mode: "Cash", category_id: "anna" });
  is("Gas 1100", { type: "expense", amount: 1100, category_id: "anna", item_id: "i-gas" });
  is("fodder 5k upi", { type: "expense", amount: 5000, payment_mode: "UPI", category_id: "cow" });
  is("Rs500 petrol", { type: "expense", amount: 500, category_id: "trav" });
  is("Medicine 230 paid by Ramesh", { type: "expense", amount: 230, category_id: "med", person_name: "Ramesh" });
});

test("income, with donations split by how they came", () => {
  is("Donation 1001 from Suresh Kumar cash", { type: "income", amount: 1001, payment_mode: "Cash", category_id: "cash", person_name: "Suresh Kumar" });
  is("Received Rs 5,000 donation from HG Ajay Prabhu GPay", { type: "income", amount: 5000, payment_mode: "UPI", category_id: "bank", person_name: "Ajay Prabhu" });
  is("Donation 1,00,000 received", { type: "income", amount: 100000 });   // cash or bank is not said, so the head is asked
  is("Sale of books 750 cash", { type: "income", amount: 750, payment_mode: "Cash", category_id: "sale" });
});

test("dates and references are not amounts", () => {
  is("24/12 vegetables 500 cash", { type: "expense", amount: 500, entry_date: "2026-12-24", payment_mode: "Cash", category_id: "anna" });
  is("Milk 56 yesterday", { type: "expense", amount: 56, entry_date: "2026-12-25", category_id: "anna" });
  is("Paid 900 on 3rd Dec for printing", { type: "expense", amount: 900, entry_date: "2026-12-03", category_id: "off" });
  is("Paid 700 upi UTR 412345678901", { type: "expense", amount: 700, payment_mode: "UPI", reference_no: "412345678901" });
  is("Paid 80 cash call 98765 43210", { type: "expense", amount: 80, payment_mode: "Cash" });
  assert.equal(one("Paid 100 on 31/12", false).entry_date, "2025-12-31", "never in the future");
});

test("conversation is left alone", () => {
  for (const t of ["Hare Krishna prabhus", "Meeting at 5 pm", "Meeting at 6:30 today", "Did you pay the Rs 500?", "108 names", "Ekadasi on 31/12", "Call 9876543210", "20 devotees coming", "Paid already", ""])
    assert.deepEqual(parseMessage(t, books), [], t);
});

test("a photo needs only the number", () => {
  is("350", { type: "expense", amount: 350 }, true);
  assert.deepEqual(parseMessage("bill", books, true), []);
});

test("one message, several payments", () => {
  const r = parseMessage("24/12 paid in cash\nMilk 200\nFlowers 150\nPetrol Rs 300 gpay", books);
  assert.deepEqual(r.map((x) => [x.amount, x.category_id, x.payment_mode, x.entry_date]),
    [[200, "anna", "Cash", "2026-12-24"], [150, "puja", "Cash", "2026-12-24"], [300, "trav", "UPI", "2026-12-24"]]);
  assert.equal(one("Milk 200\nCurd 150\nTotal 350").amount, 350);
  assert.equal(one("Vegetables\nRs 500\nGpay\nUTR 412345678901").amount, 500);
  // From real bills: the bill number stands right before "Rs", and Indian Oil is petrol, not cooking oil.
  assert.equal(one("Vegetables, Nivisha shop bill 1165 Rs 631").amount, 631);
  assert.equal(one("Milk 40 Rs").amount, 40);
  assert.equal(one("Petrol, Indian Oil Rs 500").category_id, "trav");
});

test("a correction changes only what it mentions", () => {
  assert.deepEqual(parseCorrection("450", books, true), { amount: 450 });
  assert.deepEqual(parseCorrection("cash", books, true), { payment_mode: "Cash" });
  assert.deepEqual(parseCorrection("23/12", books, true), { entry_date: "2026-12-23" });
  assert.deepEqual(parseCorrection("note: for Ekadasi", books, true), { note: "for Ekadasi" });
  assert.deepEqual(parseCorrection("350 for vegetables", books, false), { amount: 350, category_id: "anna", note: "350 for vegetables" });
});

const draft = { id: 7, status: "open", type: "expense", amount: 500, entry_date: "2026-12-26", category_id: "anna", head: "Annadanam", payment_mode: "UPI",
  bank_account_id: "uj", bank: "Ujjivan", note: "Vegetables 500 gpay", bill_file: null, proof_file: null, same_as: null, poster: "Prabhu" };
const session = { ...books, currency: "₹" };
const buttons = (c) => c.reply_markup.inline_keyboard.flat();

test("Save is offered only when nothing is missing", () => {
  assert.equal(buttons(card(draft, session))[0].callback_data, "s:7");
  for (const gap of [{ amount: null }, { payment_mode: null }, { category_id: null }, { bank_account_id: null }])
    assert.ok(!buttons(card({ ...draft, ...gap }, session)).some((b) => b.callback_data.startsWith("s:")), JSON.stringify(gap));
  assert.ok(buttons(card({ ...draft, payment_mode: "Cash", bank_account_id: null }, session)).some((b) => b.callback_data === "s:7"));
  assert.match(card({ ...draft, same_as: "2026-2027/BV/12/V003" }, session).text, /may already be recorded: 2026-2027\/BV\/12\/V003/);
});

test("every button fits Telegram's 64 bytes", () => {
  const uuid = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const s = { ...session, heads: [{ id: uuid, name: "X", kind: "expense" }], banks: [{ id: uuid, name: "Y" }] };
  for (const m of [null, "head", "mode", "bank", "date"]) for (const b of buttons(card({ ...draft, id: 9007199254740991 }, s, m))) assert.ok(Buffer.byteLength(b.callback_data) <= 64, b.callback_data);
});
