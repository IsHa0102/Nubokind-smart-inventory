// Which city / fulfilment centre a consignment goes to (sql/012).
//
// The destination says the platform ("Blinkit Warehouse"); location says where
// on that platform ("Sonepat"). Shown together as "Blinkit Sonepat".
//
// Blinkit's feeder warehouses come from the Blinkit Stock On Hand export (the
// dashboard's Blinkit Inventory page). Add a new one here; the column is plain
// text, so no migration is needed. Any location typed under "Other…" also shows
// up in the dropdown afterwards, because the list is merged with what's saved.

export const PLATFORM_LOCATIONS = {
  blinkit: ["Faridabad", "Sonepat", "Hyderabad", "Bengaluru", "Mumbai"],
}

// Platform key for a destination name: "Blinkit Warehouse" → "blinkit".
export function platformKey(destination) {
  const d = String(destination || "").toLowerCase()
  if (d.includes("blinkit")) return "blinkit"
  if (d.includes("amazon")) return "amazon"
  if (/e-?shop/.test(d)) return "eshopbox"
  return ""
}

// Spellings and facility names → one city name. Blinkit's Sonepat feeder is
// listed as "Kundli Feeder" in their export and "Sonipat" / "Sonepath" on invoices.
const CITY_ALIASES = [
  [/^(kundli|sonipat|sonepath?|sonepat)\b/i, "Sonepat"],
  [/^(bengaluru|bangalore)\b/i, "Bengaluru"],
  [/^(gurugram|gurgaon)\b/i, "Gurgaon"],
  [/^mumbai\b/i, "Mumbai"],
  [/^hyderabad\b/i, "Hyderabad"],
  [/^faridabad\b/i, "Faridabad"],
]

const titleCase = (s) => s.toLowerCase().replace(/\b\w/g, (c) => c.toUpperCase())

// "BCPL - Faridabad Feeder" → "Faridabad", "Kundli Feeder" → "Sonepat",
// "Mumbai M12 - Feeder Warehouse" → "Mumbai".
export function cleanLocation(raw) {
  const s = String(raw || "")
    .replace(/^\s*BCPL\s*[-–]\s*/i, "")
    .replace(/[\s-]*\b(Feeder|Warehouse|WH)\b.*$/i, "")
    .trim()
  if (!s) return ""
  const hit = CITY_ALIASES.find(([re]) => re.test(s))
  return hit ? hit[1] : titleCase(s)
}

// Dropdown options for a destination: the platform's known list plus any
// location already saved on a consignment to the same platform.
export function locationOptions(destination, shipments = []) {
  const key = platformKey(destination)
  const known = PLATFORM_LOCATIONS[key] || []
  const saved = shipments
    .filter((s) => s.location && platformKey(s.destination) === key)
    .map((s) => s.location)
  return [...new Set([...known, ...saved])]
}

// "Blinkit Warehouse" → "Blinkit", "amazon warehouse" → "Amazon".
function platformName(destination) {
  const name = String(destination || "").replace(/\s*\b(warehouse|wh|fc)\b\s*/gi, " ").trim()
  if (!name) return String(destination || "")
  // Only fix all-lowercase names; leave "eShop" alone.
  return name === name.toLowerCase() ? name.charAt(0).toUpperCase() + name.slice(1) : name
}

// What to call a consignment's destination on screen: "Blinkit Sonepat", or
// the destination name as-is when no location is set.
export function placeLabel(destination, location) {
  if (!location) return destination || ""
  const platform = platformName(destination)
  // "eShop Gurgaon" + "Gurgaon" shouldn't read "eShop Gurgaon Gurgaon".
  return platform.toLowerCase().includes(location.toLowerCase()) ? platform : `${platform} ${location}`
}

// Location printed on a challan / R.O. / tax invoice, for the platforms that
// have more than one. "" when it can't be told.
export function detectLocation(platform, text) {
  if (platform !== "blinkit") return ""
  const t = String(text || "")

  // R.O.: the issuing feeder sits in the header, "BCPL - Faridabad Feeder".
  const ro = /BCPL\s*[-–]\s*([^\n]+)/i.exec(t)
  if (ro) return cleanLocation(ro[1])

  // Tax invoice / challan: the last city named in the ship-to block. Bill To
  // and Ship To sit side by side, so the ship-to city is the later mention.
  const start = Math.max(t.search(/ship\s*to|delivered\s*to/i), 0)
  const endRel = t.slice(start).search(/item\s*&\s*description|^#\s|product\s*description/im)
  const block = t.slice(start, endRel > 0 ? start + endRel : undefined)
  const cityRe = /\b(kundli|sonipat|sonepath?|sonepat|bengaluru|bangalore|gurugram|gurgaon|mumbai|hyderabad|faridabad)\b/gi
  const found = [...block.matchAll(cityRe)]
  return found.length ? cleanLocation(found[found.length - 1][1]) : ""
}
