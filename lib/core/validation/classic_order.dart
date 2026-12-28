import 'package:kontakt_library_manager/core/models/kontakt_library.dart';
import 'package:kontakt_library_manager/core/validation/classic_order_validator.dart';

/// Validates [libraries] and converts their sequence into the records written
/// by the native classic-order store.
List<Map<String, Object>> classicOrderEntries(List<KontaktLibrary> libraries) {
  const ClassicOrderValidator().validate(libraries);
  return [
    for (var index = 0; index < libraries.length; index++)
      {
        'regKey': libraries[index].regKey ?? libraries[index].name,
        'name': libraries[index].name,
        if (libraries[index].snpid != null) 'snpid': libraries[index].snpid!,
        // Kontakt's classic browser stores positions as a one-based sequence.
        'userListIndex': index + 1,
      },
  ];
}

/// Sorts by saved position. Libraries without one follow alphabetically.
List<KontaktLibrary> classicOrder(List<KontaktLibrary> libraries) {
  final ordered = List<KontaktLibrary>.of(libraries);
  ordered.sort((left, right) {
    final leftIndex = left.userListIndex;
    final rightIndex = right.userListIndex;
    if (leftIndex != null && rightIndex != null) {
      final comparison = leftIndex.compareTo(rightIndex);
      if (comparison != 0) return comparison;
    } else if (leftIndex != null) {
      return -1;
    } else if (rightIndex != null) {
      return 1;
    }
    return left.name.toLowerCase().compareTo(right.name.toLowerCase());
  });
  return ordered;
}
