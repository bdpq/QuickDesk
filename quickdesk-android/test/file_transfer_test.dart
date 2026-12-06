import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:quickdesk_android/protocol/file_transfer.dart';
import 'package:quickdesk_android/protocol/proto/wire.dart';

class FakeFileChannel implements FileTransferChannel {
  @override
  bool isOpen = true;
  int bufferedAmount = 0;
  Future<int>? bufferedGate;
  @override
  Future<int> bufferedBytes() async =>
      bufferedGate != null ? await bufferedGate! : bufferedAmount;
  @override
  void Function()? onOpen;
  @override
  void Function(Uint8List)? onData;
  @override
  void Function()? onClosed;
  final sent = <Uint8List>[];
  void Function(Uint8List)? onSend;
  Future<void>? sendGate;
  bool closed = false;

  @override
  Future<void> send(Uint8List data) async {
    if (closed) throw StateError('closed');
    sent.add(data);
    onSend?.call(data);
    await sendGate;
  }

  @override
  Future<void> close() async {
    closed = true;
  }

  void reply(Uint8List data) => onData?.call(data);
}

Uint8List emptyField(int number) => lengthDelimitedField(number, Uint8List(0));
Uint8List metadata(String name, int size) => lengthDelimitedField(1,
    concatBytes([lengthDelimitedField(1, name), varintField(2, size)]));
Uint8List payload(List<int> bytes) =>
    lengthDelimitedField(2, lengthDelimitedField(1, Uint8List.fromList(bytes)));
int field(Uint8List message) => ProtobufReader(message).readTag().fieldNumber;

Future<void> waitUntil(bool Function() condition) async {
  final end = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('condition timed out');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  late Directory dir;
  final managers = <FileTransferManager>[];
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('quickdesk-file-test-');
  });
  tearDown(() async {
    for (final manager in managers) { manager.dispose(); }
    managers.clear();
    // Let cleanup close owned files before removing the test root.
    await Future<void>.delayed(const Duration(milliseconds: 30));
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  Future<File> local(String name, [int size = 1]) async {
    final file = File('${dir.path}/$name');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List.filled(size, 7));
    return file;
  }

  FileTransferManager manager(
    List<FakeFileChannel> channels, {
    DownloadPublisher? downloadPublisher,
  }) {
    final value = FileTransferManager.withChannelFactory((_) async {
      final channel = FakeFileChannel();
      channels.add(channel);
      return channel;
    }, downloadPublisher: downloadPublisher);
    managers.add(value);
    return value;
  }

  test('uploads stream bounded chunks and wait for success before next file', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    final first = await local('a/same.txt', 20000);
    final second = await local('b/same.txt');
    queue.enqueueUpload('same.txt', first.path);
    queue.enqueueUpload('same.txt', second.path);
    await waitUntil(() => channels.isNotEmpty &&
        channels.first.sent.any((message) => field(message) == 3));
    expect(channels.length, 1);
    expect(queue.tasks[1].status, FileTransferStatus.queued);
    final data = channels.first.sent.where((message) => field(message) == 2);
    expect(data.length, 3);
    expect(data.every((message) => message.length <= 8200), isTrue);
    channels.first.reply(emptyField(4));
    await waitUntil(() => channels.length == 2);
    expect(queue.tasks.first.status, FileTransferStatus.completed);
    final oldCallback = channels.first.onData;
    oldCallback?.call(emptyField(4));
    expect(queue.tasks[1].status, FileTransferStatus.transferring);
  });

  test('duplicate pending path deduplicates while same names stay distinct', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    final a = await local('a/same');
    final b = await local('b/same');
    final id = queue.enqueueUpload('same', a.path);
    expect(queue.enqueueUpload('same', a.path), id);
    queue.enqueueUpload('same', b.path);
    expect(queue.tasks.length, 2);
  });

  test('queued cancellation never opens a channel', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    final a = await local('first');
    final b = await local('second');
    queue.enqueueUpload('first', a.path);
    final second = queue.enqueueUpload('second', b.path);
    queue.cancel(second);
    await waitUntil(() => channels.isNotEmpty && channels.first.sent.any((m) => field(m) == 3));
    channels.first.reply(emptyField(4));
    await waitUntil(() => queue.tasks.first.finished);
    expect(queue.tasks[1].status, FileTransferStatus.cancelled);
    expect(channels.length, 1);
  });

  test('cancel while channel creation pending closes late channel', () async {
    final created = Completer<FileTransferChannel>();
    var requested = false;
    final queue = FileTransferManager.withChannelFactory((_) {
      requested = true;
      return created.future;
    });
    managers.add(queue);
    final file = await local('pending');
    final id = queue.enqueueUpload('pending', file.path);
    await waitUntil(() => requested);
    queue.cancel(id);
    final channel = FakeFileChannel();
    created.complete(channel);
    await waitUntil(() => channel.closed);
    expect(channel.sent, isEmpty);
    expect(queue.tasks.single.status, FileTransferStatus.cancelled);
  });

  test('cancel releases a never-resolving factory without dispatching stale data', () async {
    final late = Completer<FileTransferChannel>();
    final channels = <FakeFileChannel>[];
    var calls = 0;
    final queue = FileTransferManager.withChannelFactory((_) {
      if (calls++ == 0) return late.future;
      final channel = FakeFileChannel();
      channels.add(channel);
      return Future.value(channel);
    });
    managers.add(queue);
    final a = await local('create-a');
    final b = await local('create-b');
    final first = queue.enqueueUpload('create-a', a.path);
    queue.enqueueUpload('create-b', b.path);
    await waitUntil(() => calls == 1);
    queue.cancel(first);
    await waitUntil(() => calls == 2);
    final stale = FakeFileChannel();
    late.complete(stale);
    await waitUntil(() => stale.closed);
    expect(stale.sent, isEmpty);
  });

  test('cancel interrupts pending send without resurrecting idle timers', () async {
    final gate = Completer<void>();
    final channel = FakeFileChannel()..sendGate = gate.future;
    final queue = FileTransferManager.withChannelFactory((_) async => channel,
        idleTimeout: const Duration(milliseconds: 100));
    managers.add(queue);
    final id = queue.enqueueDownload(dir.path);
    await waitUntil(() => channel.sent.isNotEmpty);
    queue.cancel(id);
    await waitUntil(() => channel.closed);
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(queue.tasks.single.status, FileTransferStatus.cancelled);
  });

  test('active cancellation ignores stale success and frees dedicated channel', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    final file = await local('active');
    final id = queue.enqueueUpload('active', file.path);
    await waitUntil(() => channels.isNotEmpty && channels.first.sent.any((m) => field(m) == 3));
    final callback = channels.first.onData;
    queue.cancel(id);
    callback?.call(emptyField(4));
    await waitUntil(() => channels.first.closed);
    expect(queue.tasks.single.status, FileTransferStatus.cancelled);
  });

  test('download serializes writes before end and never overwrites existing file', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    final original = await local('same.txt', 4);
    queue.enqueueDownload(dir.path);
    await waitUntil(() => channels.isNotEmpty && channels.first.sent.isNotEmpty);
    final channel = channels.first;
    channel.reply(metadata('same.txt', 3));
    channel.reply(payload([1, 2]));
    channel.reply(payload([3]));
    channel.reply(emptyField(3));
    await waitUntil(() => queue.tasks.single.finished);
    final task = queue.tasks.single;
    expect(task.status, FileTransferStatus.completed);
    expect(task.savedPath, isNot(original.path));
    expect(await File(task.savedPath!).readAsBytes(), [1, 2, 3]);
    expect(await original.readAsBytes(), [7, 7, 7, 7]);
    expect(channel.sent.any((message) => field(message) == 4), isTrue);
  });

  Future<FileTransferTask> runDownload(
    FileTransferManager queue,
    List<FakeFileChannel> channels, {
    String name = 'report.pdf',
  }) async {
    queue.enqueueDownload(dir.path);
    await waitUntil(() => channels.isNotEmpty && channels.first.sent.isNotEmpty);
    final channel = channels.first;
    channel.reply(metadata(name, 3));
    channel.reply(payload([1, 2, 3]));
    channel.reply(emptyField(3));
    await waitUntil(() => queue.tasks.single.finished);
    return queue.tasks.single;
  }

  test('download publishes to public path when publisher succeeds', () async {
    final channels = <FakeFileChannel>[];
    String? publishedName;
    File? publishedFile;
    final queue = manager(channels, downloadPublisher: (name, staged) async {
      publishedName = name;
      publishedFile = staged;
      return '/sdcard/Download/QuickDesk/$name';
    });
    final task = await runDownload(queue, channels);
    expect(task.status, FileTransferStatus.completed);
    expect(task.savedPath, '/sdcard/Download/QuickDesk/report.pdf');
    expect(publishedName, 'report.pdf');
    expect(await publishedFile!.readAsBytes(), [1, 2, 3]);
  });

  test('download falls back to private path when publisher returns null', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels, downloadPublisher: (_, __) async => null);
    final task = await runDownload(queue, channels);
    expect(task.status, FileTransferStatus.completed);
    expect(task.savedPath, startsWith(dir.path));
    expect(await File(task.savedPath!).readAsBytes(), [1, 2, 3]);
  });

  test('download stays successful when publisher throws', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels, downloadPublisher: (_, __) async {
      throw StateError('MediaStore unavailable');
    });
    final task = await runDownload(queue, channels);
    expect(task.status, FileTransferStatus.completed);
    expect(task.error, isNull);
    expect(await File(task.savedPath!).readAsBytes(), [1, 2, 3]);
    expect(channels.first.sent.any((message) => field(message) == 4), isTrue);
  });

  test('peer close during download success acknowledgement preserves committed file', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    queue.enqueueDownload(dir.path);
    await waitUntil(() => channels.isNotEmpty && channels.first.sent.isNotEmpty);
    final channel = channels.first;
    channel.onSend = (message) {
      if (field(message) == 4) channel.onClosed?.call();
    };
    channel.reply(metadata('committed', 1));
    channel.reply(payload([42]));
    channel.reply(emptyField(3));
    await waitUntil(() => channel.closed);
    expect(queue.tasks.single.status, FileTransferStatus.completed);
    expect(await File(queue.tasks.single.savedPath!).readAsBytes(), [42]);
  });

  test('channel close without End fails without success or visible final file', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    queue.enqueueDownload(dir.path);
    await waitUntil(() => channels.isNotEmpty && channels.first.sent.isNotEmpty);
    channels.first.reply(metadata('../bad.txt', 5));
    channels.first.reply(payload([1]));
    await waitUntil(() => queue.tasks.single.bytes == 1);
    channels.first.onClosed?.call();
    await waitUntil(() => channels.first.closed);
    expect(queue.tasks.single.status, FileTransferStatus.failed);
    expect(queue.tasks.single.savedPath, isNull);
    expect(channels.first.sent.any((message) => field(message) == 4), isFalse);
    await waitUntil(() => dir.listSync().isEmpty);
  });

  test('advisory and omitted sizes both wait for End and accept actual bytes', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    queue.enqueueDownload(dir.path);
    await waitUntil(() => channels.isNotEmpty && channels.first.sent.isNotEmpty);
    channels.first.reply(metadata('advisory', 1));
    channels.first.reply(payload([1, 2, 3]));
    await waitUntil(() => queue.tasks.single.bytes == 3);
    expect(queue.tasks.single.finished, isFalse);
    channels.first.reply(emptyField(3));
    await waitUntil(() => channels.first.closed);
    expect(queue.tasks.single.status, FileTransferStatus.completed);
    queue.enqueueDownload(dir.path);
    await waitUntil(() => channels.length == 2 && channels.last.sent.isNotEmpty);
    channels.last.reply(lengthDelimitedField(1, lengthDelimitedField(1, 'unknown-size')));
    channels.last.reply(payload([4, 5]));
    channels.last.reply(emptyField(3));
    await waitUntil(() => channels.last.closed);
    expect(queue.tasks.last.status, FileTransferStatus.completed);
    expect(await File(queue.tasks.last.savedPath!).readAsBytes(), [4, 5]);
  });

  test('directory upload fails and does not open channel', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    queue.enqueueUpload('directory', dir.path);
    await waitUntil(() => queue.tasks.single.finished);
    expect(queue.tasks.single.status, FileTransferStatus.failed);
    expect(queue.tasks.single.error, contains('Folders'));
    expect(channels, isEmpty);
  });

  test('session disposal blocks new tasks and ignores late channel events', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    final file = await local('session');
    queue.enqueueUpload('session', file.path);
    await waitUntil(() => channels.isNotEmpty && channels.first.sent.isNotEmpty);
    final callback = channels.first.onData;
    queue.dispose();
    callback?.call(emptyField(4));
    await waitUntil(() => channels.first.closed);
    expect(queue.tasks.single.status, FileTransferStatus.cancelled);
    expect(() => queue.enqueueDownload(dir.path), throwsStateError);
  });

  test('empty uploads still require remote success', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    final file = await local('empty', 0);
    queue.enqueueUpload('empty', file.path);
    await waitUntil(() => channels.isNotEmpty && channels.first.sent.any((m) => field(m) == 3));
    expect(queue.tasks.single.finished, isFalse);
    channels.first.reply(emptyField(4));
    await waitUntil(() => queue.tasks.single.status == FileTransferStatus.completed);
  });

  test('backpressure timeout fails rather than sending beyond the window', () async {
    final channel = FakeFileChannel()..bufferedAmount = 1000000;
    final queue = FileTransferManager.withChannelFactory((_) async => channel,
        idleTimeout: const Duration(milliseconds: 50));
    managers.add(queue);
    final file = await local('backpressure', 20000);
    queue.enqueueUpload('backpressure', file.path);
    await waitUntil(() => channel.closed);
    expect(queue.tasks.single.status, FileTransferStatus.failed);
    expect(channel.sent.where((message) => field(message) == 2), isEmpty);
  });

  test('download retains 64-bit size counters without allocating content', () async {
    final channels = <FakeFileChannel>[];
    final queue = manager(channels);
    final id = queue.enqueueDownload(dir.path);
    await waitUntil(() => channels.isNotEmpty && channels.first.sent.isNotEmpty);
    channels.first.reply(metadata('large', 0x100000007));
    await waitUntil(() => queue.tasks.single.totalBytes > 0);
    expect(queue.tasks.single.totalBytes, 0x100000007);
    queue.cancel(id);
    await waitUntil(() => channels.first.closed);
    await waitUntil(() => dir.listSync().isEmpty);
    expect(queue.tasks.single.savedPath, isNull);
  });

  test('filename normalization removes traversal and staging collisions', () {
    expect(FileTransferManager.sanitizeDownloadName('../a/b\\c'), '.._a_b_c');
    expect(FileTransferManager.sanitizeDownloadName('..'), 'download');
    expect(FileTransferManager.sanitizeDownloadName('payload.part'), 'download-payload.part');
  });

  test('transfer ids start at 1 and never repeat across reconnections',
      () async {
    final ids = <String>[];
    for (var i = 0; i < 3; i++) {
      // 每次连接都会新建一个 FileTransferManager，实例级计数会重新回到 0。
      final channels = <FakeFileChannel>[];
      final queue = manager(channels);
      final file = await local('id-$i.txt');
      ids.add(queue.enqueueUpload('id-$i.txt', file.path));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      queue.dispose();
    }
    for (final id in ids) {
      expect(id, matches(RegExp(r'^filetransfer-[1-9][0-9]*$')));
    }
    expect(ids.toSet().length, ids.length,
        reason: 'reusing an id makes the Chromium host reject the channel');
  });

  test('a hanging backpressure probe cannot stall the first data chunk',
      () async {
    // 复现 flutter_webrtc 的 getBufferedAmount() 原生调用不返回的情形：
    // 旧实现会永久停在 "0 B 正在上传"，且没有任何错误提示。
    final channel = FakeFileChannel()
      ..bufferedGate = Completer<int>().future;
    final queue = FileTransferManager.withChannelFactory((_) async => channel,
        probeTimeout: const Duration(milliseconds: 15));
    managers.add(queue);
    final file = await local('probe-hang', 100);
    queue.enqueueUpload('probe-hang', file.path);
    await waitUntil(() => channel.sent.any((message) => field(message) == 2));
    expect(queue.tasks.single.bytes, greaterThan(0));
    expect(queue.tasks.single.trace.join(' '),
        contains('first data chunk sent'));
    await waitUntil(() => channel.sent.any((message) => field(message) == 3));
    channel.reply(emptyField(4));
    await waitUntil(
        () => queue.tasks.single.status == FileTransferStatus.completed);
  });

  test('a hanging DataChannel send times out instead of stalling forever',
      () async {
    final channel = FakeFileChannel()..sendGate = Completer<void>().future;
    final queue = FileTransferManager.withChannelFactory((_) async => channel,
        sendTimeout: const Duration(milliseconds: 15));
    managers.add(queue);
    final file = await local('send-hang', 100);
    queue.enqueueUpload('send-hang', file.path);
    await waitUntil(
        () => queue.tasks.single.status == FileTransferStatus.failed);
    expect(queue.tasks.single.error, contains('DataChannel send timed out'));
    expect(queue.tasks.single.error, contains('stage:'));
  });
}
