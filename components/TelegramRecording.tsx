"use client";
import { useCallback, useEffect, useState } from "react";
import { db } from "@/lib/db";
import { dmy } from "@/lib/format";
import { useWs } from "./WorkspaceProvider";
import { btnGhost, btnPrimary, input } from "./ui";

type Status = { enabled: boolean; last_heard_at: string | null; connected: boolean; error: string | null };
type Person = { tg_user_id: number; tg_name: string; user_id: string | null };
type Draft = { id: number; created_at: string; type: string; amount: number | null; entry_date: string; note: string | null; status: "open" | "saved" | "cancelled"; tg_user_id: number };

const STATE: Record<Draft["status"], string> = { open: "Waiting for Save", saved: "✓ In the ledger", cancelled: "Cancelled" };
const when = (t: string) => new Date(t).toLocaleString("en-IN", { dateStyle: "medium", timeStyle: "short" });

/** Entries from the Telegram group: switch it on, and say which Telegram account is which user of the app. */
export default function TelegramRecording({ ready }: { /** The bot token and the group are saved. */ ready: boolean }) {
  const { ws, members, money } = useWs();
  const [state, setState] = useState<Status | null>(null);
  const [people, setPeople] = useState<Person[]>([]);
  const [drafts, setDrafts] = useState<Draft[]>([]);
  const [busy, setBusy] = useState(false); const [note, setNote] = useState<{ text: string; bad?: boolean } | null>(null);

  const load = useCallback(async () => {
    const [s, p, d] = await Promise.all([
      db.rpc("telegram_recording_status", { p_ws: ws.id }),
      db.from("telegram_people").select("tg_user_id, tg_name, user_id").eq("workspace_id", ws.id).order("tg_name"),
      db.from("telegram_drafts").select("id, created_at, type, amount, entry_date, note, status, tg_user_id").eq("workspace_id", ws.id).order("id", { ascending: false }).limit(20),
    ]);
    setState(((s.data as Status[]) ?? [])[0] ?? null);
    setPeople((p.data as Person[]) ?? []); setDrafts((d.data as Draft[]) ?? []);
  }, [ws.id]);
  useEffect(() => { load(); }, [load]);

  async function call(name: string, args: Record<string, unknown>, ok: string) {
    setBusy(true); setNote(null);
    const { error } = await db.rpc(name, { p_ws: ws.id, ...args });
    setBusy(false);
    setNote(error ? { text: error.message, bad: true } : { text: ok });
    await load();
    // Telegram's answer comes back a moment later.
    if (name === "set_telegram_recording") setTimeout(load, 3000);
  }
  const on = !!state?.enabled;
  const may = members.filter((m) => m.role !== "viewer");
  const nameOf = (id: number) => people.find((p) => p.tg_user_id === id)?.tg_name ?? "—";

  return (
    <section className="space-y-4 rounded-lg border border-slate-200 bg-surface p-4 shadow-card" aria-label="Recording">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h2 className="font-display text-lg font-bold text-slate-800">Recording from the group</h2>
        <span className={`rounded-full px-2.5 py-0.5 text-xs font-semibold ${on ? "bg-emerald-50 text-emerald-800" : "bg-slate-100 text-slate-600"}`} data-testid="recording-state">{on ? "On" : "Off"}</span>
      </div>
      <p className="text-sm text-slate-600">Post a bill or payment in the group, like “Vegetables 500 gpay”, with or without a photo. The bot shows what it understood and asks for anything missing. The entry is made when you press <b>Save</b> there.</p>
      {note && <p role={note.bad ? "alert" : "status"} className={`rounded-md border p-2 text-sm ${note.bad ? "border-red-200 bg-red-50 text-red-700" : "border-emerald-200 bg-emerald-50 text-emerald-800"}`}>{note.text}</p>}
      <details className="text-sm text-slate-600" open={!on || !state?.last_heard_at}>
        <summary className="cursor-pointer font-medium text-slate-700">Setting it up</summary>
        <ol className="mt-2 list-decimal space-y-1 pl-5">
          <li>In Telegram, open the group’s settings and make the bot an <b>administrator</b>. Without that, Telegram does not show it the group’s messages.</li>
          <li>Press <b>Start recording</b>. Messages from before that are not recorded.</li>
          <li>Ask each person to write something in the group. Their name appears below; choose who they are in the app.</li>
        </ol>
      </details>
      <div className="flex flex-wrap items-center gap-3">
        <button className={on ? btnGhost : btnPrimary} disabled={busy || (!on && !ready)} onClick={() => call("set_telegram_recording", { p_on: !on }, on ? "Recording is off." : "Recording is on. Write something in the group to check.")}>{on ? "Stop recording" : "Start recording"}</button>
        {!ready && !on && <span className="text-xs text-slate-500">Save the bot token and group chat id first.</span>}
        {on && (state?.error ? <span className="text-sm text-red-700">✗ Telegram: {state.error}</span>
          : state?.last_heard_at ? <span className="text-sm text-slate-600">Last message heard: {when(state.last_heard_at)}</span>
          : <span className="text-sm text-slate-600">{state?.connected ? "Connected. No message heard yet." : "Waiting for Telegram…"}</span>)}
        {on && <button className="text-sm text-indigo-600" onClick={load}>Refresh</button>}
      </div>

      {people.length > 0 && (
        <div>
          <h3 className="mb-2 text-sm font-semibold text-slate-700">Who may record</h3>
          <ul className="space-y-2">{people.map((p) => (
            <li key={p.tg_user_id} className="flex flex-wrap items-center gap-2 text-sm">
              <span className="min-w-40 font-medium text-slate-800">{p.tg_name}</span>
              <select className={`${input} !w-auto`} aria-label={`${p.tg_name} in the app`} value={p.user_id ?? ""} disabled={busy}
                onChange={(e) => call("set_telegram_person", { p_tg_user: p.tg_user_id, p_user: e.target.value || null }, e.target.value ? `${p.tg_name} may record from Telegram.` : `${p.tg_name} may not record from Telegram.`)}>
                <option value="">May not record</option>
                {/* A super admin matched to an account need not be a member here. */}
                {p.user_id && !may.some((m) => m.user_id === p.user_id) && <option value={p.user_id}>Someone no longer able to add entries</option>}
                {may.map((m) => <option key={m.user_id} value={m.user_id}>{m.profiles?.full_name || m.profiles?.email}</option>)}
              </select>
            </li>))}</ul>
          <p className="mt-2 text-xs text-slate-500">Telegram names can be copied, so check it is really them. Entries are made in the chosen person’s name.</p>
        </div>
      )}

      {drafts.length > 0 && (
        <div className="overflow-x-auto"><table className="w-full min-w-[560px] text-sm">
          <caption className="mb-2 text-left text-sm font-semibold text-slate-700">Latest from the group</caption>
          <thead className="bg-slate-50 text-left text-xs uppercase text-slate-500"><tr><th className="p-2">Posted</th><th>By</th><th>What</th><th>Result</th></tr></thead>
          <tbody>{drafts.map((d) => (
            <tr key={d.id} className="border-t border-slate-200">
              <td className="p-2 text-slate-600">{when(d.created_at)}</td><td>{nameOf(d.tg_user_id)}</td>
              <td>{d.type === "income" ? "Income" : "Expense"} {d.amount ? money(Number(d.amount)) : "(no amount yet)"} · {dmy(d.entry_date)}{d.note ? ` · ${d.note.slice(0, 60)}` : ""}</td>
              <td className={d.status === "open" ? "text-amber-800" : d.status === "saved" ? "text-emerald-700" : "text-slate-500"}>{STATE[d.status]}</td>
            </tr>))}</tbody>
        </table></div>
      )}
    </section>
  );
}
