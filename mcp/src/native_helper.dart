import 'dart:convert';
import 'dart:io';

/// An expected failure whose message is safe to show to the user.
class KlmToolException implements Exception {
  const KlmToolException(this.message);

  final String message;

  @override
  String toString() => message;
}

class OrderStatus {
  const OrderStatus({
    required this.kontaktRunning,
    required this.alphabeticalSort,
  });

  final bool kontaktRunning;

  /// Kontakt versions whose A-Z switch currently hides the custom order.
  final List<String> alphabeticalSort;
}

/// Runs the native one-shot helper that owns every write.
class NativeHelper {
  const NativeHelper(this.executable, {this.arguments = const []});

  final String executable;
  final List<String> arguments;

  Future<OrderStatus> status() async {
    final response = await _run('status');
    return OrderStatus(
      kontaktRunning: response['kontaktRunning'] == true,
      alphabeticalSort: (response['alphabeticalSort'] as List? ?? const [])
          .cast<String>(),
    );
  }

  Future<void> save({
    required List<Map<String, Object>> entries,
    required String backupPath,
    required String reason,
  }) => _run('save', {
    'entries': entries,
    'backupPath': backupPath,
    'reason': reason,
  });

  /// The files and preferences that exist for each library.
  Future<List<Map<String, dynamic>>> records(
    List<Map<String, Object>> libraries,
  ) async =>
      ((await _run('records', {'libraries': libraries}))['libraries'] as List)
          .cast<Map<String, dynamic>>();

  /// Registers new libraries. Leftover records are backed up before they are
  /// updated. macOS asks for a password.
  Future<void> install({
    required List<Map<String, Object>> libraries,
    required String backupPath,
    required String reason,
  }) => _run('install', {
    'libraries': libraries,
    'backupPath': backupPath,
    'reason': reason,
  });

  /// Points registered libraries at other folders, after backing up their
  /// records. macOS asks for a password.
  Future<void> relocate({
    required List<Map<String, Object>> libraries,
    required String backupPath,
    required String reason,
  }) => _run('relocate', {
    'libraries': libraries,
    'backupPath': backupPath,
    'reason': reason,
  });

  /// Backs up and deletes registrations. macOS asks for a password.
  Future<void> remove({
    required List<Map<String, Object>> libraries,
    required String backupPath,
    required String reason,
  }) => _run('remove', {
    'libraries': libraries,
    'backupPath': backupPath,
    'reason': reason,
  });

  /// Puts back registrations from a removal backup.
  Future<void> restoreLibraries({required String sourcePath}) =>
      _run('restore-libraries', {'sourcePath': sourcePath});

  Future<void> restore({
    required String sourcePath,
    required String backupPath,
    required String reason,
  }) => _run('restore', {
    'sourcePath': sourcePath,
    'backupPath': backupPath,
    'reason': reason,
  });

  Future<Map<String, dynamic>> _run(
    String operation, [
    Map<String, Object> request = const {},
  ]) async {
    final Process process;
    try {
      process = await Process.start(executable, [...arguments, operation]);
    } on ProcessException {
      throw KlmToolException(
        'The KLM native helper is missing at $executable. Run mcp/build.sh again.',
      );
    }
    final output = process.stdout.transform(utf8.decoder).join();
    final errors = process.stderr.transform(utf8.decoder).join();
    try {
      process.stdin.add(utf8.encode(jsonEncode(request)));
      await process.stdin.close();
    } on IOException {
      // The helper may exit before reading; its response explains why.
    }
    final text = await output;
    final errorText = await errors;
    await process.exitCode;
    final Object? response;
    try {
      response = jsonDecode(text);
    } on FormatException {
      throw KlmToolException(
        'The KLM native helper failed. ${errorText.trim()}',
      );
    }
    if (response is! Map<String, dynamic>) {
      throw const KlmToolException('The KLM native helper failed.');
    }
    final error = response['error'];
    if (error is Map) throw KlmToolException('${error['message']}');
    return response;
  }
}
