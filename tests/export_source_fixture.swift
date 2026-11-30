import Foundation
#if canImport(UIKit)
import UIKit
typealias CompletionBase = UIViewController
#else
typealias CompletionBase = NSObject
#endif

enum ExportPreviewSourceType { case video, image }
struct ExportPreviewSource {
    let type: ExportPreviewSourceType
    let url: URL
    let mimeType: String
}
final class ExportSuccessVC: CompletionBase {
    // Intentionally not @objc: KVC cannot read this Swift struct.
    var source = ExportPreviewSource(type: .video, url: URL(fileURLWithPath: "/initial.mp4"), mimeType: "video/mp4")
    @objc var videoURL: NSURL?
}

@_cdecl("AMProjMakeExportSourceFixture")
func makeExportSourceFixture(_ urlPointer: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard let urlPointer else { return nil }
    let url = Unmanaged<NSURL>.fromOpaque(urlPointer).takeUnretainedValue() as URL
    let page = ExportSuccessVC()
    page.source = ExportPreviewSource(type: .video, url: url, mimeType: "video/mp4")
    return Unmanaged.passRetained(page).toOpaque()
}
