/// host_controller.dart - 被控端总控
///
/// 串起：设备注册(provision) → 访问码同步 → 屏幕采集 → 申请 host signal_token
/// → 连接信令监听(HostSession) → 心跳保活；并把收到的输入事件转交注入层。
///
/// 状态机对上层 UI 暴露 HostStatus 流。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../api/host_api.dart';
import '../api/signaling_api.dart' show SignalingApiException, IceServerEntry;
import 'lan_storage.dart';
import '../protocol/signaling/lan.dart';
import '../protocol/signaling/lan_pair.dart';
import '../l10n/app_strings.dart';
import '../protocol/auth/spake2.dart' as spake2;
import '../protocol/host_file_transfer.dart';
import '../protocol/host_session.dart';
import '../util/received_file.dart';
import 'host_credential_store.dart';
import 'host_file_picker.dart';
import 'host_presence.dart';
import 'input_injector.dart';
import 'screen_capture.dart';

enum HostStage {
  idle,
  provisioning,
  needAccessibility, // 无障碍未开启，等待用户授权
  requestingCapture, // 等待屏幕采集授权
  connecting, // 连接信令
  recovering, // 自动恢复时仍可手动停止
  online, // 已上线待命/被控中
  error,
}

class HostStatus {
  final HostStage stage;
  final String? deviceId;
  final String? accessCode;
  final String? lanAddress;
  final int peerCount;
  final List<ConnectedHostClient> clients;
  final String? message;

  HostStatus({
    required this.stage,
    this.deviceId,
    this.accessCode,
    this.lanAddress,
    this.peerCount = 0,
    this.clients = const [],
    this.message,
  });
}

class HostController {
  static const _identityChannel = MethodChannel('quickdesk/host_identity');
  static const _fileStoreChannel = MethodChannel('quickdesk/file_store');
  static const _fileAccessChannel = MethodChannel('quickdesk/file_access');

  /// Android 被控端向控制端声明文件传输与文件管理器能力。
  static const String hostCapabilities =
      'fileTransfer quickdeskFileBrowserV1';

  final String signalingUrl;
  final String? apiKey;

  final HostCredentialStore? _providedStore;
  final HostApi? _providedApi;
  late final HostCredentialStore _store = _providedStore ??
      HostCredentialStore(signalingUrl: signalingUrl, apiKey: apiKey);
  final ScreenCapture _capture;
  final InputInjector _injector;
  late final HostApi _api =
      _providedApi ?? HostApi(signalingUrl, apiKey: apiKey);

  Future<void>? _starting;
  Future<void>? _stopping;
  int _generation = 0;
  bool _disposed = false;

  HostCredentials? _creds;
  LanEndpoint? _local;
  String? _localCode;
  bool _keepLocal = false;
  final _lanStorage = const LanStorage();
  Future<void>? _rotation;
  bool get rotateAfterLast => _creds?.rotateAfterLast == true;
  HostSession? _session;
  HostPresence? _presence;
  ScreenCaptureResult? _captureResult;
  final List<StreamSubscription> _subs = [];

  final _statusCtrl = StreamController<HostStatus>.broadcast();
  Stream<HostStatus> get onStatus => _statusCtrl.stream;

  final _fileEventCtrl = StreamController<HostFileEvent>.broadcast();
  Stream<HostFileEvent> get onFileEvent => _fileEventCtrl.stream;

  HostStage _stage = HostStage.idle;
  int _peerCount = 0;
  bool _updatingAccessCode = false;
  bool _fileAccessGranted = false;

  /// 是否已授予 Android “所有文件访问权限”（MANAGE_EXTERNAL_STORAGE）。
  bool get fileAccessGranted => _fileAccessGranted;

  HostController({
    required this.signalingUrl,
    this.apiKey,
    HostCredentialStore? credentialStore,
    HostApi? api,
    ScreenCapture? capture,
    InputInjector? injector,
  })  : _providedStore = credentialStore,
        _providedApi = api,
        _capture = capture ?? ScreenCapture(),
        _injector = injector ?? InputInjector();

  String? get deviceId => _creds?.deviceId;
  String? get managementSecret => _local == null ? _creds?.deviceSecret : null;
  String? get accessCode => _creds?.accessCode;

  // ==================== 被控端文件传输 ====================

  /// 控制端上传完成：先把暂存文件落到 app 私有外部目录（保证一定能写），
  /// 再尝试通过 MediaStore 发布到系统「下载/QuickDesk」。发布成功即删除
  /// 私有副本；发布失败保留私有副本兜底。Android 10 以下保持私有目录路径。
  Future<String> _publishReceivedFile(String filename, File staged) async {
    return publishReceivedFile(
      filename: filename,
      staged: staged,
      preparePrivate: (name, source) async {
        final dir = await _receivedDir();
        final target = await _uniqueTarget(dir, name);
        await source.copy(target);
        return File(target);
      },
      publishPublic: (name, privateCopy) =>
          _fileStoreChannel.invokeMethod<String>(
        'publishToDownloads',
        {
          'sourcePath': privateCopy.path,
          'displayName': privateCopy.path.split(Platform.pathSeparator).last,
        },
      ),
    );
  }

  Future<Directory> _receivedDir() async {
    Directory base;
    try {
      base = await getExternalStorageDirectory() ??
          await getApplicationDocumentsDirectory();
    } catch (_) {
      base = await getApplicationDocumentsDirectory();
    }
    final dir = Directory(
      '${base.path}${Platform.pathSeparator}QuickDesk'
      '${Platform.pathSeparator}Received',
    );
    await dir.create(recursive: true);
    return dir;
  }

  /// 同名文件不覆盖，追加 (1)/(2) 后缀，避免重复上传丢数据。
  Future<String> _uniqueTarget(Directory dir, String filename) async {
    var candidate = '${dir.path}${Platform.pathSeparator}$filename';
    var index = 1;
    while (await File(candidate).exists()) {
      final dot = filename.lastIndexOf('.');
      final name = dot > 0 ? filename.substring(0, dot) : filename;
      final ext = dot > 0 ? filename.substring(dot) : '';
      candidate = '${dir.path}${Platform.pathSeparator}$name ($index)$ext';
      index++;
    }
    return candidate;
  }

  /// 控制端请求下载：在本机弹文件选择器（被控画面上可直接操作）。
  Future<String?> _pickOutgoingFile() => HostFilePickerChannel.pickFile();

  /// 刷新共享存储权限状态。Windows 仅传文件/文件管理器需要该权限。
  Future<bool> refreshFileAccess() async {
    bool granted = false;
    try {
      granted = await _fileAccessChannel.invokeMethod<bool>('isGranted') ?? false;
    } catch (_) {
      granted = false;
    }
    _fileAccessGranted = granted;
    return granted;
  }

  /// 打开系统“所有文件访问权限”授权页。
  Future<void> openFileAccessSettings() async {
    try {
      await _fileAccessChannel.invokeMethod<void>('openSettings');
    } catch (_) {}
  }

  void _emitFileEvent(HostFileEvent event) {
    if (!_disposed && !_fileEventCtrl.isClosed) _fileEventCtrl.add(event);
  }

  /// 传输暂存目录用应用 cache（比 Directory.systemTemp 在 Android 上更可靠）。
  Future<Directory?> _stagingRoot() async {
    try {
      return await getTemporaryDirectory();
    } catch (_) {
      return null;
    }
  }

  Future<HostCredentials> loadCredentials() async {
    _creds = await _store.load();
    return _creds!;
  }

  /// 启动被控：完整流程。调用前应确保无障碍已开启（否则会停在 needAccessibility）。
  Future<void> revokeLocal(String id) async {
    final session = _session;
    if (_local != null && session != null) {
      await session.revokeLocal(id);
    } else {
      await const LocalTrustStore(host: true).remove(id);
    }
  }

  Future<void> start(
      {LanEndpoint? local, bool keepLocal = false, ReviewLocal? review}) async {
    if (_disposed ||
        _starting != null ||
        _stopping != null ||
        _presence != null ||
        _session != null ||
        _updatingAccessCode) {
      return;
    }
    final generation = ++_generation;
    _local = local;
    _keepLocal = keepLocal;
    _localCode = null;
    final work = _start(generation, review);
    _starting = work;
    try {
      await work;
    } finally {
      _starting = null;
    }
  }

  void _check(int generation) {
    if (_disposed || generation != _generation) throw const _HostCancelled();
  }

  Future<void> _start(int generation, ReviewLocal? review) async {
    try {
      final local = _local;
      if (local == null) _creds = await _store.load();
      _check(generation);

      // 0. 无障碍开关检查（输入注入前提）
      _emit(HostStage.requestingCapture, message: L10n.t('host.msgCheckA11y'));
      final a11y = await _injector.isAccessibilityEnabled();
      _check(generation);
      if (!a11y) {
        _emit(HostStage.needAccessibility, message: L10n.t('host.msgNeedA11y'));
        return;
      }

      _capture.onEnded = () {
        if (_disposed || generation != _generation) return;
        _emit(HostStage.error, message: L10n.t('host.captureEnded'));
        unawaited(stop());
      };
      if (local != null) {
        final code = await _lanStorage.code(keep: _keepLocal);
        _check(generation);
        final id = await _lanStorage.device();
        _check(generation);
        await _open(generation, id, code, local: local, review: review);
        _check(generation);
        _localCode = code;
        _emit(HostStage.online, message: L10n.t('access.lanWaiting'));
        return;
      }

      final presence = HostPresence(
        api: _api,
        credentials: () => _creds!,
        connected: () => _session?.state == HostSessionState.listening,
        connect: () => _connectCloud(generation),
        reprovision: () async {
          await _releaseSession();
          _check(generation);
          await _provision(generation);
        },
        onStatus: (online) {
          if (_disposed || generation != _generation) return;
          final next = online ? HostStage.online : HostStage.recovering;
          if (_stage != next) {
            _emit(next,
                message: L10n.t(online ? 'host.msgOnline' : 'host.recovering'));
          }
        },
        onFatal: (error) {
          if (_disposed || generation != _generation) return;
          _emitFailure(error);
          unawaited(stop());
        },
      );
      _presence = presence;
      await presence.start();
    } on _HostCancelled {
      return;
    } catch (e) {
      if (generation != _generation || _disposed) return;
      _emitFailure(e);
      await _cleanup();
    }
  }

  void _emitFailure(Object error) {
    _emit(HostStage.error,
        message: error is SignalingApiException
            ? L10n.t('host.msgServerError', {'code': error.code})
            : _local == null
                ? L10n.t('host.msgStartFailed', {'e': 'HOST_START_FAILED'})
                : L10n.t('access.lanBusy'));
  }

  Future<void> _provision(int generation) async {
    final uuid = _creds!.deviceUuid;
    final result = await _api.provision(deviceUuid: uuid);
    // 一次性凭据必须保存在原服务器作用域，即使用户在请求期间停止。
    await _store.saveProvision(
      deviceId: result.deviceId,
      deviceSecret: result.deviceSecret,
    );
    _check(generation);
    _creds = await _store.load();
    _check(generation);
    if (_creds!.deviceUuid != uuid ||
        _creds!.deviceId != result.deviceId ||
        _creds!.deviceSecret != result.deviceSecret) {
      throw StateError('Host credential write failed');
    }
  }

  Future<void> _connectCloud(int generation) async {
    _check(generation);
    if (_session != null) {
      await _releaseSession();
      _check(generation);
    }
    if (!_creds!.isProvisioned) {
      if (_stage != HostStage.recovering) {
        _emit(HostStage.provisioning, message: L10n.t('host.msgProvisioning'));
      }
      await _provision(generation);
    }
    var code = _creds!.accessCode;
    if (code == null ||
        code.isEmpty ||
        _creds!.rotationPending ||
        _creds!.uploadPending) {
      if (code == null || code.isEmpty || _creds!.rotationPending) {
        code = HostCredentialStore.generateAccessCode(previous: code);
      }
      await _api.setAccessCode(
        deviceId: _creds!.deviceId!,
        deviceSecret: _creds!.deviceSecret!,
        accessCode: code,
      );
      await _store.saveAccessCode(code);
      _check(generation);
      _creds = await _store.load();
      _check(generation);
    }
    await _open(generation, _creds!.deviceId!, code);
  }

  Future<void> _open(int generation, String deviceId, String code,
      {LanEndpoint? local, ReviewLocal? review}) async {
    if (_captureResult == null) {
      _emit(HostStage.requestingCapture,
          message: L10n.t('host.msgRequestCapture'));
      _capture.onSizeChanged = (w, h) {
        _session?.updateScreenSize(w, h);
        final capture = _captureResult;
        if (capture != null) {
          _captureResult =
              ScreenCaptureResult(stream: capture.stream, width: w, height: h);
        }
      };
      _captureResult = await _capture.start();
      _check(generation);
      _emit(HostStage.connecting, message: L10n.t('host.msgConnecting'));
    }

    final iceServers = local != null
        ? const <IceServerEntry>[]
        : await _api.getIceServers(deviceSecret: _creds!.deviceSecret!);
    _check(generation);
    final token = local != null
        ? ''
        : await _api.issueSignalToken(
            deviceId: deviceId,
            deviceSecret: _creds!.deviceSecret!,
          );
    _check(generation);
    final certificate =
        await _identityChannel.invokeMethod<String>('getCertificate');
    _check(generation);
    if (certificate == null || certificate.isEmpty) {
      throw StateError('Android host certificate is unavailable');
    }
    final capture = _captureResult!;
    final stagingRoot = await _stagingRoot();
    await refreshFileAccess();
    _check(generation);
    final session = HostSession(
      signalingUrl: local?.url ?? signalingUrl,
      deviceId: deviceId,
      sharedSecretHash: spake2.getSharedSecretHash(deviceId, deviceId + code),
      hostCertificate: certificate,
      screenStreamProvider: () => capture.stream,
      screenWidth: capture.width,
      screenHeight: capture.height,
      iceServers: iceServers,
      capabilities: hostCapabilities,
      publishReceivedFile: _publishReceivedFile,
      pickOutgoingFile: _pickOutgoingFile,
      onFileEvent: _emitFileEvent,
      stagingRoot: stagingRoot,
      fileAccessGranted: () => _fileAccessGranted,
      onInput: (event) {
        if (!_disposed && generation == _generation) _injector.inject(event);
      },
    );
    _session = session;
    bool current() =>
        !_disposed && generation == _generation && identical(_session, session);
    _subs.add(session.onPeerCountChange.listen((n) {
      if (!current()) return;
      final left = _peerCount > 0 && n == 0;
      _peerCount = n;
      if (left && local == null && rotateAfterLast && _rotation == null) {
        session.pauseAccessCode();
        _rotation = _rotateLive(session, generation)
            .whenComplete(() => _rotation = null);
      }
      _emit(_stage);
    }));
    _subs.add(session.onStateChange.listen((s) {
      if (!current() || s != HostSessionState.failed) return;
      if (local == null) {
        _presence?.disconnected();
      } else {
        _emit(HostStage.error, message: L10n.t('host.msgSignalDropped'));
        unawaited(stop());
      }
    }));

    if (local == null) {
      await session.listen(token);
    } else {
      await session.listenLocal(local, code, review: review);
    }
  }

  Future<void> disconnectClient(
    String clientId, {
    DateTime? connectedAt,
  }) async {
    await _session?.disconnectClient(clientId, connectedAt: connectedAt);
  }

  Future<void> setRotation(bool enabled) async {
    if (_disposed || _local != null || _creds == null) return;
    await _store.setRotation(enabled);
    _creds = await _store.load();
  }

  Future<void> _rotateLive(HostSession session, int generation) async {
    try {
      await _store.markRotationPending();
      _creds = await _store.load();
      await _changeCode();
      if (_disposed || generation != _generation || session != _session) return;
      final id = _creds!.deviceId!;
      final code = _creds!.accessCode!;
      session.replaceCode(code, spake2.getSharedSecretHash(id, id + code));
      _emit(_stage, message: L10n.t('access.rotated'));
    } catch (_) {
      if (_disposed || generation != _generation || session != _session) return;
      // The remote write may have succeeded even if the response was lost.
      // Do not admit either secret until the next successful synchronization.
      _emit(_stage, message: L10n.t('access.rotateError'));
    }
  }

  Future<void> _changeCode() async {
    final code =
        HostCredentialStore.generateAccessCode(previous: _creds?.accessCode);
    await _api.setAccessCode(
      deviceId: _creds!.deviceId!,
      deviceSecret: _creds!.deviceSecret!,
      accessCode: code,
    );
    await _store.saveAccessCode(code);
    _creds = await _store.load();
  }

  Future<void> changeLocalCode() async {
    final session = _session;
    if (_local == null || session == null || _stage != HostStage.online) return;
    final code = await _lanStorage.code(keep: _keepLocal, rotate: true);
    if (_disposed || _session != session || _local == null) return;
    session.replaceCode(code,
        spake2.getSharedSecretHash(session.deviceId, session.deviceId + code));
    _localCode = code;
    _emit(HostStage.online);
  }

  /// 用户手动重设访问码
  Future<void> regenerateAccessCode() async {
    if (_disposed || _starting != null || _stopping != null) return;
    final generation = _generation;
    if (_stage != HostStage.idle && _stage != HostStage.error) {
      throw StateError('Stop hosting before changing the access code');
    }
    if (_session != null) throw StateError('Host session is still active');
    if (_creds == null || !_creds!.isProvisioned) return;
    if (_updatingAccessCode) return;
    _updatingAccessCode = true;
    try {
      await _changeCode();
      if (!_disposed && generation == _generation) _emit(_stage);
    } finally {
      _updatingAccessCode = false;
    }
  }

  void wake() => _presence?.wake();

  Future<void> stop() {
    ++_generation;
    _presence?.cancel();
    _capture.onEnded = null;
    _capture.onSizeChanged = null;
    return _stopping ??= _stop().whenComplete(() => _stopping = null);
  }

  Future<void> _stop() async {
    // 网络请求有自己的超时。用户停止时先释放屏幕采集，不等待 HTTP/WS。
    if (_captureResult != null) {
      _captureResult = null;
      await _capture.stop();
    }
    await _starting;
    await _cleanup();
  }

  Future<void> _releaseSession() async {
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    final needsRotation = _local == null && _peerCount > 0 && rotateAfterLast;
    await _session?.stop();
    _session?.dispose();
    _session = null;
    _peerCount = 0;
    await _rotation;
    if (needsRotation) {
      await _store.markRotationPending();
      _creds = await _store.load();
    }
  }

  Future<void> _cleanup() async {
    _presence?.cancel();
    _capture.onEnded = null;
    _capture.onSizeChanged = null;
    await _presence?.settled;
    _presence = null;
    try {
      await _releaseSession();
    } catch (_) {
      _emit(HostStage.error, message: L10n.t('access.rotateError'));
    } finally {
      if (_captureResult != null) await _capture.stop();
      _captureResult = null;
    }
    _local = null;
    _localCode = null;
    if (_stage != HostStage.error) {
      _emit(HostStage.idle);
    }
  }

  Future<void> openAccessibilitySettings() =>
      _injector.openAccessibilitySettings();

  void _emit(HostStage stage, {String? message}) {
    _stage = stage;
    if (_disposed || _statusCtrl.isClosed) {
      return;
    }
    _statusCtrl.add(
      HostStatus(
        stage: stage,
        lanAddress: _local?.address,
        deviceId: _local == null ? _creds?.deviceId : null,
        accessCode: _local == null
            ? (_creds?.rotationPending == true ? null : _creds?.accessCode)
            : stage == HostStage.online
                ? _localCode
                : null,
        peerCount: _peerCount,
        clients: _session?.connectedClients ?? const [],
        message: message,
      ),
    );
  }

  void dispose() {
    _disposed = true;
    unawaited(stop().whenComplete(() {
      _statusCtrl.close();
      _fileEventCtrl.close();
    }));
  }
}

class _HostCancelled implements Exception {
  const _HostCancelled();
}
