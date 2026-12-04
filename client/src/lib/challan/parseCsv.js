// Consignment CSV → the same draft shape parseChallanItems() returns, so the
// challan review table (product matching, colour picking, learned aliases)
// handles it unchanged. Pure, no I/O.
//
// The file is the one we hand Eshopbox for a website consignment:
//
//   Product ID*,Quantity*
//   Flashcard kit,360
//   ele teether green pink,15
//
// Product names are free text ("orbi teether blue", "bookset"), so each line
// goes through matchRow()'s keyword + colour rules and is shown for checking
// before anything is used. The filename carries what the file itself does not:
//
//   Mumbai_Consignment_8_dec_1110.csv  → city Mumbai, dispatch 8 Dec, 1110 units
//
// A filename total that disagrees with the rows is warned, never silently fixed.

const MONTHS_SHORT = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
const pad = (n) => String(n).padStart(2, "0")

// One CSV line → cells. Handles quoted cells with commas and doubled quotes.
export function splitCsvLine(line) {
  const out = []
  let cur = ""
  let quoted = false
  for (let i = 0; i < line.length; i++) {
    const ch = line[i]
    if (quoted) {
      if (ch === '"' && line[i + 1] === '"') { cur += '"'; i++ }
      else if (ch === '"') quoted = false
      else cur += ch
    } else if (ch === '"') quoted = true
    else if (ch === ",") { out.push(cur); cur = "" }
    else cur += ch
  }
  out.push(cur)
  return out.map((c) => c.trim())
}

const norm = (s) => String(s ?? "").toLowerCase().replace(/[*\s]+/g, " ").trim()

// "8_dec", "30 sept", "Dec08" → ISO date. The filename has no year: take the
// year that puts the date closest to today (a December upload of "2_jan" is
// next January, a "30_sept" file uploaded in December is this past September).
export function dateFromFilename(name, today = new Date()) {
  const base = String(name).replace(/\.[^.]+$/, "")
  const m = /(?:^|[^a-z0-9])(\d{1,2})[\s_-]*([a-z]{3,9})(?=$|[^a-z])/i.exec(base)
    || /(?:^|[^a-z])([a-z]{3,9})[\s_-]*(\d{1,2})(?=$|\D)/i.exec(base)
  if (!m) return ""
  const [day, monthWord] = /^\d/.test(m[1]) ? [Number(m[1]), m[2]] : [Number(m[2]), m[1]]
  const month = MONTHS_SHORT.indexOf(monthWord.slice(0, 3).toLowerCase()) + 1
  if (!month || day < 1 || day > 31) return ""
  const y0 = today.getFullYear()
  const candidates = [y0 - 1, y0, y0 + 1].map((y) => new Date(y, month - 1, day))
  const best = candidates.reduce((a, b) => (Math.abs(b - today) < Math.abs(a - today) ? b : a))
  return `${best.getFullYear()}-${pad(month)}-${pad(day)}`
}

// Last whole number in the filename after the date: "…_8_dec_1110" → 1110.
// Ignores Windows' " - Copy" / " (2)" suffixes.
export function totalFromFilename(name) {
  const base = String(name).replace(/\.[^.]+$/, "").replace(/\s*(-\s*copy|\(\d+\))\s*$/i, "")
  const m = /[_\s-](\d{2,6})$/.exec(base)
  return m ? Number(m[1]) : null
}

// text: the file's contents; fileName: used for date, city and total.
// → { platform, text, reference, challanDate, boxes, hints, printedTotal, rows, error }
export function parseConsignmentCsv(text, fileName = "", today = new Date()) {
  const fail = (error) => ({ platform: "eshopbox", text: fileName, reference: "", challanDate: "", boxes: null, hints: [], printedTotal: null, rows: [], error })

  const lines = String(text).replace(new RegExp("^" + String.fromCharCode(0xfeff)), "").split(/\r?\n/).filter((l) => l.trim())
  if (!lines.length) return fail("The file is empty.")

  const header = splitCsvLine(lines[0]).map(norm)
  const nameCol = header.findIndex((h) => /^(product( id| name)?|sku|item|description)$/.test(h))
  const qtyCol = header.findIndex((h) => /^(quantity|qty)$/.test(h))
  if (nameCol < 0 || qtyCol < 0) {
    return fail(`Expected "Product ID*" and "Quantity*" columns; found: ${splitCsvLine(lines[0]).join(", ")}`)
  }

  const hints = []
  const rows = []
  lines.slice(1).forEach((line, i) => {
    const cells = splitCsvLine(line)
    const description = cells[nameCol] || ""
    const raw = cells[qtyCol] || ""
    if (!description && !raw) return
    // Excel re-saves big numbers as "1.11E+03"; refuse anything not a plain whole number.
    const quantity = /^\d{1,3}(,\d{3})*$|^\d+$/.test(raw) ? Number(raw.replace(/,/g, "")) : NaN
    if (!description || !Number.isInteger(quantity) || quantity <= 0) {
      hints.push(`⚠ Row ${i + 2} skipped: "${description}" with quantity "${raw}" isn't a product and a whole number.`)
      return
    }
    rows.push({ description, quantity, itemCode: "" })
  })
  if (!rows.length) return { ...fail("Found the columns but no product rows."), hints }

  const challanDate = dateFromFilename(fileName, today)
  if (challanDate) hints.push(`Dispatch date ${challanDate} taken from the filename — check it.`)
  else hints.push("No date in the filename — set the dispatch date in the form.")
  hints.push("A CSV has no DC number — type it in Reference (e.g. DC033) before saving.")

  const printedTotal = totalFromFilename(fileName)
  const read = rows.reduce((s, r) => s + r.quantity, 0)
  if (printedTotal !== null && printedTotal !== read) {
    hints.unshift(`⚠ The filename says ${printedTotal} units but the rows add up to ${read}. Check for a missing or extra line.`)
  }

  return {
    platform: "eshopbox",
    // guessDestination() reads the city from this ("Mumbai_…" → Eshopbox Mumbai).
    text: fileName,
    reference: "",
    challanDate,
    boxes: null,
    hints,
    printedTotal,
    rows,
    error: null,
  }
}
