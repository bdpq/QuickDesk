/// 被控端（Win 控 Android）接收文件后的落盘策略。
///
/// 历史行为：先复制一份到 app 私有 Received/ 再发布到公共 Download/QuickDesk，
/// 两份都留。私有副本在 Android 11+ 用户根本访问不到，却占双份空间。
/// 现在改为：发布成功就删除私有副本，只有发布失败才保留作为兜底——
/// 既不让文件丢，也不浪费空间。
library;

import 'dart:io';

/// 生成私有持久化副本（内部完成同名去重），返回该文件。
typedef PrivateCopyPreparer = Future<File> Function(String filename, File staged);

/// 把私有副本发布到公共「下载」目录，返回公共路径；失败返回 null 或抛错。
typedef PublicFilePublisher = Future<String?> Function(
    String filename, File privateCopy);

/// 发布成功 → 删除私有副本，返回公共路径。
/// 发布失败（null 或异常）→ 保留私有副本并返回其路径，保证文件不丢。
Future<String> publishReceivedFile({
  required String filename,
  required File staged,
  required PrivateCopyPreparer preparePrivate,
  required PublicFilePublisher publishPublic,
}) async {
  final private = await preparePrivate(filename, staged);
  try {
    final publicPath = await publishPublic(filename, private);
    if (publicPath != null && publicPath.isNotEmpty) {
      // 公共目录已有完整副本；私有副本用户不可见且浪费空间，删掉。
      // 删除失败（文件被占用等）不影响传输成功，公共副本仍然有效。
      try {
        await private.delete();
      } catch (_) {}
      return publicPath;
    }
  } catch (_) {
    // 发布失败，保留私有副本兜底。
  }
  return private.path;
}
