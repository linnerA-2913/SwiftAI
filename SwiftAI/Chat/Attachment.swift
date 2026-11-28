import AppKit
import Foundation
import PDFKit
import UniformTypeIdentifiers
import Vision

/// 待发送的一个附件。
///
/// 两条路：
/// - **文本类 / PDF**：本地抽成文字，随消息发出去；
/// - **图片**：能看图的原生协议（OpenAI 兼容的视觉模型）直接发图片本体（base64 的 `image_url`）；
///   其余通道（DeepSeek / 千问网页版这种没法上传文件的）退化成**本地 OCR**——用系统 Vision
///   把图里的文字认出来，再当文本发过去。
struct ChatAttachment: Identifiable, Hashable {

    enum Kind: Hashable {
        case text
        case pdf
        case image

        var symbolName: String {
            switch self {
            case .text: "doc.text"
            case .pdf: "doc.richtext"
            case .image: "photo"
            }
        }
    }

    let id = UUID()
    let url: URL
    let kind: Kind
    /// 抽取出来的正文；图片这里是 OCR 结果（可能为空）。
    let text: String
    /// 缩放后的 JPEG 数据（仅图片有）。
    let imageData: Data?

    var name: String { url.lastPathComponent }
    var isImage: Bool { kind == .image }
}

enum AttachmentError: LocalizedError {
    case unreadable(String)
    case empty(String)
    case tooLarge(String)
    case notAnImage(String)
    case noTextInImage(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let name):
            "「\(name)」读不出来（可能格式不受支持或文件损坏）"
        case .empty(let name):
            "「\(name)」里没有可用的文字（扫描版 PDF 需要先做 OCR）"
        case .tooLarge(let name):
            "「\(name)」太大了（单个文件上限 \(AttachmentLoader.perFileByteLimit / 1024 / 1024) MB）"
        case .notAnImage(let name):
            "「\(name)」无法解码成图片"
        case .noTextInImage(let name):
            "「\(name)」里没有识别到文字，而当前模型不能直接看图（换一个视觉模型，例如 qwen-vl-max）"
        }
    }
}

enum AttachmentLoader {

    /// 单个文件上限。
    static let perFileByteLimit = 12 * 1024 * 1024
    /// 单个文件抽出来的文字上限（超过截断，避免把上下文撑爆）。
    static let perFileCharacterLimit = 12_000
    /// 图片长边上限：视觉模型的最佳尺寸，再大只是浪费 token。
    static let imageMaxPixel: CGFloat = 1568

    /// 读文件（可能涉及解码 / OCR，放在后台线程做）。
    static func load(_ url: URL) async -> Result<ChatAttachment, AttachmentError> {
        await Task.detached(priority: .userInitiated) { loadSync(url) }.value
    }

    private static func loadSync(_ url: URL) -> Result<ChatAttachment, AttachmentError> {
        let name = url.lastPathComponent

        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size > perFileByteLimit { return .failure(.tooLarge(name)) }

        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
        let isPDF = type?.conforms(to: .pdf) == true || url.pathExtension.lowercased() == "pdf"
        let isImage = type?.conforms(to: .image) == true

        if isImage {
            guard let data = try? Data(contentsOf: url),
                  let jpeg = downscaledJPEG(from: data) else {
                return .failure(.notAnImage(name))
            }
            let ocr = recognizeText(in: jpeg)
            return .success(ChatAttachment(url: url, kind: .image, text: ocr, imageData: jpeg))
        }

        let raw: String?
        if isPDF {
            raw = PDFDocument(url: url)?.string
        } else {
            raw = (try? String(contentsOf: url, encoding: .utf8))
                ?? (try? String(contentsOf: url, encoding: .isoLatin1))
        }

        guard let raw else { return .failure(.unreadable(name)) }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty(name)) }

        let text = trimmed.count > perFileCharacterLimit
            ? String(trimmed.prefix(perFileCharacterLimit)) + "\n…（内容较长，已截断）"
            : trimmed

        return .success(ChatAttachment(url: url, kind: isPDF ? .pdf : .text, text: text, imageData: nil))
    }

    /// 拼给模型看的附件块（图片走 OCR 文本时用）。
    static func contextBlock(for attachments: [ChatAttachment]) -> String {
        guard !attachments.isEmpty else { return "" }
        let blocks = attachments.enumerated().map { index, attachment -> String in
            let title = attachment.isImage
                ? "【图片 \(index + 1)：\(attachment.name)（本地 OCR 识别，可能不全）】"
                : "【附件 \(index + 1)：\(attachment.name)】"
            let body = attachment.text.isEmpty ? "（这里没有识别到文字）" : attachment.text
            return title + "\n```\n" + body + "\n```"
        }
        return "以下是用户附上的内容：\n\n" + blocks.joined(separator: "\n\n")
    }

    // MARK: - 图片

    /// 按长边缩放并转成 JPEG（视觉模型要的就是这个尺寸）。
    private static func downscaledJPEG(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: imageMaxPixel,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let bitmap = NSBitmapImageRep(cgImage: thumbnail)
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    /// 系统级 OCR：中文优先，其次英文。
    private static func recognizeText(in jpeg: Data) -> String {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return "" }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil else { return "" }

        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
