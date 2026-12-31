/// host_file_browser.dart - Android 被控端的远端文件浏览器
///
/// Windows/Web 主控端在协商出 `quickdeskFileBrowserV1` 后，通过
/// `quickdesk-file-browser` DataChannel 请求目录列表，并通过
/// `quickdesk-file-transfer-<id>` 通道上传/下载选中的条目。
///
/// 线协议（与 WebClient/js/protocol/file-browser.js 一致）：
///
///   FileBrowserListRequest { uint32 request = 1; string directory_id = 2; }
///   FileBrowserListResult  { uint32 request = 1; string id = 2;
///                            string name = 3; string parent = 4;
///                            repeated Entry entries = 5; bool last = 6;
///                            bool truncated = 7; bool error = 8; }
///   Entry { string id = 1; string name = 2; bool is_directory = 3;
///           uint64 size = 4; }
///
/// 每个列表响应不超过 8192 字节，条目总数不超过 1024；每次成功列表都会
/// 轮换当前可用的条目令牌，旧令牌随即失效。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'file_transfer.dart';
import 'host_file_transfer.dart';
import 'proto/wire.dart';

const String _browserMaxBytesMarker = 'quickdesk-file-browser';

class HostFileBrowser {
  HostFileBrowser({
    List<Directory>? roots,
    this.hasStorageAccess,
    this.onEvent,
    this.onLog,
    this.idleTimeout = const Duration(seconds: 60),
    this.maxEntries = 1024,
  }) : _rootsOverride = roots;

  static bool isBrowserChannel(String label) => label == _browserMaxBytesMarker;

  final List<Directory>? _rootsOverride;
  final bool Function()? hasStorageAccess;
  final void Function(HostFileEvent event)? onEvent;
  final void Function(String message)? onLog;
  final Duration idleTimeout;
  final int maxEntries;

  FileTransferChannel? _channel;
  Future<void> _queue = Future<void>.value();
  Timer? _idleTimer;
  bool _disposed = false;
  bool _notifiedMissingAccess = false;

  /// 当前列表轮次仍然有效的令牌。每次成功列出目录后整体替换。
  final Map<String, String> _allowedDirs = {};
  final Map<String, String> _allowedFiles = {};

  void _log(String message) {
    onLog?.call(message);
  }

  void _notifyFailed(String message) {
    onEvent?.call(HostFileEvent(
      kind: HostFileEventKind.failed,
      filename: '文件浏览',
      message: message,
    ));
  }

  /// 接管控制端创建的 quickdesk-file-browser 通道。
  void accept(FileTransferChannel channel) {
    if (_disposed) {
      unawaited(channel.close());
      return;
    }
    final old = _channel;
    if (old != null && !identical(old, channel)) {
      old.onData = null;
      old.onClosed = null;
      unawaited(old.close().catchError((Object _) {}));
    }
    _channel = channel;
    _log('browser accept open=${channel.isOpen}');
    channel.onOpen = () => _log('browser open');
    channel.onClosed = () {
      if (identical(_channel, channel)) {
        _channel = null;
        _idleTimer?.cancel();
        _idleTimer = null;
        _log('browser closed');
      }
    };
    channel.onData = (bytes) {
      if (_disposed || !identical(_channel, channel)) return;
      _touch();
      // 按到达顺序串行处理，避免刷新/导航的回复交错。
      _queue = _queue
          .then((_) => _handleRequest(channel, bytes))
          .catchError((Object error) {
        _log('browser request failed: $error');
      });
    };
    _touch();
  }

  void _touch() {
    _idleTimer?.cancel();
    _idleTimer = Timer(idleTimeout, () {
      final channel = _channel;
      if (channel == null) return;
      _log('browser idle timeout');
      _channel = null;
      channel.onData = null;
      channel.onClosed = null;
      unawaited(channel.close().catchError((Object _) {}));
    });
  }

  bool _storageAllowed() => hasStorageAccess?.call() ?? true;

  Future<void> _handleRequest(FileTransferChannel channel, Uint8List bytes) async {
    if (_disposed || !identical(_channel, channel)) return;
    int requestId = 0;
    String directoryId = '';
    try {
      final reader = ProtobufReader(bytes);
      while (reader.hasMore) {
        final tag = reader.readTag();
        if (tag.fieldNumber == 1 && tag.wireType == 0) {
          requestId = reader.readVarint();
        } else if (tag.fieldNumber == 2 && tag.wireType == 2) {
          directoryId = reader.readString();
        } else {
          reader.skipField(tag.wireType);
        }
      }
    } catch (error) {
      _log('browser bad request: $error');
      return;
    }
    if (requestId <= 0 || requestId > 0xffffffff) {
      _log('browser invalid request id=$requestId');
      return;
    }
    _log('browser request seq=$requestId dir=${directoryId.isEmpty ? '<root>' : directoryId}');
    try {
      if (!_storageAllowed()) {
        if (!_notifiedMissingAccess) {
          _notifiedMissingAccess = true;
          _notifyFailed('需要开启“所有文件访问权限”，Windows 才能浏览和下载手机文件');
        }
        await _sendError(channel, requestId);
        return;
      }
      final listing = await _buildListing(directoryId);
      _allowedDirs
        ..clear()
        ..addAll(listing.dirs);
      _allowedFiles
        ..clear()
        ..addAll(listing.files);
      final frames = _encodeListing(listing, requestId);
      for (final frame in frames) {
        if (_disposed || !identical(_channel, channel)) return;
        if (!channel.isOpen) {
          _log('browser channel not open while sending');
          return;
        }
        await channel.send(frame);
      }
      _log('browser reply seq=$requestId entries=${listing.entries.length} '
          'truncated=${listing.truncated} chunks=${frames.length}');
    } catch (error) {
      _log('browser list failed dir=${directoryId.isEmpty ? '<root>' : directoryId}: $error');
      await _sendError(channel, requestId);
    }
  }

  Future<void> _sendError(FileTransferChannel channel, int requestId) async {
    final frame = concatBytes([
      varintField(1, requestId),
      lengthDelimitedField(2, ''),
      lengthDelimitedField(3, ''),
      lengthDelimitedField(4, ''),
      varintField(6, true),
      varintField(8, true),
    ]);
    try {
      if (channel.isOpen) await channel.send(frame);
    } catch (error) {
      _log('browser send error reply failed: $error');
    }
  }

  // ==================== 路径与令牌 ====================

  static String _tokenOf(String kind, String path) {
    var token = crypto.md5.convert(utf8.encode('quickdesk-fb:$kind:$path')).toString();
    if (RegExp(r'^0+$').hasMatch(token)) {
      token = crypto.md5.convert(utf8.encode('quickdesk-fb:$kind:$path#')).toString();
    }
    return token;
  }

  List<Directory> _storageRoots() {
    final override = _rootsOverride;
    if (override != null) {
      return override.where((d) => d.existsSync()).toList();
    }
    final result = <Directory>[];
    final seen = <String>{};
    void add(String path) {
      if (path.isEmpty || !seen.add(path)) return;
      final dir = Directory(path);
      try {
        if (dir.existsSync()) result.add(dir);
      } catch (_) {}
    }

    final env = Platform.environment['EXTERNAL_STORAGE'];
    if (env != null && env.isNotEmpty) add(env);
    add('/storage/emulated/0');
    final storage = Directory('/storage');
    try {
      if (storage.existsSync()) {
        for (final entity in storage.listSync(followLinks: false)) {
          final path = entity.path;
          if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.directory) continue;
          final name = _baseName(path);
          if (name.isEmpty || name == 'emulated' || name == 'self') continue;
          add(path);
        }
      }
    } catch (_) {}
    return result;
  }

  static String _baseName(String path) {
    final separator = Platform.pathSeparator;
    var normalized = path;
    while (normalized.length > 1 && normalized.endsWith(separator)) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    final index = normalized.lastIndexOf(separator);
    return index < 0 ? normalized : normalized.substring(index + 1);
  }

  static String _join(String dir, String name) => dir.endsWith(Platform.pathSeparator)
      ? '$dir$name'
      : '$dir${Platform.pathSeparator}$name';

  Future<_HostListing> _buildListing(String directoryId) async {
    if (directoryId.isEmpty) {
      return _listRoots();
    }
    final path = _allowedDirs[directoryId];
    if (path == null) {
      throw StateError('Directory token is stale or unknown');
    }
    return _listDirectory(path, directoryId);
  }

  _HostListing _listRoots() {
    final roots = _storageRoots();
    final entries = <_HostEntry>[];
    final dirs = <String, String>{};
    final used = <String>{};
    final rootNames = <String>{};
    for (final root in roots) {
      var display = _baseName(root.path) == '0' || root.path.contains('/emulated/0')
          ? '内部存储'
          : '存储卡 ${_baseName(root.path)}';
      if (display.contains('\\')) display = display.replaceAll('\\', '_');
      while (!rootNames.add(display)) {
        display = '$display (${rootNames.length})';
      }
      final token = _uniqueToken(_tokenOf('d', root.path), used);
      used.add(token);
      entries.add(_HostEntry(
        token: token,
        name: display,
        isDirectory: true,
        size: 0,
        path: root.path,
      ));
      dirs[token] = root.path;
    }
    if (entries.isEmpty) {
      throw StateError('No accessible storage directory');
    }
    final limited = entries.length > maxEntries;
    final rows = limited ? entries.sublist(0, maxEntries) : entries;
    if (limited) {
      for (final row in entries.sublist(maxEntries)) {
        dirs.remove(row.token);
      }
    }
    return _HostListing(
      id: '',
      parent: '',
      name: 'Android',
      entries: rows,
      dirs: dirs,
      files: const {},
      truncated: limited,
    );
  }

  Future<_HostListing> _listDirectory(String dirPath, String directoryId) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      throw StateError('Directory does not exist');
    }
    final roots = _storageRoots().map((d) => d.path).toSet();
    final isVolumeRoot = roots.contains(dirPath);
    final parentPath = isVolumeRoot ? '' : _parentOf(dirPath);
    final parentToken = parentPath.isEmpty ? '' : _tokenOf('d', parentPath);
    final dirToken = directoryId;

    final raw = await dir.list(followLinks: false).toList();
    final rows = <_HostEntry>[];
    for (final entity in raw) {
      try {
        final name = _baseName(entity.path);
        if (name.isEmpty || name == '.' || name == '..') continue;
        if (name.contains('\u0000') || name.contains('\\')) continue;
        final type = await FileSystemEntity.type(entity.path, followLinks: false);
        if (type == FileSystemEntityType.directory) {
          rows.add(_HostEntry(
            token: '',
            name: name,
            isDirectory: true,
            size: 0,
            path: entity.path,
          ));
        } else if (type == FileSystemEntityType.file) {
          rows.add(_HostEntry(
            token: '',
            name: name,
            isDirectory: false,
            size: await File(entity.path).length(),
            path: entity.path,
          ));
        }
      } catch (_) {
        // 单个条目不可读/已被删除时跳过，不影响整个目录。
      }
    }
    rows.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    final truncated = rows.length > maxEntries;
    final selected = truncated ? rows.sublist(0, maxEntries) : rows;

    final used = <String>{dirToken, parentToken};
    final dirs = <String, String>{dirToken: dirPath};
    final files = <String, String>{};
    if (parentToken.isNotEmpty) dirs[parentToken] = parentPath;
    final assigned = <_HostEntry>[];
    for (final row in selected) {
      final token = _uniqueToken(
        _tokenOf(row.isDirectory ? 'd' : 'f', row.path),
        used,
      );
      used.add(token);
      assigned.add(_HostEntry(
        token: token,
        name: row.name,
        isDirectory: row.isDirectory,
        size: row.size,
        path: row.path,
      ));
      if (row.isDirectory) {
        dirs[token] = row.path;
      } else {
        files[token] = row.path;
      }
    }
    return _HostListing(
      id: dirToken,
      parent: parentToken,
      name: _baseName(dirPath),
      entries: assigned,
      dirs: dirs,
      files: files,
      truncated: truncated,
    );
  }

  static String _parentOf(String path) {
    final separator = Platform.pathSeparator;
    var normalized = path;
    while (normalized.length > 1 && normalized.endsWith(separator)) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    final index = normalized.lastIndexOf(separator);
    if (index <= 0) return separator;
    return normalized.substring(0, index);
  }

  static String _uniqueToken(String base, Set<String> used) {
    if (!used.contains(base)) return base;
    for (var i = 1; i < 1000; i++) {
      final token =
          crypto.md5.convert(utf8.encode('quickdesk-fb:alt:$base:$i')).toString();
      if (!RegExp(r'^0+$').hasMatch(token) && !used.contains(token)) {
        return token;
      }
    }
    throw StateError('Unable to allocate unique entry token');
  }

  // ==================== 响应编码 ====================

  List<Uint8List> _encodeListing(_HostListing listing, int requestId) {
    final encodedEntries = <Uint8List>[];
    for (final entry in listing.entries) {
      encodedEntries.add(concatBytes([
        lengthDelimitedField(1, entry.token),
        lengthDelimitedField(2, entry.name),
        varintField(3, entry.isDirectory),
        varintField(4, entry.size),
      ]));
    }
    final frames = <Uint8List>[];
    Uint8List build(List<Uint8List> batch, {required bool last}) {
      return concatBytes([
        varintField(1, requestId),
        lengthDelimitedField(2, listing.id),
        lengthDelimitedField(3, listing.name),
        lengthDelimitedField(4, listing.parent),
        for (final e in batch) lengthDelimitedField(5, e),
        varintField(6, last),
        if (listing.truncated && last) varintField(7, true),
      ]);
    }

    if (encodedEntries.isEmpty) {
      frames.add(build(const [], last: true));
      return frames;
    }
    var index = 0;
    while (index < encodedEntries.length) {
      final batch = <Uint8List>[];
      var current = build(const [], last: false);
      while (index < encodedEntries.length) {
        final entry = encodedEntries[index];
        final entryField = lengthDelimitedField(5, entry);
        if (batch.isNotEmpty && current.length + entryField.length > 8192) {
          break;
        }
        if (current.length + entryField.length > 8192) {
          throw StateError('Single directory entry exceeds frame limit');
        }
        batch.add(entry);
        current = concatBytes([current, entryField]);
        index++;
      }
      final last = index >= encodedEntries.length;
      final frame = build(batch, last: last);
      if (frame.length > 8192) {
        throw StateError('Directory listing frame exceeds limit');
      }
      frames.add(frame);
    }
    return frames;
  }

  // ==================== 供文件传输复用的令牌解析 ====================

  /// 浏览器下载：把条目令牌解析为手机上的普通文件路径。
  Future<String> resolveSource(String sourceId) async {
    if (sourceId.startsWith('qd-folder:')) {
      throw StateError('Folder download is not supported by this host');
    }
    if (!_storageAllowed()) {
      throw StateError('未开启“所有文件访问权限”');
    }
    final path = _allowedFiles[sourceId];
    if (path == null) {
      throw StateError('Source token is stale or unknown');
    }
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type != FileSystemEntityType.file) {
      throw StateError('Selected item is not a regular file');
    }
    return path;
  }

  /// 浏览器上传：把暂存文件写入当前选中的远端目录，绝不覆盖同名文件。
  Future<String> publishToDirectory(
    String filename,
    File staged,
    String destinationId,
  ) async {
    if (!_storageAllowed()) {
      throw StateError('未开启“所有文件访问权限”');
    }
    final dirPath = _allowedDirs[destinationId];
    if (dirPath == null) {
      throw StateError('Destination directory is stale or unknown');
    }
    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      throw StateError('Destination directory no longer exists');
    }
    final safe = FileTransferManager.sanitizeDownloadName(filename);
    for (var attempt = 0; attempt < 1000; attempt++) {
      final candidate = attempt == 0 ? safe : _numberedName(safe, attempt);
      final target = File(_join(dir.path, candidate));
      try {
        await target.create(exclusive: true);
      } on FileSystemException {
        continue;
      }
      try {
        final sink = target.openWrite(mode: FileMode.writeOnly);
        await staged.openRead().pipe(sink);
        return target.path;
      } catch (error) {
        try {
          await target.delete();
        } catch (_) {}
        rethrow;
      }
    }
    throw StateError('Too many files with the same name');
  }

  static String _numberedName(String filename, int index) {
    final dot = filename.lastIndexOf('.');
    if (dot <= 0) return '$filename ($index)';
    return '${filename.substring(0, dot)} ($index)${filename.substring(dot)}';
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _idleTimer?.cancel();
    _allowedDirs.clear();
    _allowedFiles.clear();
    final channel = _channel;
    _channel = null;
    if (channel != null) {
      channel.onOpen = null;
      channel.onData = null;
      channel.onClosed = null;
      try {
        await channel.close();
      } catch (_) {}
    }
  }
}

class _HostEntry {
  final String token;
  final String name;
  final bool isDirectory;
  final int size;
  final String path;

  const _HostEntry({
    required this.token,
    required this.name,
    required this.isDirectory,
    required this.size,
    required this.path,
  });
}

class _HostListing {
  final String id;
  final String parent;
  final String name;
  final List<_HostEntry> entries;
  final Map<String, String> dirs;
  final Map<String, String> files;
  final bool truncated;

  const _HostListing({
    required this.id,
    required this.parent,
    required this.name,
    required this.entries,
    required this.dirs,
    required this.files,
    required this.truncated,
  });
}
