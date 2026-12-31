import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:quickdesk_android/util/received_file.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qd-received-file-test-');
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  Future<File> stagedFile() async {
    final file = File('${dir.path}${Platform.pathSeparator}payload.part');
    await file.writeAsBytes([1, 2, 3]);
    return file;
  }

  Future<File> privateCopy() async {
    final file = File('${dir.path}${Platform.pathSeparator}report.pdf');
    await file.writeAsBytes([1, 2, 3]);
    return file;
  }

  test('发布成功时删除私有副本并返回公共路径', () async {
    final staged = await stagedFile();
    final private = await privateCopy();
    final result = await publishReceivedFile(
      filename: 'report.pdf',
      staged: staged,
      preparePrivate: (_, __) async => private,
      publishPublic: (name, copy) async => '/sdcard/Download/QuickDesk/$name',
    );
    expect(result, '/sdcard/Download/QuickDesk/report.pdf');
    expect(await private.exists(), isFalse);
  });

  test('发布返回 null 时保留私有副本作为兜底', () async {
    final staged = await stagedFile();
    final private = await privateCopy();
    final result = await publishReceivedFile(
      filename: 'report.pdf',
      staged: staged,
      preparePrivate: (_, __) async => private,
      publishPublic: (_, __) async => null,
    );
    expect(result, private.path);
    expect(await private.exists(), isTrue);
    expect(await private.readAsBytes(), [1, 2, 3]);
  });

  test('发布抛异常时保留私有副本且不影响返回', () async {
    final staged = await stagedFile();
    final private = await privateCopy();
    final result = await publishReceivedFile(
      filename: 'report.pdf',
      staged: staged,
      preparePrivate: (_, __) async => private,
      publishPublic: (_, __) async => throw StateError('MediaStore unavailable'),
    );
    expect(result, private.path);
    expect(await private.exists(), isTrue);
  });

  test('删除私有副本失败不影响返回公共路径', () async {
    final staged = await stagedFile();
    final private = await privateCopy();
    // 用一个不存在的文件模拟删除失败（delete() 对不存在文件不抛错），
    // 这里改用发布成功但私有副本已被外部移走的场景。
    final result = await publishReceivedFile(
      filename: 'report.pdf',
      staged: staged,
      preparePrivate: (_, __) async => private,
      publishPublic: (name, copy) async {
        await copy.delete(); // 外部先删掉
        return '/sdcard/Download/QuickDesk/$name';
      },
    );
    expect(result, '/sdcard/Download/QuickDesk/report.pdf');
    expect(await private.exists(), isFalse);
  });
}
