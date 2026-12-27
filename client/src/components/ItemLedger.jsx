import { Fragment, useEffect, useState } from "react"
import { Link } from "react-router-dom"
import { fetchItemLedger } from "../api/inventoryApi"

const signed = (n) => (n > 0 ? `+${n}` : String(n))

const IST = "Asia/Kolkata"
// "YYYY-MM-DD" is a calendar day, not a moment: format it in UTC so it can't shift.
const fmtDay = (day) =>
  new Date(`${day}T00:00:00Z`).toLocaleDateString("en-GB", { day: "2-digit", month: "short", year: "numeric", timeZone: "UTC" })
const fmtLogged = (ts) =>
  new Date(ts).toLocaleString("en-GB", { day: "2-digit", month: "short", hour: "2-digit", minute: "2-digit", hour12: false, timeZone: IST })
const dayOf = (ts) => new Date(ts).toLocaleDateString("en-CA", { timeZone: IST })

const isCount = (r) => r.kind === "count"
const countName = (r) => (r.type === "sheet" ? `Sheet count ${r.label || fmtDay(r.day)}` : "Manual recount")

function countNote(r) {
  if (r.type === "manual") return "Stock was set by hand"
  switch (r.status) {
    case "matched":  return "Matched the system"
    case "applied":  return "Accepted: stock was set to this count"
    case "kept":     return "Reviewed: system number kept"
    case "replaced": return "Not reviewed: a newer count came in"
    default:         return r.counted === r.balance ? "Matches the system" : `Not reviewed yet: differs by ${signed(r.counted - r.balance)}`
  }
}

function describe(r) {
  if (r.type === "adjustment") return r.remarks || "Recount"
  if (r.type === "add") return r.source ? `In from ${r.source}` : "Stock added"
  return r.destination ? `Out to ${r.destination}` : "Stock removed"
}

// "last count + in − out = system stock", from the newest accepted count.
function Calculation({ ledger }) {
  const { rows, stock, opening } = ledger
  const anchor = rows.filter((r) => isCount(r) && r.anchored_at)
    .sort((a, b) => new Date(a.anchored_at) - new Date(b.anchored_at) || a.id - b.id).pop()
  const later = anchor ? rows.filter((r) => r.seq > anchor.seq) : rows
  const sum = (list) => list.reduce((t, r) => t + r.change, 0)
  const moves = later.filter((r) => r.type !== "adjustment")
  const corrections = sum(later.filter((r) => r.type === "adjustment"))
  const parts = [
    { label: anchor ? countName(anchor) : "Opening stock", value: anchor ? anchor.balance : opening },
    { label: "Came in since", value: signed(sum(moves.filter((r) => r.change > 0))) },
    { label: "Went out since", value: String(sum(moves.filter((r) => r.change < 0))) },
    ...(corrections ? [{ label: "Other recounts", value: signed(corrections) }] : []),
  ]
  const booked = -sum(rows.filter((r) => r.day > ledger.today))

  return (
    <div className="rounded-xl border border-slate-200 bg-white p-4 shadow-sm">
      <p className="text-xs font-semibold uppercase tracking-wide text-slate-500">How System Stock is calculated</p>
      <div className="mt-3 flex flex-wrap items-end gap-x-6 gap-y-3">
        {parts.map((p) => (
          <div key={p.label}>
            <p className="text-xs text-slate-500">{p.label}</p>
            <p className="text-lg font-semibold tabular-nums text-slate-800">{p.value}</p>
          </div>
        ))}
        <div className="border-l border-slate-200 pl-6">
          <p className="text-xs text-slate-500">System Stock</p>
          <p className={`text-lg font-bold tabular-nums ${stock < 0 ? "text-rose-600" : "text-indigo-700"}`}>= {stock}</p>
        </div>
      </div>
      {booked > 0 && (
        <p className="mt-3 text-xs text-slate-500">
          {booked} of what went out is booked for a later date and still on the shelf, so the shelf has {stock + booked} today.
        </p>
      )}
      {anchor?.type === "sheet" && anchor.balance !== anchor.counted && (
        <p className="mt-3 text-xs text-amber-700">
          The sheet said {anchor.counted}, but the entries work out to {anchor.balance} on that day. Accepting the next sheet count corrects this.
        </p>
      )}
    </div>
  )
}

function LedgerRow({ r }) {
  if (isCount(r)) {
    const waiting = r.status === "open" && r.counted !== r.balance
    return (
      <tr className={`border-b border-slate-200 ${waiting ? "bg-amber-50" : "bg-indigo-50"}`}>
        <td className="px-3 py-2">
          <p className="font-semibold text-slate-900">{countName(r)}: {r.counted}</p>
          <p className={`text-xs ${waiting ? "text-amber-800" : "text-slate-600"}`}>{countNote(r)}</p>
        </td>
        <td /><td />
        <td className="px-3 py-2 text-right font-semibold tabular-nums text-slate-900">{r.balance}</td>
        <td className="whitespace-nowrap px-3 py-2 text-xs text-slate-500">
          {r.type === "sheet" ? "Synced" : "Set"} {fmtLogged(r.recorded_at)}
        </td>
      </tr>
    )
  }
  const correction = r.type === "adjustment"
  const late = !correction && dayOf(r.recorded_at) > r.day
  return (
    <tr className="border-b border-slate-100 bg-white hover:bg-slate-50">
      <td className="px-3 py-2">
        <p className={correction ? "text-slate-600" : "font-medium text-slate-800"}>
          {describe(r)}
          {r.consignment_id && (
            <Link to={`/planned-shipments?id=${r.consignment_id}`} className="ml-2 text-xs font-semibold text-indigo-600 hover:underline">
              Consignment #{r.consignment_id}
            </Link>
          )}
        </p>
        {!correction && r.remarks && <p className="max-w-xl text-xs text-slate-500">{r.remarks}</p>}
      </td>
      <td className="px-3 py-2 text-right font-semibold tabular-nums text-emerald-700">{r.change > 0 ? signed(r.change) : ""}</td>
      <td className="px-3 py-2 text-right font-semibold tabular-nums text-rose-700">{r.change < 0 ? r.change : ""}</td>
      <td className="px-3 py-2 text-right tabular-nums text-slate-700">{r.balance}</td>
      <td className="whitespace-nowrap px-3 py-2 text-xs text-slate-500">
        {fmtLogged(r.recorded_at)}
        {late && (
          <span className="ml-1.5 rounded bg-amber-100 px-1.5 py-0.5 font-semibold text-amber-800" title="Logged after the day it happened">
            logged late
          </span>
        )}
      </td>
    </tr>
  )
}

/**
 * One item's history by the date things happened (sql/017), newest first.
 * Mount with key={productId} so switching items starts clean.
 */
export default function ItemLedger({ productId }) {
  const [state, setState] = useState({ ledger: null, error: "" })

  useEffect(() => {
    let live = true
    fetchItemLedger(productId)
      .then((ledger) => live && setState({ ledger, error: "" }))
      .catch((e) => live && setState({ ledger: null, error: e.message }))
    return () => { live = false }
  }, [productId])

  const { ledger, error } = state
  if (error) return <div className="rounded-lg border border-red-200 bg-red-50 px-4 py-3 text-sm text-red-700">Couldn't load this item's history: {error}</div>
  if (!ledger) return <p className="px-1 py-6 text-sm text-slate-500">Loading history...</p>

  const days = []
  for (const r of [...ledger.rows].reverse()) {
    if (days.at(-1)?.day !== r.day) days.push({ day: r.day, rows: [] })
    days.at(-1).rows.push(r)
  }

  return (
    <div className="space-y-4">
      <Calculation ledger={ledger} />
      <div className="overflow-x-auto rounded-xl border border-slate-200 bg-white shadow-sm">
        <table className="min-w-full text-left text-sm">
          <thead className="border-b border-slate-300 bg-slate-100 text-xs font-semibold uppercase tracking-wide text-slate-600">
            <tr>
              <th className="px-3 py-2">What happened</th>
              <th className="px-3 py-2 text-right">In</th>
              <th className="px-3 py-2 text-right">Out</th>
              <th className="px-3 py-2 text-right">Balance</th>
              <th className="px-3 py-2">Logged on</th>
            </tr>
          </thead>
          <tbody>
            {days.length === 0 && (
              <tr><td colSpan="5" className="px-3 py-6 text-center text-slate-500">Nothing logged for this item yet.</td></tr>
            )}
            {days.map(({ day, rows }) => (
              <Fragment key={day}>
                <tr className="border-b border-slate-200 bg-slate-50">
                  <th colSpan="5" scope="rowgroup" className="px-3 py-1.5 text-xs font-semibold text-slate-600">
                    {fmtDay(day)}
                    {day > ledger.today && <span className="ml-2 font-medium text-slate-500">booked, not left yet</span>}
                  </th>
                </tr>
                {rows.map((r) => <LedgerRow key={`${r.kind}-${r.id}`} r={r} />)}
              </Fragment>
            ))}
            <tr className="bg-white">
              <td className="px-3 py-2 text-slate-500">Opening stock</td>
              <td /><td />
              <td className="px-3 py-2 text-right tabular-nums text-slate-600">{ledger.opening}</td>
              <td />
            </tr>
          </tbody>
        </table>
      </div>
      <p className="text-xs text-slate-500">
        Sorted by the date things happened, not the date they were logged. Anything dated before an accepted count is
        shown here but doesn't change stock again. For entries made before this page existed, "logged on" is an estimate.
      </p>
    </div>
  )
}
