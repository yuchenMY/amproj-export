// 猫鹤 AM · 编辑器流畅度优化与 AE 风格分段预渲染引擎（仅作用于 6.2.58 / 865 实时预览，严格隔离导出）
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 安装编辑器性能优化钩子（幂等，仅在 Build 865 启用）。
FOUNDATION_EXPORT void AMEditorPerformanceInstall(void);

/// 当前是否处于编辑器（ProjectEditVC）活跃状态；用于抑制非编辑器后台扫描与浮层开销。
FOUNDATION_EXPORT BOOL AMEditorPerformanceIsEditorActive(void);

/// 供主入口触摸监控调用：用户触摸开始/结束时立即让路后台预渲染并切换交互态。
FOUNDATION_EXPORT void AMEditorPerformanceNotifyTouchActive(BOOL active, NSString * _Nullable viewClassName);

NS_ASSUME_NONNULL_END
