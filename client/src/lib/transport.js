// Who carries a consignment to its destination (sql/010).
// Add a new carrier here; the column is plain text, so no migration is needed.
export const TRANSPORT_OPTIONS = ["Dinesh", "Amazon pickup", "Safe Express"]

// Default carrier for a destination. Same rule as the backfill in sql/010:
//   Amazon …            → Amazon pickup
//   eShop … Gurgaon     → Dinesh (our warehouse person delivers)
//   eShop … Mumbai      → Safe Express
//   eShop … Hyderabad   → Safe Express
//   eShop … Bangalore   → Safe Express
//   Blinkit … Faridabad → Dinesh
//   any other Blinkit   → Safe Express
// Anything else gets no default and is picked by hand. Matching on words, not
// exact names, so "Eshop Gurgaon", "eShopbox Gurugram" etc. all work. The
// location (sql/012) counts too: "Blinkit Warehouse" + "Faridabad" → Dinesh.
export function defaultTransport(destination, location = "") {
  const d = `${destination || ""} ${location || ""}`.trim().toLowerCase()
  if (!d) return ""
  if (d.includes("amazon")) return "Amazon pickup"
  const eshop = /e-?shop/.test(d)
  if (eshop && /gurgaon|gurugram/.test(d)) return "Dinesh"
  if (eshop && /mumbai|hyderabad|bangalore|bengaluru/.test(d)) return "Safe Express"
  if (d.includes("blinkit")) return d.includes("faridabad") ? "Dinesh" : "Safe Express"
  return ""
}
