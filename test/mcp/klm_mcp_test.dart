import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kontakt_library_manager/core/models/kontakt_library.dart';
import 'package:kontakt_library_manager/platform/kontakt_platform.dart';
import 'package:kontakt_library_manager/platform/macos/macos_inventory_reader.dart';

import '../../mcp/src/native_helper.dart';
import '../../mcp/src/server.dart';
import '../../mcp/src/tools.dart';

/// Runs the server against the real native helper, using throwaway preference
/// domains so the machine's Kontakt settings are never touched.
void main() {
  if (!Platform.isMacOS) return;

  late Directory build;
  late Directory backups;
  late Directory records;
  late String prefix;
  late List<KontaktLibrary> libraries;
  late DateTime now;
  late McpServer server;
  late Future<InventorySnapshot> Function()? inventory;

  setUpAll(() async {
    build = await Directory.systemTemp.createTemp('klm-mcp-build-');
    final result = await Process.run('/usr/bin/xcrun', [
      'swiftc',
      'macos/Runner/Native/AdministratorHelper.swift',
      'macos/Runner/Native/ClassicOrderStore.swift',
      'macos/KontaktLibraryHelper/KontaktHelperService.swift',
      'mcp/native/main.swift',
      '-o',
      '${build.path}/klm-helper',
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
  });
  tearDownAll(() => build.delete(recursive: true));

  Future<ProcessResult> defaults(List<String> arguments) =>
      Process.run('/usr/bin/defaults', arguments);

  Future<String?> read(String domain, String key) async {
    final result = await defaults(['read', '$prefix$domain', key]);
    return result.exitCode == 0 ? '${result.stdout}'.trim() : null;
  }

  setUp(() async {
    backups = await Directory.systemTemp.createTemp('klm-mcp-backups-');
    prefix = 'com.klm-test.${backups.path.split('-').last}.';
    // The helper rejects symbolic links, and /var is one.
    records = Directory(
      await (await Directory.systemTemp.createTemp(
        'klm-mcp-records-',
      )).resolveSymbolicLinks(),
    );
    now = DateTime(2026);
    inventory = null;
    libraries = [
      const KontaktLibrary(id: 'cello', name: 'Cello', regKey: 'Cello'),
      const KontaktLibrary(
        id: 'alto-sax',
        name: 'Alto Sax',
        regKey: 'Alto Sax',
        snpid: 'A01',
      ),
      const KontaktLibrary(
        id: 'bass',
        name: 'Bass',
        regKey: 'Bass',
        issues: [
          LibraryIssue(
            code: 'content_offline',
            message: 'x',
            severity: IssueSeverity.error,
          ),
        ],
      ),
    ];
    server = McpServer(
      KlmTools(
        readInventory: () async =>
            await inventory?.call() ??
            InventorySnapshot(
              // Pick up what the helper wrote, as the real reader does.
              libraries: [
                for (final library in libraries)
                  library.copyWith(
                    userListIndex: int.tryParse(
                      await read(library.regKey!, 'UserListIndex') ?? '',
                    ),
                  ),
              ],
              diagnostics: const [],
              scannedAt: now,
            ),
        helper: NativeHelper(
          '${build.path}/klm-helper',
          arguments: ['--domain-prefix', prefix, '--test-root', records.path],
        ),
        backupDirectory: backups,
        now: () => now,
      ),
    );
  });
  tearDown(() async {
    for (final domain in [
      'Cello',
      'Alto Sax',
      'Bass',
      'Kontakt',
      'Kontakt 7',
      'Kontakt 8',
    ]) {
      await defaults(['delete', '$prefix$domain']);
      final file = File(
        '${Platform.environment['HOME']}/Library/Preferences/$prefix$domain.plist',
      );
      if (await file.exists()) await file.delete();
    }
    await backups.delete(recursive: true);
    await records.delete(recursive: true);
  });

  Future<Map<String, dynamic>> request(
    String method, [
    Map<String, Object?> params = const {},
  ]) async =>
      jsonDecode(
            jsonEncode(
              await server.handle(
                jsonEncode({
                  'jsonrpc': '2.0',
                  'id': 1,
                  'method': method,
                  'params': params,
                }),
              ),
            ),
          )
          as Map<String, dynamic>;

  Future<(bool, String)> raw(
    String tool, [
    Map<String, Object?> arguments = const {},
  ]) async {
    final response = await request('tools/call', {
      'name': tool,
      'arguments': arguments,
    });
    final result = response['result'] as Map<String, dynamic>;
    return (
      result['isError'] as bool,
      (result['content'] as List).single['text'] as String,
    );
  }

  Future<Map<String, dynamic>> ok(
    String tool, [
    Map<String, Object?> arguments = const {},
  ]) async {
    final (isError, text) = await raw(tool, arguments);
    expect(isError, isFalse, reason: text);
    return jsonDecode(text) as Map<String, dynamic>;
  }

  Future<List<String>> names() async => [
    for (final library in (await ok('list_libraries'))['libraries'] as List)
      library['name'] as String,
  ];

  test('speaks the MCP handshake', () async {
    final initialized = await request('initialize', {
      'protocolVersion': '2025-03-26',
    });
    expect(initialized['result']['protocolVersion'], '2025-03-26');
    expect((await request('tools/list'))['result']['tools'], hasLength(10));
    expect((await request('nope'))['error']['code'], -32601);
    expect((await server.handle('{bad'))?['error'], isNotNull);
    expect(
      await server.handle(
        '{"jsonrpc":"2.0","method":"notifications/initialized"}',
      ),
      isNull,
    );
  });

  test('lists and diagnoses libraries', () async {
    expect(await names(), ['Alto Sax', 'Bass', 'Cello']);
    final report = await ok('diagnose_libraries');
    expect(report['with_problems'], 1);
    expect(report['problems'][0]['code'], 'content_offline');
  });

  test('previews without writing, applies, and restores exactly', () async {
    await defaults([
      'write',
      '${prefix}Kontakt 8',
      'browserLibsAZSort',
      '-bool',
      'true',
    ]);
    await defaults(['write', '${prefix}Bass', 'Volume', '-int', '5']);

    final plan = await ok('preview_reorder', {
      'libraries': ['Cello', 'bass'],
    });
    expect(plan['new_order'], [
      '1. Cello (was 3)',
      '2. Bass',
      '3. Alto Sax (was 1)',
    ]);
    expect(plan['alphabetical_sort'], contains('Kontakt 8'));
    expect(await read('Cello', 'UserListIndex'), isNull);

    final applied = await ok('apply_plan', {'plan_id': plan['plan_id']});
    expect(await names(), ['Cello', 'Bass', 'Alto Sax']);
    expect(await read('Alto Sax', 'SNPID'), 'A01');
    expect(await read('Kontakt 8', 'browserLibsAZSort'), '0');

    final (reused, _) = await raw('apply_plan', {'plan_id': plan['plan_id']});
    expect(reused, isTrue);

    final backup = (await ok('list_backups'))['backups'][0];
    expect(backup['backup_id'], applied['backup_id']);
    final restore = await ok('preview_restore', {
      'backup_id': applied['backup_id'],
    });
    expect(restore['new_order'].first, '1. Alto Sax (was 3)');
    expect(restore['alphabetical_sort'], contains('back on in Kontakt 8'));
    await ok('apply_plan', {'plan_id': restore['plan_id']});

    for (final key in ['UserListIndex', 'Name', 'RegKey', 'SNPID']) {
      expect(await read('Alto Sax', key), isNull);
    }
    expect(await read('Bass', 'Volume'), '5');
    expect(await read('Kontakt 8', 'browserLibsAZSort'), '1');
    expect(await read('Kontakt 7', 'browserLibsAZSort'), isNull);
    expect((await ok('list_backups'))['backups'], hasLength(2));
  });

  test('removes registrations and restores them exactly', () async {
    Future<File> record(String path, String text) async {
      final file = File('${records.path}/$path');
      await file.parent.create(recursive: true);
      return file.writeAsString(text);
    }

    final files = {
      await record('service/Bass.xml', '<ProductHints></ProductHints>'),
      await record(
        'preferences/com.native-instruments.Bass.plist',
        '<?xml version="1.0"?><plist version="1.0"><dict>'
            '<key>SNPID</key><string>B01</string></dict></plist>',
      ),
      await record('installed/Bass.json', '{"ContentDir":"/gone"}'),
    };
    final contents = [for (final file in files) await file.readAsBytes()];
    final other = await record('installed/Cello.json', '{}');
    await defaults(['write', '${prefix}Bass', 'Volume', '-int', '5']);

    final plan = await ok('preview_remove', {
      'libraries': ['Bass'],
    });
    expect(plan['libraries'][0]['samples_still_exist'], isFalse);
    expect(plan['libraries'][0]['records_to_delete'], hasLength(4));
    expect(files.every((file) => file.existsSync()), isTrue);

    final applied = await ok('apply_plan', {'plan_id': plan['plan_id']});
    expect(files.any((file) => file.existsSync()), isFalse);
    expect(other.existsSync(), isTrue);
    expect(await read('Bass', 'Volume'), isNull);

    final backup = {'backup_id': applied['backup_id']};
    final restore = await ok('preview_restore', backup);
    expect(restore['libraries_to_register_again'], ['Bass']);
    await ok('apply_plan', {'plan_id': restore['plan_id']});
    expect([for (final file in files) await file.readAsBytes()], contents);
    expect(await read('Bass', 'Volume'), '5');

    // Never overwrite a library that is registered again.
    expect((await raw('preview_restore', backup)).$1, isTrue);
  });

  test('does not confuse a removed duplicate with the one kept', () async {
    libraries.add(
      const KontaktLibrary(id: 'bass', name: 'Bass Folder', regKey: 'Folder'),
    );
    final file = File('${records.path}/installed/Bass Folder.json');
    await file.parent.create(recursive: true);
    await file.writeAsString('{}');

    final plan = await ok('preview_remove', {
      'libraries': ['Bass Folder'],
    });
    libraries.removeLast();
    final applied = await ok('apply_plan', {'plan_id': plan['plan_id']});

    expect(file.existsSync(), isFalse);
    expect(applied.containsKey('still_listed'), isFalse);
  });

  test('refuses unsafe removals', () async {
    libraries.add(
      const KontaktLibrary(
        id: 'kontakt-application',
        name: 'Kontakt',
        regKey: 'Kontakt Application',
      ),
    );
    final (refused, message) = await raw('preview_remove', {
      'libraries': ['Kontakt'],
    });
    expect(refused, isTrue);
    expect(message, contains('Kontakt itself'));

    final file = File('${records.path}/installed/Bass.json');
    await file.parent.create(recursive: true);
    await file.writeAsString('damaged');
    final damaged = await ok('preview_remove', {
      'libraries': ['Bass'],
    });
    final (failed, reason) = await raw('apply_plan', {
      'plan_id': damaged['plan_id'],
    });
    expect(failed, isTrue);
    expect(reason, contains('damaged'));
    expect(file.existsSync(), isTrue);

    final stale = await ok('preview_remove', {
      'libraries': ['Bass'],
    });
    await file.writeAsString('{"ContentDir":"/new"}');
    expect((await raw('apply_plan', {'plan_id': stale['plan_id']})).$1, isTrue);
    expect(file.existsSync(), isTrue);
  });

  test('places libraries around an anchor and sorts alphabetically', () async {
    final after = await ok('preview_reorder', {
      'libraries': ['Alto Sax'],
      'position': 'after',
      'anchor': 'Bass',
    });
    expect(after['new_order'], [
      '1. Bass (was 2)',
      '2. Alto Sax (was 1)',
      '3. Cello',
    ]);
    final sorted = await ok('preview_reorder', {'base': 'alphabetical'});
    expect(sorted['libraries_changing_position'], 0);
  });

  test('refuses stale, expired and invalid requests', () async {
    Future<String> preview() async =>
        (await ok('preview_reorder', {
              'libraries': ['Cello'],
            }))['plan_id']
            as String;

    final stale = await preview();
    await defaults(['write', '${prefix}Bass', 'UserListIndex', '-int', '1']);
    final (refused, message) = await raw('apply_plan', {'plan_id': stale});
    expect(refused, isTrue);
    expect(message, contains('changed since the preview'));

    final expired = await preview();
    now = now.add(const Duration(minutes: 31));
    expect((await raw('apply_plan', {'plan_id': expired})).$1, isTrue);

    for (final arguments in <Map<String, Object?>>[
      {},
      {
        'libraries': ['Piano'],
      },
      {
        'libraries': ['Bass', 'bass'],
      },
      {
        'libraries': ['Bass'],
        'position': 'before',
        'anchor': 'Bass',
      },
    ]) {
      expect((await raw('preview_reorder', arguments)).$1, isTrue);
    }
    expect(
      (await raw('preview_restore', {'backup_id': '../../etc/passwd'})).$1,
      isTrue,
    );
    expect(await read('Cello', 'UserListIndex'), isNull);
  });

  group('installing', () {
    late Directory content;

    Future<void> addFolder(String name, String snpid) async {
      final folder = await Directory('${content.path}/$name').create();
      await Directory('${folder.path}/Samples').create();
      await File('${folder.path}/$name.nicnt').writeAsString(
        '<ProductHints><Product><Name>$name</Name><RegKey>$name</RegKey>'
        '<SNPID>$snpid</SNPID><Type>Content</Type>'
        '<PoweredBy>Kontakt</PoweredBy></Product></ProductHints>',
      );
    }

    File record(String path) => File('${records.path}/$path');

    setUp(() async {
      content = await Directory('${records.path}/content').create();
      await addFolder('Violin', 'V01');
      await addFolder('Viola', 'V02');
      // Read back what the helper really wrote.
      inventory = MacOSInventoryReader(
        serviceCenterPath: '${records.path}/service',
        preferencesPath: '${records.path}/preferences',
        userPreferencesPath: '${records.path}/user',
        installedProductsPath: '${records.path}/installed',
        volumesPath: '${records.path}/volumes',
      ).scanLibraries;
    });

    test('registers only the approved libraries and can be undone', () async {
      final plan = await ok('preview_install', {
        'path': content.path,
        'libraries': ['violin'],
      });
      expect(plan['libraries_to_install'], [
        {'name': 'Violin', 'path': '${content.path}/Violin', 'snpid': 'V01'},
      ]);
      expect(record('installed/Violin.json').existsSync(), isFalse);

      final applied = await ok('apply_plan', {'plan_id': plan['plan_id']});
      expect(applied['installed'], ['Violin']);
      expect(applied.containsKey('not_listed'), isFalse);
      expect(applied.containsKey('backup_id'), isFalse);
      expect((await ok('list_backups'))['backups'], isEmpty);
      expect(await names(), ['Violin']);
      expect((await ok('diagnose_libraries'))['with_problems'], 0);
      for (final path in [
        'service/Violin.xml',
        'preferences/com.native-instruments.Violin.plist',
        'installed/Violin.json',
      ]) {
        expect(record(path).existsSync(), isTrue, reason: path);
      }

      // The rest of the folder can follow; the registered one is left alone.
      final rest = await ok('preview_install', {'path': content.path});
      expect(rest['libraries_to_install'].single['name'], 'Viola');
      expect(rest['already_registered'], [
        {'name': 'Violin'},
      ]);
      final (refused, message) = await raw('preview_install', {
        'path': '${content.path}/Violin',
      });
      expect(refused, isTrue);
      expect(message, contains('Already registered: Violin'));

      final undo = await ok('preview_remove', {
        'libraries': applied['installed'],
      });
      await ok('apply_plan', {'plan_id': undo['plan_id']});
      expect(await names(), isEmpty);
      expect(File('${content.path}/Violin/Violin.nicnt').existsSync(), isTrue);
    });

    test('backs up leftover records before updating them', () async {
      final leftover = record('installed/Violin.json');
      await leftover.parent.create(recursive: true);
      const original = '{"ContentDir":"/gone","Keep":true}';
      await leftover.writeAsString(original);

      final plan = await ok('preview_install', {
        'path': '${content.path}/Violin',
      });
      expect(
        plan['libraries_to_install'].single['leftover_records_to_update'],
        [leftover.path],
      );
      final applied = await ok('apply_plan', {'plan_id': plan['plan_id']});
      expect(jsonDecode(await leftover.readAsString()), {
        'ContentDir': '${content.path}/Violin',
        'Keep': true,
      });

      final undo = await ok('preview_remove', {
        'libraries': ['Violin'],
      });
      await ok('apply_plan', {'plan_id': undo['plan_id']});
      final restore = await ok('preview_restore', {
        'backup_id': applied['backup_id'],
      });
      await ok('apply_plan', {'plan_id': restore['plan_id']});
      expect(await leftover.readAsString(), original);
      expect(record('service/Violin.xml').existsSync(), isFalse);
    });

    test('relocates a renamed library and can be undone', () async {
      final install = await ok('preview_install', {'path': content.path});
      await ok('apply_plan', {'plan_id': install['plan_id']});
      final old = '${content.path}/Violin';
      // A folder name can end with a space.
      final moved = '${content.path}/Renamed ';
      await Directory(old).rename(moved);
      expect((await ok('diagnose_libraries'))['with_problems'], 1);
      final files = [
        record('service/Violin.xml'),
        record('preferences/com.native-instruments.Violin.plist'),
        record('installed/Violin.json'),
      ];
      final originals = [for (final file in files) await file.readAsBytes()];

      Future<Map<String, dynamic>> preview() => ok('preview_relocate', {
        // A parent folder works too.
        'relocations': [
          {'library': 'violin', 'path': content.path},
        ],
      });
      final plan = await preview();
      final entry = plan['libraries_to_relocate'].single;
      expect(entry['from'], old);
      expect(entry['from_still_exists'], isFalse);
      expect(entry['to'], moved);
      expect(entry['records_to_update'], hasLength(2));
      expect(await files.last.readAsBytes(), originals.last);

      final applied = await ok('apply_plan', {'plan_id': plan['plan_id']});
      expect(applied['relocated'], ['Violin']);
      expect(applied.containsKey('still_elsewhere'), isFalse);
      expect((await ok('diagnose_libraries'))['with_problems'], 0);
      expect(await files.first.readAsBytes(), originals.first);

      for (final relocations in <Object?>[
        null,
        <Object>[],
        [
          {'library': 'Violin', 'path': moved},
        ],
        [
          {'library': 'Violin', 'path': '${content.path}/Viola'},
        ],
        [
          {'library': 'Tuba', 'path': moved},
        ],
        [
          {'library': 'Violin'},
        ],
      ]) {
        final (refused, _) = await raw('preview_relocate', {
          'relocations': relocations,
        });
        expect(refused, isTrue, reason: '$relocations');
      }

      final undo = await ok('preview_remove', {
        'libraries': ['Violin'],
      });
      await ok('apply_plan', {'plan_id': undo['plan_id']});
      final restore = await ok('preview_restore', {
        'backup_id': applied['backup_id'],
      });
      await ok('apply_plan', {'plan_id': restore['plan_id']});
      expect([for (final file in files) await file.readAsBytes()], originals);

      final stale = await preview();
      await Directory(moved).rename(old);
      expect(
        (await raw('apply_plan', {'plan_id': stale['plan_id']})).$1,
        isTrue,
      );
    });

    test('refuses damaged records, stale previews and bad input', () async {
      final leftover = record('installed/Violin.json');
      await leftover.parent.create(recursive: true);
      await leftover.writeAsString('damaged');
      final damaged = await ok('preview_install', {'path': content.path});
      final (failed, reason) = await raw('apply_plan', {
        'plan_id': damaged['plan_id'],
      });
      expect(failed, isTrue);
      expect(reason, contains('damaged'));
      expect(await leftover.readAsString(), 'damaged');
      expect(record('service/Viola.xml').existsSync(), isFalse);
      await leftover.delete();

      final stale = await ok('preview_install', {'path': content.path});
      await addFolder('Harp', 'H01');
      final (refused, message) = await raw('apply_plan', {
        'plan_id': stale['plan_id'],
      });
      expect(refused, isTrue);
      expect(message, contains('changed since the preview'));
      expect(record('service/Violin.xml').existsSync(), isFalse);

      for (final arguments in <Map<String, Object?>>[
        {},
        {'path': 'relative'},
        {'path': '${content.path}/missing'},
        {'path': content.path, 'libraries': <String>[]},
        {
          'path': content.path,
          'libraries': ['Tuba'],
        },
      ]) {
        expect((await raw('preview_install', arguments)).$1, isTrue);
      }
    });
  });

  test('scans a folder and marks registered libraries', () async {
    final root = await Directory.systemTemp.createTemp('klm-mcp-scan-');
    addTearDown(() => root.delete(recursive: true));
    for (final name in ['Cello', 'Violin']) {
      final folder = await Directory('${root.path}/$name').create();
      await File('${folder.path}/$name.nicnt').writeAsString(
        '<ProductHints><Product><Name>$name</Name><RegKey>$name</RegKey>'
        '<SNPID>Z0${name.length}</SNPID><Type>Content</Type>'
        '<PoweredBy>Kontakt</PoweredBy></Product></ProductHints>',
      );
    }
    final result = await ok('scan_folder', {'path': root.path});
    expect(result['found'], 2);
    expect(result['not_registered'], 1);
    expect(result.containsKey('other_registrations_here'), isFalse);
    expect((await raw('scan_folder', {'path': 'relative'})).$1, isTrue);
  });

  test('scan reports registrations it cannot match to a library', () async {
    final root = await Directory.systemTemp.createTemp('klm-mcp-scan-');
    addTearDown(() => root.delete(recursive: true));
    final loose = await Directory('${root.path}/Loose ').create();
    final sibling = await Directory('${root.path}/Loose 2').create();
    expect((await raw('scan_folder', {'path': root.path})).$1, isTrue);

    libraries.addAll([
      KontaktLibrary(id: 'loose', name: 'Old Name', contentPath: loose.path),
      KontaktLibrary(id: 'gone', name: 'Gone', contentPath: '${root.path}/x'),
      const KontaktLibrary(id: 'far', name: 'Far', contentPath: '/elsewhere'),
    ]);
    // The fake inventory looks preferences up by RegKey.
    libraries = [
      for (final library in libraries)
        library.copyWith(regKey: library.regKey ?? library.name),
    ];
    final all = await ok('scan_folder', {'path': '${root.path}/'});
    expect(all['found'], 0);
    expect(all['scan_problem'], isNotNull);
    expect(
      [for (final item in all['other_registrations_here']) item['name']],
      ['Old Name', 'Gone'],
    );
    expect(
      [
        for (final item in all['other_registrations_here'])
          item['folder_exists'],
      ],
      [true, false],
    );
    final one = await ok('scan_folder', {'path': loose.path});
    expect(one['other_registrations_here'].single['name'], 'Old Name');
    expect((await raw('scan_folder', {'path': sibling.path})).$1, isTrue);
  });
}
