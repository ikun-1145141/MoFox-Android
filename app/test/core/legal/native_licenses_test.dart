import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/core/legal/native_licenses.dart';

void main() {
  test('Android 侧引入的两个库都登记了许可', () async {
    registerNativeLicenses();

    final entries = await LicenseRegistry.licenses.toList();
    final packages = <String>[
      for (final entry in entries) ...entry.packages,
    ];

    expect(packages, containsAll(<String>['Java-WebSocket', 'SLF4J']));
    for (final entry in entries) {
      // slf4j 的原文为了对齐用了不规则的空格，比较前先把空白归一。
      final text = entry.paragraphs
          .map((paragraph) => paragraph.text)
          .join('\n')
          .replaceAll(RegExp(r'\s+'), ' ');
      expect(text, contains('Permission is hereby granted'));
      // MIT 许可要求分发时保留的正是这一句。
      expect(
        text,
        contains(
          'The above copyright notice and this permission notice shall '
          'be included in all copies',
        ),
      );
    }
  });
}
