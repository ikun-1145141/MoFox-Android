import 'package:flutter/foundation.dart';

// 许可原文逐字保留：不在开头加空行来迎合多行字符串的换行要求。
// ignore_for_file: leading_newlines_in_multiline_strings

/// 登记 Android 原生侧手动引入的第三方库的许可。
///
/// 「第三方许可」页读的是 Flutter 的 [LicenseRegistry]，里面只有 Dart 包和引擎
/// 自带的；Android 侧的依赖不会自动出现在那里。所以每手动引入一个 Android 库，
/// 就要在这里登记一次，否则分发出去的包里没有它的版权和许可声明。
///
/// 要在第一次读取 [LicenseRegistry.licenses] 之前调用。
void registerNativeLicenses() {
  LicenseRegistry.addLicense(
    () => Stream<LicenseEntry>.value(
      const LicenseEntryWithLineBreaks(
        <String>['Java-WebSocket'],
        _javaWebSocketLicense,
      ),
    ),
  );
  LicenseRegistry.addLicense(
    () => Stream<LicenseEntry>.value(
      const LicenseEntryWithLineBreaks(
        <String>['SLF4J'],
        _slf4jLicense,
      ),
    ),
  );
}

/// org.java-websocket:Java-WebSocket 1.5.7，聊天桥用它做 WebSocket 收发。
/// 原文取自该版本源码仓库里的 LICENSE 文件。
const String _javaWebSocketLicense = '''Java-WebSocket
Copyright (c) 2010-2020 Nathan Rajlich

Permission is hereby granted, free of charge, to any person
obtaining a copy of this software and associated documentation
files (the "Software"), to deal in the Software without
restriction, including without limitation the rights to use,
copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following
conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
OTHER DEALINGS IN THE SOFTWARE.
''';

/// org.slf4j:slf4j-api 2.0.6，Java-WebSocket 用它打日志。
/// 原文取自该版本源码仓库里的 LICENSE.txt 文件。
const String _slf4jLicense = '''SLF4J
Copyright (c) 2004-2022 QOS.ch Sarl (Switzerland)
All rights reserved.

Permission is hereby granted, free  of charge, to any person obtaining
a  copy  of this  software  and  associated  documentation files  (the
"Software"), to  deal in  the Software without  restriction, including
without limitation  the rights to  use, copy, modify,  merge, publish,
distribute,  sublicense, and/or sell  copies of the Software,  and  to
permit persons to whom the  Software  is furnished to do so, subject to
the following conditions:

The  above  copyright  notice  and  this permission  notice  shall  be
included in all copies or substantial portions of the Software.

THE  SOFTWARE IS  PROVIDED  "AS  IS", WITHOUT  WARRANTY  OF ANY  KIND,
EXPRESS OR  IMPLIED, INCLUDING  BUT NOT LIMITED  TO THE  WARRANTIES OF
MERCHANTABILITY,    FITNESS    FOR    A   PARTICULAR    PURPOSE    AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
OF CONTRACT, TORT OR OTHERWISE,  ARISING FROM, OUT OF OR IN CONNECTION
WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
''';
