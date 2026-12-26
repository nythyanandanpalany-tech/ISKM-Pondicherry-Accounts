// End to end: recording from the Telegram group. Messages are posted to the real webhook the way Telegram posts them;
// the stand-in Telegram (gateway.mjs) remembers what the bot answered; the entries are read back from the database.
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { launch, newSession, login, reseed, sql, shot, openLedger, BASE } from "./helpers.mjs";
import { USERS, WS, TELEGRAM_TOKEN } from "./fixtures.mjs";

const CHAT = -1009876543210;
const ESHA = { id: 501, first_name: "Esha", last_name: "TG" }, GUEST = { id: 502, first_name: "Guest" }, ANAND = { id: 503, first_name: "Anand" };
let browser, o, page, key, n = 100;

const post = (update, k = key) => fetch(`${BASE}/api/telegram/webhook`, { method: "POST", headers: { "Content-Type": "application/json", "X-Telegram-Bot-Api-Secret-Token": k }, body: JSON.stringify({ update_id: ++n, ...update }) });
const calls = async () => (await fetch("http://127.0.0.1:54321/__telegram")).json();
/** Do something in the group; returns what the bot did in answer. */
async function group(update) {
  const from = (await calls()).length;
  assert.equal((await post(update)).status, 200);
  return (await calls()).slice(from).map((c, i) => ({ ...c, id: 5000 + from + i + 1 }));
}
const say = (text, from = ESHA, more = {}) => group({ message: { message_id: ++n, from, chat: { id: CHAT, type: "supergroup" }, text, ...more } });
const photo = (id, caption, more = {}) => say(undefined, ESHA, { caption, photo: [{ file_id: `${id}-small`, width: 90, height: 120 }, { file_id: id, width: 960, height: 1280 }], ...more });
const buttonsOf = (c) => c.reply_markup.inline_keyboard.flat();
/** Press a button by its label; returns the card as it then looks. */
async function press(c, label, from = ESHA) {
  const b = buttonsOf(c).find((x) => x.text === label);
  assert.ok(b, `no button "${label}" in ${JSON.stringify(buttonsOf(c).map((x) => x.text))}`);
  const id = c.message_id ?? c.id;
  const did = await group({ callback_query: { id: "1", from, data: b.callback_data, message: { message_id: id, chat: { id: CHAT, type: "supergroup" } } } });
  return did.find((x) => x.method === "editMessageText") ?? did.find((x) => x.method === "answerCallbackQuery");
}
const entries = () => Number(sql(`select count(*) from entries where workspace_id = '${WS}'`));
const latest = (cols) => sql(`select ${cols} from entries e where workspace_id = '${WS}' order by created_at desc limit 1`);
const recording = () => page.getByRole("region", { name: "Recording" });

before(async () => {
  reseed();
  sql(`insert into report_settings (workspace_id, telegram_chat_id) values ('${WS}', '${CHAT}')`);
  sql(`insert into private.report_secrets (workspace_id, telegram_token) values ('${WS}', '${TELEGRAM_TOKEN}')`);
  browser = await launch();
  o = await newSession(browser); page = o.page;
  await login(page, USERS.owner);
});
after(async () => { await o?.close(); await browser?.close(); });

test("an owner switches it on, and Telegram is told where to deliver", async () => {
  await page.goto(`${BASE}/app/daily-report`);
  await recording().getByRole("button", { name: "Start recording" }).click();
  await recording().getByRole("status").getByText(/Recording is on/).waitFor();
  assert.equal(await recording().getByTestId("recording-state").textContent(), "On");
  key = sql("select secret from private.telegram_hooks");
  assert.ok(!(await page.content()).includes(key), "the secret never reaches the page");
});

test("the webhook refuses anyone without the secret", async () => {
  assert.equal((await post({ message: {} }, "guess")).status, 401);
  const quiet = (await calls()).length;
  await post({ message: { message_id: 1, from: ESHA, chat: { id: CHAT, type: "supergroup" }, text: "Rice 500 cash" } }, "0".repeat(64));
  assert.equal((await calls()).length, quiet);
});

test("someone not allowed is told once, then the owner allows them on screen", async () => {
  const [a] = await say("Vegetables 500 cash");
  assert.match(a.text, /Esha TG, I cannot record this yet/);
  assert.equal((await say("Vegetables 500 cash")).length, 0);
  await say("Hare Krishna", GUEST); await say("Hare Krishna", ANAND);
  await recording().getByRole("button", { name: "Refresh" }).click();
  await recording().getByLabel("Esha TG in the app").selectOption({ label: USERS.editor.name });
  await recording().getByText("Esha TG may record from Telegram.").waitFor();
  await recording().getByLabel("Anand in the app").selectOption({ label: USERS.accountant.name });
  await recording().getByText("Anand may record from Telegram.").waitFor();
  assert.equal(entries(), 0);
});

test("conversation gets no answer", async () => {
  assert.equal((await say("Hare Krishna prabhus, meeting at 5 pm")).length, 0);
});

test("a complete message needs only Save", async () => {
  const [c] = await say("Annadanam 1,250 cash");
  assert.match(c.text, /^Expense ₹1,250\nHead: Annadanam\nPaid by: Cash\nDate: \d\d\/\d\d\/\d{4}\nNote: Annadanam 1,250 cash\n\nCorrect\?/);
  assert.equal(entries(), 0, "nothing is recorded before Save");
  const saved = await press(c, "✅ Save");
  const no = latest("voucher_no");
  assert.match(no, /^\d{4}-\d{4}\/CV\/\d\d\/V001$/);
  assert.ok(saved.text.startsWith(`✅ Saved as ${no}\n`), saved.text);
  assert.equal(buttonsOf(saved).length, 0);
  assert.equal(latest("created_by || '|' || amount || '|' || no_bill"), `${USERS.editor.id}|1250.00|true`);
  const again = await press({ ...c, message_id: c.id }, "✅ Save");
  assert.ok(again.text.startsWith(`✅ Saved as ${no}\n`));
  assert.equal(entries(), 1, "pressing Save twice makes one entry");
});

test("what is missing is asked for, one thing at a time; a likely double entry is pointed out", async () => {
  let [c] = await say("Paid 1250");
  assert.match(c.text, /How was it paid\?$/);
  c = await press(c, "UPI");
  assert.match(c.text, /Which head\?$/);
  c = await press(c, "Annadanam");
  assert.match(c.text, /Which bank account\?$/);
  c = await press(c, "IDFC");
  assert.match(c.text, /⚠️ This may already be recorded: .*\/CV\/\d\d\/V001/);
  c = await press(c, "✖ Cancel");
  assert.equal(c.text, "✖ Not recorded: Expense ₹1,250");
  assert.equal(entries(), 1);
});

test("a bill photo, the amount after it, and a payment screenshot by reply", async () => {
  let [c] = await photo("BILL1");
  assert.match(c.text, /Expense amount\?[\s\S]*Photo: bill[\s\S]*How much\?/);
  const at = c.id;
  [c] = await say("Festival 3400 gpay idfc");
  assert.equal(c.method, "editMessageText"); assert.equal(c.message_id, at);
  assert.match(c.text, /Expense ₹3,400\nHead: Festival\nPaid by: UPI · IDFC/);
  const reply = { reply_to_message: { message_id: at, from: { id: 9, is_bot: true } } };
  [c] = await photo("PAY1", undefined, reply);
  assert.match(c.text, /Photo: bill and payment screenshot/);
  [c] = await say("3450", ESHA, reply);
  assert.match(c.text, /Expense ₹3,450/);
  c = await press(c, "✅ Save");
  assert.match(c.text, /^✅ Saved as .*\/BV\//);
  const [amount, bill, proof, avail] = latest("amount, bill_path, payment_proof_path, receipt_available").split("|");
  assert.deepEqual([amount, avail], ["3450.00", "t"]);
  assert.equal(sql(`select count(*) from storage.objects where name in ('${bill}', '${proof}')`), "2", "both photos are stored where the entry says");
});

test("an album is one entry", async () => {
  const [c] = await photo("A1", "Gaushala 900 cash", { media_group_id: "g1" });
  const [d] = await photo("A2", undefined, { media_group_id: "g1" });
  assert.equal(d.message_id, c.id);
  assert.match(d.text, /Photo: bill and payment screenshot/);
  await press(d, "✖ Cancel");
});

test("a donation with the donor's name; only the poster or the accountant may act on it", async () => {
  let [c] = await say("Donation 5001 from Govind Das cash");
  assert.match(c.text, /^Income ₹5,001\nHead: Donation\nReceived by: Cash\n[\s\S]*From: Govind Das/);
  assert.match((await press(c, "✅ Save", GUEST)).text, /not allowed to record/);
  const count = entries();
  c = await press(c, "✅ Save", ANAND);
  assert.match(c.text, /^✅ Saved as .*\/CR\//);
  assert.equal(entries(), count + 1);
  assert.equal(latest("(select name from people p where p.id = e.person_id) || '|' || created_by"), `Govind Das|${USERS.editor.id}`);
  assert.equal(sql("select actor_name from activity_log where area = 'Entries' order by id desc limit 1"), USERS.accountant.name, "the log names who pressed Save");
});

test("the entries are in the ledger, and the screen lists what came from the group", async () => {
  await recording().getByRole("button", { name: "Refresh" }).click();
  await recording().getByText("✓ In the ledger").first().waitFor();
  assert.equal(await recording().getByText("✓ In the ledger").count(), 3);
  await recording().scrollIntoViewIfNeeded();
  await shot(page, "telegram-recording");
  await openLedger(page);
  await page.getByText("Govind Das").first().waitFor();
});

test("switched off, nothing is heard", async () => {
  await page.goto(`${BASE}/app/daily-report`);
  await recording().getByRole("button", { name: "Stop recording" }).click();
  await recording().getByRole("status").getByText("Recording is off.").waitFor();
  assert.equal((await say("Annadanam 100 cash")).length, 0);
});

test("no page reported an error along the way", () => o.clean());
