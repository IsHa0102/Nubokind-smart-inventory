import { useState } from "react"

const OTHER = "__other__"

// Location dropdown with an "Other…" escape hatch for a city not on the list.
// A value typed there is saved as-is and shows in the list from then on
// (locationOptions merges saved values in).
export default function LocationSelect({ value, options, onChange, className = "", id, placeholder = "Select location…" }) {
  const known = !value || options.includes(value)
  const [typing, setTyping] = useState(!known)

  if (typing) {
    return (
      <div className="flex gap-1">
        <input
          id={id}
          autoFocus
          value={value}
          onChange={(e) => onChange(e.target.value)}
          placeholder="City or warehouse"
          aria-label="Location"
          className={className}
        />
        {options.length > 0 && (
          <button
            type="button"
            onClick={() => { setTyping(false); if (!options.includes(value)) onChange("") }}
            className="shrink-0 rounded-md px-2 text-xs text-slate-500 hover:bg-slate-100"
            title="Back to the list"
          >
            List
          </button>
        )}
      </div>
    )
  }

  return (
    <select
      id={id}
      value={value}
      onChange={(e) => (e.target.value === OTHER ? (setTyping(true), onChange("")) : onChange(e.target.value))}
      aria-label="Location"
      className={className}
    >
      <option value="">{placeholder}</option>
      {options.map((o) => <option key={o} value={o}>{o}</option>)}
      <option value={OTHER}>Other…</option>
    </select>
  )
}
