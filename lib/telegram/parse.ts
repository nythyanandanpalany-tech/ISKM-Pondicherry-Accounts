// Reading a payment out of what people write in the group: "Vegetables 500 gpay", "Rs. 1,200/- donation from
// Ramesh cash", a bill photo with "350" under it. It is plain rules, no AI service: nothing leaves the app and it
// costs nothing. It only has to be a good first guess, because the bot shows it and waits for Save. Whatever it is
// not sure of it leaves empty, and the bot asks.

export type Named = { id: string; name: string };
export type Books = { heads: (Named & { kind: "expense" | "income" })[]; items: (Named & { category_id: string })[]; banks: Named[]; people: string[]; today: string };
export type Fields = {
  type?: "expense" | "income"; amount?: number; entry_date?: string; category_id?: string; item_id?: string;
  payment_mode?: string; bank_account_id?: string; person_name?: string; reference_no?: string; note?: string;
};

const N = String.raw`(\d{1,3}(?:,\d{2,3})+(?:\.\d{1,2})?|\d+(?:\.\d{1,2})?)(?:\s*(k|lakhs?|lacs?)\b)?`;
const UNIT = String.raw`(?:kgs?|gms?|grams?|g|litres?|liters?|ltrs?|l|ml|nos?|pcs|pieces?|packets?|pkts?|bags?|box(?:es)?|bundles?|cans?|days?|months?|hours?|hrs?|people|persons?|devotees|plates?|km|am|pm|st|nd|rd|th|%)(?![a-z])`;
const MONTHS = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"];
const MONTH = String.raw`(${MONTHS.join("|")})[a-z]*`;

const INCOME = /\b(received|recd|rcvd|donat\w*|donors?|hundi|collections?|credited|income|sold|sales?)\b/i;
const SURELY_INCOME = /\b(donat\w*|donors?|hundi|sold)\b/i;
const EXPENSE = /\b(paid|pay|spent|bought|purchased?|bills?|expenses?|debited|gave|given)\b/i;
const MODES: [RegExp, string][] = [
  [/\b(g\s?-?pay|google\s?pay|phone\s?pe|paytm|upi|bhim)\b/i, "UPI"],
  [/\b(neft|imps|rtgs|bank\s?transfer|net\s?banking|transferred)\b/i, "Bank Transfer"],
  [/\b(cheque|check|chq|dd)\b/i, "Cheque"],
  [/\b(debit card|credit card|card|swiped?)\b/i, "Card"],
  [/\bcash\b/i, "Cash"],
];
// Everyday words -> a word in the name of the head they belong under, in the temple's chart or the app's starting list.
const EVERYDAY: [RegExp, RegExp][] = [
  [/\b(vegetables?|veg|rice|dal|milk|curd|ghee|(?<!indian\s?)oil|sugar|grocer(?:y|ies)|provisions?|fruits?|prasadam?|gas cylinder|cylinder)\b/i, /annadanam|vegetable|grocer/i],
  [/\b(cows?|fodder|hay|cattle|goshala|gaushala)\b/i, /g(au|o)sh?ala/i],
  [/\b(flowers?|garlands?|pooja|puja|deity|deities|incense|agarbatti|camphor|abhishekam?)\b/i, /puja|deity/i],
  [/\b(petrol|diesel|fuel|taxi|cab|auto|bus|train|tickets?|travel\w*|ola|uber|toll|parking)\b/i, /travel/i],
  [/\b(electricity|eb bill|current bill|water bill|internet|wifi|broadband|phone bill|recharge|fees?)\b/i, /electricity|utilit/i],
  [/\b(medicines?|doctor|hospital|pharmacy|tablets?)\b/i, /medical/i],
  [/\b(stationery|printing|print|xerox|photocop\w+|courier|paper)\b/i, /office|stationery/i],
  [/\b(salary|salaries|allowance|stipend|honorarium)\b/i, /allowance|salar/i],
  [/\b(cement|bricks?|sand|steel|mason|construction)\b/i, /construction/i],
  [/\b(repairs?|plumb\w+|electrician|maintenance)\b/i, /repair|maintenance/i],
];
const COMMON = new Set(["received", "cash", "bank", "other", "charges", "purchase", "sale", "income", "donations", "staff", "purchased", "assets", "fixed", "building", "devotees", "events", "supplies", "savings", "accounts"]);

const esc = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const has = (text: string, phrase: string) => new RegExp(`(?<![\\p{L}\\p{N}])${esc(phrase)}(?![\\p{L}\\p{N}])`, "iu").test(text);
const value = (digits: string, scale?: string) => Math.round(parseFloat(digits.replaceAll(",", "")) * (!scale ? 1 : /^k/i.test(scale) ? 1e3 : 1e5) * 100) / 100;

const iso = (y: number, m: number, d: number) => {
  const t = new Date(Date.UTC(y, m - 1, d));
  return t.getUTCFullYear() === y && t.getUTCMonth() === m - 1 && t.getUTCDate() === d ? t.toISOString().slice(0, 10) : null;
};

/** The date written in the message, never one in the future, with the text it was written in taken out. */
function takeDate(text: string, today: string): { date?: string; rest: string } {
  const year = Number(today.slice(0, 4));
  const pick = (d: string, m: number, y?: string) => {
    if (y) { const x = iso(Number(y.length === 2 ? `20${y}` : y), m, Number(d)); return x && x <= today ? x : null; }
    const x = iso(year, m, Number(d));
    return x && x > today ? iso(year - 1, m, Number(d)) : x;   // "28 Dec" written in January was last month
  };
  let date: string | undefined;
  const found = (x: string | null, whole: string) => { if (x && !date) date = x; return x ? " " : whole; };
  let rest = text
    .replace(new RegExp(String.raw`\b(\d{1,2})[/.-](\d{1,2})[/.-](\d{4}|\d{2})\b`, "g"), (w, d, m, y) => found(pick(d, Number(m), y), w))
    .replace(new RegExp(String.raw`\b(\d{1,2})(?:st|nd|rd|th)?[\s-]+${MONTH}\b(?:[\s,-]+(\d{4})\b)?`, "gi"), (w, d, m, y) => found(pick(d, MONTHS.indexOf(m.toLowerCase()) + 1, y), w))
    .replace(new RegExp(String.raw`(?<![\d/])(\d{1,2})/(\d{1,2})(?![\d/]|\s*${UNIT})`, "gi"), (w, d, m) => found(pick(d, Number(m)), w));
  const back = /\byesterday\b/i.test(rest) ? 1 : /\btoday\b/i.test(rest) ? 0 : null;
  if (back !== null && !date) {
    date = new Date(Date.parse(`${today}T00:00:00Z`) - back * 86400e3).toISOString().slice(0, 10);
    rest = rest.replace(/\b(yesterday|today)\b/gi, " ");
  }
  return { date, rest };
}

function takeReference(text: string): { ref?: string; rest: string } {
  const m = text.match(/\b(?:utr|ref(?:erence)?|txn|transaction)\b(?:\s*(?:id|no|number)\b)?\.?\s*[:#-]*\s*((?=[A-Z]*\d)[A-Z0-9]{6,})\b/i) ?? text.match(/(?<!\d)(\d{12})(?!\d)/);
  return m ? { ref: m[1], rest: text.replace(m[0], " ") } : { rest: text };
}

/** `sure` when it was written as money (₹, Rs, /-), rather than being just a number. */
function findAmount(text: string): { amount: number; sure: boolean } | null {
  const marked = [...text.matchAll(new RegExp(String.raw`(?:₹|\b(?:rs\.?|inr|rupees))\s*${N}|(?<![\d.,])${N}\s*(?:/-|/=|(?:₹|rs\b|rupees\b|rupaye\b)(?!\.?\s*\d))`, "gi"))]
    .map((m) => ({ amount: value(m[1] ?? m[3], m[2] ?? m[4]), at: m.index })).filter((m) => m.amount > 0);
  const total = text.match(new RegExp(String.raw`\btotal\b[^\d\n]{0,12}${N}`, "i"));
  if (total && value(total[1], total[2]) > 0) return { amount: value(total[1], total[2]), sure: true };
  if (marked.length) return { amount: marked[0].amount, sure: true };
  const plain = text.replace(/(?<!\d)\d{1,2}[:.]\d{2}\s*(?:am|pm)\b|\b\d{1,2}:\d{2}\b/gi, " ")
    .replace(new RegExp(String.raw`\d+(?:[./]\d+)?\s*${UNIT}`, "gi"), " ")
    .replace(/\+?\d[\d\s-]{8,}\d/g, " ");   // phone and account numbers
  const bare = [...plain.matchAll(new RegExp(String.raw`(?<![\p{L}\d.,/-])${N}(?![\d\p{L}/])`, "giu"))].map((m) => value(m[1], m[2])).filter((n) => n > 0);
  return bare.length ? { amount: Math.max(...bare), sure: false } : null;
}

/** The head this text points to, if it points to one clearly. */
export function guessHead(text: string, books: Books, type: "expense" | "income", mode?: string): Pick<Fields, "category_id" | "item_id"> {
  const score = new Map<string, { n: number; item?: string }>();
  const add = (id: string, n: number, item?: string) => { if (n > (score.get(id)?.n ?? 0)) score.set(id, { n, item }); };
  for (const h of books.heads) {
    if (h.kind !== type) continue;
    if (has(text, h.name)) add(h.id, 100 + h.name.length);
    for (const w of h.name.match(/\p{L}{4,}/gu) ?? []) if (!COMMON.has(w.toLowerCase()) && has(text, w)) add(h.id, 20);
    for (const i of books.items) if (i.category_id === h.id && i.name.length > 2 && has(text, i.name)) add(h.id, 50 + i.name.length, i.id);
    if (type === "expense") for (const [word, head] of EVERYDAY) if (head.test(h.name) && word.test(text)) add(h.id, 10);
    if (type === "income" && /donation/i.test(h.name) && /\bdonat|\bdonor/i.test(text)) {
      // The chart keeps donations in cash and in bank apart; which one follows from how it was paid.
      const split = /cash/i.test(h.name) ? "cash" : /bank/i.test(h.name) ? "bank" : null;
      if (!split) add(h.id, /^donations?$/i.test(h.name) ? 21 : 5);
      else if (mode && (mode === "Cash") === (split === "cash")) add(h.id, 22);
    }
  }
  const best = [...score].sort((a, b) => b[1].n - a[1].n);
  if (!best.length || (best[1] && best[1][1].n === best[0][1].n)) return {};
  return { category_id: best[0][0], ...(best[0][1].item ? { item_id: best[0][1].item } : {}) };
}

function findPerson(text: string, books: Books, type: "expense" | "income"): string | undefined {
  const known = books.people.filter((p) => p.length > 2 && has(text, p)).sort((a, b) => b.length - a.length)[0];
  if (known) return known;
  // "from Nilgiris" on an expense is the shop, not who paid.
  const m = text.match(type === "income" ? /\b(?:[Ff]rom|FROM|[Bb]y)[ :]+((?:\p{Lu}[\p{L}\p{M}.']*[ ]*){1,5})/u : /\b(?:[Pp]aid|PAID)\s+[Bb]y[ :]+((?:\p{Lu}[\p{L}\p{M}.']*[ ]*){1,5})/u);
  if (!m) return undefined;
  const words = m[1].trim().split(/ +/);
  const stop = words.findIndex((w) => MODES.some(([re]) => re.test(w)) || /^(rs\.?|inr|for|on|via|to|bank|google|phone|net)$/i.test(w));
  return (stop < 0 ? words : words.slice(0, stop)).join(" ").replace(/[.\s]+$/, "") || undefined;
}

function read(text: string, books: Books): { f: Fields; sure: boolean; money: boolean } {
  const { date, rest: a } = takeDate(text, books.today);
  const { ref, rest } = takeReference(a);
  const amount = findAmount(rest);
  const income = INCOME.test(text), expense = EXPENSE.test(text);
  let type: Fields["type"] = income && (!expense || SURELY_INCOME.test(text)) ? "income" : expense ? "expense" : undefined;
  const mode = MODES.find(([re]) => re.test(text))?.[1];
  let head = guessHead(text, books, type ?? "expense", mode);
  if (!type && !head.category_id) { const h = guessHead(text, books, "income", mode); if (h.category_id) { head = h; type = "income"; } }
  const bank = books.banks.filter((b) => { const w = b.name.match(/\p{L}{4,}/u)?.[0]; return w && !COMMON.has(w.toLowerCase()) && has(text, w); });
  const person = findPerson(text, books, type ?? "expense");
  const f: Fields = { type, amount: amount?.amount, entry_date: date, payment_mode: mode, reference_no: ref, person_name: person, ...head,
    bank_account_id: bank.length === 1 && mode !== "Cash" ? bank[0].id : undefined };
  for (const k of Object.keys(f) as (keyof Fields)[]) if (f[k] === undefined) delete f[k];
  return { f, sure: !!amount?.sure, money: !!type || !!mode || !!head.category_id };
}

const note = (s: string) => s.replace(/\s+/g, " ").trim().slice(0, 500);

/**
 * The payments in a message: usually one, several when each line is its own ("Milk 200 / Flowers 150"), none when it
 * is just conversation. With a photo, a plain number is enough to be an amount.
 */
export function parseMessage(text: string, books: Books, withPhoto = false): Fields[] {
  const t = text.trim();
  if (!t) return [];
  const whole = read(t, books);
  if (!whole.f.amount) return [];
  if (!withPhoto) {
    if (/\?\s*$/.test(t)) return [];
    if (!whole.sure && (!whole.money || t.split(/\s+/).length > 25)) return [];
  }
  const lines = t.split("\n").map((l) => l.trim()).filter(Boolean);
  if (!withPhoto && lines.length > 1 && !/\btotal\b/i.test(t)) {
    const each = lines.map((l) => ({ l, r: read(l, books) }));
    // A line is a payment of its own when it has an amount and says what for, not "Rs 500" above "UTR 4123...".
    const own = each.filter(({ l, r }) => r.f.amount && /\p{L}{3,}/u.test(l.replace(/\b(rs|inr|rupees|cash|gpay|upi|paid|by|amount)\b/gi, "")));
    if (own.length > 1) {
      // What the heading says ("Paid in cash, 24/12") holds for every line that does not say otherwise.
      const shared = read(each.filter((e) => !own.includes(e)).map((e) => e.l).join("\n") || " ", books).f;
      return own.slice(0, 10).map(({ l, r }) => ({ ...pickShared(shared), ...r.f, type: r.f.type ?? shared.type ?? "expense", note: note(l) }));
    }
  }
  return [{ ...whole.f, type: whole.f.type ?? "expense", note: note(t) }];
}
const pickShared = ({ entry_date, payment_mode, bank_account_id, person_name }: Fields): Fields =>
  JSON.parse(JSON.stringify({ entry_date, payment_mode, bank_account_id, person_name }));

/** A reply to the bot changes only what it mentions: "450", "cash", "24/12", "from Ramesh"; "note: ..." sets the note. */
export function parseCorrection(text: string, books: Books, hadNote: boolean): Fields {
  const n = text.match(/^\s*note\s*[:-]\s*([\s\S]+)$/i);
  if (n) return { note: note(n[1]) };
  const { f } = read(text, books);
  if (!Object.keys(f).length || (!hadNote && /\p{L}{3,}/u.test(text))) f.note = note(text);
  return f;
}
