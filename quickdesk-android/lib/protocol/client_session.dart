/// client_session.dart - 主控端会话状态机
///
/// 对照 WebClient/js/protocol/session.js：
/// WebSocket 信令 + Jingle 编解码 + SPAKE2 认证 + RTCPeerConnection。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:path_provider/path_provider.dart';

import '../api/signaling_api.dart';
import '../core/rand_id.dart';
import '../core/quality_settings.dart';
import 'auth/spake2.dart' as spake2;
import 'auth/spake2_authenticator.dart';
import 'datachannel_config.dart';
import 'datachannel_handler.dart';
import 'peer/candidates.dart';
import 'peer/peer_connection.dart';
import 'peer/serial_queue.dart';
import 'signaling/jingle.dart';
import 'signaling/sdp_signature.dart';
import 'signaling/websocket_transport.dart';
import 'signaling/lan.dart';

enum SessionState {
  idle,
  connecting,
  initiating,
  accepting,
  authenticating,
  connected,
  closed,
  failed,
}

String sessionTimeoutCode(SessionState stage) => switch (stage) {
  SessionState.connecting => 'SIGNAL_TIMEOUT',
  SessionState.initiating => 'SEND_TIMEOUT',
  SessionState.accepting => 'NO_RESPONSE',
  SessionState.authenticating => 'AUTH_TIMEOUT',
  _ => 'SESSION_FAILED',
};

/// 修正 BUNDLE 组内 a=extmap 的 id 冲突：
/// 同一 URI 在各 m-line 使用同一 id；不同 URI 复用同一 id 时改用空闲 id。
/// 否则 libwebrtc 在 setLocalDescription 时报
/// "A BUNDLE group contains a codec collision for header extension id=N"。
String _normalizeBundledExtmapIds(String sdp) {
  final extmapRe = RegExp(r'^a=extmap:(\d+)(/\S+)?\s+(\S+)\s*$');
  final usedIds = <int>{};
  for (final line in sdp.split('\r\n')) {
    final m = extmapRe.firstMatch(line);
    if (m != null) usedIds.add(int.parse(m.group(1)!));
  }
  final idToUri = <int, String>{};
  final uriToId = <String, int>{};

  int allocateId() {
    for (var id = 12; id < 256; id++) {
      if (!usedIds.contains(id)) {
        usedIds.add(id);
        return id;
      }
    }
    return 255;
  }

  final out = <String>[];
  for (final line in sdp.split('\r\n')) {
    final m = extmapRe.firstMatch(line);
    if (m == null) {
      out.add(line);
      continue;
    }
    final origId = int.parse(m.group(1)!);
    final dir = m.group(2) ?? '';
    final uri = m.group(3)!;
    var id = uriToId[uri] ?? origId;
    if (!uriToId.containsKey(uri) &&
        idToUri.containsKey(id) &&
        idToUri[id] != uri) {
      id = allocateId();
    }
    idToUri[id] = uri;
    uriToId[uri] = id;
    out.add(id == origId ? line : 'a=extmap:$id$dir $uri');
  }
  return out.join('\r\n');
}

class ClientSession {
  Timer? _deadline;
  bool _closing = false;
  final String signalingUrl;
  final List<IceServerEntry> iceServers;
  final LanGrant? lan;
  final bool relayOnly;

  SessionState state = SessionState.idle;
  String? failureReason;

  String? deviceId;
  late String _clientId;

  WebSocketTransport? _transport;
  final JingleBuilder _jingleBuilder = JingleBuilder();
  final JingleParser _jingleParser = JingleParser();
  Spake2ClientAuthenticator? _authenticator;
  RTCPeerConnection? _pc;
  late final DataChannelHandler dcHandler = DataChannelHandler(onLog: _log);
  File? _diagFile;

  Future<void> _openDiagLog() async {
    try {
      final dir = await getExternalStorageDirectory();
      if (dir == null) return;
      final file = File('${dir.path}/client_session.log');
      file.writeAsStringSync('', flush: true);
      _diagFile = file;
    } catch (_) {}
  }

  /// 远端 candidate：remote description 就绪前缓冲
  late final RemoteCandidateSink _remoteCandidates = RemoteCandidateSink(
    () => _pc!,
    _log,
  );

  /// 本端 candidate：认证完成前缓冲（签名 SDP 必须先于 candidate 到达对端）
  late final LocalCandidateGate _localCandidates = LocalCandidateGate(
    _sendCandidateNow,
  );

  RTCDataChannel? _eventChannel;

  /// flutter_webrtc 在 Android 上，会话进入 Stable 之后新建的 in-band
  /// DataChannel 不会向对端发出 DCEP OPEN。把文件传输通道提前到 offer
  /// 协商期创建，确保它们随 SDP 一起建立并在连接稳定后处于 OPEN。
  /// 传输结束通道即关闭、不放回池，32 条是单次会话的传输上限。
  static const int kPrecreatedFileChannels = 32;
  final List<RTCDataChannel> _precreatedFileChannels = [];

  /// 从池中取一条已 OPEN 的通道；调用方接管其生命周期。
  RTCDataChannel? takePrecreatedFileChannel() {
    for (var i = 0; i < _precreatedFileChannels.length; i++) {
      final ch = _precreatedFileChannels[i];
      if (ch.state == RTCDataChannelState.RTCDataChannelOpen) {
        _precreatedFileChannels.removeAt(i);
        _log('take precreated file channel label=${ch.label} sid=${ch.id}');
        return ch;
      }
    }
    _log('precreated file channel pool has no open channel '
        '(size=${_precreatedFileChannels.length})');
    return null;
  }

  Future<void> _precreateFileTransferChannels() async {
    if (_precreatedFileChannels.isNotEmpty || _pc == null || _closing) return;
    for (var i = 1; i <= kPrecreatedFileChannels; i++) {
      try {
        final ch = await _pc!.createDataChannel(
          'filetransfer-$i',
          createRemotingDataChannelInit(),
        );
        _precreatedFileChannels.add(ch);
      } catch (e) {
        _log('precreate filetransfer-$i failed: $e');
      }
    }
    _log('precreated ${_precreatedFileChannels.length} filetransfer channels');
  }

  // 消息串行处理队列（防止 async 处理交叉）
  late final SerialTaskQueue<String> _signalQueue = SerialTaskQueue(
    _processSignalingMessage,
    onError: (e) => _log('error processing signaling message: $e'),
  );

  /// 接收到的远端媒体流（按 stream id 索引，支持桌面端多显示器多流）
  final Map<String, MediaStream> remoteStreams = {};

  final _stateCtrl = StreamController<SessionState>.broadcast();
  final _trackCtrl = StreamController<MediaStreamTrack>.broadcast();
  final _streamCtrl = StreamController<void>.broadcast();
  final _logCtrl = StreamController<String>.broadcast();

  Stream<SessionState> get onStateChange => _stateCtrl.stream;
  Stream<MediaStreamTrack> get onTrack => _trackCtrl.stream;

  /// 远端流集合发生变化（新流到达）时触发
  Stream<void> get onRemoteStreamsChanged => _streamCtrl.stream;
  Stream<String> get onLog => _logCtrl.stream;

  ClientSession({
    required this.signalingUrl,
    this.iceServers = const [],
    this.lan,
    bool relayOnly = false,
  }) : relayOnly = lan == null && relayOnly;

  /// 供文件传输创建独立 DataChannel 使用（连接后才非空）
  RTCPeerConnection? get peerConnection => _pc;

  /// 建立连接。
  /// [signalToken] 由 SignalingApi.verifyAccessCode 预先换取（一次性）。
  Future<void> connect(
    String deviceId,
    String accessCode,
    String signalToken,
  ) async {
    this.deviceId = deviceId;

    try {
      await _openDiagLog();
      _setState(SessionState.connecting);

      // 1. 共享密钥哈希: HMAC(device_id, device_id + access_code)
      final sharedSecretHash = spake2.getSharedSecretHash(
        deviceId,
        deviceId + accessCode,
      );

      // 2. JID：与 WebClient / Chromium Host 的 FTL resource 格式对齐
      if (lan != null && (deviceId != lan!.device || signalToken != lan!.token ||
          signalingUrl != lan!.endpoint.url || accessCode != lan!.sessionCode || !isLanCode(accessCode) || iceServers.isNotEmpty) ||
          lan == null && (accessCode.startsWith('QDL1-') || signalToken.startsWith('QDL1-'))) {
        throw StateError('LAN credentials do not match the session');
      }
      // 在消耗信令票据前确认本机策略可以满足。
      final routes = relayOnly ? requireTurnServers(iceServers) : iceServers;
      _clientId = lan?.client ?? (accessCode.startsWith('QDI1-')
          ? 'qdi_android_${randomHex(16)}'
          : 'android_${randomHex(12)}');
      final localJid = '$deviceId@quickdesk.local/chromoting_ftl_$_clientId';
      final remoteJid =
          '$deviceId@quickdesk.local/chromoting_ftl_quickdesk_host';

      _jingleBuilder.localJid = localJid;
      _jingleBuilder.remoteJid = remoteJid;

      // 3. SPAKE2 认证器（Alice）
      _authenticator = Spake2ClientAuthenticator(
        localJid,
        remoteJid,
        sharedSecretHash,
      );

      // 4. 信令 WebSocket（首帧 auth）
      _transport = WebSocketTransport(
        signalingUrl: signalingUrl,
        lan: lan?.endpoint,
        onMessage: (msg, _) => _onSignalingMessage(msg),
        onClose: (code, reason) {
          if (!_closing && state != SessionState.connected) {
            failureReason ??= 'SIGNAL_CLOSED';
            _setState(SessionState.failed);
          }
        },
        onError: (e) => _log('signaling error: $e'),
      );
      await _transport!.connect(
        deviceId: deviceId,
        signalToken: signalToken,
        clientId: _clientId,
        role: 'client',
      );
      if (_closing) return;
      _log('signaling auth_ok');

      // 5. PeerConnection
      await _createPeerConnection(routes);
      if (_closing) return;

      // 6. SDP Offer + session-initiate
      _setState(SessionState.initiating);
      await _createAndSendOffer();
      if (state == SessionState.initiating) _setState(SessionState.accepting);
    } catch (e) {
      if (_closing) return;
      failureReason ??= switch (e) {
        TimeoutException() => sessionTimeoutCode(state),
        SignalAuthFailure(:final code) => code,
        SignalingApiException(:final code) => code,
        _ => 'SIGNAL_FAILED',
      };
      _log('connect failed: $failureReason');
      _setState(SessionState.failed);
      rethrow;
    }
  }

  /// 主动发一次带 video 的 re-offer，用于打破主机侧的“无 transceiver”死结。
  ///
  /// 该 Windows 主机会自己发起 offer，但它的 offer 里始终没有 video 段；
  /// 主机日志同时出现 "Webrtc desktop size 0x0"、
  /// "No transceiver, can't set updated framerate" 与
  /// "Not scheduling capture because framerate is set to 0"，
  /// 即：没有 video transceiver → 帧率恒为 0 → 采集不启动 → 永远不会补 video 段。
  /// 由客户端补一段 recvonly video 发起重协商，给主机一个可用的 transceiver。
  Future<void> requestVideoRenegotiation() async {
    final pc = _pc;
    final transport = _transport;
    final authKey = _authenticator?.authKey;
    if (pc == null || transport == null || authKey == null || _closing) return;
    try {
      final state = await pc.getSignalingState();
      if (state != RTCSignalingState.RTCSignalingStateStable) {
        _log('skip video renegotiation: signaling state $state');
        return;
      }
      final transceivers = await pc.getTransceivers();
      _log('renegotiation transceivers: ${transceivers.map((t) => '${t.receiver.track?.kind}:mid=${t.mid}').toList()}');
      var hasVideo = false;
      for (final t in transceivers) {
        final kind = t.receiver.track?.kind;
        if (kind == 'video' && t.mid.isNotEmpty) hasVideo = true;
      }
      if (hasVideo) {
        _log('video transceiver already negotiated, skip renegotiation');
        return;
      }
      // 主机先发的两次 offer 会让初始 offer 里的 transceiver 变成 mid 为空的残留。
      // 它们若继续参与后续 BUNDLE offer，会和已协商的 m-line 产生 header extension
      // id 冲突（codec collision for header extension id=1），必须先停掉。
      for (final t in transceivers) {
        if (t.mid.isEmpty) {
          _log('stopping stale transceiver ${t.receiver.track?.kind}:mid=${t.mid}');
          await t.stop();
        }
      }
      await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );
      final offer = await pc.createOffer();
      final rawOfferSdp = offer.sdp!;
      final offerSdp = _normalizeBundledExtmapIds(rawOfferSdp);
      if (offerSdp != rawOfferSdp) {
        _log('normalized offer extmaps for BUNDLE');
      }
      await pc.setLocalDescription(RTCSessionDescription(offerSdp, 'offer'));
      _log('renegotiation offer sdp: ${_sdpSummary(offerSdp)}');
      final signature = signSdp(authKey, offerSdp, 'offer');
      transport.send(
        _jingleBuilder.buildTransportInfoSdp(
          offerSdp,
          'offer',
          signature: signature,
        ),
      );
      _log('sent video renegotiation offer');
    } catch (e) {
      _log('video renegotiation failed: $e');
    }
  }

  /// 拉取 WebRTC 统计（供性能面板使用）；未连接时返回空列表。
  Future<List<StatsReport>> getStats() async {
    final pc = _pc;
    if (pc == null) return const [];
    try {
      return await pc.getStats();
    } catch (_) {
      return const [];
    }
  }

  Future<void> disconnect() async {
    if (_transport != null &&
        _transport!.isConnected &&
        _jingleBuilder.sessionId != null) {
      try {
        _transport!.send(_jingleBuilder.buildSessionTerminate('success'));
      } catch (_) {}
    }
    await _cleanup();
    _setState(SessionState.closed);
  }

  // ==================== 内部 ====================

  Future<void> _createPeerConnection(List<IceServerEntry> routes) async {
    final pc = await createRemotingPeerConnection(routes, relayOnly: relayOnly);
    if (_closing) {
      await pc.close();
      return;
    }
    _pc = pc;
    _log('PeerConnection created, ICE policy: ${relayOnly ? 'relay' : 'all'}');

    var gatheredRelay = false;
    _pc!.onIceCandidate = (candidate) {
      if (_closing) return;
      if (relayOnly) {
        final value = candidate.candidate;
        if (value == null || value.isEmpty) return;
        if (!isRelayCandidate(value)) {
          _failRelay();
          return;
        }
        gatheredRelay = true;
      }
      _localCandidates.add(candidate);
    };

    _pc!.onIceConnectionState = (iceState) {
      if (_closing) return;
      _log('ICE state: $iceState');
      if (iceState == RTCIceConnectionState.RTCIceConnectionStateConnected ||
          iceState == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        if (state != SessionState.connected) {
          _setState(SessionState.connected);
        }
      } else if (iceState ==
          RTCIceConnectionState.RTCIceConnectionStateFailed) {
        failureReason = relayOnly ? 'TURN_FAILED' : 'ICE_FAILED';
        _setState(SessionState.failed);
      }
    };

    _pc!.onConnectionState = (connectionState) {
      _log('PeerConnection state: $connectionState');
    };

    _pc!.onIceGatheringState = (gatheringState) {
      _log('ICE gathering state: $gatheringState');
      if (relayOnly && !gatheredRelay &&
          gatheringState == RTCIceGatheringState.RTCIceGatheringStateComplete) {
        _failRelay();
      }
    };

    _pc!.onSignalingState = (signalingState) {
      _log('signaling state: $signalingState');
    };

    _pc!.onTrack = (event) async {
      if (_closing) return;
      if (event.track.kind == 'audio') {
        _audioTracks.add(event.track);
        event.track.enabled = !_audioMuted;
      }
      _log(
        'track received: ${event.track.kind}, streams=${event.streams.length}',
      );
      if (event.track.kind == 'video' && event.streams.isNotEmpty) {
        for (final stream in event.streams) {
          remoteStreams[stream.id] = stream;
        }
      } else if (event.track.kind == 'video') {
        // 兜底：track 未关联 stream 时自建一个
        final s = await createLocalMediaStream('remote_${event.track.id}');
        await s.addTrack(event.track);
        remoteStreams[s.id] = s;
      }
      if (_closing) return;
      _streamCtrl.add(null);
      _trackCtrl.add(event.track);
    };

    _pc!.onRemoveStream = (stream) {
      // The native plugin constructs different wrappers for onTrack and
      // onRemoveStream. Compare track ids, not Dart object identity.
      final known = remoteStreams[stream.id];
      final removed = stream.getVideoTracks();
      if (known == null || removed.isNotEmpty &&
          !known.getVideoTracks().any((t) => removed.any((r) => r.id == t.id))) {
        return;
      }
      remoteStreams.remove(stream.id);
      if (!_streamCtrl.isClosed) _streamCtrl.add(null);
    };
    _pc!.onRemoveTrack = (stream, track) {
      if (track.kind != 'video' ||
          remoteStreams[stream.id]?.getVideoTracks().any((t) => t.id == track.id) != true) {
        return;
      }
      remoteStreams.remove(stream.id);
      if (!_streamCtrl.isClosed) _streamCtrl.add(null);
    };

    _pc!.onDataChannel = (channel) {
      _log(
        'datachannel received: ${channel.label}, '
        'sid=${channel.id}, state=${channel.state}',
      );
      dcHandler.handleDataChannel(channel);
    };
  }

  bool _audioMuted = false;
  final List<MediaStreamTrack> _audioTracks = [];
  String preferredVideoCodec = '';

  void setAudioMuted(bool muted) {
    _audioMuted = muted;
    for (final track in _audioTracks) {
      track.enabled = !muted;
    }
    dcHandler.sendAudioControl(enable: !muted);
  }

  Future<void> _applyCodecPreferences({
    RTCRtpTransceiver? videoTransceiver,
  }) async {
    if (preferredVideoCodec.isEmpty) return;
    try {
      final capabilities = await getRtpReceiverCapabilities('video');
      final codecs = capabilities.codecs;
      if (codecs == null || codecs.isEmpty) return;
      final ordered = preferCodec(
        codecs,
        preferredVideoCodec,
        (c) => c.mimeType,
      );
      final transceivers = videoTransceiver == null
          ? await _pc!.getTransceivers()
          : [videoTransceiver];
      for (final transceiver in transceivers) {
        if (identical(transceiver, videoTransceiver) ||
            transceiver.receiver.track?.kind == 'video') {
          await transceiver.setCodecPreferences(ordered);
        }
      }
    } catch (_) {
      _log('Codec preference unavailable; keeping negotiated defaults');
    }
  }

  void _failRelay() {
    if (_closing) return;
    failureReason = 'TURN_FAILED';
    _setState(SessionState.failed);
  }

  /// 在 SCTP 可用之后创建 "event" DataChannel（键鼠输入）。
  ///
  /// 注意：Windows / Chromium 主机自己会通过 DCEP 打开 event、control、
  /// video_stats 通道，客户端自建同名通道会占用同一 SID 并触发
  /// "StreamId reserved"，因此该方法默认不再调用，仅保留给自研主机端。
  Future<void> _ensureEventChannel(String reason) async {
    if (_eventChannel != null || _pc == null || _closing) return;
    try {
      _eventChannel = await _pc!.createDataChannel(
        'event',
        createRemotingDataChannelInit(),
      );
      dcHandler.handleDataChannel(_eventChannel!);
      _log('created "event" DataChannel ($reason): sid=${_eventChannel!.id}');
    } catch (e) {
      _log('failed to create "event" DataChannel ($reason): $e');
    }
  }

  /// 打印 SDP 里与 SCTP/媒体段结构相关的关键行，便于定位协商失败点。
  String _sdpSummary(String sdp) {
    final parts = <String>[];
    for (final line in sdp.split(RegExp(r'\r?\n'))) {
      if (line.startsWith('m=') ||
          line.startsWith('a=mid:') ||
          line.startsWith('a=sctp-port') ||
          line.startsWith('a=max-message-size') ||
          line.startsWith('a=setup') ||
          line.startsWith('a=group:')) {
        parts.add(line.trim());
      }
    }
    return parts.join(' | ');
  }

  Future<void> _createAndSendOffer() async {
    // 局域网与云端统一走「客户端出 offer」：与桌面主控一致。
    // 若让主机出 offer，主机在收到 answer 后会立刻判定数据通道未初始化并销毁
    // PeerConnection（日志：One or more data channels were not initialized）。
    final videoTransceiver = await _pc!.addTransceiver(
      kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
      init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
    );
    await _pc!.addTransceiver(
      kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
      init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
    );

    preferredVideoCodec = await QualitySettings.loadCodec();

    await _applyCodecPreferences(videoTransceiver: videoTransceiver);
    final offer = await _pc!.createOffer();
    _log(
      'offer sdp check: app=${offer.sdp!.contains("m=application")} '
      'sctp=${offer.sdp!.contains("a=sctp-port")} '
      'setup=${RegExp(r"a=setup:(\w+)").firstMatch(offer.sdp!)?.group(1)}',
    );
    _log('offer sdp: ${_sdpSummary(offer.sdp!)}');
    if (relayOnly && !isRelayDescription(offer.sdp!)) {
      _failRelay();
      return;
    }
    await _pc!.setLocalDescription(offer);

    final authMessage = _authenticator!.getFirstNegotiationMessage();
    final xml = _jingleBuilder.buildSessionInitiate(offer.sdp!, authMessage);
    _log('sending session-initiate');
    _transport!.send(xml);
  }

  void _sendIqResult(String iqId, String toJid) {
    if (_transport == null || !_transport!.isConnected) return;
    _transport!.send(_jingleBuilder.buildIqResult(iqId, toJid));
  }

  void _sendCandidateNow(RTCIceCandidate candidate) {
    if (lan != null && !localCandidate(candidate.candidate)) return;
    if (_transport == null || !_transport!.isConnected) return;
    _transport!.send(
      _jingleBuilder.buildTransportInfo(
        IceCandidateInfo(
          candidate: candidate.candidate!,
          sdpMid: candidate.sdpMid ?? '',
          sdpMLineIndex: candidate.sdpMLineIndex ?? 0,
        ),
      ),
    );
  }

  void _onSignalingMessage(String message) => _signalQueue.add(message);

  Future<void> _processSignalingMessage(String message) async {
    final trimmed = message.trim();

    if (trimmed.startsWith('{')) {
      try {
        final json = jsonDecode(trimmed) as Map<String, dynamic>;
        _handleJsonMessage(json);
        return;
      } catch (_) {
        // 不是 JSON，继续按 XML 处理
      }
    }

    if (trimmed.startsWith('<')) {
      // 诊断：记录原始 XML 的关键属性，便于发现被 sid 过滤或解析失败的消息
      final action = RegExp(r'action="([^"]*)"').firstMatch(trimmed)?.group(1);
      final sid = RegExp(r'\bsid="([^"]*)"').firstMatch(trimmed)?.group(1);
      final descType = RegExp(r'<session-description[^>]*type="([^"]*)"')
          .firstMatch(trimmed)?.group(1);
      _log(
        'raw xml len=${trimmed.length} action=$action sid=$sid '
        'descType=$descType hasSdp=${trimmed.contains('session-description')}',
      );
      if (trimmed.contains('type="error"')) {
        final errMatch =
            RegExp(r'<error[\s\S]*?</error>|<error[^>]*/>').firstMatch(trimmed);
        final iqId = RegExp(r'\bid="([^"]*)"').firstMatch(trimmed)?.group(1);
        final err = errMatch?.group(0) ?? '';
        _log('RAW IQ ERROR id=$iqId err=${err.length > 400 ? err.substring(0, 400) : err}');
      }
      final parsed = _jingleParser.parse(trimmed);
      if (parsed != null) {
        await _handleJingleMessage(parsed);
      } else {
        _log('XML parse returned null: ${trimmed.substring(0, trimmed.length < 160 ? trimmed.length : 160)}');
      }
    }
  }

  void _handleJsonMessage(Map<String, dynamic> json) {
    if (json['type'] != 'error') return;
    final code =
        (json['code'] ??
                (json['data'] is Map ? json['data']['code'] : '') ??
                '')
            .toString();
    _log('signaling error: $code');
    if (code == 'HOST_OFFLINE' ||
        code == 'SERVICE_UNAVAILABLE' ||
        code == 'PRESENCE_UNAVAILABLE' ||
        code == 'PEER_DISCONNECTED' ||
        code == 'TOKEN_INVALID' ||
        code == 'AUTH_INVALID') {
      failureReason = code;
      _setState(SessionState.failed);
    }
  }

  Future<void> _handleJingleMessage(JingleMessage message) async {
    // LAN 信令中继会把本端发出的 XML 原样广播回来（自回显）。若不丢弃，
    // 自己发出的重协商 offer 会被当成远端 offer 执行 rollback，直接拆掉连接。
    if (message.from.isNotEmpty &&
        _jingleBuilder.localJid.isNotEmpty &&
        message.from == _jingleBuilder.localJid) {
      _log(
        'DROP self echo: action=${message.action} iq=${message.iqType} '
        'sdp=${message.sdp?.type}',
      );
      return;
    }
    if (message.iqType == 'error') {
      // IQ error 的 payload 是原请求回显，绝不能当作对端 SDP 处理
      _log('DROP iq error payload: action=${message.action} sdp=${message.sdp?.type}');
      return;
    }
    _log(
      'jingle action=${message.action} sid=${message.sid} iq=${message.iqType} '
      'from=${message.from} sdp=${message.sdp?.type} auth=${message.authMessage != null} '
      'cands=${message.iceCandidates.length}',
    );
    // 过滤不属于本会话的消息（多客户端并发场景）
    if (message.sid.isNotEmpty &&
        _jingleBuilder.sessionId != null &&
        message.sid != _jingleBuilder.sessionId) {
      if (message.sdp != null) {
        _log('DROP sid mismatch: action=${message.action} sdp=${message.sdp!.type} sid=${message.sid}');
      }
      if (message.iqType == 'set' &&
          message.iqId.isNotEmpty &&
          message.from.isNotEmpty) {
        _sendIqResult(message.iqId, message.from);
      }
      return;
    }

    // Chromium 的 Jingle 实现先确认当前 IQ，再发送认证或 transport 应答。
    if (message.iqType == 'set' &&
        message.iqId.isNotEmpty &&
        message.from.isNotEmpty) {
      _sendIqResult(message.iqId, message.from);
    }

    if (lan != null && message.sdp != null) {
      final sdp = message.sdp!;
      final key = _authenticator?.authKey;
      final isOffer = sdp.type == 'offer';
      final checked = isOffer
          ? (message.action == 'transport-info' &&
              key != null &&
              verifySdpSignature(key, sdp.sdp, 'offer', sdp.signature) &&
              localDescription(sdp.sdp))
          : (sdp.type == 'answer' &&
              (sdp.signature == null ||
                  sdp.signature!.isEmpty ||
                  (key != null &&
                      verifySdpSignature(
                          key, sdp.sdp, 'answer', sdp.signature))));
      if (!checked) {
        _log(
          'LAN SDP rejected: action=${message.action} type=${sdp.type} '
          'sig=${sdp.signature == null ? 'null' : sdp.signature!.isNotEmpty}',
        );
        failureReason = 'AUTH_INVALID';
        _setState(SessionState.failed);
        return;
      }
    }

    switch (message.action) {
      case 'session-accept':
        await _handleSessionAccept(message);
        break;
      case 'transport-info':
        await _handleTransportInfo(message);
        break;
      case 'session-info':
        await _handleSessionInfo(message);
        break;
      case 'session-terminate':
        _log(
          'session terminated by host: '
          '${message.terminateInfo?.describe() ?? 'unknown'}',
        );
        await _cleanup();
        _setState(SessionState.closed);
        break;
      case '_iq_response':
        break;
      default:
        _log('unhandled jingle action: ${message.action}');
    }
  }

  Future<void> _handleSessionAccept(JingleMessage message) async {
    _log('processing session-accept');

    if (message.authMessage != null) {
      _setState(SessionState.authenticating);
      final st = driveAuthExchange(_authenticator!, message.authMessage!, (
        next,
      ) {
        _transport!.send(_jingleBuilder.buildSessionInfo(next));
        _log('sent auth message (session-info)');
      });
      if (st == AuthState.rejected) {
        _log('auth rejected: ${_authenticator!.rejectionReason}');
        _setState(SessionState.failed);
        return;
      }
    }

    if (message.sdp != null) {
      try {
        _log(
          'session-accept sdp: ${_sdpSummary(message.sdp!.sdp)}',
        );
        await _pc!.setRemoteDescription(
          RTCSessionDescription(message.sdp!.sdp, message.sdp!.type),
        );
        _log('remote SDP set');
        await _remoteCandidates.markReady();
      } catch (e) {
        _log('failed to set remote SDP: $e');
        _setState(SessionState.failed);
      }
    }
  }

  Future<void> _handleTransportInfo(JingleMessage message) async {
    if (message.sdp != null) {
      final sdpType = message.sdp!.type;
      _log('incoming $sdpType sdp: ${_sdpSummary(message.sdp!.sdp)}');
      try {
        if (sdpType == 'offer') {
          // 重协商：host 会重新发 offer（如开始推视频流）
          final signalingState = await _pc!.getSignalingState();
          if (signalingState ==
              RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
            await _pc!.setLocalDescription(
              RTCSessionDescription('', 'rollback'),
            );
          }
          await _pc!.setRemoteDescription(
            RTCSessionDescription(message.sdp!.sdp, 'offer'),
          );

          // 不再自建 "event" 通道：Windows 主机自己会通过 DCEP 打开
          // event / video_stats / control 通道，我方自建会占用同一 SID，
          // 触发 "Failed to create DataChannel ... StreamId reserved"，
          // 连带把主机的 control 通道顶掉，表现为“已连接但无画面”。
          await _applyCodecPreferences();
          final answer = await _pc!.createAnswer();
          _log(
            'answer sdp check: app=${answer.sdp!.contains("m=application")} '
            'sctp=${answer.sdp!.contains("a=sctp-port")} '
            'setup=${RegExp(r"a=setup:(\w+)").firstMatch(answer.sdp!)?.group(1)} '
            'bundle=${answer.sdp!.contains("a=group:BUNDLE")}',
          );
          _log('answer sdp: ${_sdpSummary(answer.sdp!)}');
          if (relayOnly && !isRelayDescription(answer.sdp!)) {
            _failRelay();
            return;
          }
          if (lan != null && !localDescription(answer.sdp!)) {
            failureReason = 'LAN_DESCRIPTION_REJECTED';
            _setState(SessionState.failed);
            return;
          }
          await _pc!.setLocalDescription(answer);

          final authKey = _authenticator?.authKey;
          if (authKey == null) {
            throw StateError(
              'authentication key unavailable for SDP signature',
            );
          }
          final answerSdpForLan =
              lan != null ? lanAnswerSdp(answer.sdp!) : answer.sdp!;
          _log(
            'lan answer sdp candidates: '
            '${RegExp(r"^a=candidate:.*$", multiLine: true).allMatches(answer.sdp!).length} -> '
            '${RegExp(r"^a=candidate:.*$", multiLine: true).allMatches(answerSdpForLan).length}',
          );
          final signature = signSdp(authKey, answerSdpForLan, 'answer');
          final answerXml = _jingleBuilder.buildTransportInfoSdp(
            answerSdpForLan,
            'answer',
            signature: signature,
          );
          final answerIqId = RegExp(r'\bid="([^"]*)"').firstMatch(answerXml)?.group(1);
          _log('FULL ANSWER XML: $answerXml');
          _transport!.send(answerXml);
          _log('sent SDP answer via transport-info iqId=$answerIqId');

          // “双数据通道就绪”是主机开始推视频的前提：host 建 control，
          // client 建 event。必须在 setLocalDescription(answer) 之后才建，
          // 否则 DCEP 的 OPEN 会和主机 control 通道抢同一个 SID，触发
          // "StreamId reserved" 并把 control 通道顶掉（表现为已连接但无画面）。
          // 时序与 WebClient/js/protocol/session.js:671-680 保持一致。
          await _ensureEventChannel('after answer');
          // 与 event 同一时机预建文件传输通道池：必须在主机下发的
          // m=application offer 已完成 answer 协商之后创建，不能提前塞进
          // 初始 offer，否则主机再次发 transport-info offer 会触发
          // “Failed to start SCTP transport”，客户端卡在认证中。
          await _precreateFileTransferChannels();
        } else {
          await _pc!.setRemoteDescription(
            RTCSessionDescription(message.sdp!.sdp, sdpType),
          );
        }
        await _remoteCandidates.markReady();
      } catch (e) {
        _log('failed to handle SDP from transport-info: $e');
      }
    }

    for (final info in message.iceCandidates) {
      if (lan == null || localCandidate(info.candidate)) await _remoteCandidates.add(info);
    }
  }

  Future<void> _handleSessionInfo(JingleMessage message) async {
    if (message.authMessage == null) return;

    final st = driveAuthExchange(
      _authenticator!,
      message.authMessage!,
      (next) => _transport!.send(_jingleBuilder.buildSessionInfo(next)),
    );

    if (st == AuthState.rejected) {
      _log('auth rejected: ${_authenticator!.rejectionReason}');
      _setState(SessionState.failed);
      return;
    }

    if (st == AuthState.accepted) {
      _log('authentication successful');
      final flushed = _localCandidates.open();
      _log('flushed $flushed buffered candidates');
    }
  }

  Future<void> _cleanup() async {
    if (_closing) return;
    _closing = true;
    _deadline?.cancel();
    _signalQueue.clear();
    remoteStreams.clear();
    _eventChannel = null;
    for (final ch in _precreatedFileChannels) {
      try {
        await ch.close();
      } catch (_) {}
    }
    _precreatedFileChannels.clear();
    _transport?.disconnect();
    _transport = null;
    final pc = _pc;
    _pc = null;
    await pc?.close();
    _remoteCandidates.reset();
    _localCandidates.reset();
  }

  void _setState(SessionState newState) {
    if (_stateCtrl.isClosed || (_closing && newState != SessionState.closed)) return;
    _deadline?.cancel();
    state = newState;
    _stateCtrl.add(newState);
    if (newState == SessionState.failed) {
      unawaited(_cleanup());
    } else if (newState != SessionState.connected && newState != SessionState.closed) {
      _deadline = Timer(const Duration(seconds: 20), () {
        failureReason = sessionTimeoutCode(newState);
        _setState(SessionState.failed);
      });
    }
  }

  void _log(String message) {
    // ignore: avoid_print
    print('[ClientSession] $message');
    try {
      _diagFile?.writeAsStringSync(
        '${DateTime.now().toIso8601String()} $message\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {}
    if (!_logCtrl.isClosed) _logCtrl.add(message);
  }

  void dispose() {
    _cleanup();
    dcHandler.dispose();
    _stateCtrl.close();
    _trackCtrl.close();
    _streamCtrl.close();
    _logCtrl.close();
  }
}
