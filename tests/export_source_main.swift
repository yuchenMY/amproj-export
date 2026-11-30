import Foundation

func resolved(_ page: AnyObject) -> URL? {
    let result = copyExportSuccessSourceURL(Unmanaged.passUnretained(page).toOpaque())
    return result.map { Unmanaged<NSURL>.fromOpaque($0).takeRetainedValue() as URL }
}
@main struct ExportSourceTest {
    static func main() {
        let old = URL(fileURLWithPath: "/previous.mp4")
        let current = URL(fileURLWithPath: "/current.mp4")
        let page = ExportSuccessVC()
        page.source = ExportPreviewSource(type: .video, url: current, mimeType: "video/mp4")
        precondition(resolved(page) == current)
        page.source = ExportPreviewSource(type: .video, url: old, mimeType: "video/mp4")
        precondition(resolved(page) == old)
        page.source = ExportPreviewSource(type: .image, url: current, mimeType: "image/png")
        precondition(resolved(page) == nil)
        page.source = ExportPreviewSource(type: .video, url: URL(string: "https://example.invalid/video.mp4")!, mimeType: "video/mp4")
        precondition(resolved(page) == nil)
        precondition(resolved(NSObject()) == nil)
        precondition(copyExportSuccessSourceURL(nil) == nil)
        precondition(resolved(ExportSuccessVC()) == URL(fileURLWithPath: "/initial.mp4"))
        print("SWIFT_EXPORT_SOURCE_PASS")
    }
}
