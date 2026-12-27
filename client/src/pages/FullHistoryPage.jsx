import { useEffect, useMemo, useState } from "react"
import { Link, useSearchParams } from "react-router-dom"
import { fetchInventoryEntries, fetchProducts, deleteInventoryEntry } from "../api/inventoryApi"
import ItemLedger from "../components/ItemLedger"

const formatDate = (value) => {
  const date = new Date(value)
  return new Intl.DateTimeFormat("en-GB", {
    day: "2-digit",
    month: "short",
    hour: "2-digit",
    minute: "2-digit",
    hour12: false,
  }).format(date)
}

const getSignedQuantity = (entry) => {
  if (entry.type === "add") return `+${entry.quantity}`
  if (entry.type === "remove" || entry.type === "shipment") return `-${entry.quantity}`
  return `=${entry.quantity}`
}

// Images are full Supabase public URLs — just render them directly
function ImageModal({ images, onClose }) {
  const [current, setCurrent] = useState(0)
  const [errored, setErrored] = useState({})

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/80 backdrop-blur-sm"
      onClick={onClose}
    >
      <div
        className="relative mx-4 w-full max-w-xl rounded-2xl bg-white shadow-2xl overflow-hidden"
        onClick={(e) => e.stopPropagation()}
      >
        {/* Header */}
        <div className="flex items-center justify-between border-b border-slate-100 px-5 py-3">
          <h3 className="text-sm font-semibold text-slate-800">
            Image {current + 1} of {images.length}
          </h3>
          <button
            onClick={onClose}
            className="flex h-8 w-8 items-center justify-center rounded-full bg-slate-100 text-slate-500 hover:bg-slate-200 text-sm"
          >
            ✕
          </button>
        </div>

        {/* Image viewer */}
        <div className="flex items-center justify-center bg-slate-900 min-h-[300px] max-h-[60vh]">
          {errored[current] ? (
            <div className="text-center text-slate-400 p-8">
              <div className="text-4xl mb-2">🖼️</div>
              <p className="text-xs mt-1 text-slate-500">Could not load image</p>
            </div>
          ) : (
            <img
              key={current}
              src={images[current]}
              alt={`Image ${current + 1}`}
              className="max-h-[60vh] max-w-full object-contain"
              onError={() => setErrored((prev) => ({ ...prev, [current]: true }))}
            />
          )}
        </div>

        {/* Navigation */}
        {images.length > 1 && (
          <div className="border-t border-slate-100 px-5 py-3 flex items-center gap-2">
            <button
              onClick={() => setCurrent((c) => Math.max(0, c - 1))}
              disabled={current === 0}
              className="rounded-lg border border-slate-200 px-3 py-1 text-xs disabled:opacity-40 hover:bg-slate-50"
            >
              ← Prev
            </button>
            <div className="flex flex-1 justify-center gap-1">
              {images.map((_, i) => (
                <button
                  key={i}
                  onClick={() => setCurrent(i)}
                  className={`h-2 w-2 rounded-full transition ${
                    i === current ? "bg-indigo-500" : "bg-slate-300 hover:bg-slate-400"
                  }`}
                />
              ))}
            </div>
            <button
              onClick={() => setCurrent((c) => Math.min(images.length - 1, c + 1))}
              disabled={current === images.length - 1}
              className="rounded-lg border border-slate-200 px-3 py-1 text-xs disabled:opacity-40 hover:bg-slate-50"
            >
              Next →
            </button>
          </div>
        )}
      </div>
    </div>
  )
}

function AllEntries({ products }) {
  const [entries, setEntries] = useState([])
  const [loading, setLoading] = useState(true)
  const [meta, setMeta] = useState({ total: 0, page: 1, limit: 25, totalPages: 1 })
  const [filters, setFilters] = useState({
    productId: "",
    type: "",
    from: "",
    to: "",
    page: 1,
    limit: 25,
  })
  const [lightboxImages, setLightboxImages] = useState(null)
  const [deletingId, setDeletingId] = useState(null)
  const [confirmId, setConfirmId] = useState(null)
  const [selectedIds, setSelectedIds] = useState(new Set())
  const [bulkDeleting, setBulkDeleting] = useState(false)

  const handleDelete = async (id) => {
    setDeletingId(id)
    try {
      await deleteInventoryEntry(id)
      setEntries((prev) => prev.filter((e) => e.id !== id))
      setMeta((prev) => ({ ...prev, total: prev.total - 1 }))
      setSelectedIds((prev) => { const next = new Set(prev); next.delete(id); return next })
    } catch (err) {
      alert(err?.message || "Failed to delete entry. Please try again.")
    } finally {
      setDeletingId(null)
      setConfirmId(null)
    }
  }

  const handleBulkDelete = async () => {
    const ids = [...selectedIds]
    if (!window.confirm(`Delete ${ids.length} entr${ids.length === 1 ? "y" : "ies"}? This cannot be undone.`)) return
    setBulkDeleting(true)
    try {
      await Promise.all(ids.map((id) => deleteInventoryEntry(id)))
      setEntries((prev) => prev.filter((e) => !selectedIds.has(e.id)))
      setMeta((prev) => ({ ...prev, total: prev.total - ids.length }))
      setSelectedIds(new Set())
    } catch (err) {
      alert(err?.message || "Failed to delete some entries. Please try again.")
    } finally {
      setBulkDeleting(false)
    }
  }

  const toggleSelect = (id) => {
    setSelectedIds((prev) => {
      const next = new Set(prev)
      next.has(id) ? next.delete(id) : next.add(id)
      return next
    })
  }

  // Entries created by a consignment can only change through the consignment
  // (edit / cancel), so they can't be selected or deleted here.
  const deletable = entries.filter((e) => !e.consignment_id)
  const allSelected = deletable.length > 0 && deletable.every((e) => selectedIds.has(e.id))
  const someSelected = deletable.some((e) => selectedIds.has(e.id))

  const toggleSelectAll = () => {
    if (allSelected) {
      setSelectedIds(new Set())
    } else {
      setSelectedIds(new Set(deletable.map((e) => e.id)))
    }
  }

  useEffect(() => {
    const load = async () => {
      setLoading(true)
      setSelectedIds(new Set())
      try {
        const payload = { page: filters.page, limit: filters.limit }
        if (filters.productId) payload.productId = filters.productId
        if (filters.type) payload.type = filters.type
        if (filters.from) payload.from = filters.from
        if (filters.to) payload.to = filters.to
        const response = await fetchInventoryEntries(payload)
        setEntries(response.items || [])
        setMeta({
          total: response.total || 0,
          page: response.page || 1,
          limit: response.limit || 25,
          totalPages: response.totalPages || 1,
        })
      } finally {
        setLoading(false)
      }
    }
    load()
  }, [filters])

  const hasEntries = useMemo(() => entries.length > 0, [entries])

  const updateFilter = (name, value) => {
    setFilters((prev) => ({ ...prev, [name]: value, page: 1 }))
  }

  return (
    <div className="space-y-4">
      {/* ── Filters ── */}
      <div className="grid gap-3 rounded-xl border border-slate-200 bg-white p-4 shadow-sm md:grid-cols-2 xl:grid-cols-4">
        <select
          value={filters.productId}
          onChange={(e) => updateFilter("productId", e.target.value)}
          className="rounded-lg border border-slate-300 px-3 py-2 text-sm"
        >
          <option value="">All products</option>
          {products.map((item) => (
            <option key={item.id} value={item.id}>{item.name}</option>
          ))}
        </select>

        <select
          value={filters.type}
          onChange={(e) => updateFilter("type", e.target.value)}
          className="rounded-lg border border-slate-300 px-3 py-2 text-sm"
        >
          <option value="">All types</option>
          <option value="add">Add</option>
          <option value="shipment">Shipment</option>
          <option value="remove">Remove (legacy)</option>
          <option value="adjustment">Recount</option>
        </select>

        {/* Fix 2: Date inputs with visible labels */}
        <div className="flex flex-col gap-1">
          <label className="text-xs font-medium text-slate-500">From date</label>
          <input
            type="date"
            value={filters.from}
            onChange={(e) => updateFilter("from", e.target.value)}
            className="rounded-lg border border-slate-300 px-3 py-2 text-sm"
          />
        </div>

        <div className="flex flex-col gap-1">
          <label className="text-xs font-medium text-slate-500">To date</label>
          <input
            type="date"
            value={filters.to}
            onChange={(e) => updateFilter("to", e.target.value)}
            className="rounded-lg border border-slate-300 px-3 py-2 text-sm"
          />
        </div>
      </div>

      {/* ── Bulk action toolbar ── */}
      {someSelected && (
        <div className="flex items-center gap-3 rounded-lg border border-rose-200 bg-rose-50 px-4 py-2.5">
          <span className="text-sm text-rose-700 font-medium">{selectedIds.size} selected</span>
          <button
            onClick={handleBulkDelete}
            disabled={bulkDeleting}
            className="rounded-lg bg-rose-600 px-3 py-1.5 text-xs font-semibold text-white hover:bg-rose-700 disabled:opacity-50 transition-colors"
          >
            {bulkDeleting ? "Deleting…" : `Delete selected (${selectedIds.size})`}
          </button>
          <button
            onClick={() => setSelectedIds(new Set())}
            className="text-xs text-rose-500 hover:text-rose-700 transition-colors"
          >
            Clear selection
          </button>
        </div>
      )}

      {/* ── Table ── Fix 5: spreadsheet/compact style */}
      <section className="rounded-xl border border-slate-200 bg-white shadow-sm">
        {loading ? (
          <p className="px-4 py-6 text-sm text-slate-500">Loading history...</p>
        ) : !hasEntries ? (
          <p className="px-4 py-6 text-sm text-slate-500">No entries found</p>
        ) : (
          <div className="overflow-x-auto">
            <table className="min-w-full border-collapse text-sm">
              <thead>
                <tr className="border-b border-slate-300 bg-slate-100">
                  <th className="border-r border-slate-200 px-3 py-2">
                    <input
                      type="checkbox"
                      checked={allSelected}
                      ref={(el) => { if (el) el.indeterminate = someSelected && !allSelected }}
                      onChange={toggleSelectAll}
                      className="cursor-pointer"
                    />
                  </th>
                  <th className="border-r border-slate-200 px-3 py-2 text-left text-xs font-semibold uppercase tracking-wide text-slate-600 whitespace-nowrap">Date</th>
                  <th className="border-r border-slate-200 px-3 py-2 text-left text-xs font-semibold uppercase tracking-wide text-slate-600 whitespace-nowrap">Item Name</th>
                  <th className="border-r border-slate-200 px-3 py-2 text-left text-xs font-semibold uppercase tracking-wide text-slate-600 whitespace-nowrap">Type</th>
                  <th className="border-r border-slate-200 px-3 py-2 text-right text-xs font-semibold uppercase tracking-wide text-slate-600 whitespace-nowrap">Qty</th>
                  <th className="border-r border-slate-200 px-3 py-2 text-right text-xs font-semibold uppercase tracking-wide text-slate-600 whitespace-nowrap">Before</th>
                  <th className="border-r border-slate-200 px-3 py-2 text-right text-xs font-semibold uppercase tracking-wide text-slate-600 whitespace-nowrap">After</th>
                  <th className="border-r border-slate-200 px-3 py-2 text-left text-xs font-semibold uppercase tracking-wide text-slate-600 whitespace-nowrap">From</th>
                  <th className="border-r border-slate-200 px-3 py-2 text-left text-xs font-semibold uppercase tracking-wide text-slate-600 whitespace-nowrap">To</th>
                  <th className="border-r border-slate-200 px-3 py-2 text-left text-xs font-semibold uppercase tracking-wide text-slate-600 whitespace-nowrap">Remarks</th>
                  <th className="px-3 py-2 text-left text-xs font-semibold uppercase tracking-wide text-slate-600 whitespace-nowrap">Images</th>
                  <th className="px-3 py-2 text-left text-xs font-semibold uppercase tracking-wide text-slate-600 whitespace-nowrap"></th>
                </tr>
              </thead>
              <tbody>
                {entries.map((entry, idx) => {
                  const typeLabel =
                    entry.type === "add" ? "Add"
                    : entry.type === "shipment" ? "Shipment"
                    : entry.type === "remove" ? "Remove"
                    : "Recount"
                  const typeColor =
                    entry.type === "add"
                      ? "text-emerald-700 bg-emerald-50 border border-emerald-200"
                      : entry.type === "shipment" || entry.type === "remove"
                      ? "text-rose-700 bg-rose-50 border border-rose-200"
                      : "text-amber-700 bg-amber-50 border border-amber-200"
                  const qty = getSignedQuantity(entry)
                  const rowBg = idx % 2 === 0 ? "bg-white" : "bg-slate-50/60"
                  return (
                    <tr key={entry.id} className={`${rowBg} hover:bg-indigo-50/40 border-b border-slate-200 transition-colors`}>
                      <td className="border-r border-slate-200 px-3 py-1.5">
                        {!entry.consignment_id && (
                          <input
                            type="checkbox"
                            checked={selectedIds.has(entry.id)}
                            onChange={() => toggleSelect(entry.id)}
                            className="cursor-pointer"
                          />
                        )}
                      </td>
                      <td className="border-r border-slate-200 px-3 py-1.5 text-xs text-slate-500 whitespace-nowrap tabular-nums">
                        {formatDate(entry.created_at)}
                      </td>
                      <td className="border-r border-slate-200 px-3 py-1.5 font-medium text-slate-900 min-w-[160px]">
                        {entry.product_name}
                      </td>
                      <td className="border-r border-slate-200 px-3 py-1.5">
                        <div className="flex flex-col items-start gap-1">
                          <span className={`inline-flex rounded px-1.5 py-0.5 text-xs font-semibold ${typeColor}`}>
                            {typeLabel}
                          </span>
                          {entry.consignment_id && (
                            <Link
                              to={`/planned-shipments?id=${entry.consignment_id}`}
                              className="whitespace-nowrap rounded bg-indigo-50 px-1.5 py-0.5 text-[11px] font-semibold text-indigo-700 border border-indigo-200 hover:bg-indigo-100"
                            >
                              Consignment #{entry.consignment_id}
                            </Link>
                          )}
                        </div>
                      </td>
                      <td className="border-r border-slate-200 px-3 py-1.5 text-right tabular-nums font-semibold text-slate-800 whitespace-nowrap">
                        {qty}
                      </td>
                      <td className="border-r border-slate-200 px-3 py-1.5 text-right tabular-nums text-xs text-slate-500 whitespace-nowrap">
                        {entry.stock_before ?? <span className="text-slate-300">—</span>}
                      </td>
                      <td className="border-r border-slate-200 px-3 py-1.5 text-right tabular-nums text-xs font-medium text-slate-700 whitespace-nowrap">
                        {entry.stock_after ?? <span className="text-slate-300">—</span>}
                      </td>
                      <td className="border-r border-slate-200 px-3 py-1.5 text-xs text-slate-600 whitespace-nowrap">
                        {entry.source || <span className="text-slate-300">—</span>}
                      </td>
                      <td className="border-r border-slate-200 px-3 py-1.5 text-xs text-slate-600 whitespace-nowrap">
                        {entry.destination || <span className="text-slate-300">—</span>}
                      </td>
                      <td className="border-r border-slate-200 px-3 py-1.5 text-xs text-slate-600 max-w-[200px] truncate">
                        {entry.remarks || <span className="text-slate-300">—</span>}
                      </td>
                      {/* Fix 4: clickable image viewer */}
                      <td className="px-3 py-1.5">
                        {entry.images?.length > 0 ? (
                          <button
                            onClick={() => setLightboxImages(entry.images)}
                            className="flex items-center gap-1 rounded-md border border-slate-200 bg-white px-2 py-1 text-xs font-medium text-indigo-600 hover:bg-indigo-50 hover:border-indigo-200 transition-colors whitespace-nowrap"
                          >
                            <span>📎</span>
                            <span>{entry.images.length} file{entry.images.length > 1 ? "s" : ""}</span>
                          </button>
                        ) : (
                          <span className="text-slate-300 text-xs">—</span>
                        )}
                      </td>
                      {/* Delete */}
                      <td className="px-3 py-1.5">
                        {entry.consignment_id ? (
                          <span
                            title="Part of a consignment — edit or cancel the consignment to change it"
                            className="text-[11px] text-slate-400 whitespace-nowrap"
                          >
                            🔒 via consignment
                          </span>
                        ) : confirmId === entry.id ? (
                          <div className="flex items-center gap-1 whitespace-nowrap">
                            <button
                              onClick={() => handleDelete(entry.id)}
                              disabled={deletingId === entry.id}
                              className="rounded px-2 py-1 text-xs font-semibold bg-red-500 text-white hover:bg-red-600 disabled:opacity-50 transition-colors"
                            >
                              {deletingId === entry.id ? "..." : "Yes"}
                            </button>
                            <button
                              onClick={() => setConfirmId(null)}
                              className="rounded px-2 py-1 text-xs font-medium bg-slate-100 text-slate-600 hover:bg-slate-200 transition-colors"
                            >
                              No
                            </button>
                          </div>
                        ) : (
                          <button
                            onClick={() => setConfirmId(entry.id)}
                            className="rounded px-2 py-1 text-xs font-medium text-rose-500 hover:bg-rose-50 border border-transparent hover:border-rose-200 transition-colors"
                          >
                            Delete
                          </button>
                        )}
                      </td>
                    </tr>
                  )
                })}
              </tbody>
            </table>
          </div>
        )}

        {/* Pagination */}
        <div className="flex flex-col gap-3 border-t border-slate-100 px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
          <div className="flex items-center gap-3">
            <p className="text-sm text-slate-500">
              Page {meta.page} of {meta.totalPages} &nbsp;·&nbsp; {meta.total} entries
            </p>
            <select
              value={filters.limit}
              onChange={(e) => setFilters((prev) => ({ ...prev, limit: Number(e.target.value), page: 1 }))}
              className="rounded border border-slate-300 px-2 py-1 text-xs"
            >
              <option value={25}>25 / page</option>
              <option value={50}>50 / page</option>
              <option value={100}>100 / page</option>
            </select>
          </div>
          <div className="flex gap-2">
            <button
              type="button"
              disabled={meta.page <= 1}
              onClick={() => setFilters((prev) => ({ ...prev, page: prev.page - 1 }))}
              className="rounded border border-slate-300 px-3 py-1.5 text-sm disabled:cursor-not-allowed disabled:opacity-50"
            >
              ← Prev
            </button>
            <button
              type="button"
              disabled={meta.page >= meta.totalPages}
              onClick={() => setFilters((prev) => ({ ...prev, page: prev.page + 1 }))}
              className="rounded border border-slate-300 px-3 py-1.5 text-sm disabled:cursor-not-allowed disabled:opacity-50"
            >
              Next →
            </button>
          </div>
        </div>
      </section>

      {/* Fix 4: Image lightbox modal */}
      {lightboxImages && (
        <ImageModal images={lightboxImages} onClose={() => setLightboxImages(null)} />
      )}
    </div>
  )
}

const TABS = [["item", "By item"], ["all", "All entries"]]

// ?item=<id> opens that item's date-wise history (linked from Inventory).
function FullHistoryPage() {
  const [products, setProducts] = useState([])
  const [error, setError] = useState("")
  const [params, setParams] = useSearchParams()
  const tab = params.get("tab") === "all" ? "all" : "item"
  const itemId = params.get("item") || ""

  useEffect(() => {
    fetchProducts()
      .then((data) => setProducts([...data].sort((a, b) => a.name.localeCompare(b.name))))
      .catch((e) => setError(e.message))
  }, [])

  return (
    <div className="space-y-4">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <h2 className="text-2xl font-bold text-slate-900">Inventory History</h2>
        <div className="flex gap-1 rounded-lg bg-slate-100 p-1">
          {TABS.map(([key, label]) => (
            <button
              key={key}
              type="button"
              aria-pressed={tab === key}
              onClick={() => setParams({ tab: key, ...(itemId ? { item: itemId } : {}) })}
              className={`rounded-md px-3 py-1.5 text-sm font-medium transition-colors ${
                tab === key ? "bg-white text-slate-900 shadow-sm" : "text-slate-600 hover:text-slate-900"
              }`}
            >
              {label}
            </button>
          ))}
        </div>
      </div>

      {error && <div className="rounded-lg border border-red-200 bg-red-50 px-4 py-3 text-sm text-red-700">Couldn't load items: {error}</div>}

      {tab === "all" ? <AllEntries products={products} /> : (
        <>
          <label className="block max-w-xl">
            <span className="text-sm font-medium text-slate-700">Item / SKU</span>
            <select
              value={itemId}
              onChange={(e) => setParams(e.target.value ? { item: e.target.value } : {})}
              className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm"
            >
              <option value="">Select an item to see its history</option>
              {products.map((p) => (
                <option key={p.id} value={p.id}>{p.name}{p.item_code ? ` (${p.item_code})` : ""}</option>
              ))}
            </select>
          </label>
          {itemId && <ItemLedger key={itemId} productId={itemId} />}
        </>
      )}
    </div>
  )
}

export default FullHistoryPage
