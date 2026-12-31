/// 主控端下载落盘：把私有暂存文件发布到公共「下载」目录。
///
/// Android 10+ 的公共目录必须经 MediaStore 写入，Android 9- 原生侧返回
/// null，本层退化为保留私有暂存路径（历史行为）。发布失败同样不能影响
/// 传输成功判定，因此这里吞掉所有异常并返回 null。
library;

import 'dart:io';

import 'package:flutter/services.dart';

class PublicDownloadPublisher {
  static const MethodChannel _channel = MethodChannel('quickdesk/file_store');

  /// [staged] 是下载落到私有目录的完成文件；发布器只读取它，不移动/删除。
  /// 返回公共路径（形如 /sdcard/Download/QuickDesk/xxx），失败返回 null。
  static Future<String?> publish(String filename, File staged) async {
    try {
      return await _channel.invokeMethod<String>('publishToDownloads', {
        'sourcePath': staged.path,
        'displayName': filename,
        // 与被控端上传共用同一子目录，两个方向的公共文件集中在一处。
        'subDir': 'QuickDesk',
      });
    } catch (_) {
      return null;
    }
  }
}
