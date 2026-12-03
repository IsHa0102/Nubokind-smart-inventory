import { useMemo, useState } from "react"
import { updateConsignmentMeta } from "../api/inventoryApi"
import { shortLineLabel } from "../lib/shipmentConfig"
import { TRANSPORT_OPTIONS } from "../lib/transport"
import { PLATFORM_LOCATIONS, locationOptions, placeLabel, platformKey } from "../lib/locations"
import LocationSelect from "./LocationSelect"
import { buildXlsx, downloadBlob } from "../lib/xlsx"

// Dispatch schedule: every live consignment (scheduled / dispatched, confirmed
// or tentative) as one row, in dispatch-date order. Mirrors the team's
// shared sheet: Dispatch date · Platform · Product · Transport · Appointment.
// Dispatch date, location, appointment, transport and confirmed/tentative can
// be edited in the row. Confirming deducts stock; switching to tentative
// returns it (sql/011). Moving the date moves no stock (sql/012). Quantities
// go through the full form.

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

// Dispatched without an appointment stays "in transit" this long, so a load
// whose slot was never entered doesn't vanish the day it leaves.
const IN_TRANSIT_GRACE_DAYS = 14

// Upcoming: not shipped yet. Every scheduled consignment, tentative ones
// included (a tentative one stays scheduled even after its date passes), plus
// anything dated today: it's marked dispatched, but pickup can be this evening.
const isUpcoming = (s, today) => s.status === "scheduled" || s.dispatch_date === today

// Dispatched on an earlier day: its date and confirmation are history now.
// Real stage first (sql/013 manual marks), then the date-based status.
const stageText = (s, today, tentativeText) =>
  s.received_at ? "Received"
    : s.loaded_at ? "Dispatched"
    : s.confirmation === "tentative" ? tentativeText
    : s.dispatch_date === today ? "Ships today"
    : s.status === "scheduled" ? "Scheduled"
    : "Not marked dispatched"
const hasLeft = (s, today) => s.status === "dispatched" && s.dispatch_date < today

// In transit: shipped on an earlier day, not landed. Slot still ahead, or
// recently shipped with no slot entered.
function isInTransit(s, today, graceStart) {
  if (!hasLeft(s, today)) return false
  if (s.appointment_date) return s.appointment_date >= today
  return s.dispatch_date >= graceStart
}

const linesOf = (s) =>
  (s.warehouse_planned_shipment_lines || []).map((l) => ({
    qty: l.quantity,
    name: shortLineLabel(l.sku_key, l.variant_key),
  }))

const VIEWS = [
  { key: "upcoming", label: "Upcoming" },
  { key: "transit", label: "In transit" },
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

function EditRow({ s, lines, today, shipments, onCancel, onSaved, onEditFull }) {
  const [dispatchDate, setDispatchDate] = useState(s.dispatch_date || "")
  const [location, setLocation] = useState(s.location || "")
  const [appointment, setAppointment] = useState(s.appointment_date || "")
  const [transport, setTransport] = useState(s.transport || "")
  const [confirmation, setConfirmation] = useState(s.confirmation || "confirmed")
  const [saving, setSaving] = useState(false)
  const [error, setError] = useState("")

  const was = s.confirmation || "confirmed"
  const left = hasLeft(s, today)
  const options = useMemo(() => locationOptions(s.destination, shipments), [s.destination, shipments])
  const save = async () => {
    if (!dispatchDate) { setError("Enter the dispatch date."); return }
    if (left && dispatchDate > today) { setError("Already dispatched, so the date can't be in the future."); return }
    if (appointment && appointment < dispatchDate) { setError("Appointment can't be before the dispatch date."); return }
    setSaving(true)
    setError("")
    try {
      onSaved(await updateConsignmentMeta(s.id, {
        dispatch_date: dispatchDate, location, appointment_date: appointment, transport, confirmation,
      }))
    } catch (e) {
      setError(e.message)
      setSaving(false)
    }
  }

  const cls = "w-full rounded-md border border-slate-300 px-2 py-1 text-xs focus:border-indigo-400 focus:outline-none focus:ring-2 focus:ring-indigo-100"
  return (
    <>
      <td className="px-3 py-2 align-top">
        <input type="date" value={dispatchDate} max={left ? today : undefined}
          onChange={(e) => setDispatchDate(e.target.value)} className={cls} aria-label="Dispatch date" />
        {dispatchDate !== s.dispatch_date && dispatchDate && (
          <p className="mt-1 text-[11px] text-slate-500">
            {confirmation === "tentative" ? "Moves the plan only." : "Moves the date only; stock stays deducted."}
          </p>
        )}
      </td>
      <td className="px-3 py-2 align-top">
        <p className="mb-1 text-xs font-medium text-slate-900">{s.destination}</p>
        <LocationSelect value={location} options={options} onChange={setLocation} className={cls}
          placeholder={options.length ? "Location…" : "Location (optional)"} />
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
      <td className="px-3 py-2 align-top">
        <select value={transport} onChange={(e) => setTransport(e.target.value)} className={cls} aria-label="Transport">
          <option value="">—</option>
          {TRANSPORT_OPTIONS.map((t) => <option key={t} value={t}>{t}</option>)}
          {s.transport && !TRANSPORT_OPTIONS.includes(s.transport) && <option value={s.transport}>{s.transport}</option>}
        </select>
      </td>
      <td className="px-3 py-2 align-top">
        <input type="date" value={appointment} min={dispatchDate || undefined} onChange={(e) => setAppointment(e.target.value)} className={cls} aria-label="Appointment date" />
      </td>
      <td className="px-3 py-2 align-top">
        <select value={confirmation} onChange={(e) => setConfirmation(e.target.value)} className={cls} aria-label="Confirmation">
          <option value="confirmed">Confirmed</option>
          <option value="tentative" disabled={left}>Tentative</option>
        </select>
        {confirmation !== was && (
          <p className="mt-1 text-[11px] font-medium text-amber-700">
            {confirmation === "confirmed" ? "Saving deducts its stock now." : "Saving returns its stock."}
          </p>
        )}
        {error && <p className="mt-1 text-[11px] text-rose-600">{error}</p>}
      </td>
      <td className="px-3 py-2 align-top text-right whitespace-nowrap">
        <button type="button" onClick={save} disabled={saving}
          className="rounded-md bg-indigo-600 px-2.5 py-1 text-xs font-semibold text-white hover:bg-indigo-700 disabled:opacity-50">
          {saving ? "…" : confirmation === "confirmed" && was === "tentative" ? "Confirm" : "Save"}
        </button>
        <button type="button" onClick={onCancel} disabled={saving}
          className="ml-1 rounded-md px-2 py-1 text-xs text-slate-500 hover:bg-slate-100">
          Cancel
        </button>
        <button type="button" onClick={() => onEditFull(s.id)} disabled={saving}
          className="mt-1.5 block w-full text-right text-[11px] font-medium text-indigo-600 hover:text-indigo-800">
          Change quantities →
        </button>
      </td>
    </>
  )
}

export default function ConsignmentSchedule({ shipments, selectedId, onSelect, onUpdated, onEditFull }) {
  const [view, setView] = useState("upcoming")
  const [conf, setConf] = useState("all")
  const [editingId, setEditingId] = useState(null)
  const [notice, setNotice] = useState("")

  const handleSaved = ({ row, result }, prev) => {
    onUpdated(row)
    setEditingId(null)
    const before = prev.confirmation || "confirmed"
    const n = result.entries_written
    const items = `${n} item${n !== 1 ? "s" : ""}`
    const short = result.short?.length ? ` ⚠ Short: ${result.short.map((x) => `${x.name} ${x.stock}`).join(", ")}.` : ""
    const moved = row.dispatch_date !== prev.dispatch_date ? ` Now ships ${shortDate(row.dispatch_date)}.` : ""
    setNotice(
      (before === "tentative" && row.confirmation === "confirmed" ? `✓ #${row.id} confirmed — ${items} deducted from stock.${short}`
      : before !== "tentative" && row.confirmation === "tentative" ? `✓ #${row.id} is now tentative — ${items} returned to stock.`
      : `✓ #${row.id} updated.`) + moved
    )
  }

  const today = todayISO()

  const { byView, viewCounts } = useMemo(() => {
    const graceStart = daysAgoISO(IN_TRANSIT_GRACE_DAYS)
    const all = shipments
      .filter((s) => (s.status === "scheduled" || s.status === "dispatched") && s.dispatch_date)
      .sort((a, b) => a.dispatch_date.localeCompare(b.dispatch_date) || a.id - b.id)
    const byView = {
      upcoming: all.filter((s) => isUpcoming(s, today)),
      transit: all.filter((s) => isInTransit(s, today, graceStart)),
      all,
    }
    return {
      byView,
      viewCounts: { upcoming: byView.upcoming.length, transit: byView.transit.length, all: all.length },
    }
  }, [shipments, today])
  const live = byView[view]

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
          placeLabel(s.destination, s.location),
          linesOf(s).map((l) => `${l.qty} ${l.name}`).join(", "),
          s.transport || "",
          s.appointment_date ? shortDate(s.appointment_date) : "TBD",
          s.confirmation === "tentative" ? "Tentative" : "Confirmed",
          stageText(s, today, "Not deducted"),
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
          <Segmented label="Which consignments" options={VIEWS} value={view} onChange={setView} counts={viewCounts} />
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

      {notice && (
        <p className={`border-b px-4 py-2 text-xs font-medium ${notice.includes("⚠") ? "border-amber-100 bg-amber-50 text-amber-800" : "border-emerald-100 bg-emerald-50 text-emerald-700"}`}>
          {notice}
        </p>
      )}

      {rows.length === 0 ? (
        <p className="px-4 py-10 text-center text-sm text-slate-400">
          {view === "upcoming" ? "Nothing waiting to ship."
            : view === "transit" ? "Nothing in transit right now."
            : "No consignments yet."}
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
                    {!editing && <>
                    <td className="px-3 py-2">
                      <p className="font-semibold text-slate-900 whitespace-nowrap">{shortDate(s.dispatch_date)}</p>
                      <p className="text-[11px] text-slate-400">
                        {weekday(s.dispatch_date)} · {stageText(s, today, "No stock deducted")}
                      </p>
                    </td>
                    <td className="px-3 py-2">
                      <button
                        type="button"
                        onClick={(e) => { e.stopPropagation(); onSelect(s.id) }}
                        className="text-left font-medium text-slate-900 hover:text-indigo-700 focus:outline-none focus-visible:underline"
                      >
                        {placeLabel(s.destination, s.location)}
                      </button>
                      <p className="text-[11px] text-slate-400">
                        #{s.id}{s.location ? <> · {s.destination}</> : PLATFORM_LOCATIONS[platformKey(s.destination)] && <> · <span className="text-rose-500">no location</span></>}
                      </p>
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
                    </>}
                    {editing ? (
                      <EditRow
                        s={s}
                        lines={lines}
                        today={today}
                        shipments={shipments}
                        onCancel={() => setEditingId(null)}
                        onSaved={(res) => handleSaved(res, s)}
                        onEditFull={(id) => { setEditingId(null); onEditFull(id) }}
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
