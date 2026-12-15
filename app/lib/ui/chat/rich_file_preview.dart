import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../theme/theme.dart';

/// Parsed tabular CSV/TSV dataset for in-app rich file preview.
class ParsedCsvTable {
  const ParsedCsvTable({
    required this.headers,
    required this.rows,
    required this.truncatedRows,
  });

  final List<String> headers;
  final List<List<String>> rows;
  final bool truncatedRows;
}

/// Parses RFC-4180 CSV or TSV text into headers and bounded data rows.
ParsedCsvTable parseCsvTable(
  String raw, {
  String delimiter = ',',
  int maxRows = 500,
}) {
  final allRows = <List<String>>[];
  final currentRow = <String>[];
  final cell = StringBuffer();
  var inQuotes = false;
  var i = 0;
  final len = raw.length;
  final sep = delimiter.isEmpty ? ',' : delimiter[0];

  while (i < len) {
    final ch = raw[i];
    if (inQuotes) {
      if (ch == '"') {
        if (i + 1 < len && raw[i + 1] == '"') {
          cell.write('"');
          i += 2;
          continue;
        }
        inQuotes = false;
        i++;
        continue;
      }
      cell.write(ch);
      i++;
      continue;
    }

    if (ch == '"' && cell.isEmpty) {
      inQuotes = true;
      i++;
      continue;
    }
    if (ch == sep) {
      currentRow.add(cell.toString());
      cell.clear();
      i++;
      continue;
    }
    if (ch == '\r' || ch == '\n') {
      currentRow.add(cell.toString());
      cell.clear();
      if (currentRow.any((c) => c.trim().isNotEmpty)) {
        allRows.add(List<String>.of(currentRow));
      }
      currentRow.clear();
      if (ch == '\r' && i + 1 < len && raw[i + 1] == '\n') {
        i += 2;
      } else {
        i++;
      }
      if (allRows.length > maxRows + 1) break;
      continue;
    }
    cell.write(ch);
    i++;
  }

  if (cell.isNotEmpty || currentRow.isNotEmpty) {
    currentRow.add(cell.toString());
    if (currentRow.any((c) => c.trim().isNotEmpty)) {
      allRows.add(List<String>.of(currentRow));
    }
  }

  if (allRows.isEmpty) {
    return const ParsedCsvTable(
      headers: [],
      rows: [],
      truncatedRows: false,
    );
  }

  final truncated = allRows.length > maxRows + 1;
  final headers = allRows.first;
  final colCount = headers.length;
  final dataRows = allRows.skip(1).take(maxRows).map((r) {
    if (r.length == colCount) return r;
    if (r.length > colCount) return r.sublist(0, colCount);
    return [...r, for (var k = r.length; k < colCount; k++) ''];
  }).toList();

  return ParsedCsvTable(
    headers: headers,
    rows: dataRows,
    truncatedRows: truncated,
  );
}

/// Metadata for a single entry read from a ZIP archive Central Directory.
class ZipPreviewEntry {
  const ZipPreviewEntry({
    required this.name,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.isDirectory,
  });

  final String name;
  final int compressedSize;
  final int uncompressedSize;
  final bool isDirectory;
}

/// Reads the ZIP End-of-Central-Directory (EOCD) and Central Directory entries
/// directly from [bytes] without extracting archive payloads to disk.
List<ZipPreviewEntry> readZipDirectoryEntries(
  Uint8List bytes, {
  int maxEntries = 2000,
}) {
  if (bytes.length < 22) return const [];
  final data = ByteData.sublistView(bytes);

  // Locate EOCD signature 0x06054b50 scanning backwards up to 65557 bytes.
  final minSearch = (bytes.length - 65557).clamp(0, bytes.length - 22);
  var eocdOffset = -1;
  for (var pos = bytes.length - 22; pos >= minSearch; pos--) {
    if (bytes[pos] == 0x50 &&
        bytes[pos + 1] == 0x4b &&
        bytes[pos + 2] == 0x05 &&
        bytes[pos + 3] == 0x06) {
      eocdOffset = pos;
      break;
    }
  }
  if (eocdOffset < 0) return const [];

  final totalEntries = data.getUint16(eocdOffset + 10, Endian.little);
  final cdOffset = data.getUint32(eocdOffset + 16, Endian.little);
  if (cdOffset >= bytes.length) return const [];

  final entries = <ZipPreviewEntry>[];
  var cursor = cdOffset;
  final limit = totalEntries < maxEntries ? totalEntries : maxEntries;

  for (var idx = 0; idx < limit; idx++) {
    if (cursor + 46 > bytes.length) break;
    final sig = data.getUint32(cursor, Endian.little);
    if (sig != 0x02014b50) break;
    final compSize = data.getUint32(cursor + 20, Endian.little);
    final uncompSize = data.getUint32(cursor + 24, Endian.little);
    final nameLen = data.getUint16(cursor + 28, Endian.little);
    final extraLen = data.getUint16(cursor + 30, Endian.little);
    final commentLen = data.getUint16(cursor + 32, Endian.little);
    final nameStart = cursor + 46;
    final nameEnd = nameStart + nameLen;
    if (nameEnd > bytes.length) break;
    final name = utf8.decode(
      bytes.sublist(nameStart, nameEnd),
      allowMalformed: true,
    );
    entries.add(
      ZipPreviewEntry(
        name: name,
        compressedSize: compSize,
        uncompressedSize: uncompSize,
        isDirectory: name.endsWith('/'),
      ),
    );
    cursor = nameEnd + extraLen + commentLen;
  }
  entries.sort((a, b) => a.name.compareTo(b.name));
  return entries;
}

String _formatEntryBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
}

/// Interactive horizontal-scrollable table view for CSV / TSV files.
class CsvTablePreviewView extends StatelessWidget {
  const CsvTablePreviewView({super.key, required this.table});

  final ParsedCsvTable table;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final scheme = theme.colorScheme;

    if (table.headers.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            '空表格文件',
            style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (table.truncatedRows)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '已显示前 ${table.rows.length} 行（共 ${table.headers.length} 列）',
              style: theme.textTheme.bodySmall?.copyWith(color: dsh.warning),
            ),
          ),
        GlassSurface(
          tier: GlassTier.card,
          borderRadius: AppShape.radiusMd,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: DataTable(
              headingRowHeight: 40,
              dataRowMinHeight: 34,
              dataRowMaxHeight: 54,
              columnSpacing: 18,
              horizontalMargin: 14,
              headingRowColor: WidgetStatePropertyAll(
                scheme.primary.withValues(alpha: 0.08),
              ),
              columns: [
                for (final h in table.headers)
                  DataColumn(
                    label: Text(
                      h.isEmpty ? '—' : h,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
              ],
              rows: [
                for (final row in table.rows)
                  DataRow(
                    cells: [
                      for (final cell in row)
                        DataCell(
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 220),
                            child: Text(
                              cell,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: AppType.monoSmall(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Interactive archive directory browser for `.zip` / `.jar` files.
class ZipDirectoryPreviewView extends StatelessWidget {
  const ZipDirectoryPreviewView({super.key, required this.entries});

  final List<ZipPreviewEntry> entries;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final scheme = theme.colorScheme;
    final fileCount = entries.where((e) => !e.isDirectory).length;
    final totalUncompressed = entries.fold<int>(
      0,
      (sum, e) => sum + e.uncompressedSize,
    );

    if (entries.isEmpty) {
      return GlassSurface(
        tier: GlassTier.card,
        borderRadius: AppShape.radiusMd,
        padding: const EdgeInsets.all(20),
        child: Text(
          '未解析到压缩包目录项（可能为空包、加密包或非标准 ZIP 格式）。',
          style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            '共 $fileCount 个文件（${entries.length} 项）· 解压后约 ${_formatEntryBytes(totalUncompressed)}',
            style: AppType.monoLabel(color: dsh.textTertiary),
          ),
        ),
        GlassSurface(
          tier: GlassTier.card,
          borderRadius: AppShape.radiusMd,
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            children: [
              for (var i = 0; i < entries.length; i++) ...[
                if (i > 0)
                  Divider(
                    height: 1,
                    indent: 40,
                    color: scheme.outlineVariant.withValues(alpha: 0.3),
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        entries[i].isDirectory
                            ? AppIcons.folder
                            : AppIcons.document,
                        size: 16,
                        color: entries[i].isDirectory
                            ? scheme.primary
                            : dsh.textTertiary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          entries[i].name,
                          style: AppType.monoSmall(
                            color: scheme.onSurface,
                          ).copyWith(fontSize: 12),
                        ),
                      ),
                      if (!entries[i].isDirectory) ...[
                        const SizedBox(width: 8),
                        Text(
                          _formatEntryBytes(entries[i].uncompressedSize),
                          style: AppType.monoSmall(
                            color: dsh.textTertiary,
                          ).copyWith(fontSize: 11),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
