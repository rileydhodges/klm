import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:kontakt_library_manager/core/models/kontakt_library.dart';
import 'package:kontakt_library_manager/core/models/kontakt_mutation.dart';
import 'package:kontakt_library_manager/core/validation/classic_order.dart';
import 'package:kontakt_library_manager/features/mutations/library_candidate_scanner.dart';
import 'package:kontakt_library_manager/platform/kontakt_platform.dart';

import 'native_helper.dart';

class KlmTools {
  KlmTools({
    required this.readInventory,
    required this.helper,
    required this.backupDirectory,
    this.scanner = const LibraryCandidateScanner(),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  static const _planLifetime = Duration(minutes: 30);

  final Future<InventorySnapshot> Function() readInventory;
  final NativeHelper helper;
  final Directory backupDirectory;
  final LibraryCandidateScanner scanner;
  final DateTime Function() _now;
  final Map<String, _Plan> _plans = {};

  static const definitions = <Map<String, Object>>[
    {
      'name': 'list_libraries',
      'description':
          'List the Kontakt libraries registered on this Mac in their saved '
          'classic-browser order, with any problems found. Read-only.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'query': {
            'type': 'string',
            'description': 'Only libraries whose name contains this text.',
          },
          'include_details': {
            'type': 'boolean',
            'description': 'Include content paths, RegKeys and SNPIDs.',
          },
        },
        'additionalProperties': false,
      },
      'annotations': {'readOnlyHint': true, 'openWorldHint': false},
    },
    {
      'name': 'diagnose_libraries',
      'description':
          'Report libraries with problems, grouped by problem: missing '
          'folders, duplicate SNPIDs, missing registrations and so on. '
          'Read-only.',
      'inputSchema': {
        'type': 'object',
        'properties': <String, Object>{},
        'additionalProperties': false,
      },
      'annotations': {'readOnlyHint': true, 'openWorldHint': false},
    },
    {
      'name': 'scan_folder',
      'description':
          'Look inside a folder for Kontakt libraries and say which are not '
          'registered yet. Also lists registrations in that folder that '
          'match none of the libraries found, such as a folder without a '
          '.nicnt file. Read-only: it does not add anything.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'path': {'type': 'string', 'description': 'Absolute folder path.'},
        },
        'required': ['path'],
        'additionalProperties': false,
      },
      'annotations': {'readOnlyHint': true, 'openWorldHint': false},
    },
    {
      'name': 'preview_install',
      'description':
          'Show which libraries in a folder would be installed, meaning '
          'registered so Kontakt lists them, without changing anything. The '
          'folder must already be in its final place: nothing is downloaded, '
          'unpacked, copied or moved. Libraries that are already registered '
          'are left alone. Returns a plan_id. Show the user the result and '
          'get their explicit approval before calling apply_plan.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'path': {
            'type': 'string',
            'description':
                'Absolute path of a library folder, or of a folder that holds '
                'several.',
          },
          'libraries': {
            'type': 'array',
            'items': {'type': 'string'},
            'minItems': 1,
            'description':
                'Only install these, by name as given by scan_folder. '
                'Defaults to every unregistered library in the folder.',
          },
        },
        'required': ['path'],
        'additionalProperties': false,
      },
      'annotations': {'readOnlyHint': true, 'openWorldHint': false},
    },
    {
      'name': 'preview_relocate',
      'description':
          'Show how registered libraries would be pointed at the folders they '
          'are in now, for example after a folder was moved or renamed, '
          'without changing anything. No files are moved. The new folder must '
          'contain that same library. Returns a plan_id. Show the user the '
          'result and get their explicit approval before calling apply_plan.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'relocations': {
            'type': 'array',
            'minItems': 1,
            'items': {
              'type': 'object',
              'properties': {
                'library': {
                  'type': 'string',
                  'description': 'Library name or id from list_libraries.',
                },
                'path': {
                  'type': 'string',
                  'description':
                      'Absolute path of its folder now, or of a folder that '
                      'holds it.',
                },
              },
              'required': ['library', 'path'],
              'additionalProperties': false,
            },
          },
        },
        'required': ['relocations'],
        'additionalProperties': false,
      },
      'annotations': {'readOnlyHint': true, 'openWorldHint': false},
    },
    {
      'name': 'preview_reorder',
      'description':
          'Work out a new classic-browser order without changing anything. '
          'Moves the named libraries, in the sequence given, to one position; '
          'every other library keeps its relative order. Pass every library '
          'to set the full order, or none with base "alphabetical" to sort '
          'A-Z. Returns a plan_id. Show the user the result and get their '
          'explicit approval before calling apply_plan.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'libraries': {
            'type': 'array',
            'items': {'type': 'string'},
            'description':
                'Library names or ids from list_libraries, in the wanted '
                'sequence.',
          },
          'position': {
            'type': 'string',
            'enum': ['top', 'bottom', 'before', 'after'],
            'description': 'Where to put them. Defaults to top.',
          },
          'anchor': {
            'type': 'string',
            'description': 'The library to place them before or after.',
          },
          'base': {
            'type': 'string',
            'enum': ['saved', 'alphabetical'],
            'description':
                'Starting order for the other libraries. Defaults to saved.',
          },
        },
        'additionalProperties': false,
      },
      'annotations': {'readOnlyHint': true, 'openWorldHint': false},
    },
    {
      'name': 'preview_remove',
      'description':
          'Show which registrations would be deleted to uninstall libraries '
          'from Kontakt, without changing anything. Sample folders are never '
          'deleted. Returns a plan_id. Show the user the result, point out '
          'any library whose samples still exist, and get their explicit '
          'approval before calling apply_plan.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'libraries': {
            'type': 'array',
            'items': {'type': 'string'},
            'minItems': 1,
            'description': 'Library names or ids from list_libraries.',
          },
        },
        'required': ['libraries'],
        'additionalProperties': false,
      },
      'annotations': {'readOnlyHint': true, 'openWorldHint': false},
    },
    {
      'name': 'list_backups',
      'description':
          'List the backups saved before each reorder, relocation and '
          'removal, and before an install that updated leftover records, '
          'newest first. Read-only.',
      'inputSchema': {
        'type': 'object',
        'properties': <String, Object>{},
        'additionalProperties': false,
      },
      'annotations': {'readOnlyHint': true, 'openWorldHint': false},
    },
    {
      'name': 'preview_restore',
      'description':
          'Show the order or the removed libraries a backup would bring back, '
          'without changing anything. Returns a plan_id. Show the user the result and get '
          'their explicit approval before calling apply_plan.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'backup_id': {
            'type': 'string',
            'description': 'An id from list_backups.',
          },
        },
        'required': ['backup_id'],
        'additionalProperties': false,
      },
      'annotations': {'readOnlyHint': true, 'openWorldHint': false},
    },
    {
      'name': 'apply_plan',
      'description':
          'Carry out a previewed install, relocation, reorder, removal or '
          'restore. Only call this after the user has seen that preview and approved it. '
          'Backs up anything it replaces, and refuses while Kontakt is open '
          'or if something changed since the preview. Kontakt running as a '
          'plug-in cannot be detected, so ask the user to close their DAW '
          'too. Everything except reordering opens a macOS password prompt; '
          'tell the user to expect it.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'plan_id': {'type': 'string'},
        },
        'required': ['plan_id'],
        'additionalProperties': false,
      },
      'annotations': {
        'readOnlyHint': false,
        'destructiveHint': true,
        'idempotentHint': false,
        'openWorldHint': false,
      },
    },
  ];

  Future<Map<String, Object?>> call(
    String name,
    Map<String, dynamic> arguments,
  ) => switch (name) {
    'list_libraries' => _listLibraries(arguments),
    'diagnose_libraries' => _diagnose(),
    'scan_folder' => _scanFolder(arguments),
    'preview_install' => _previewInstall(arguments),
    'preview_relocate' => _previewRelocate(arguments),
    'preview_reorder' => _previewReorder(arguments),
    'preview_remove' => _previewRemove(arguments),
    'list_backups' => _listBackups(),
    'preview_restore' => _previewRestore(arguments),
    'apply_plan' => _applyPlan(arguments),
    _ => throw KlmToolException('Unknown tool: $name'),
  };

  Future<Map<String, Object?>> _listLibraries(
    Map<String, dynamic> arguments,
  ) async {
    final query = _string(arguments, 'query')?.toLowerCase();
    final details = arguments['include_details'] == true;
    final (:libraries, :status, :diagnostics) = await _load();
    return {
      'total': libraries.length,
      ..._sortNote(status),
      if (diagnostics.isNotEmpty) 'warnings': diagnostics,
      'libraries': [
        for (final (index, library) in libraries.indexed)
          if (query == null || library.name.toLowerCase().contains(query))
            {
              'position': index + 1,
              'name': library.name,
              'id': library.id,
              'has_saved_position': library.userListIndex != null,
              if (_problems(library).isNotEmpty) 'problems': _problems(library),
              if (details) ...{
                'path': library.contentPath,
                'reg_key': library.regKey,
                'snpid': library.snpid,
              },
            },
      ],
    };
  }

  Future<Map<String, Object?>> _diagnose() async {
    final (:libraries, :status, :diagnostics) = await _load();
    final groups = <String, List<Map<String, Object?>>>{};
    for (final library in libraries) {
      for (final problem in _problems(library)) {
        groups.putIfAbsent(problem, () => []).add({
          'name': library.name,
          'path': library.contentPath,
          'snpid': library.snpid,
        });
      }
    }
    return {
      'total': libraries.length,
      'with_problems': libraries.where((l) => _problems(l).isNotEmpty).length,
      ..._sortNote(status),
      if (diagnostics.isNotEmpty) 'warnings': diagnostics,
      'problems': [
        for (final MapEntry(:key, :value) in groups.entries)
          {
            'code': key,
            'meaning': _problemMeanings[key] ?? key,
            'count': value.length,
            'libraries': value,
          },
      ],
    };
  }

  Future<Map<String, Object?>> _scanFolder(
    Map<String, dynamic> arguments,
  ) async {
    final path = _path(arguments);
    final registered = (await readInventory()).libraries;
    var candidates = const <KontaktLibraryCandidate>[];
    KlmToolException? failure;
    try {
      candidates = await _candidates(path);
    } on KlmToolException catch (error) {
      failure = error;
    }
    final found = _match(candidates, registered);
    final unmatched = [
      for (final library in await _registeredInside(path, registered))
        if (!candidates.any((item) => item.matches(library))) library,
    ];
    if (failure != null && unmatched.isEmpty) throw failure;
    return {
      if (failure != null) 'scan_problem': failure.message,
      'found': found.length,
      'not_registered': found.where((item) => item.$2 == null).length,
      'libraries': [
        for (final (candidate, existing) in found)
          {
            'name': candidate.metadata.name,
            'path': candidate.contentPath,
            'snpid': candidate.metadata.snpid,
            'registered': existing != null,
            if (existing != null) ..._registeredElsewhere(candidate, existing),
          },
      ],
      if (unmatched.isNotEmpty)
        'other_registrations_here': [
          for (final library in unmatched)
            {
              'name': library.name,
              'path': library.contentPath,
              'folder_exists': library.contentPathExists,
              if (_problems(library).isNotEmpty) 'problems': _problems(library),
            },
        ],
    };
  }

  /// Libraries registered at [path] or below it.
  Future<List<KontaktLibrary>> _registeredInside(
    String? path,
    List<KontaktLibrary> registered,
  ) async {
    if (path == null || !await Directory(path).exists()) return const [];
    // Not trimmed, because a folder name can end with a space.
    String folder(String value) =>
        '${value.replaceFirst(RegExp(r'/+$'), '').toLowerCase()}/';
    final roots = {
      folder(path),
      folder(await Directory(path).resolveSymbolicLinks()),
    };
    return [
      for (final library in registered)
        if (library.contentPath case final location?
            when roots.any(folder(location).startsWith))
          library,
    ];
  }

  /// The libraries in a folder, each with the registration it already has.
  Future<List<(KontaktLibraryCandidate, KontaktLibrary?)>> _scan(
    String? path,
  ) async {
    final candidates = await _candidates(path);
    return _match(candidates, (await readInventory()).libraries);
  }

  List<(KontaktLibraryCandidate, KontaktLibrary?)> _match(
    List<KontaktLibraryCandidate> candidates,
    List<KontaktLibrary> registered,
  ) => [
    for (final candidate in candidates)
      (candidate, registered.where(candidate.matches).firstOrNull),
  ];

  Future<List<KontaktLibraryCandidate>> _candidates(String? path) async {
    if (path == null || !path.startsWith('/')) {
      throw const KlmToolException('Give the absolute path of a folder.');
    }
    if (!await Directory(path).exists()) {
      throw KlmToolException('The folder $path does not exist.');
    }
    try {
      return (await scanner.scanDirectories([path])).candidates;
    } on LibraryCandidateException catch (error) {
      throw KlmToolException(error.message);
    }
  }

  Map<String, Object?> _registeredElsewhere(
    KontaktLibraryCandidate candidate,
    KontaktLibrary existing,
  ) => {
    if (_key(existing.name) != _key(candidate.metadata.name))
      'registered_as': existing.name,
    if (existing.contentPath != candidate.contentPath)
      'registered_path': existing.contentPath,
  };

  Future<Map<String, Object?>> _previewInstall(
    Map<String, dynamic> arguments,
  ) async {
    final path = _path(arguments);
    final requested = arguments['libraries'];
    if (requested != null &&
        (requested is! List ||
            requested.isEmpty ||
            requested.any((value) => value is! String))) {
      throw const KlmToolException('"libraries" must be a list of names.');
    }
    final wanted = (requested as List?)?.cast<String>().map(_key).toSet();

    Future<
      ({
        List<KontaktLibraryCandidate> targets,
        List<(KontaktLibraryCandidate, KontaktLibrary)> registered,
        List<Map<String, Object>> requests,
        List<Map<String, dynamic>> records,
        String fingerprint,
      })
    >
    inspect() async {
      final found = await _scan(path);
      final names = {for (final (item, _) in found) _key(item.metadata.name)};
      final missing = wanted?.difference(names) ?? const <String>{};
      if (missing.isNotEmpty) {
        throw KlmToolException(
          'Not found in that folder: ${missing.join(', ')}. It contains: '
          '${found.map((item) => item.$1.metadata.name).join(', ')}.',
        );
      }
      final chosen = found.where(
        (item) => wanted?.contains(_key(item.$1.metadata.name)) ?? true,
      );
      final targets = [
        for (final (candidate, existing) in chosen)
          if (existing == null) candidate,
      ];
      final requests = [for (final item in targets) item.toUpsertRequest()];
      final records = targets.isEmpty
          ? const <Map<String, dynamic>>[]
          : await helper.records([
              for (final item in targets)
                {'name': item.metadata.name, 'regKey': item.metadata.regKey},
            ]);
      return (
        targets: targets,
        registered: [
          for (final (candidate, existing) in chosen)
            if (existing != null) (candidate, existing),
        ],
        requests: requests,
        records: records,
        fingerprint: jsonEncode([requests, records]),
      );
    }

    final (:targets, :registered, :requests, :records, :fingerprint) =
        await inspect();
    if (targets.isEmpty) {
      throw KlmToolException(
        'Nothing to install. Already registered: '
        '${registered.map((item) => '${item.$2.name} (${item.$2.contentPath ?? 'no folder recorded'})').join(', ')}. '
        'Use preview_relocate to point a registered library at another '
        'folder.',
      );
    }
    for (final item in targets) {
      if ([item.metadata.name, item.metadata.regKey].any(_isKontaktItself)) {
        throw KlmToolException(
          '"${item.metadata.name}" is Kontakt itself, not a library.',
        );
      }
    }
    final names = targets.map((item) => item.metadata.name).join(', ');
    final hasLeftovers = records.any(
      (item) => (item['files'] as List).isNotEmpty,
    );
    final planId = _store(
      _Plan(
        fingerprint: fingerprint,
        currentFingerprint: () async => (await inspect()).fingerprint,
        expires: _now().add(_planLifetime),
        apply: () async {
          final result = await _withBackup(
            'install',
            (path) => helper.install(
              libraries: requests,
              backupPath: path,
              reason: 'installation of $names',
            ),
          );
          final libraries = (await readInventory()).libraries;
          final unlisted = targets.where(
            (item) => !libraries.any(item.matches),
          );
          return {
            'applied': true,
            'installed': [for (final item in targets) item.metadata.name],
            if (unlisted.isNotEmpty)
              'not_listed':
                  '${unlisted.map((item) => item.metadata.name).join(', ')}: '
                  'registered, but missing from the inventory. Check '
                  'diagnose_libraries.',
            if (hasLeftovers) 'backup_id': result['backup_id'],
            'undo': hasLeftovers
                ? 'Call preview_remove with these names. After that, '
                      'preview_restore with this backup_id brings back the '
                      'leftover records.'
                : 'Call preview_remove with these names.',
            'next_step':
                'Open Kontakt to check the result. Use preview_reorder to '
                'choose where new libraries appear.',
          };
        },
      ),
    );
    return {
      'plan_id': planId,
      'nothing_changed_yet': true,
      'libraries_to_install': [
        for (final (index, item) in targets.indexed)
          {
            'name': item.metadata.name,
            'path': item.contentPath,
            'snpid': item.metadata.snpid,
            if ((records[index]['files'] as List).isNotEmpty)
              'leftover_records_to_update': [
                for (final file in records[index]['files'] as List)
                  file['path'],
              ],
          },
      ],
      if (registered.isNotEmpty)
        'already_registered': [
          for (final (candidate, existing) in registered)
            {
              'name': candidate.metadata.name,
              ..._registeredElsewhere(candidate, existing),
            },
        ],
      'note':
          'This registers the folders where they are now, so they should not '
          'be moved afterwards. It does not activate anything: a library that '
          'needs a serial number still has to be activated in Native Access. '
          'macOS will ask for a password.',
    };
  }

  Future<Map<String, Object?>> _previewRelocate(
    Map<String, dynamic> arguments,
  ) async {
    final requested = arguments['relocations'];
    if (requested is! List ||
        requested.isEmpty ||
        requested.any((item) => item is! Map<String, dynamic>)) {
      throw const KlmToolException(
        'Give at least one library with its new folder.',
      );
    }
    final wanted = [
      for (final item in requested.cast<Map<String, dynamic>>())
        (library: _string(item, 'library') ?? '', path: _path(item)),
    ];

    Future<
      ({
        List<(KontaktLibrary, KontaktLibraryCandidate)> targets,
        List<Map<String, Object>> requests,
        List<Map<String, dynamic>> records,
        String fingerprint,
      })
    >
    inspect() async {
      final libraries = (await readInventory()).libraries;
      final scanned = <String?, List<KontaktLibraryCandidate>>{};
      final targets = <(KontaktLibrary, KontaktLibraryCandidate)>[];
      for (final (library: name, :path) in wanted) {
        final library = _find(libraries, name);
        final found = scanned[path] ??= await _candidates(path);
        targets.add((library, _folderOf(library, found, path)));
      }
      final requests = [
        for (final (library, candidate) in targets)
          KontaktMutationRequest.relocate(
            library,
            candidate.contentPath,
          ).payload,
      ];
      final records = await helper.records(requests);
      return (
        targets: targets,
        requests: requests,
        records: records,
        fingerprint: jsonEncode([requests, records]),
      );
    }

    final (:targets, :requests, :records, :fingerprint) = await inspect();
    if ({for (final (library, _) in targets) library}.length !=
        targets.length) {
      throw const KlmToolException('A library is listed more than once.');
    }
    for (final (library, candidate) in targets) {
      if (library.contentPath == candidate.contentPath) {
        throw KlmToolException(
          '"${library.name}" is already registered at '
          '${candidate.contentPath}.',
        );
      }
    }
    final names = _names(targets.map((item) => item.$1));
    final planId = _store(
      _Plan(
        fingerprint: fingerprint,
        currentFingerprint: () async => (await inspect()).fingerprint,
        expires: _now().add(_planLifetime),
        apply: () async {
          final result = await _withBackup(
            'relocation',
            (path) => helper.relocate(
              libraries: requests,
              backupPath: path,
              reason: 'relocation of $names',
            ),
          );
          final paths = {
            for (final library in (await readInventory()).libraries)
              _key(library.name): library.contentPath,
          };
          final unchanged = [
            for (final (library, candidate) in targets)
              if (paths[_key(library.name)] != candidate.contentPath) library,
          ];
          return {
            ...result,
            'relocated': [for (final (library, _) in targets) library.name],
            if (unchanged.isNotEmpty)
              'still_elsewhere':
                  '${_names(unchanged)}: another record still gives a '
                  'different folder. Check list_libraries.',
            'undo':
                'Call preview_remove with these names. After that, '
                'preview_restore with this backup_id brings back the previous '
                'registrations.',
          };
        },
      ),
    );
    return {
      'plan_id': planId,
      'nothing_changed_yet': true,
      'libraries_to_relocate': [
        for (final (index, (library, candidate)) in targets.indexed)
          {
            'name': library.name,
            if (_key(candidate.metadata.name) != _key(library.name))
              'name_in_folder': candidate.metadata.name,
            'from': library.contentPath,
            'from_still_exists': library.contentPathExists,
            'to': candidate.contentPath,
            'records_to_update': [
              for (final file in records[index]['files'] as List)
                if (!(file['path'] as String).endsWith('.xml')) file['path'],
            ],
          },
      ],
      'note':
          'Only the registered folder changes; no files are moved. The '
          'records are backed up first. macOS will ask for a password.',
    };
  }

  /// The scanned folder that holds [library]. RegKey decides if several match.
  KontaktLibraryCandidate _folderOf(
    KontaktLibrary library,
    List<KontaktLibraryCandidate> found,
    String? path,
  ) {
    final matches = found.where((item) => item.matches(library)).toList();
    final exact = matches.where(
      (item) =>
          _key(item.metadata.regKey) == _key(library.regKey ?? library.name),
    );
    if (exact.length == 1) return exact.single;
    if (matches.length == 1) return matches.single;
    throw KlmToolException(
      matches.isEmpty
          ? '"${library.name}" is not in $path.'
          : 'More than one library in $path matches "${library.name}".',
    );
  }

  Future<Map<String, Object?>> _previewReorder(
    Map<String, dynamic> arguments,
  ) async {
    final requested = arguments['libraries'] ?? const <String>[];
    if (requested is! List || requested.any((value) => value is! String)) {
      throw const KlmToolException('"libraries" must be a list of names.');
    }
    final position = _string(arguments, 'position') ?? 'top';
    if (!const {'top', 'bottom', 'before', 'after'}.contains(position)) {
      throw KlmToolException('Unknown position: $position');
    }
    final base = _string(arguments, 'base') ?? 'saved';
    if (!const {'saved', 'alphabetical'}.contains(base)) {
      throw KlmToolException('Unknown base: $base');
    }
    if (requested.isEmpty && base == 'saved') {
      throw const KlmToolException('Name at least one library to move.');
    }

    final (:libraries, :status, diagnostics: _) = await _load();
    final moved = [
      for (final value in requested.cast<String>()) _find(libraries, value),
    ];
    if (moved.toSet().length != moved.length) {
      throw const KlmToolException('A library is listed more than once.');
    }
    final next = List.of(libraries);
    if (base == 'alphabetical') {
      next.sort((a, b) => _key(a.name).compareTo(_key(b.name)));
    }
    next.removeWhere(moved.contains);

    var insertAt = position == 'bottom' ? next.length : 0;
    if (position == 'before' || position == 'after') {
      final anchorName = _string(arguments, 'anchor');
      if (anchorName == null) {
        throw KlmToolException('"$position" needs an anchor library.');
      }
      final index = next.indexOf(_find(libraries, anchorName));
      if (index < 0) {
        throw const KlmToolException(
          'The anchor cannot be one of the libraries being moved.',
        );
      }
      insertAt = position == 'before' ? index : index + 1;
    }
    next.insertAll(insertAt, moved);

    final List<Map<String, Object>> entries;
    try {
      entries = classicOrderEntries(next);
    } catch (error) {
      throw KlmToolException('This order cannot be saved. $error');
    }
    return _remember(
      _Plan(
        fingerprint: _fingerprint(libraries, status),
        currentFingerprint: _orderFingerprint,
        expires: _now().add(_planLifetime),
        apply: () => _withBackup(
          'order',
          (path) => helper.save(
            entries: entries,
            backupPath: path,
            reason: 'reorder of ${entries.length} libraries',
          ),
        ),
      ),
      before: libraries,
      after: next,
      status: status,
      hidesOrder: const [],
    );
  }

  Future<Map<String, Object?>> _previewRemove(
    Map<String, dynamic> arguments,
  ) async {
    final requested = arguments['libraries'];
    if (requested is! List ||
        requested.isEmpty ||
        requested.any((value) => value is! String)) {
      throw const KlmToolException('Name at least one library to remove.');
    }
    final libraries = classicOrder((await readInventory()).libraries);
    final targets = {
      for (final value in requested.cast<String>()) _find(libraries, value),
    }.toList();
    for (final library in targets) {
      if ([library.name, library.regKey ?? ''].any(_isKontaktItself)) {
        throw KlmToolException(
          '"${library.name}" is Kontakt itself, not a library.',
        );
      }
    }
    final requests = [
      for (final library in targets)
        <String, Object>{
          'name': library.name,
          'regKey': library.regKey ?? library.name,
        },
    ];
    Future<(List<Map<String, dynamic>>, String)> inspect() async {
      final records = await helper.records(requests);
      return (records, jsonEncode(records));
    }

    final (records, fingerprint) = await inspect();
    final planId = _store(
      _Plan(
        fingerprint: fingerprint,
        currentFingerprint: () async => (await inspect()).$2,
        expires: _now().add(_planLifetime),
        apply: () async {
          final result = await _withBackup(
            'removal',
            (path) => helper.remove(
              libraries: requests,
              backupPath: path,
              reason: 'removal of ${_names(targets)}',
            ),
          );
          // Ids can be shared by duplicates, so compare names instead.
          final remaining = {
            for (final library in (await readInventory()).libraries)
              _key(library.name),
          };
          final listed = targets.where(
            (item) => remaining.contains(_key(item.name)),
          );
          return {
            ...result,
            if (listed.isNotEmpty)
              'still_listed':
                  '${_names(listed)}: another record still mentions this '
                  'library. Check list_libraries.',
          };
        },
      ),
    );
    return {
      'plan_id': planId,
      'nothing_changed_yet': true,
      'libraries': [
        for (final (index, library) in targets.indexed)
          {
            'name': library.name,
            'samples_path': library.contentPath,
            'samples_still_exist': library.contentPathExists,
            'records_to_delete': [
              for (final file in records[index]['files'] as List) file['path'],
              if (records[index]['hasUserPreferences'] == true)
                'your own Kontakt preferences for this library',
            ],
          },
      ],
      'note':
          'Only registrations are deleted, never samples. They are backed up '
          'first. macOS will ask for a password.',
    };
  }

  String _names(Iterable<KontaktLibrary> libraries) =>
      libraries.map((library) => library.name).join(', ');

  bool _isKontaktItself(String value) => RegExp(
    r'^kontakt( \d+)?( player)?( application)?$',
  ).hasMatch(_key(value));

  Future<Map<String, Object?>> _listBackups() async {
    final backups = <Map<String, Object?>>[];
    for (final file in await _backupFiles()) {
      try {
        final backup = _readBackup(file);
        backups.add({
          'backup_id': _backupId(file),
          'created_at': backup['createdAt'],
          'saved_before': backup['reason'],
        });
      } on KlmToolException {
        backups.add({'backup_id': _backupId(file), 'unreadable': true});
      }
    }
    return {'folder': backupDirectory.path, 'backups': backups};
  }

  Future<Map<String, Object?>> _previewRestore(
    Map<String, dynamic> arguments,
  ) async {
    final id = _string(arguments, 'backup_id');
    final file = (await _backupFiles())
        .where((file) => _backupId(file) == id)
        .firstOrNull;
    if (file == null) throw KlmToolException('There is no backup named $id.');
    final backup = _readBackup(file);
    if (backup['libraries'] case final List<dynamic> removed) {
      return _previewRestoreLibraries(file, removed);
    }
    final values = backup['values'] as Map<String, dynamic>;
    final saved = {
      for (final MapEntry(:key, :value) in values.entries)
        _key(key): (value as Map)['UserListIndex'] as num?,
    };

    final (:libraries, :status, diagnostics: _) = await _load();
    final next = classicOrder([
      for (final library in libraries)
        _withIndex(
          library,
          saved.containsKey(_key(library.regKey ?? library.name))
              ? saved[_key(library.regKey ?? library.name)]?.toInt()
              : library.userListIndex,
        ),
    ]);
    return _remember(
      _Plan(
        fingerprint: _fingerprint(libraries, status),
        currentFingerprint: _orderFingerprint,
        expires: _now().add(_planLifetime),
        apply: () => _withBackup(
          'order',
          (path) => helper.restore(
            sourcePath: file.path,
            backupPath: path,
            reason: 'restoring ${_backupId(file)}',
          ),
        ),
      ),
      before: libraries,
      after: next,
      status: status,
      hidesOrder: [
        for (final MapEntry(:key, :value) in values.entries)
          if ((value as Map)['browserLibsAZSort'] case true || 1) key,
      ],
    );
  }

  Future<Map<String, Object?>> _previewRestoreLibraries(
    File file,
    List<dynamic> removed,
  ) async {
    final requests = [
      for (final library in removed.cast<Map<String, dynamic>>())
        <String, Object>{
          'name': library['name'] as String,
          'regKey': library['regKey'] as String,
        },
    ];
    final records = await helper.records(requests);
    final present = [
      for (final record in records)
        if ((record['files'] as List).isNotEmpty) record['name'],
    ];
    if (present.isNotEmpty) {
      throw KlmToolException(
        'These libraries are registered again, so the backup cannot be '
        'restored over them: ${present.join(', ')}.',
      );
    }
    final planId = _store(
      _Plan(
        fingerprint: jsonEncode(records),
        currentFingerprint: () async =>
            jsonEncode(await helper.records(requests)),
        expires: _now().add(_planLifetime),
        apply: () async {
          await helper.restoreLibraries(sourcePath: file.path);
          return {'applied': true, 'next_step': 'Open Kontakt to check.'};
        },
      ),
    );
    return {
      'plan_id': planId,
      'nothing_changed_yet': true,
      'libraries_to_register_again': [
        for (final request in requests) request['name'],
      ],
      'note':
          'This brings back registrations, not samples. macOS will ask for a '
          'password.',
    };
  }

  Future<Map<String, Object?>> _applyPlan(
    Map<String, dynamic> arguments,
  ) async {
    final id = _string(arguments, 'plan_id');
    final plan = _plans[id];
    if (plan == null || plan.expires.isBefore(_now())) {
      _plans.remove(id);
      throw const KlmToolException(
        'That preview has expired or does not exist. Make a new preview.',
      );
    }
    if ((await helper.status()).kontaktRunning) {
      throw const KlmToolException(
        'Kontakt is open. Close Kontakt and any DAW using it, then apply '
        'the same plan again. Nothing was changed.',
      );
    }
    if (await plan.currentFingerprint() != plan.fingerprint) {
      _plans.remove(id);
      throw const KlmToolException(
        'Something changed since the preview. Nothing was changed by this '
        'request. Make a new preview.',
      );
    }
    _plans.remove(id);
    return plan.apply();
  }

  Future<Map<String, Object?>> _withBackup(
    String kind,
    Future<void> Function(String path) change,
  ) async {
    await backupDirectory.create(recursive: true);
    final id = _newBackupId(kind);
    await change('${backupDirectory.path}/$id.json');
    return {
      'applied': true,
      'backup_id': id,
      'undo': 'Call preview_restore with this backup_id.',
      'next_step': 'Open Kontakt to check the result.',
    };
  }

  String _store(_Plan plan) {
    _plans.removeWhere((_, plan) => plan.expires.isBefore(_now()));
    final id = _randomId();
    _plans[id] = plan;
    return id;
  }

  Future<String> _orderFingerprint() async {
    final (:libraries, :status, diagnostics: _) = await _load();
    return _fingerprint(libraries, status);
  }

  Map<String, Object?> _remember(
    _Plan plan, {
    required List<KontaktLibrary> before,
    required List<KontaktLibrary> after,
    required OrderStatus status,
    required List<String> hidesOrder,
  }) {
    final oldPositions = {
      for (final (index, library) in before.indexed) library.id: index + 1,
    };
    return {
      'plan_id': _store(plan),
      'nothing_changed_yet': true,
      'libraries_changing_position': [
        for (final (index, library) in after.indexed)
          if (oldPositions[library.id] != index + 1) library.id,
      ].length,
      'new_order': [
        for (final (index, library) in after.indexed)
          '${index + 1}. ${library.name}'
              '${oldPositions[library.id] == index + 1 ? '' : ' (was ${oldPositions[library.id]})'}',
      ],
      if (status.kontaktRunning)
        'kontakt_open': 'Kontakt must be closed before this can be applied.',
      if (hidesOrder.isNotEmpty)
        'alphabetical_sort':
            'This also turns A-Z sorting back on in ${hidesOrder.join(', ')}, '
            'which hides the custom order there.'
      else if (status.alphabeticalSort.isNotEmpty)
        'alphabetical_sort':
            'A-Z sorting is on in ${status.alphabeticalSort.join(', ')}, so '
            'Kontakt shows an alphabetical list there now. Applying this '
            'turns that off so the new order is visible.',
    };
  }

  Future<
    ({
      List<KontaktLibrary> libraries,
      OrderStatus status,
      List<String> diagnostics,
    })
  >
  _load() async {
    final (snapshot, status) = await (readInventory(), helper.status()).wait;
    return (
      libraries: classicOrder(snapshot.libraries),
      status: status,
      diagnostics: [
        for (final diagnostic in snapshot.diagnostics)
          diagnostic.detail ?? diagnostic.code,
      ],
    );
  }

  KontaktLibrary _find(List<KontaktLibrary> libraries, String value) {
    final key = _key(value);
    for (final test in <bool Function(KontaktLibrary)>[
      (library) => _key(library.name) == key,
      (library) => library.id == key,
      (library) => _key(library.regKey ?? '') == key,
    ]) {
      final matches = libraries.where(test).toList();
      if (matches.length == 1) return matches.single;
      if (matches.length > 1) {
        throw KlmToolException(
          'More than one library matches "$value": '
          '${matches.map((library) => library.id).join(', ')}.',
        );
      }
    }
    final similar = libraries
        .where((library) => _key(library.name).contains(key))
        .take(5)
        .map((library) => library.name);
    throw KlmToolException(
      'No library is named "$value".'
      '${similar.isEmpty ? '' : ' Did you mean: ${similar.join(', ')}?'}',
    );
  }

  Map<String, Object> _sortNote(OrderStatus status) => {
    if (status.alphabeticalSort.isNotEmpty)
      'alphabetical_sort':
          'A-Z sorting is on in ${status.alphabeticalSort.join(', ')}, so '
          'Kontakt ignores the saved order there.',
  };

  List<String> _problems(KontaktLibrary library) => [
    for (final issue in library.issues)
      if (issue.severity != IssueSeverity.information) issue.code,
  ];

  String _fingerprint(List<KontaktLibrary> libraries, OrderStatus status) =>
      jsonEncode([
        for (final library in libraries)
          [library.regKey, library.name, library.snpid, library.userListIndex],
        status.alphabeticalSort,
      ]);

  KontaktLibrary _withIndex(KontaktLibrary library, int? index) =>
      KontaktLibrary(
        id: library.id,
        name: library.name,
        regKey: library.regKey,
        userListIndex: index,
      );

  Future<List<File>> _backupFiles() async {
    if (!await backupDirectory.exists()) return const [];
    final files = [
      await for (final entity in backupDirectory.list(followLinks: false))
        if (entity is File && entity.path.endsWith('.json')) entity,
    ];
    return files..sort((a, b) => b.path.compareTo(a.path));
  }

  Map<String, dynamic> _readBackup(File file) {
    try {
      final backup = jsonDecode(file.readAsStringSync());
      if (backup is Map<String, dynamic> &&
          (backup['values'] is Map<String, dynamic> ||
              backup['libraries'] is List)) {
        return backup;
      }
    } on FormatException {
      // Reported below.
    } on FileSystemException {
      // Reported below.
    }
    throw KlmToolException('The backup ${_backupId(file)} is unreadable.');
  }

  String _backupId(File file) {
    final name = file.path.split('/').last;
    return name.substring(0, name.length - '.json'.length);
  }

  String _newBackupId(String kind) {
    // Sorts chronologically and stays unique within the same second.
    final stamp = _now().toUtc().toIso8601String().replaceAll(
      RegExp(r'[:.]'),
      '-',
    );
    return '$stamp-$kind-${_randomId().substring(0, 4)}';
  }

  String _randomId() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 8; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  String _key(String value) => value.trim().toLowerCase();

  /// Not trimmed: a folder name can end with a space.
  String? _path(Map<String, dynamic> arguments) =>
      _string(arguments, 'path') == null ? null : arguments['path'] as String;

  String? _string(Map<String, dynamic> arguments, String key) {
    final value = arguments[key];
    if (value == null) return null;
    if (value is! String) throw KlmToolException('"$key" must be text.');
    return value.trim().isEmpty ? null : value.trim();
  }
}

class _Plan {
  const _Plan({
    required this.fingerprint,
    required this.currentFingerprint,
    required this.expires,
    required this.apply,
  });

  /// What the preview was based on; compared again right before applying.
  final String fingerprint;
  final Future<String> Function() currentFingerprint;
  final DateTime expires;
  final Future<Map<String, Object?>> Function() apply;
}

const _problemMeanings = {
  'missing_product_hints':
      'No Service Center XML, and not listed in NativeAccess.xml.',
  'missing_legacy_registration': 'No classic Kontakt registration.',
  'hidden_in_kontakt': 'Registered, but set to be hidden in Kontakt.',
  'missing_content_path': 'No content folder is recorded.',
  'content_offline':
      'The content folder does not exist, or its drive is disconnected.',
  'content_permission_denied':
      'macOS did not allow this program to check the content folder.',
  'content_unavailable': 'The content folder could not be checked just now.',
  'duplicate_snpid': 'Another library uses the same SNPID.',
  'duplicate_path': 'Another library is registered to the same folder.',
};
