import 'dart:convert';
import 'dart:io';

import 'package:kontakt_library_manager/platform/macos/macos_inventory_reader.dart';

import 'src/native_helper.dart';
import 'src/server.dart';
import 'src/tools.dart';

Future<void> main() async {
  if (!Platform.isMacOS) {
    stderr.writeln('The KLM MCP server only supports macOS.');
    exitCode = 1;
    return;
  }
  final home = Platform.environment['HOME'] ?? '';
  if (home.isEmpty) {
    stderr.writeln('HOME is not set.');
    exitCode = 1;
    return;
  }
  final binaries = File(Platform.resolvedExecutable).parent.path;
  final server = McpServer(
    KlmTools(
      readInventory: MacOSInventoryReader().scanLibraries,
      helper: NativeHelper('$binaries/klm-helper'),
      backupDirectory: Directory(
        '$home/Library/Application Support/KLM MCP/backups',
      ),
    ),
  );
  await server.serve(
    stdin.transform(utf8.decoder).transform(const LineSplitter()),
    stdout.writeln,
  );
  await stdout.flush();
}
