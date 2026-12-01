import { useMemo, useState } from "react"
import { updateConsignmentMeta } from "../api/inventoryApi"
import { shortLineLabel } from "../lib/shipmentConfig"
import { TRANSPORT_OPTIONS } from "../lib/transport"
import { buildXlsx, downloadBlob } from "../lib/xlsx"

// Dispatch schedule: every live consignment (scheduled / dispatched, confirmed
// or tentative) as one row, in dispatch-date order. Mirrors the team's
// shared sheet: Dispatch date · Platform · Product · Transport · Appointment.
// Appointment, transport and confirmed/tentative can be edited in the row;
// they never move stock. Lines and dates that do go through the full form.

const localISO = (d) =>
  `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`
const todayISO = () => localISO(new Date())
const daysAgoISO = (n) => { const d = new Date(); d.setDate(d.getDate() - n); return localISO(d) }

// "YYYY-MM-DD" parsed as a local date (no UTC shift).
const parse = (iso) => { const [y, m, d] = iso.split("-"); return new Date(y, m - 1, d) }
function shortDate(iso) {
  if (!iso) return ""
  const d = parse(iso)
  const sameYear = d.getFullYear() === new Date().getFullYear()
  return d.toLocaleDateString("en-GB", { day: "numeric", month: "short", ...(sameYear ? {} : { year: "numeric" }) })
}
const weekday = (iso) => parse(iso).toLocaleDateString("en-GB", { weekday: "short" })

// Dispatched without an appointment stays "upcoming" this long, so a load
// whose slot was never entered doesn't vanish the day it leaves.
const IN_TRANSIT_GRACE_DAYS = 14

// Not landed yet: still to ship, slot ahead, or recently shipped with no slot.
function isUpcoming(s, today, graceStart) {
  if (s.status === "scheduled" || s.dispatch_date >= today) return true
  if (s.appointment_date) return s.appointment_date >= today
  return s.dispatch_date >= graceStart
}

const linesOf = (s) =>
  (s.warehouse_planned_shipment_lines || []).map((l) => ({
    qty: l.quantity,
    name: shortLineLabel(l.sku_key, l.variant_key),
  }))

const VIEWS = [
  { key: "upcoming", label: "Upcoming & in transit" },
  { key: "all", label: "All" },
]
const CONF_FILTERS = [
  { key: "all", label: "All" },
  { key: "confirmed", label: "Confirmed" },
  { key: "tentative", label: "Tentative" },
]

function Segmented({ options, value, onChange, counts, label }) {
  return (
    <div role="radiogroup" aria-label={label} className="inline-flex rounded-lg border border-slate-200 bg-slate-50 p-0.5">
      {options.map((o) => (
        <button
          key={o.key}
          type="button"
          role="radio"
          aria-checked={value === o.key}
          onClick={() => onChange(o.key)}
          className={`rounded-md px-2.5 py-1 text-xs font-medium transition-colors ${
            value === o.key ? "bg-white text-slate-900 shadow-sm" : "text-slate-500 hover:text-slate-800"}`}
        >
          {o.label}
          {counts && <span className="ml-1 tabular-nums text-slate-400">{counts[o.key]}</span>}
        </button>
      ))}
    </div>
  )
}

function ConfirmationBadge({ value }) {
  return value === "tentative"
    ? <span className="inline-flex rounded-full border border-dashed border-amber-400 bg-amber-50 px-2 py-0.5 text-[11px] font-semibold text-amber-700">Tentative</span>
    : <span className="inline-flex rounded-full bg-emerald-50 px-2 py-0.5 text-[11px] font-semibold text-emerald-700">Confirmed</span>
}

function EditRow({ s, onCancel, onSaved }) {
  const [appointment, setAppointment] = useState(s.appointment_date || "")
  const [transport, setTransport] = useState(s.transport || "")
  const [confirmation, setConfirmation] = useState(s.confirmation || "confirmed")
  const [saving, setSaving] = useState(false)
  const [error, setError] = useState("")

  const save = async () => {
    if (appointment && appointment < s.dispatch_date) { setError("Appointment can't be before the dispatch date."); return }
    setSaving(true)
    setError("")
    try {
      onSaved(await updateConsignmentMeta(s.id, { appointment_date: appointment, transport, confirmation }))
    } catch (e) {
      setError(e.message)
      setSaving(false)
    }
  }

  const cls = "w-full rounded-md border border-slate-300 px-2 py-1 text-xs focus:border-indigo-400 focus:outline-none focus:ring-2 focus:ring-indigo-100"
  return (
    <>
      <td className="px-3 py-2 align-top">
        <select value={transport} onChange={(e) => setTransport(e.target.value)} className={cls} aria-label="Transport">
          <option value="">—</option>
          {TRANSPORT_OPTIONS.map((t) => <option key={t} value={t}>{t}</option>)}
          {s.transport && !TRANSPORT_OPTIONS.includes(s.transport) && <option value={s.transport}>{s.transport}</option>}
        </select>
      </td>
      <td className="px-3 py-2 align-top">
        <input type="date" value={appointment} min={s.dispatch_date} onChange={(e) => setAppointment(e.target.value)} className={cls} aria-label="Appointment date" />
      </td>
      <td className="px-3 py-2 align-top">
        <select value={confirmation} onChange={(e) => setConfirmation(e.target.value)} className={cls} aria-label="Confirmation">
          <option value="confirmed">Confirmed</option>
          <option value="tentative">Tentative</option>
        </select>
        {error && <p className="mt-1 text-[11px] text-rose-600">{error}</p>}
      </td>
      <td className="px-3 py-2 align-top text-right whitespace-nowrap">
        <button type="button" onClick={save} disabled={saving}
          className="rounded-md bg-indigo-600 px-2.5 py-1 text-xs font-semibold text-white hover:bg-indigo-700 disabled:opacity-50">
          {saving ? "…" : "Save"}
        </button>
        <button type="button" onClick={onCancel} disabled={saving}
          className="ml-1 rounded-md px-2 py-1 text-xs text-slate-500 hover:bg-slate-100">
          Cancel
        </button>
      </td>
    </>
  )
}

export default function ConsignmentSchedule({ shipments, selectedId, onSelect, onUpdated }) {
  const [view, setView] = useState("upcoming")
  const [conf, setConf] = useState("all")
  const [editingId, setEditingId] = useState(null)

  const today = todayISO()

  const live = useMemo(() => {
    const graceStart = daysAgoISO(IN_TRANSIT_GRACE_DAYS)
    return shipments
      .filter((s) => (s.status === "scheduled" || s.status === "dispatched") && s.dispatch_date)
      .filter((s) => view === "all" || isUpcoming(s, today, graceStart))
      .sort((a, b) => a.dispatch_date.localeCompare(b.dispatch_date) || a.id - b.id)
  }, [shipments, view, today])

  const counts = useMemo(() => ({
    all: live.length,
    confirmed: live.filter((s) => s.confirmation !== "tentative").length,
    tentative: live.filter((s) => s.confirmation === "tentative").length,
  }), [live])

  const rows = conf === "all" ? live : live.filter((s) => (s.confirmation || "confirmed") === conf)
  const missingSlots = rows.filter((s) => !s.appointment_date).length
  // "Today" marker goes above the first row that ships today or later,
  // only when there are rows on both sides of it.
  const todayIdx = rows.findIndex((s) => s.dispatch_date >= today)

  const exportExcel = () => {
    const B = (v) => ({ v, bold: true })
    const blob = buildXlsx([{
      name: "Dispatch schedule",
      colWidths: [14, 24, 60, 16, 16, 13, 12, 8],
      rows: [
        [B("Dispatch date"), B("Platform"), B("Product"), B("Transport"), B("Appointment date"), B("Confirmation"), B("Status"), B("#")],
        ...rows.map((s) => [
          shortDate(s.dispatch_date),
          s.destination,
          linesOf(s).map((l) => `${l.qty} ${l.name}`).join(", "),
          s.transport || "",
          s.appointment_date ? shortDate(s.appointment_date) : "TBD",
          s.confirmation === "tentative" ? "Tentative" : "Confirmed",
          s.status === "scheduled" ? "Scheduled" : "Dispatched",
          s.id,
        ]),
      ],
    }])
    downloadBlob(blob, `dispatch-schedule-${today}.xlsx`)
  }

  const th = "px-3 py-2 text-left text-[11px] font-semibold uppercase tracking-wide text-white"

  return (
    <section className="overflow-hidden rounded-xl border border-slate-200 bg-white shadow-sm" aria-labelledby="schedule-title">
      <div className="flex flex-wrap items-end justify-between gap-3 border-b border-slate-100 px-4 py-3">
        <div>
          <h3 id="schedule-title" className="text-base font-bold text-slate-900">Dispatch Schedule</h3>
          <p className="text-xs text-slate-500">
            {rows.length} consignment{rows.length !== 1 ? "s" : ""}
            {missingSlots > 0 && <> · <span className="font-medium text-rose-600">{missingSlots} without an appointment</span></>}
          </p>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <Segmented label="Which consignments" options={VIEWS} value={view} onChange={setView} />
          <Segmented label="Confirmation" options={CONF_FILTERS} value={conf} onChange={setConf} counts={counts} />
          <button
            type="button"
            onClick={exportExcel}
            disabled={rows.length === 0}
            className="rounded-lg border border-slate-200 px-3 py-1.5 text-xs font-medium text-slate-600 hover:bg-slate-50 disabled:opacity-40"
          >
            ⬇ Excel
          </button>
        </div>
      </div>

      {rows.length === 0 ? (
        <p className="px-4 py-10 text-center text-sm text-slate-400">
          {view === "upcoming" ? "Nothing shipping or in transit right now. Switch to All to see past consignments." : "No consignments yet."}
        </p>
      ) : (
        // Scrolls sideways on its own on a phone, so the page never does.
        <div className="max-h-[70vh] overflow-auto">
          <table className="w-full min-w-[820px] text-sm">
            <thead className="sticky top-0 z-10 bg-indigo-800">
              <tr>
                <th className={`${th} w-28`}>Dispatch</th>
                <th className={`${th} w-44`}>Platform</th>
                <th className={th}>Products</th>
                <th className={`${th} w-36`}>Transport</th>
                <th className={`${th} w-32`}>Appointment</th>
                <th className={`${th} w-32`}>Confirmation</th>
                <th className="w-28 px-3 py-2"><span className="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              {rows.map((s, i) => {
                const lines = linesOf(s)
                const editing = editingId === s.id
                const tentative = s.confirmation === "tentative"
                return [
                  i === todayIdx && i > 0 && (
                    <tr key="today" aria-hidden="true">
                      <td colSpan={7} className="bg-indigo-50 px-3 py-1 text-[11px] font-semibold uppercase tracking-wide text-indigo-600">
                        Today · {shortDate(today)}
                      </td>
                    </tr>
                  ),
                  <tr
                    key={s.id}
                    onClick={editing ? undefined : () => onSelect(s.id)}
                    className={`border-t border-slate-100 align-top transition-colors ${
                      editing ? "bg-indigo-50/40" : "cursor-pointer hover:bg-slate-50"} ${
                      selectedId === s.id && !editing ? "bg-indigo-50" : ""} ${
                      tentative ? "border-l-4 border-l-amber-400" : "border-l-4 border-l-transparent"}`}
                  >
                    <td className="px-3 py-2">
                      <p className="font-semibold text-slate-900 whitespace-nowrap">{shortDate(s.dispatch_date)}</p>
                      <p className="text-[11px] text-slate-400">
                        {weekday(s.dispatch_date)} · {s.status === "scheduled" ? "Scheduled" : "Dispatched"}
                      </p>
                    </td>
                    <td className="px-3 py-2">
                      <button
                        type="button"
                        onClick={(e) => { e.stopPropagation(); onSelect(s.id) }}
                        className="text-left font-medium text-slate-900 hover:text-indigo-700 focus:outline-none focus-visible:underline"
                      >
                        {s.destination}
                      </button>
                      <p className="text-[11px] text-slate-400">#{s.id}</p>
                    </td>
                    <td className="px-3 py-2">
                      <ul className="space-y-0.5">
                        {lines.map((l, j) => (
                          <li key={j} className="text-slate-700">
                            <span className="inline-block min-w-[2.5rem] font-semibold tabular-nums text-slate-900">{l.qty}</span>
                            {l.name}
                          </li>
                        ))}
                      </ul>
                    </td>
                    {editing ? (
                      <EditRow
                        s={s}
                        onCancel={() => setEditingId(null)}
                        onSaved={(row) => { onUpdated(row); setEditingId(null) }}
                      />
                    ) : (
                      <>
                        <td className="px-3 py-2 text-slate-700">{s.transport || <span className="text-slate-300">—</span>}</td>
                        <td className={`px-3 py-2 ${s.appointment_date ? "" : "bg-rose-50"}`}>
                          {s.appointment_date
                            ? <span className="font-medium text-slate-900 whitespace-nowrap">{shortDate(s.appointment_date)}</span>
                            : <span className="font-semibold text-rose-600">TBD</span>}
                        </td>
                        <td className="px-3 py-2"><ConfirmationBadge value={s.confirmation} /></td>
                        <td className="px-3 py-2 text-right">
                          <button
                            type="button"
                            onClick={(e) => { e.stopPropagation(); setEditingId(s.id) }}
                            className="rounded-md border border-slate-200 px-2.5 py-1 text-xs font-medium text-slate-600 hover:bg-white"
                          >
                            Edit
                          </button>
                        </td>
                      </>
                    )}
                  </tr>,
                ]
              })}
            </tbody>
          </table>
        </div>
      )}
    </section>
  )
}
