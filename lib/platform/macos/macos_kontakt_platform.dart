import 'dart:io';

import 'package:flutter/services.dart';
import 'package:kontakt_library_manager/core/metadata/product_hints_parser.dart';
import 'package:kontakt_library_manager/core/models/kontakt_library.dart';
import 'package:kontakt_library_manager/core/models/kontakt_mutation.dart';
import 'package:kontakt_library_manager/core/validation/library_validator.dart';
import 'package:kontakt_library_manager/core/validation/classic_order.dart';
import 'package:kontakt_library_manager/features/mutations/library_candidate_scanner.dart';
import 'package:kontakt_library_manager/platform/kontakt_platform.dart';
import 'package:kontakt_library_manager/platform/macos/macos_inventory_reader.dart';

class MacOSKontaktPlatform implements KontaktPlatform {
  MacOSKontaktPlatform({
    ProductHintsParser parser = const ProductHintsParser(),
    LibraryValidator validator = const LibraryValidator(),
    LibraryCandidateScanner candidateScanner = const LibraryCandidateScanner(),
    String serviceCenterPath =
        '/Library/Application Support/Native Instruments/Service Center',
    String preferencesPath = '/Library/Preferences',
    String? userPreferencesPath,
    String installedProductsPath =
        '/Users/Shared/Native Instruments/installed_products',
  }) : _candidateScanner = candidateScanner,
       _reader = MacOSInventoryReader(
         parser: parser,
         validator: validator,
         candidateScanner: candidateScanner,
         serviceCenterPath: serviceCenterPath,
         preferencesPath: preferencesPath,
         userPreferencesPath: userPreferencesPath,
         installedProductsPath: installedProductsPath,
       );

  final LibraryCandidateScanner _candidateScanner;
  final MacOSInventoryReader _reader;

  @override
  PlatformCapabilities get capabilities => const PlatformCapabilities(
    platformName: 'macOS',
    canReadInventory: true,
    privilegedMutationsAvailable: true,
    registryLayoutVerified: true,
    canManageClassicOrder: true,
  );

  @override
  Future<InventorySnapshot> scanLibraries() => _reader.scanLibraries();

  @override
  Future<void> revealInFileManager(String path) async {
    final result = await Process.run('/usr/bin/open', ['-R', path]);
    if (result.exitCode != 0) {
      throw FileSystemException('Finder no pudo mostrar la ruta.', path);
    }
  }

  @override
  Future<void> saveClassicLibraryOrder(List<KontaktLibrary> libraries) async {
    final entries = classicOrderEntries(libraries);
    await _systemChannel.invokeMethod<void>('saveClassicOrder', {
      'entries': entries,
    });
  }

  static const _systemChannel = MethodChannel(
    'com.juanayala.kontaktLibraryManager/system',
  );

  @override
  Future<PrivilegedHelperStatus> privilegedHelperStatus() async {
    final value = await _systemChannel.invokeMethod<String>('helperStatus');
    return _helperStatus(value);
  }

  @override
  Future<PrivilegedHelperStatus> enablePrivilegedHelper() async {
    final value = await _systemChannel.invokeMethod<String>('enableHelper');
    return _helperStatus(value);
  }

  @override
  Future<LibraryCandidateScanResult> chooseLibraryCandidates({
    required bool allowMultiple,
  }) async {
    final paths =
        await _systemChannel.invokeListMethod<String>('selectDirectories', {
          'allowMultiple': allowMultiple,
        }) ??
        const <String>[];
    return _candidateScanner.scanDirectories(paths);
  }

  @override
  Future<String?> chooseContentDirectory() async {
    final paths =
        await _systemChannel.invokeListMethod<String>('selectDirectories', {
          'allowMultiple': false,
        }) ??
        const <String>[];
    if (paths.isEmpty) return null;
    return Directory(paths.single).resolveSymbolicLinks();
  }

  @override
  Future<KontaktMutationResult> upsertLibrary(
    KontaktLibraryCandidate candidate,
  ) {
    return _executeMutation(candidate.toUpsertRequest());
  }

  @override
  Future<List<KontaktMutationResult>> upsertLibraries(
    List<KontaktLibraryCandidate> candidates,
  ) {
    if (candidates.isEmpty) return Future.value(const []);
    if (candidates.length == 1) {
      return upsertLibrary(candidates.single).then((result) => [result]);
    }
    return _executeMutations(
      candidates.map((candidate) => candidate.toUpsertRequest()).toList(),
    );
  }

  @override
  Future<KontaktMutationResult> relocateLibrary(
    KontaktLibrary library,
    String contentPath,
  ) {
    return _executeMutation(
      KontaktMutationRequest.relocate(library, contentPath).payload,
    );
  }

  @override
  Future<KontaktMutationResult> removeLibrary(KontaktLibrary library) async {
    final result = await _executeMutation(
      KontaktMutationRequest.remove(library).payload,
    );
    final regKey = library.regKey;
    final home = Platform.environment['HOME'];
    if (regKey != null && home != null && _isSafeComponent(regKey)) {
      final userPlist = File(
        '$home/Library/Preferences/com.native-instruments.$regKey.plist',
      );
      if (await userPlist.exists()) await userPlist.delete();
    }
    return result;
  }

  @override
  Future<List<KontaktMutationResult>> removeLibraries(
    List<KontaktLibrary> libraries,
  ) async {
    if (libraries.isEmpty) return const [];
    if (libraries.length == 1) return [await removeLibrary(libraries.single)];
    final results = await _executeMutations(
      libraries
          .map((library) => KontaktMutationRequest.remove(library).payload)
          .toList(),
    );
    for (final library in libraries) {
      await _removeUserOrderPreference(library);
    }
    return results;
  }

  Future<void> _removeUserOrderPreference(KontaktLibrary library) async {
    final regKey = library.regKey;
    final home = Platform.environment['HOME'];
    if (regKey == null || home == null || !_isSafeComponent(regKey)) return;
    final userPlist = File(
      '$home/Library/Preferences/com.native-instruments.$regKey.plist',
    );
    if (await userPlist.exists()) await userPlist.delete();
  }

  Future<KontaktMutationResult> _executeMutation(
    Map<String, Object> request,
  ) async {
    final response = await _systemChannel.invokeMapMethod<Object?, Object?>(
      'executeMutation',
      request,
    );
    if (response == null) {
      throw PlatformException(
        code: 'empty_helper_response',
        message: 'The privileged helper returned no response.',
      );
    }
    return KontaktMutationResult.fromMap(response);
  }

  Future<List<KontaktMutationResult>> _executeMutations(
    List<Map<String, Object>> operations,
  ) async {
    final response = await _systemChannel.invokeMapMethod<Object?, Object?>(
      'executeMutation',
      KontaktMutationRequest.batch(operations).payload,
    );
    if (response == null) {
      throw PlatformException(
        code: 'empty_helper_response',
        message: 'The privileged helper returned no response.',
      );
    }
    return KontaktMutationResult.listFromMap(response);
  }

  PrivilegedHelperStatus _helperStatus(String? value) => switch (value) {
    'enabled' => PrivilegedHelperStatus.enabled,
    'notRegistered' => PrivilegedHelperStatus.notRegistered,
    'approvalRequired' => PrivilegedHelperStatus.approvalRequired,
    'unsupported' => PrivilegedHelperStatus.unsupported,
    _ => PrivilegedHelperStatus.unavailable,
  };

  bool _isSafeComponent(String value) =>
      value.isNotEmpty &&
      value != '.' &&
      value != '..' &&
      !value.contains('/') &&
      !value.contains('\\') &&
      !value.contains('\n') &&
      !value.contains('\r');
}
