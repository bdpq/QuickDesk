import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:quickdesk_android/protocol/file_transfer.dart';
import 'package:quickdesk_android/protocol/host_file_browser.dart';
import 'package:quickdesk_android/protocol/host_file_transfer.dart';
import 'package:quickdesk_android/protocol/proto/wire.dart';

class FakeBrowserChannel implements FileTransferChannel {
  @override
  bool isOpen = true;
  @override
  void Function()? onOpen;
  @override
  void Function(Uint8List)? onData;
  @override
  void Function()? onClosed;
  final sent = <Uint8List>[];
  bool closed = false;

  @override
  Future<int> bufferedBytes() async => 0;

  @override
  Future<void> send(Uint8List data) async {
    if (closed) throw StateError('closed');
    expect(data.length, lessThanOrEqualTo(8192));
    sent.add(data);
  }

  @override
  Future<void> close() async {
    closed = true;
  }

  void request(int seq, String directoryId) {
    onData?.call(concatBytes([
      varintField(1, seq),
      lengthDelimitedField(2, directoryId),
    ]));
  }
}

class ListingChunk {
  int seq = 0;
  String id = '';
  String name = '';
  String parent = '';
  final entries = <({String id, String name, bool folder, int size})>[];
  bool last = false;
  bool truncated = false;
  bool error = false;
}

ListingChunk decodeChunk(Uint8List bytes) {
  expect(bytes.length, lessThanOrEqualTo(8192));
  final result = ListingChunk();
  final reader = ProtobufReader(bytes);
  while (reader.hasMore) {
    final tag = reader.readTag();
    if (tag.fieldNumber == 1 && tag.wireType == 0) {
      result.seq = reader.readVarint();
    } else if (tag.fieldNumber == 2 && tag.wireType == 2) {
      result.id = reader.readString();
    } else if (tag.fieldNumber == 3 && tag.wireType == 2) {
      result.name = reader.readString();
    } else if (tag.fieldNumber == 4 && tag.wireType == 2) {
      result.parent = reader.readString();
    } else if (tag.fieldNumber == 5 && tag.wireType == 2) {
      final entry = ProtobufReader(reader.readBytes());
      var id = '';
      var name = '';
      var folder = false;
      var size = 0;
      while (entry.hasMore) {
        final et = entry.readTag();
        if (et.fieldNumber == 1 && et.wireType == 2) {
          id = entry.readString();
        } else if (et.fieldNumber == 2 && et.wireType == 2) {
          name = entry.readString();
        } else if (et.fieldNumber == 3 && et.wireType == 0) {
          folder = entry.readVarint() != 0;
        } else if (et.fieldNumber == 4 && et.wireType == 0) {
          size = entry.readVarint();
        } else {
          entry.skipField(et.wireType);
        }
      }
      result.entries.add((id: id, name: name, folder: folder, size: size));
    } else if (tag.fieldNumber == 6 && tag.wireType == 0) {
      result.last = reader.readVarint() != 0;
    } else if (tag.fieldNumber == 7 && tag.wireType == 0) {
      result.truncated = reader.readVarint() != 0;
    } else if (tag.fieldNumber == 8 && tag.wireType == 0) {
      result.error = reader.readVarint() != 0;
    } else {
      reader.skipField(tag.wireType);
    }
  }
  return result;
}

Future<void> settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> waitUntil(bool Function() condition) async {
  final end = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('condition timed out');
    await Future<void>.delayed(const Duration(milliseconds: 3));
  }
}

final _token = RegExp(r'^[a-f0-9]{32}$');

void validateChunks(List<ListingChunk> chunks) {
  expect(chunks, isNotEmpty);
  final header = '${chunks.first.id}|${chunks.first.parent}|${chunks.first.name}';
  final ids = <String>{};
  for (var i = 0; i < chunks.length; i++) {
    final c = chunks[i];
    expect(c.seq, chunks.first.seq);
    expect('${c.id}|${c.parent}|${c.name}', header);
    expect(c.last, i == chunks.length - 1);
    if (!c.last) expect(c.entries, isNotEmpty);
    for (final e in c.entries) {
      expect(_token.hasMatch(e.id), isTrue);
      expect(e.id, isNot(c.id));
      expect(e.id, isNot(c.parent));
      expect(ids.add(e.id), isTrue, reason: 'duplicate entry id');
      expect(e.name, isNotEmpty);
      expect(e.name.contains(r'\'), isFalse);
    }
  }
}

void main() {
  late Directory root;
  final browsers = <HostFileBrowser>[];
  final managers = <HostFileTransferManager>[];
  final events = <HostFileEvent>[];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('qd-host-browser-test-');
    events.clear();
  });

  tearDown(() async {
    for (final m in managers) {
      await m.dispose();
    }
    managers.clear();
    for (final b in browsers) {
      await b.dispose();
    }
    browsers.clear();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('lists roots, lists a directory, and enforces stale tokens', () async {
    await Directory('${root.path}/sub').create();
    await File('${root.path}/a.txt').writeAsString('hello');
    final browser = HostFileBrowser(roots: [root], onLog: (m) { print('BLOG: ' + m); });
    browsers.add(browser);
    final channel = FakeBrowserChannel();
    browser.accept(channel);

    channel.request(1, '');
    await waitUntil(() => channel.sent.isNotEmpty);
    final rootChunks = channel.sent.map(decodeChunk).toList();
    validateChunks(rootChunks);
    final rootReply = rootChunks.last;
    expect(rootReply.id, '');
    expect(rootReply.parent, '');
    expect(rootReply.entries, isNotEmpty);
    expect(rootReply.entries.every((e) => e.folder), isTrue);
    final rootToken = rootReply.entries.single.id;

    channel.sent.clear();
    channel.request(2, rootToken);
    await waitUntil(() => channel.sent.isNotEmpty);
    final dirChunks = channel.sent.map(decodeChunk).toList();
    validateChunks(dirChunks);
    final dir = dirChunks.last;
    expect(dir.id, rootToken);
    expect(dir.parent, '');
    expect(dir.entries.map((e) => e.name).toList(), ['sub', 'a.txt']);
    expect(dir.entries.first.folder, isTrue);
    expect(dir.entries.last.folder, isFalse);
    expect(dir.entries.last.size, 5);

    channel.sent.clear();
    channel.request(3, '1' * 32);
    await waitUntil(() => channel.sent.isNotEmpty);
    expect(decodeChunk(channel.sent.single).error, isTrue);
  });

  test('chunks large directories and caps entries at 1024', () async {
    for (var i = 0; i < 1100; i++) {
      await File('${root.path}/file-${'x' * 60}-$i.txt').writeAsString('');
    }
    final browser = HostFileBrowser(roots: [root], maxEntries: 1024);
    browsers.add(browser);
    final channel = FakeBrowserChannel();
    browser.accept(channel);
    channel.request(1, '');
    await waitUntil(() => channel.sent.isNotEmpty);
    final rootToken = channel.sent.map(decodeChunk).toList().last.entries.single.id;
    channel.sent.clear();

    channel.request(2, rootToken);
    await waitUntil(() {
      final chunks = channel.sent.map(decodeChunk).toList();
      return chunks.isNotEmpty && chunks.last.last;
    });
    final chunks = channel.sent.map(decodeChunk).toList();
    validateChunks(chunks);
    expect(chunks.fold<int>(0, (n, c) => n + c.entries.length), 1024);
    expect(chunks.last.truncated, isTrue);
  });

  test('browser upload goes to selected directory without overwriting', () async {
    final browser = HostFileBrowser(roots: [root], onLog: (_) {});
    browsers.add(browser);
    final list = FakeBrowserChannel();
    browser.accept(list);
    list.request(1, '');
    await waitUntil(() => list.sent.isNotEmpty);
    final rootToken = list.sent.map(decodeChunk).toList().last.entries.single.id;
    list.sent.clear();
    list.request(2, rootToken);
    await waitUntil(() => list.sent.isNotEmpty);

    final manager = HostFileTransferManager(
      publish: (name, staged) async => 'classic-should-not-be-used',
      pickOutgoing: () async => null,
      publishToDirectory: browser.publishToDirectory,
      resolveOutgoing: browser.resolveSource,
      onEvent: events.add,
      stagingRoot: root,
      idleTimeout: const Duration(seconds: 10),
    );
    managers.add(manager);

    Future<FakeBrowserChannel> upload(String name, List<int> bytes) async {
      final ch = FakeBrowserChannel();
      manager.accept(ch, label: 'quickdesk-file-transfer-1');
      ch.onData?.call(encodeFtMetadata(name, bytes.length, destination: rootToken));
      ch.onData?.call(encodeFtData(Uint8List.fromList(bytes)));
      ch.onData?.call(encodeFtEnd());
      await waitUntil(() => ch.sent.any((f) => decodeFtMessage(f).success));
      return ch;
    }

    await upload('up.txt', [1, 2, 3]);
    expect(await File('${root.path}/up.txt').readAsBytes(), [1, 2, 3]);
    await waitUntil(() => events.isNotEmpty);
    expect(events.last.kind, HostFileEventKind.received);
    expect(events.last.path, endsWith('up.txt'));
    events.clear();

    await upload('up.txt', [9, 9]);
    expect(await File('${root.path}/up (1).txt').readAsBytes(), [9, 9]);
    expect(await File('${root.path}/up.txt').readAsBytes(), [1, 2, 3]);
  });

  test('browser download resolves entry token and streams the file', () async {
    await File('${root.path}/source.bin').writeAsBytes([5, 6, 7, 8]);
    final browser = HostFileBrowser(roots: [root], onLog: (_) {});
    browsers.add(browser);
    final list = FakeBrowserChannel();
    browser.accept(list);
    list.request(1, '');
    await waitUntil(() => list.sent.isNotEmpty);
    final rootToken = list.sent.map(decodeChunk).toList().last.entries.single.id;
    list.sent.clear();
    list.request(2, rootToken);
    await waitUntil(() => list.sent.isNotEmpty);
    final chunks = list.sent.map(decodeChunk).toList();
    final fileToken = chunks.last.entries.single.id;

    final manager = HostFileTransferManager(
      publish: (name, staged) async => '',
      pickOutgoing: () async => null,
      publishToDirectory: browser.publishToDirectory,
      resolveOutgoing: browser.resolveSource,
      onEvent: events.add,
      stagingRoot: root,
      idleTimeout: const Duration(seconds: 10),
    );
    managers.add(manager);
    final ch = FakeBrowserChannel();
    manager.accept(ch, label: 'quickdesk-file-transfer-2');
    ch.onData?.call(encodeFtRequestTransfer(source: fileToken));
    await waitUntil(() => ch.sent.any((f) => decodeFtMessage(f).end));

    final meta = ch.sent.map(decodeFtMessage).firstWhere((m) => m.metadata);
    expect(meta.metaFilename, 'source.bin');
    expect(meta.metaSize, 4);
    final data = ch.sent
        .map(decodeFtMessage)
        .where((m) => m.data != null)
        .expand((m) => m.data!)
        .toList();
    expect(data, [5, 6, 7, 8]);
    ch.onData?.call(encodeFtSuccess());
    await waitUntil(() => events.isNotEmpty);
    expect(events.single.kind, HostFileEventKind.sent);
    expect(events.single.path, endsWith('source.bin'));
  });

  test('browser download rejects stale token with host error frame', () async {
    final browser = HostFileBrowser(roots: [root], onLog: (_) {});
    browsers.add(browser);
    final manager = HostFileTransferManager(
      publish: (name, staged) async => '',
      pickOutgoing: () async => null,
      resolveOutgoing: browser.resolveSource,
      onEvent: events.add,
      stagingRoot: root,
      idleTimeout: const Duration(seconds: 10),
    );
    managers.add(manager);
    final ch = FakeBrowserChannel();
    manager.accept(ch, label: 'quickdesk-file-transfer-3');
    ch.onData?.call(encodeFtRequestTransfer(source: 'a' * 32));
    await waitUntil(() => ch.sent.any((f) => decodeFtMessage(f).errorType != null));
    expect(ch.sent.map(decodeFtMessage).firstWhere((m) => m.errorType != null).errorType, 1);
  });
}
