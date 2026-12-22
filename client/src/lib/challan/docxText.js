// Word challan (.docx) → { paragraphs, tables }, in the browser, no library.
//
// A .docx is a ZIP; the text lives in word/document.xml. The ZIP is read from
// its central directory and the one entry inflated with the browser's own
// DecompressionStream("deflate-raw"), so nothing is added to the bundle.
//
// Our website challans (DC033…) are Word files first and PDFs only once
// someone exports them, so reading the .docx saves that step. The parsing of
// what the text MEANS stays in parseChallan.js (parseChallanDocx), the same
// rules the PDF goes through.

const u16 = (b, o) => b[o] | (b[o + 1] << 8)
const u32 = (b, o) => (b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24)) >>> 0

async function inflateRaw(bytes) {
  if (typeof DecompressionStream === "undefined") {
    throw new Error("This browser can't open Word files. Upload the challan as a PDF instead.")
  }
  const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("deflate-raw"))
  return new Uint8Array(await new Response(stream).arrayBuffer())
}

// bytes of a ZIP → bytes of the named entry, or null when it isn't there.
export async function readZipEntry(bytes, wanted) {
  // End of central directory: signature 0x06054b50, within the last 64 KiB + 22 bytes.
  let eocd = -1
  for (let i = bytes.length - 22; i >= Math.max(0, bytes.length - 65557); i--) {
    if (u32(bytes, i) === 0x06054b50) { eocd = i; break }
  }
  if (eocd < 0) throw new Error("This isn't a valid Word (.docx) file.")
  const count = u16(bytes, eocd + 10)
  let p = u32(bytes, eocd + 16)
  const decoder = new TextDecoder()
  for (let n = 0; n < count; n++) {
    if (u32(bytes, p) !== 0x02014b50) break
    const method = u16(bytes, p + 10)
    const compSize = u32(bytes, p + 20)
    const nameLen = u16(bytes, p + 28)
    const extraLen = u16(bytes, p + 30)
    const commentLen = u16(bytes, p + 32)
    const local = u32(bytes, p + 42)
    const name = decoder.decode(bytes.subarray(p + 46, p + 46 + nameLen))
    if (name === wanted) {
      // The local header repeats name + extra with its own lengths.
      const start = local + 30 + u16(bytes, local + 26) + u16(bytes, local + 28)
      const data = bytes.subarray(start, start + compSize)
      if (method === 0) return data
      if (method === 8) return inflateRaw(data)
      throw new Error(`Unsupported compression in this Word file (method ${method}).`)
    }
    p += 46 + nameLen + extraLen + commentLen
  }
  return null
}

const ENTITIES = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'" }
const decodeXml = (s) => s.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, e) =>
  e[0] === "#" ? String.fromCodePoint(e[1] === "x" || e[1] === "X" ? parseInt(e.slice(2), 16) : Number(e.slice(1))) : (ENTITIES[e] ?? m))

// One <w:p>…</w:p> → its text. Tabs become spaces, so "Order date : 22 Dec"
// reads the same as in the PDF.
function paragraphText(xml) {
  const runs = xml.replace(/<w:(tab|br)\/>/g, "<w:t> </w:t>").match(/<w:t(?:\s[^>]*)?>[^<]*<\/w:t>/g) || []
  return decodeXml(runs.map((t) => t.replace(/<[^>]+>/g, "")).join("")).replace(/\s+/g, " ").trim()
}

// document.xml → { paragraphs: string[] (outside tables), tables: string[][][] }.
// Pure: also used by tests in Node.
export function docxStructure(xml) {
  const body = xml.replace(/<w:tbl>[\s\S]*?<\/w:tbl>/g, " ")
  const paragraphs = (body.match(/<w:p[ >][\s\S]*?<\/w:p>/g) || []).map(paragraphText).filter(Boolean)
  const tables = (xml.match(/<w:tbl>[\s\S]*?<\/w:tbl>/g) || []).map((tbl) =>
    (tbl.match(/<w:tr[ >][\s\S]*?<\/w:tr>/g) || []).map((tr) =>
      (tr.match(/<w:tc>[\s\S]*?<\/w:tc>/g) || []).map((tc) =>
        (tc.match(/<w:p[ >][\s\S]*?<\/w:p>/g) || []).map(paragraphText).filter(Boolean).join(" "))))
  return { paragraphs, tables }
}

export async function readDocxStructure(file) {
  const bytes = new Uint8Array(await file.arrayBuffer())
  const xml = await readZipEntry(bytes, "word/document.xml")
  if (!xml) throw new Error("This Word file has no document in it. Is it a .docx?")
  return docxStructure(new TextDecoder().decode(xml))
}
