import 'dart:convert';
import 'dart:io';

import 'package:kontakt_library_manager/core/metadata/native_access_catalog.dart';
import 'package:kontakt_library_manager/core/metadata/product_hints_parser.dart';
import 'package:kontakt_library_manager/core/models/kontakt_library.dart';
import 'package:kontakt_library_manager/core/validation/library_validator.dart';
import 'package:kontakt_library_manager/features/mutations/library_candidate_scanner.dart';
import 'package:kontakt_library_manager/platform/inventory_assembler.dart';
import 'package:kontakt_library_manager/platform/kontakt_platform.dart';
import 'package:kontakt_library_manager/platform/macos/macos_content_path.dart';

/// Reads the macOS library inventory without depending on Flutter, so the
/// desktop application and the command-line MCP server share one code path.
class MacOSInventoryReader {
  MacOSInventoryReader({
    ProductHintsParser parser = const ProductHintsParser(),
    LibraryValidator validator = const LibraryValidator(),
    LibraryCandidateScanner candidateScanner = const LibraryCandidateScanner(),
    this.serviceCenterPath =
        '/Library/Application Support/Native Instruments/Service Center',
    this.preferencesPath = '/Library/Preferences',
    String? userPreferencesPath,
    this.installedProductsPath =
        '/Users/Shared/Native Instruments/installed_products',
    this.volumesPath = '/Volumes',
  }) : _parser = parser,
       _validator = validator,
       _candidateScanner = candidateScanner,
       userPreferencesPath =
           userPreferencesPath ??
           '${Platform.environment['HOME'] ?? ''}/Library/Preferences';

  static const _maxConcurrentConversions = 8;

  final ProductHintsParser _parser;
  final LibraryValidator _validator;
  final LibraryCandidateScanner _candidateScanner;
  final String serviceCenterPath;
  final String preferencesPath;
  final String userPreferencesPath;
  final String installedProductsPath;
  final String volumesPath;

  Future<InventorySnapshot> scanLibraries() async {
    final assembler = InventoryAssembler();
    final diagnostics = <InventoryDiagnostic>[];
    final knownIdentities = <String>{};
    final excludedIdentities = <String>{};

    await _readServiceCenter(
      assembler,
      diagnostics,
      knownIdentities,
      excludedIdentities,
    );
    await _readPreferences(
      assembler,
      diagnostics,
      knownIdentities,
      excludedIdentities,
    );
    await _readInstalledProducts(
      assembler,
      diagnostics,
      knownIdentities,
      excludedIdentities,
    );
    await _readUserListIndexes(assembler);

    final libraries =
        await _validator.validateAsync(
            await applyNativeAccessCatalogIfNeeded(
              assembler.build(),
              Directory(serviceCenterPath),
              parser: _parser,
            ),
            pathProbe: _probeContentPath,
          )
          ..sort(
            (left, right) =>
                left.name.toLowerCase().compareTo(right.name.toLowerCase()),
          );
    return InventorySnapshot(
      libraries: libraries,
      diagnostics: diagnostics,
      scannedAt: DateTime.now(),
    );
  }

  Future<void> _readServiceCenter(
    InventoryAssembler assembler,
    List<InventoryDiagnostic> diagnostics,
    Set<String> knownIdentities,
    Set<String> excludedIdentities,
  ) async {
    final directory = Directory(serviceCenterPath);
    if (!await directory.exists()) {
      diagnostics.add(
        const InventoryDiagnostic(
          code: 'service_center_missing',
          title: 'Service Center no encontrado',
          message: 'No existe la carpeta compartida de Service Center.',
          severity: IssueSeverity.warning,
        ),
      );
      return;
    }

    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File || !entity.path.toLowerCase().endsWith('.xml')) {
        continue;
      }
      if (NativeAccessCatalog.isCatalogFileName(_fileName(entity.path))) {
        continue;
      }
      try {
        final metadata = _parser.parseBytes(await entity.readAsBytes());
        if (!metadata.isKontaktLibraryMetadata) {
          _addIdentities(
            excludedIdentities,
            metadata.name,
            metadata.regKey,
            metadata.snpid,
          );
          continue;
        }
        _addIdentities(
          knownIdentities,
          metadata.name,
          metadata.regKey,
          metadata.snpid,
        );
        assembler.add(
          name: metadata.name,
          regKey: metadata.regKey,
          snpid: metadata.snpid,
          minimumKontaktVersion: metadata.minimumKontaktVersion,
          source: RegistrationSource.serviceCenter,
        );
      } catch (_) {
        // Service Center también contiene XML de aplicaciones que no son
        // librerías. Se omiten sin convertirlos en falsos positivos.
      }
    }
  }

  Future<void> _readInstalledProducts(
    InventoryAssembler assembler,
    List<InventoryDiagnostic> diagnostics,
    Set<String> knownIdentities,
    Set<String> excludedIdentities,
  ) async {
    final directory = Directory(installedProductsPath);
    if (!await directory.exists()) {
      return;
    }

    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File || !entity.path.toLowerCase().endsWith('.json')) {
        continue;
      }
      try {
        final object = jsonDecode(await entity.readAsString());
        if (object is! Map<String, dynamic>) continue;
        final name = _stem(entity.path);
        final regKey = _stringValue(object, const ['RegKey', 'regKey']);
        var snpid = _stringValue(object, const ['SNPID', 'snpid']);
        final contentPath = await _withVolumesPrefix(
          posixContentPath(
            _rawStringValue(object, const [
              'ContentDir',
              'contentDir',
              'content_path',
            ]),
          ),
        );
        final identities = _identities(name, regKey, snpid);
        if (_intersects(excludedIdentities, identities)) {
          continue;
        }
        if (!_intersects(knownIdentities, identities)) {
          if (contentPath == null) continue;
          if (snpid == null) {
            final metadata = await _candidateScanner.readKontaktLibraryMetadata(
              contentPath,
            );
            if (metadata == null) continue;
            snpid = metadata.snpid;
          }
        } else if (snpid == null && contentPath != null) {
          final metadata = await _candidateScanner.readKontaktLibraryMetadata(
            contentPath,
          );
          snpid = metadata?.snpid;
        }
        knownIdentities.addAll(_identities(name, regKey, snpid));
        assembler.add(
          name: name,
          regKey: regKey,
          snpid: snpid,
          contentPath: contentPath,
          preferContentPath: true,
          source: RegistrationSource.installedProducts,
        );
      } catch (error) {
        diagnostics.add(
          InventoryDiagnostic(
            code: 'invalid_json',
            title: 'JSON ilegible',
            message: '${_fileName(entity.path)}: $error',
            severity: IssueSeverity.warning,
            detail: '${_fileName(entity.path)}: $error',
          ),
        );
      }
    }
  }

  Future<void> _readPreferences(
    InventoryAssembler assembler,
    List<InventoryDiagnostic> diagnostics,
    Set<String> knownIdentities,
    Set<String> excludedIdentities,
  ) async {
    final directory = Directory(preferencesPath);
    if (!await directory.exists()) return;

    for (final (fileName, object) in await _readPropertyLists(directory)) {
      try {
        final name =
            _stringValue(object, const ['Name', 'name']) ??
            _libraryNameFromPlistFileName(fileName);
        var snpid = _stringValue(object, const ['SNPID', 'snpid']);
        if (name == null) continue;
        final regKey = _stringValue(object, const ['RegKey', 'regKey']) ?? name;
        final contentPath = posixContentPath(
          _rawStringValue(object, const ['ContentDir', 'contentDir']),
        );
        final visibility = _intValue(object, const [
          'Visibility',
          'visibility',
        ]);
        final hu = _stringValue(object, const ['HU', 'hu']);
        final jdx = _stringValue(object, const ['JDX', 'jdx']);
        final identities = _identities(name, regKey, snpid);
        if (_intersects(excludedIdentities, identities)) {
          continue;
        }
        final isKnownLibrary = _intersects(knownIdentities, identities);
        final looksLikeKontaktLibrary = _looksLikeInstallerLibraryPlist(
          contentPath: contentPath,
          visibility: visibility,
          hu: hu,
          jdx: jdx,
        );
        if (!isKnownLibrary && snpid == null && !looksLikeKontaktLibrary) {
          continue;
        }
        if (!isKnownLibrary && contentPath == null && visibility == null) {
          continue;
        }
        if (snpid == null && contentPath != null) {
          final metadata = await _candidateScanner.readKontaktLibraryMetadata(
            contentPath,
          );
          snpid = metadata?.snpid;
        }
        knownIdentities.addAll(_identities(name, regKey, snpid));
        assembler.add(
          name: name,
          regKey: regKey,
          snpid: snpid,
          contentPath: contentPath,
          visibility: visibility,
          source: RegistrationSource.preferences,
        );
      } catch (_) {
        // Un PLIST de Native Instruments que no sea de librería es esperado.
      }
    }
  }

  Future<void> _readUserListIndexes(InventoryAssembler assembler) async {
    final directory = Directory(userPreferencesPath);
    if (!await directory.exists()) return;

    const prefix = 'com.native-instruments.';
    for (final (fileName, object) in await _readPropertyLists(directory)) {
      try {
        final rawIndex = object['UserListIndex'];
        if (rawIndex is! num) continue;
        final fileRegKey = fileName.substring(
          prefix.length,
          fileName.length - '.plist'.length,
        );
        final regKey =
            _stringValue(object, const ['RegKey', 'regKey', 'Name', 'name']) ??
            fileRegKey;
        if (!_isSafeComponent(regKey)) continue;
        assembler.setUserListIndex(
          regKey: regKey,
          userListIndex: rawIndex.toInt(),
        );
      } catch (_) {
        // Other Native Instruments preferences are unrelated to libraries.
      }
    }
  }

  /// Converts the Native Instruments property lists in [directory], several at
  /// a time, and returns them in directory order. Unreadable files are skipped.
  Future<List<(String, Map<String, dynamic>)>> _readPropertyLists(
    Directory directory,
  ) async {
    final files = <File>[];
    await for (final entity in directory.list(followLinks: false)) {
      final name = _fileName(entity.path).toLowerCase();
      if (entity is File &&
          name.startsWith('com.native-instruments.') &&
          name.endsWith('.plist')) {
        files.add(entity);
      }
    }

    final objects = List<Map<String, dynamic>?>.filled(files.length, null);
    var next = 0;
    Future<void> convertNext() async {
      while (next < files.length) {
        final index = next++;
        try {
          final result = await Process.run('/usr/bin/plutil', [
            '-convert',
            'json',
            '-o',
            '-',
            files[index].path,
          ]);
          if (result.exitCode != 0) continue;
          final object = jsonDecode(result.stdout as String);
          if (object is Map<String, dynamic>) objects[index] = object;
        } catch (_) {
          // Other Native Instruments preferences may not convert to JSON.
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < _maxConcurrentConversions; i++) convertNext(),
    ]);
    return [
      for (final (index, file) in files.indexed)
        if (objects[index] case final object?) (_fileName(file.path), object),
    ];
  }

  /// Some installed-products records name an external drive as `/Drive/...`
  /// instead of `/Volumes/Drive/...`. Use the real folder when only that exists.
  Future<String?> _withVolumesPrefix(String? path) async {
    if (path == null ||
        !path.startsWith('/') ||
        path.startsWith('$volumesPath/') ||
        await Directory(path).exists()) {
      return path;
    }
    final mounted = '$volumesPath$path';
    return await Directory(mounted).exists() ? mounted : path;
  }

  String? _stringValue(Map<String, dynamic> object, List<String> keys) =>
      _rawStringValue(object, keys)?.trim();

  String? _rawStringValue(Map<String, dynamic> object, List<String> keys) {
    for (final key in keys) {
      final value = object[key];
      if (value is String && value.trim().isNotEmpty) return value;
    }
    return null;
  }

  int? _intValue(Map<String, dynamic> object, List<String> keys) {
    for (final key in keys) {
      final value = object[key];
      if (value is num) return value.toInt();
      if (value is String) return int.tryParse(value.trim());
    }
    return null;
  }

  Set<String> _identities(String name, String? regKey, String? snpid) {
    return {name, ?regKey, ?snpid}
        .map((value) => value.trim().toLowerCase())
        .where((value) => value.isNotEmpty)
        .toSet();
  }

  void _addIdentities(
    Set<String> destination,
    String name,
    String? regKey,
    String? snpid,
  ) {
    destination.addAll(_identities(name, regKey, snpid));
  }

  bool _intersects(Set<String> left, Set<String> right) {
    return right.any(left.contains);
  }

  Future<ContentPathAccess> _probeContentPath(String path) async {
    try {
      await Directory(path).list(followLinks: false).take(1).drain<void>();
      return ContentPathAccess.available;
    } on FileSystemException catch (error) {
      return switch (error.osError?.errorCode) {
        1 || 13 => ContentPathAccess.permissionDenied,
        2 || 20 => ContentPathAccess.missing,
        _ => ContentPathAccess.unavailable,
      };
    } catch (_) {
      return ContentPathAccess.unavailable;
    }
  }

  String _fileName(String path) => path.split('/').last;

  String? _libraryNameFromPlistFileName(String fileName) {
    const prefix = 'com.native-instruments.';
    const suffix = '.plist';
    final lower = fileName.toLowerCase();
    if (!lower.startsWith(prefix) || !lower.endsWith(suffix)) return null;
    final name = fileName
        .substring(prefix.length, fileName.length - suffix.length)
        .trim();
    return name.isEmpty ? null : name;
  }

  bool _looksLikeInstallerLibraryPlist({
    required String? contentPath,
    required int? visibility,
    required String? hu,
    required String? jdx,
  }) {
    if (contentPath == null || contentPath.isEmpty) return false;
    return visibility != null || hu != null || jdx != null;
  }

  String _stem(String path) {
    final name = _fileName(path);
    return name.toLowerCase().endsWith('.json')
        ? name.substring(0, name.length - 5)
        : name;
  }

  bool _isSafeComponent(String value) =>
      value.isNotEmpty &&
      value != '.' &&
      value != '..' &&
      !value.contains('/') &&
      !value.contains('\\') &&
      !value.contains('\n') &&
      !value.contains('\r');
}
