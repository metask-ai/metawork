import { memo } from "react";

const MAX_CODE_UNITS = 256 * 1024;
const MAX_ROWS = 1_500;
const MAX_COLUMNS = 256;
const MAX_CELLS = 10_000;

export function parseDelimitedTable(
  path: string,
  content: string,
): string[][] | null {
  const delimiter = /\.csv$/i.test(path)
    ? ","
    : /\.tsv$/i.test(path)
      ? "\t"
      : null;
  if (!delimiter || content.length > MAX_CODE_UNITS || content.includes("\0"))
    return null;

  const rows: string[][] = [];
  let row: string[] = [];
  let index = content.startsWith("\uFEFF") ? 1 : 0;
  let cells = 0;
  // A trailing delimiter adds an empty field. A trailing newline ends the row.
  while (index < content.length || row.length > 0) {
    if (
      rows.length >= MAX_ROWS ||
      row.length >= MAX_COLUMNS ||
      cells >= MAX_CELLS
    )
      return null;
    cells += 1;

    if (content[index] === '"') {
      const start = index + 1;
      let end = content.indexOf('"', start);
      while (end !== -1 && content[end + 1] === '"')
        end = content.indexOf('"', end + 2);
      if (end === -1) return null;
      row.push(content.slice(start, end).replaceAll('""', '"'));
      index = end + 1;
    } else {
      const start = index;
      while (index < content.length) {
        const char = content[index];
        if (char === delimiter || char === "\r" || char === "\n") break;
        if (char === '"') return null;
        index += 1;
      }
      row.push(content.slice(start, index));
    }

    const boundary = content[index];
    if (boundary === delimiter) {
      index += 1;
      continue;
    }
    if (index < content.length && boundary !== "\r" && boundary !== "\n")
      return null;
    if (rows.length && row.length !== rows[0].length) return null;
    rows.push(row);
    row = [];
    index += boundary === "\r" && content[index + 1] === "\n" ? 2 : 1;
  }
  return rows.length ? rows : null;
}

// The panel records scroll position on every scroll without changing the rows.
export const DelimitedTable = memo(function DelimitedTable({
  rows,
}: {
  rows: string[][];
}) {
  return (
    <table className="task-panel-delimited-table">
      <tbody>
        {rows.map((row, rowIndex) => (
          <tr key={rowIndex}>
            {row.map((value, columnIndex) => (
              <td key={columnIndex}>{value}</td>
            ))}
          </tr>
        ))}
      </tbody>
    </table>
  );
});
