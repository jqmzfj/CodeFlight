import SwiftUI
import AppKit
import PDFKit
import Quartz

// MARK: - Image Preview (PNG / JPG / GIF / WebP / HEIC / ICO / SVG)

struct ImageFilePreviewView: View {
    let path: String
    let language: AppLanguage

    @State private var image: NSImage?
    @State private var pixelSize: CGSize?
    @State private var fileSizeBytes: UInt64 = 0
    @State private var zoom: CGFloat = 1.0
    @State private var fitToWindow = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let pixelSize {
                    Text("\(Int(pixelSize.width)) × \(Int(pixelSize.height)) px")
                        .monospacedDigit()
                }
                if fileSizeBytes > 0 {
                    Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 1, height: 10)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(fileSizeBytes), countStyle: .file))
                        .monospacedDigit()
                }
                Spacer()
                Button {
                    fitToWindow = false
                    zoom = max(0.25, zoom - 0.25)
                } label: {
                    Image(systemName: "minus.magnifyingglass").font(.system(size: 11))
                }
                .buttonStyle(WorkbenchIconButtonStyle())
                .help(Copy.t("缩小", "Zoom out", language: language))

                Text(fitToWindow ? Copy.t("适应", "Fit", language: language) : "\(Int(zoom * 100))%")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .frame(minWidth: 38)

                Button {
                    fitToWindow = false
                    zoom = min(4.0, zoom + 0.25)
                } label: {
                    Image(systemName: "plus.magnifyingglass").font(.system(size: 11))
                }
                .buttonStyle(WorkbenchIconButtonStyle())
                .help(Copy.t("放大", "Zoom in", language: language))

                Button {
                    fitToWindow.toggle()
                    if !fitToWindow { zoom = 1.0 }
                } label: {
                    Text(fitToWindow ? "100%" : Copy.t("适应窗口", "Fit", language: language))
                        .font(.system(size: 10.5))
                        .padding(.horizontal, 6)
                }
                .buttonStyle(WorkbenchIconButtonStyle())
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(WorkbenchChrome.raised)

            Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 0.5)

            ZStack {
                CheckerboardBackdrop()
                if let image {
                    if fitToWindow {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .padding(24)
                    } else {
                        ScrollView([.horizontal, .vertical]) {
                            Image(nsImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(
                                    width: max(24, image.size.width * zoom),
                                    height: max(24, image.size.height * zoom)
                                )
                                .padding(24)
                        }
                    }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "photo")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text(Copy.t("无法解码此图片文件", "Unable to decode this image", language: language))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: path) {
            let loadedPath = path
            fileSizeBytes = FilePreviewReader.fileSize(path: loadedPath)
            let data = await Task.detached(priority: .userInitiated) {
                try? Data(contentsOf: URL(fileURLWithPath: loadedPath))
            }.value
            guard path == loadedPath else { return }
            if let data, let img = NSImage(data: data) {
                image = img
                if let rep = img.representations.first, rep.pixelsWide > 0 && rep.pixelsHigh > 0 {
                    pixelSize = CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
                } else {
                    pixelSize = img.size
                }
            } else {
                image = nil
                pixelSize = nil
            }
        }
    }
}

private struct CheckerboardBackdrop: View {
    var body: some View {
        Canvas { context, size in
            let cell: CGFloat = 12
            let cols = Int(ceil(size.width / cell))
            let rows = Int(ceil(size.height / cell))
            for r in 0..<rows {
                for c in 0..<cols where (r + c).isMultiple(of: 2) {
                    context.fill(
                        Path(CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell, width: cell, height: cell)),
                        with: .color(Color.primary.opacity(0.035))
                    )
                }
            }
        }
        .background(WorkbenchChrome.editor)
    }
}

// MARK: - Native PDF Preview (System PDFKit, 0 KB overhead)

struct PDFFilePreviewView: NSViewRepresentable {
    let path: String

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.backgroundColor = WorkbenchChrome.editorColor
        view.document = PDFDocument(url: URL(fileURLWithPath: path))
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        let url = URL(fileURLWithPath: path)
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
        }
        view.backgroundColor = WorkbenchChrome.editorColor
    }

    static func dismantleNSView(_ view: PDFView, coordinator: ()) {
        view.document = nil
    }
}

// MARK: - CSV / TSV Lightweight Table Preview

enum TabularDataParser {
    static let maxPreviewRows = 2_000

    static func parse(_ text: String, delimiter: Character) -> (headers: [String], rows: [[String]], truncated: Bool) {
        var allRows: [[String]] = []
        var currentRow: [String] = []
        var field = ""
        var inQuotes = false
        var truncated = false
        let chars = Array(text)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if inQuotes {
                if ch == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        field.append("\"")
                        i += 2
                        continue
                    }
                    inQuotes = false
                } else {
                    field.append(ch)
                }
            } else {
                if ch == "\"" && field.isEmpty {
                    inQuotes = true
                } else if ch == delimiter {
                    currentRow.append(field)
                    field = ""
                } else if ch == "\n" || ch == "\r" {
                    if ch == "\r" && i + 1 < chars.count && chars[i + 1] == "\n" {
                        i += 1
                    }
                    currentRow.append(field)
                    field = ""
                    if !(currentRow.count == 1 && currentRow[0].isEmpty) {
                        allRows.append(currentRow)
                    }
                    currentRow = []
                    if allRows.count > maxPreviewRows {
                        truncated = true
                        break
                    }
                } else {
                    field.append(ch)
                }
            }
            i += 1
        }
        if !truncated && (!field.isEmpty || !currentRow.isEmpty) {
            currentRow.append(field)
            allRows.append(currentRow)
        }

        guard let first = allRows.first else { return ([], [], false) }
        return (first, Array(allRows.dropFirst()), truncated)
    }
}

struct TabularFilePreviewView: View {
    let text: String
    let isTSV: Bool
    let language: AppLanguage

    var body: some View {
        let parsed = TabularDataParser.parse(text, delimiter: isTSV ? "\t" : ",")
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(Copy.t("共 \(parsed.rows.count) 行 · \(parsed.headers.count) 列", "\(parsed.rows.count) rows · \(parsed.headers.count) columns", language: language))
                    .monospacedDigit()
                if parsed.truncated {
                    Text(Copy.t("（仅展示前 \(TabularDataParser.maxPreviewRows) 行）", "(Showing first \(TabularDataParser.maxPreviewRows) rows)", language: language))
                        .foregroundStyle(.orange)
                }
                Spacer()
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(WorkbenchChrome.raised)

            Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 0.5)

            if parsed.headers.isEmpty {
                VStack {
                    Text(Copy.t("空表格文件", "Empty table file", language: language))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(WorkbenchChrome.editor)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(Array(parsed.rows.enumerated()), id: \.offset) { rIdx, row in
                                HStack(spacing: 0) {
                                    Text("\(rIdx + 1)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 42, alignment: .trailing)
                                        .padding(.trailing, 8)
                                    ForEach(0..<parsed.headers.count, id: \.self) { cIdx in
                                        let val = cIdx < row.count ? row[cIdx] : ""
                                        Text(val)
                                            .font(.system(size: 11.5))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                            .padding(.horizontal, 8)
                                            .frame(width: 140, height: 24, alignment: .leading)
                                            .overlay(alignment: .leading) {
                                                Rectangle().fill(WorkbenchChrome.subtleDivider).frame(width: 0.5)
                                            }
                                    }
                                }
                                .background(rIdx % 2 == 1 ? Color.primary.opacity(0.02) : WorkbenchChrome.editor)
                                .overlay(alignment: .bottom) {
                                    Rectangle().fill(WorkbenchChrome.subtleDivider).frame(height: 0.5)
                                }
                            }
                        } header: {
                            HStack(spacing: 0) {
                                Text("#")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 42, alignment: .trailing)
                                    .padding(.trailing, 8)
                                ForEach(Array(parsed.headers.enumerated()), id: \.offset) { _, header in
                                    Text(header)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .padding(.horizontal, 8)
                                        .frame(width: 140, height: 26, alignment: .leading)
                                        .overlay(alignment: .leading) {
                                            Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 0.5)
                                        }
                                }
                            }
                            .background(WorkbenchChrome.raised)
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 0.5)
                            }
                        }
                    }
                }
                .background(WorkbenchChrome.editor)
                .textSelection(.enabled)
            }
        }
    }
}

// MARK: - macOS System Quick Look Fallback (Office / Media / Fonts, hosted out-of-process)

struct QuickLookFilePreviewView: View {
    let path: String
    let language: AppLanguage

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "eye")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(Copy.t("系统快速查看预览", "macOS Quick Look Preview", language: language))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(Copy.t("用默认应用打开", "Open Externally", language: language)) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                }
                .controlSize(.small)
                Button(Copy.t("在 Finder 中显示", "Reveal in Finder", language: language)) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(WorkbenchChrome.raised)

            Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 0.5)

            QuickLookRepresentable(url: URL(fileURLWithPath: path))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct QuickLookRepresentable: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = true
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? URL) != url {
            view.previewItem = url as NSURL
        }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) {
        view.previewItem = nil
        view.close()
    }
}
