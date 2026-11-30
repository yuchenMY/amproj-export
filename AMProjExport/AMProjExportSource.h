#import <Foundation/Foundation.h>

// 主线程读取当前 Swift 完成页；失败返回 NULL，成功返回保留的 NSURL。
// 调用方必须用 CFBridgingRelease 接管一次；无缓存或跨次导出状态。
FOUNDATION_EXPORT void * _Nullable AMProjCopyExportSuccessSourceURL(const void * _Nullable controller);
