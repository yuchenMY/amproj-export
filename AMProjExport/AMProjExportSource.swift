import Foundation

/// 读取 865 当前完成页的 Swift source.url，失败返回空指针。
/// 仅在主线程呈现完成页时调用；不扫描缓存，不跨次保存地址。
/// 返回保留的 NSURL，调用方必须用 CFBridgingRelease 接管一次。
@_cdecl("AMProjCopyExportSuccessSourceURL")
public func copyExportSuccessSourceURL(_ pointer: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard let pointer else { return nil }
    let controller = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
    guard String(reflecting: type(of: controller)) == "AlightMotion.ExportSuccessVC" else { return nil }
    let fields = Mirror(reflecting: controller).children
    guard let source = fields.first(where: { $0.label == "source" })?.value,
          String(reflecting: type(of: source)) == "AlightMotion.ExportPreviewSource" else { return nil }
    let sourceFields = Mirror(reflecting: source).children
    guard let kind = sourceFields.first(where: { $0.label == "type" })?.value,
          String(describing: kind) == "video",
          let url = sourceFields.first(where: { $0.label == "url" })?.value as? URL,
          url.isFileURL else { return nil }
    return Unmanaged.passRetained(url as NSURL).toOpaque()
}
