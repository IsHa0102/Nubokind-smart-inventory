import { useEffect, useId, useRef, useState } from "react"

const labelOf = (p) => `${p.name}${p.item_code ? ` (${p.item_code})` : ""}`

/**
 * Type-to-search replacement for a product <select>. Every typed word must
 * appear in the name or item code, in any order. onChange gets the id as a
 * string, or "" when cleared.
 */
export default function ItemPicker({ id, products, value, onChange, placeholder, ariaLabel }) {
  const [open, setOpen] = useState(false)
  const [query, setQuery] = useState("")
  const [active, setActive] = useState(0)
  const inputRef = useRef(null)
  const activeRef = useRef(null)
  const listId = useId()

  const selected = products.find((p) => String(p.id) === String(value))
  const words = query.toLowerCase().split(/\s+/).filter(Boolean)
  const matches = products.filter((p) => {
    const text = labelOf(p).toLowerCase()
    return words.every((w) => text.includes(w))
  })

  useEffect(() => {
    if (open) activeRef.current?.scrollIntoView({ block: "nearest" })
  }, [open, active])

  const openList = () => {
    if (open) return
    setQuery("")
    setActive(Math.max(0, products.findIndex((p) => String(p.id) === String(value))))
    setOpen(true)
  }

  const choose = (nextId) => {
    onChange(nextId)
    inputRef.current?.blur()
  }

  const onKeyDown = (e) => {
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault()
      const step = e.key === "ArrowDown" ? 1 : -1
      setActive((i) => Math.max(0, Math.min(matches.length - 1, i + step)))
    } else if (e.key === "Enter") {
      e.preventDefault()
      if (matches[active]) choose(String(matches[active].id))
    } else if (e.key === "Escape") {
      inputRef.current?.blur()
    }
  }

  return (
    <div className="relative">
      <input
        ref={inputRef}
        id={id}
        type="text"
        role="combobox"
        aria-label={ariaLabel}
        aria-expanded={open}
        aria-controls={listId}
        aria-autocomplete="list"
        aria-activedescendant={open && matches[active] ? `${listId}-${matches[active].id}` : undefined}
        autoComplete="off"
        value={open ? query : selected ? labelOf(selected) : ""}
        placeholder={open && selected ? labelOf(selected) : placeholder}
        onFocus={openList}
        onBlur={() => setOpen(false)}
        onChange={(e) => { setQuery(e.target.value); setActive(0) }}
        onKeyDown={onKeyDown}
        className="w-full rounded-lg border border-slate-300 bg-white py-2 pl-3 pr-9 text-sm text-slate-800 placeholder-slate-500 focus:border-indigo-400 focus:outline-none focus:ring-2 focus:ring-indigo-100"
      />
      {value && (
        <button
          type="button"
          aria-label="Clear item"
          onMouseDown={(e) => e.preventDefault()}
          onClick={() => choose("")}
          className="absolute inset-y-0 right-0 px-3 text-sm text-slate-400 hover:text-slate-600"
        >
          ✕
        </button>
      )}
      {open && (
        // preventDefault keeps focus in the input, so blur can't close the list before the click lands
        <ul
          id={listId}
          role="listbox"
          onMouseDown={(e) => e.preventDefault()}
          className="absolute left-0 top-full z-40 mt-1 max-h-80 w-full overflow-y-auto rounded-lg border border-slate-200 bg-white py-1 shadow-xl"
        >
          {matches.length === 0 && (
            <li className="px-3 py-2 text-sm text-slate-500">
              {query.trim() ? `No items match "${query.trim()}"` : "No items to show"}
            </li>
          )}
          {matches.map((p, i) => (
            <li
              key={p.id}
              id={`${listId}-${p.id}`}
              ref={i === active ? activeRef : null}
              role="option"
              aria-selected={String(p.id) === String(value)}
              onMouseMove={() => { if (i !== active) setActive(i) }}
              onClick={() => choose(String(p.id))}
              className={`cursor-pointer px-3 py-2 text-sm ${i === active ? "bg-indigo-50" : ""} ${
                String(p.id) === String(value) ? "font-semibold text-indigo-700" : "text-slate-800"
              }`}
            >
              {p.name}
              {p.item_code && <span className="ml-2 font-mono text-xs font-normal text-slate-500">{p.item_code}</span>}
            </li>
          ))}
        </ul>
      )}
    </div>
  )
}
