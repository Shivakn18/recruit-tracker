// Excel and PDF files, written by hand: the site uses no third-party code.
// A table is {name, columns: [{title, width, points, format}], rows: [[cell]]}. A cell is a text, a number,
// null, or {text, link, fill, bold}. `width` is for Excel (in letters), `points` for the PDF.

const encoder = new TextEncoder();
const HEAD = "1F4E78";
const cellOf = (value) => (value !== null && typeof value === "object" ? value : { text: value });
const isNumber = (value) => typeof value === "number" && Number.isFinite(value);

// ---------- Excel ----------

const CRC = Uint32Array.from({ length: 256 }, (_, n) => {
  for (let k = 0; k < 8; k++) n = n & 1 ? 0xedb88320 ^ (n >>> 1) : n >>> 1;
  return n;
});

function crc32(bytes) {
  let crc = ~0;
  for (const byte of bytes) crc = CRC[(crc ^ byte) & 255] ^ (crc >>> 8);
  return ~crc >>> 0;
}

/** A zip file with its parts stored as they are. files: [[name, text]] */
function zip(files) {
  const now = new Date();
  const time = (now.getHours() << 11) | (now.getMinutes() << 5) | (now.getSeconds() >> 1);
  const day = ((now.getFullYear() - 1980) << 9) | ((now.getMonth() + 1) << 5) | now.getDate();
  const number = (value, size) => Array.from({ length: size }, (_, i) => (value >>> (8 * i)) & 255);
  const parts = [];
  const index = [];
  let offset = 0;
  const add = (list, bytes) => { list.push(bytes); return bytes.length; };
  for (const [name, text] of files) {
    const title = encoder.encode(name);
    const data = encoder.encode(text);
    const about = [...number(20, 2), ...number(0x0800, 2), ...number(0, 2), ...number(time, 2), ...number(day, 2),
      ...number(crc32(data), 4), ...number(data.length, 4), ...number(data.length, 4), ...number(title.length, 2), ...number(0, 2)];
    add(index, Uint8Array.from([0x50, 0x4b, 1, 2, ...number(20, 2), ...about, ...number(0, 6), ...number(0, 4), ...number(offset, 4), ...title]));
    offset += add(parts, Uint8Array.from([0x50, 0x4b, 3, 4, ...about, ...title])) + add(parts, data);
  }
  const size = index.reduce((sum, part) => sum + part.length, 0);
  return joined([...parts, ...index, Uint8Array.from([0x50, 0x4b, 5, 6, ...number(0, 4), ...number(files.length, 2), ...number(files.length, 2),
    ...number(size, 4), ...number(offset, 4), ...number(0, 2)])]);
}

function joined(parts) {
  const all = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
  let at = 0;
  for (const part of parts) { all.set(part, at); at += part.length; }
  return all;
}

// Characters that XML does not allow would make Excel call the file damaged.
const xml = (text) => String(text).toWellFormed().replace(/[\0-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff]/g, "")
  .replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);
const column = (i) => (i > 25 ? String.fromCharCode(64 + Math.floor(i / 26)) : "") + String.fromCharCode(65 + (i % 26));

/** One Excel file with a tab for each table. Text always stays text, so nothing in it can run as a formula. */
export function excelFile(tables) {
  const DECL = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n';
  const MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main";
  const REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
  const PACK = "http://schemas.openxmlformats.org/package/2006/relationships";
  const styles = ['<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'];
  const fills = [];
  const style = ({ format = 0, font = 0, fill = null, border = 1 }) => {
    if (fill && !fills.includes(fill)) fills.push(fill);
    const text = `<xf numFmtId="${format}" fontId="${font}" fillId="${fill ? fills.indexOf(fill) + 2 : 0}" borderId="${border}" xfId="0"`
      + ' applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center" wrapText="1"/></xf>';
    if (!styles.includes(text)) styles.push(text);
    return styles.indexOf(text);
  };
  const files = [];
  tables.forEach((table, n) => {
    const links = [];
    const write = (value, r, c, look) => {
      const { text, link, fill, bold } = cellOf(value);
      const at = `${column(c)}${r}`;
      const s = style(look ?? { format: table.columns[c].format ?? 0, font: link ? 3 : bold ? 1 : 0, fill });
      if (text === null || text === undefined || text === "") return `<c r="${at}" s="${s}"/>`;
      if (isNumber(text)) return `<c r="${at}" s="${s}"><v>${text}</v></c>`;
      if (link) links.push([at, link]);
      return `<c r="${at}" s="${s}" t="inlineStr"><is><t xml:space="preserve">${xml(text)}</t></is></c>`;
    };
    const line = (cells, r, look) => `<row r="${r}">${cells.map((value, c) => write(value, r, c, look)).join("")}</row>`;
    const area = `A1:${column(table.columns.length - 1)}${table.rows.length + 1}`;
    const rows = line(table.columns.map(({ title }) => title), 1, { font: 2, fill: HEAD }) + table.rows.map((cells, i) => line(cells, i + 2)).join("");
    files.push([`xl/worksheets/sheet${n + 1}.xml`, `${DECL}<worksheet xmlns="${MAIN}" xmlns:r="${REL}"><sheetPr><pageSetUpPr fitToPage="1"/></sheetPr><dimension ref="${area}"/>`
      + `<sheetViews><sheetView workbookViewId="0"${n ? "" : ' tabSelected="1"'}><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/><selection pane="bottomLeft" activeCell="A2" sqref="A2"/></sheetView></sheetViews>`
      + `<cols>${table.columns.map(({ width }, c) => `<col min="${c + 1}" max="${c + 1}" width="${width}" customWidth="1"/>`).join("")}</cols>`
      + `<sheetData>${rows}</sheetData><autoFilter ref="${area}"/>`
      + (links.length ? `<hyperlinks>${links.map(([at], i) => `<hyperlink ref="${at}" r:id="rId${i + 1}"/>`).join("")}</hyperlinks>` : "")
      + '<pageSetup orientation="landscape" fitToHeight="0"/></worksheet>']);
    if (links.length) files.push([`xl/worksheets/_rels/sheet${n + 1}.xml.rels`, `${DECL}<Relationships xmlns="${PACK}">`
      + `${links.map(([, to], i) => `<Relationship Id="rId${i + 1}" Type="${REL}/hyperlink" Target="${xml(to)}" TargetMode="External"/>`).join("")}</Relationships>`]);
  });
  const font = (inside, color) => `<font>${inside}<sz val="11"/><color rgb="FF${color}"/><name val="Calibri"/><family val="2"/></font>`;
  const side = (name) => `<${name} style="thin"><color rgb="FFD0D0D0"/></${name}>`;
  const TYPE = "application/vnd.openxmlformats-officedocument.spreadsheetml";
  return zip([
    ["[Content_Types].xml", `${DECL}<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>`
      + `<Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="${TYPE}.sheet.main+xml"/><Override PartName="/xl/styles.xml" ContentType="${TYPE}.styles+xml"/>`
      + `${tables.map((_, n) => `<Override PartName="/xl/worksheets/sheet${n + 1}.xml" ContentType="${TYPE}.worksheet+xml"/>`).join("")}</Types>`],
    ["_rels/.rels", `${DECL}<Relationships xmlns="${PACK}"><Relationship Id="rId1" Type="${REL}/officeDocument" Target="xl/workbook.xml"/></Relationships>`],
    ["xl/workbook.xml", `${DECL}<workbook xmlns="${MAIN}" xmlns:r="${REL}"><sheets>${tables.map(({ name }, n) => `<sheet name="${xml(name)}" sheetId="${n + 1}" r:id="rId${n + 1}"/>`).join("")}</sheets>`
      + `<definedNames>${tables.map(({ name, columns, rows }, n) => `<definedName name="_xlnm._FilterDatabase" localSheetId="${n}" hidden="1">'${xml(name)}'!$A$1:$${column(columns.length - 1)}$${rows.length + 1}</definedName>`).join("")}`
      + `${tables.map(({ name }, n) => `<definedName name="_xlnm.Print_Titles" localSheetId="${n}">'${xml(name)}'!$1:$1</definedName>`).join("")}</definedNames></workbook>`],
    ["xl/_rels/workbook.xml.rels", `${DECL}<Relationships xmlns="${PACK}">${tables.map((_, n) => `<Relationship Id="rId${n + 1}" Type="${REL}/worksheet" Target="worksheets/sheet${n + 1}.xml"/>`).join("")}`
      + `<Relationship Id="rId${tables.length + 1}" Type="${REL}/styles" Target="styles.xml"/></Relationships>`],
    ["xl/styles.xml", `${DECL}<styleSheet xmlns="${MAIN}"><fonts count="4">${font("", "1B1B1B")}${font("<b/>", "1B1B1B")}${font("<b/>", "FFFFFF")}${font("<u/>", "0563C1")}</fonts>`
      + `<fills count="${fills.length + 2}"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>`
      + `${fills.map((color) => `<fill><patternFill patternType="solid"><fgColor rgb="FF${color}"/><bgColor indexed="64"/></patternFill></fill>`).join("")}</fills>`
      + `<borders count="2"><border><left/><right/><top/><bottom/><diagonal/></border><border>${["left", "right", "top", "bottom"].map(side).join("")}<diagonal/></border></borders>`
      + `<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="${styles.length}">${styles.join("")}</cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>`],
    ...files,
  ]);
}

// ---------- PDF ----------

// The fonts every PDF reader has know Western European letters only; others lose their accent.
const EXTRA = new Map([..."€‚ƒ„…†‡ˆ‰Š‹Œ"].map((c, i) => [c, 0x80 + i]).concat([["Ž", 0x8e]], [..."‘’“”•–—˜™š›œ"].map((c, i) => [c, 0x91 + i]), [["ž", 0x9e], ["Ÿ", 0x9f]]));
const PLAIN = { ł: "l", Ł: "L", đ: "d", Đ: "D", ı: "i", ə: "e", "→": "to" };
const known = (c) => (c >= " " && c <= "~") || (c >= "\u00a0" && c <= "\u00ff") || EXTRA.has(c);
const western = (text) => [...String(text).normalize("NFC").replace(/[\p{Cc}\p{Cf}\s]+/gu, (gap) => (/\s/.test(gap) ? " " : ""))].map((c) => {
  if (known(c)) return c;
  if (c in PLAIN) return PLAIN[c];
  const base = c.normalize("NFD").replace(/\p{M}/gu, "");
  return base && [...base].every(known) ? base : "?";
}).join("");
const pdfText = (text) => `<${[...text].map((c) => (EXTRA.get(c) ?? c.codePointAt(0)).toString(16).padStart(2, "0")).join("")}>`;

const PAGE = { width: 792, height: 612, margin: 34 }; // Letter, on its side
const SIZE = 8.5;
const LEADING = 10.5;

/** A PDF with the tables one after the other, each starting on a page of its own. */
export function pdfFile(title, subtitle, tables) {
  const pen = document.createElement("canvas").getContext("2d");
  const measure = (text, size, bold) => { pen.font = `${bold ? "bold " : ""}100px Helvetica, Arial, sans-serif`; return (pen.measureText(text).width * size) / 100; };
  /** Breaks between words; inside a word only when it is wider than the column. */
  const wrap = (text, width, bold) => {
    const lines = [""];
    for (const word of western(text).split(" ")) {
      const longer = lines.at(-1) ? `${lines.at(-1)} ${word}` : word;
      if (measure(longer, SIZE, bold) <= width) { lines[lines.length - 1] = longer; continue; }
      if (lines.at(-1)) lines.push("");
      for (const c of word) {
        if (lines.at(-1) && measure(lines.at(-1) + c, SIZE, bold) > width) lines.push("");
        lines[lines.length - 1] += c;
      }
    }
    return lines;
  };
  const color = (hex) => [0, 2, 4].map((i) => (parseInt(hex.slice(i, i + 2), 16) / 255).toFixed(3)).join(" ");
  const write = (text, x, y, { size = SIZE, bold = false, ink = "1B1B1B" } = {}) => `BT /F${bold ? 2 : 1} ${size} Tf ${color(ink)} rg ${x.toFixed(2)} ${y.toFixed(2)} Td ${pdfText(text)} Tj ET\n`;
  const box = (x, y, width, height, hex) => `${color(hex)} rg ${x.toFixed(2)} ${y.toFixed(2)} ${width.toFixed(2)} ${height.toFixed(2)} re f\n`;

  const pages = [];
  for (const table of tables) {
    const wide = table.columns.reduce((sum, { points }) => sum + points, 0);
    let y = 0;
    let page;
    const newPage = (first) => {
      page = { draw: "", links: [] };
      pages.push(page);
      y = PAGE.height - PAGE.margin - 12;
      page.draw += write(western(title), PAGE.margin, y, { size: 15, bold: true });
      y -= 14;
      page.draw += write(western(subtitle), PAGE.margin, y, { size: 9, ink: "555555" });
      y -= 20;
      page.draw += write(western(`${table.name}${first ? `: ${table.rows.length} ${table.rows.length === 1 ? "player" : "players"}` : ", continued"}`), PAGE.margin, y, { size: 12, bold: true });
      y -= 8;
      page.draw += box(PAGE.margin, y - 16, wide, 16, HEAD);
      let x = PAGE.margin;
      for (const { title: heading, points } of table.columns) { page.draw += write(western(heading), x + 4, y - 11, { bold: true, ink: "FFFFFF" }); x += points; }
      y -= 16;
    };
    newPage(true);
    for (const row of table.rows) {
      const cells = row.map((value, c) => {
        const cell = cellOf(value);
        const { points, format } = table.columns[c];
        const text = isNumber(cell.text) && format === 2 ? cell.text.toFixed(2) : cell.text ?? "";
        return { ...cell, lines: wrap(text, points - 8, cell.bold) };
      });
      const height = Math.max(...cells.map(({ lines }) => lines.length)) * LEADING + 6;
      if (y - height < PAGE.margin + 12) newPage(false);
      let x = PAGE.margin;
      cells.forEach(({ lines, link, fill, bold }, c) => {
        const { points } = table.columns[c];
        if (fill) page.draw += box(x, y - height, points, height, fill);
        lines.forEach((line, i) => { if (line) page.draw += write(line, x + 4, y - 11 - i * LEADING, { bold, ink: link ? "0563C1" : "1B1B1B" }); });
        if (link) page.links.push([x + 2, y - height, x + points - 2, y, link]);
        x += points;
      });
      y -= height;
      page.draw += box(PAGE.margin, y, wide, 0.5, "CCCCCC");
    }
  }
  pages.forEach((page, i) => {
    const text = `Page ${i + 1} of ${pages.length}`;
    page.draw += write(text, PAGE.width - PAGE.margin - measure(text, 8), PAGE.margin - 8, { size: 8, ink: "555555" });
  });

  // 1 catalog, 2 pages, 3 and 4 fonts, 5 title, then each page with its content and links.
  const objects = [];
  const pageIds = [];
  const add = (text) => objects.push(text) + 5;
  for (const { draw, links } of pages) {
    const content = add(`<< /Length ${draw.length} >>\nstream\n${draw}endstream`);
    const notes = links.map(([a, b, c, d, to]) => add(`<< /Type /Annot /Subtype /Link /Border [0 0 0] /Rect [${[a, b, c, d].map((n) => n.toFixed(2)).join(" ")}] /A << /S /URI /URI ${pdfText(western(to))} >> >>`));
    pageIds.push(add(`<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${PAGE.width} ${PAGE.height}] /Resources << /Font << /F1 3 0 R /F2 4 0 R >> >> /Contents ${content} 0 R /Annots [${notes.map((id) => `${id} 0 R`).join(" ")}] >>`));
  }
  const fontOf = (name) => `<< /Type /Font /Subtype /Type1 /BaseFont /${name} /Encoding /WinAnsiEncoding >>`;
  const all = ["<< /Type /Catalog /Pages 2 0 R /ViewerPreferences << /DisplayDocTitle true >> >>",
    `<< /Type /Pages /Count ${pageIds.length} /Kids [${pageIds.map((id) => `${id} 0 R`).join(" ")}] >>`,
    fontOf("Helvetica"), fontOf("Helvetica-Bold"), `<< /Title ${pdfText(western(title))} >>`, ...objects];
  let file = "%PDF-1.4\n";
  const starts = all.map((text, i) => { const at = file.length; file += `${i + 1} 0 obj\n${text}\nendobj\n`; return at; });
  const table = file.length;
  file += `xref\n0 ${all.length + 1}\n0000000000 65535 f \n${starts.map((at) => `${String(at).padStart(10, "0")} 00000 n \n`).join("")}`
    + `trailer\n<< /Size ${all.length + 1} /Root 1 0 R /Info 5 0 R >>\nstartxref\n${table}\n%%EOF\n`;
  return encoder.encode(file); // only plain ASCII in it, so lengths and places are right
}
