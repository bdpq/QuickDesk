/// host_file_picker.dart - 被控端"下载文件"用的自定义文件选择器
///
/// 为什么不直接用 file_picker：它的 Android 实现把 pendingResult 保存在
/// 静态字段里。远程被控时 QuickDesk 常常不在前台，系统会拦截后台 Activity
/// 启动，选择页停在任务栈里永远不返回结果；此后每次 pickFiles 都会立刻抛
/// already_active，表现为"点下载没反应或秒失败"。
///
/// 这里改走专用 MethodChannel，原生侧每次请求独立登记、带 120s 超时，并在
/// Activity 销毁时复位；前台/锁屏等无法展示选择页的情况会返回明确错误码，
/// 由本层翻译成可直接展示给用户的中文原因。
library;

import 'package:flutter/services.dart';

import '../util/diag_log.dart';

/// 选择文件失败。[code] 为原生错误码，[message] 已是可展示的中文描述。
class HostFilePickerException implements Exception {
  const HostFilePickerException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'HostFilePickerException($code): $message';
}

/// 被控端挑选本地文件的通道封装。
class HostFilePickerChannel {
  static const MethodChannel _channel = MethodChannel('quickdesk/file_picker');

  /// 弹出系统文件选择器。
  ///
  /// 返回选中文件的本地路径；用户取消返回 null；失败抛
  /// [HostFilePickerException]。
  static Future<String?> pickFile() async {
    try {
      DiagLog.log('PICK', 'invoke pickFile');
      final path = await _channel.invokeMethod<String>('pickFile');
      DiagLog.log('PICK', 'result path=$path');
      return path;
    } on PlatformException catch (error) {
      DiagLog.log('PICK', 'platform error code=${error.code} message=${error.message}');
      throw HostFilePickerException(error.code, _describe(error));
    } on MissingPluginException {
      DiagLog.log('PICK', 'missing plugin');
      throw const HostFilePickerException('unsupported', '当前平台不支持选择文件');
    }
  }

  static String _describe(PlatformException error) {
    switch (error.code) {
      case 'not_foreground':
        return '手机端 QuickDesk 不在前台或已锁屏，请先在手机上打开应用并解锁后重试';
      case 'already_active':
        return '上一次文件选择尚未结束，请在手机上完成或取消后重试';
      case 'foreground_required':
        return '未能打开文件选择器，请在手机上解锁并保持 QuickDesk 在前台后重试';
      case 'timeout':
        return '选择文件超时，请重试';
      case 'copy_failed':
        return '无法读取所选文件，请换一个文件重试';
      case 'launch_failed':
        return '无法打开文件选择器，请重试';
      case 'picker_blocked':
        return '无法弹出系统文件选择器，请解锁手机并将 QuickDesk 切到前台后重试';
      case 'picker_closed':
        return '文件选择已关闭，请重试';
      case 'activity_destroyed':
        return '页面已关闭，请重试';
      default:
        final message = error.message;
        return message != null && message.isNotEmpty ? message : '选择文件失败';
    }
  }
}
