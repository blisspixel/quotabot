/// Fixed, bounded JSON summaries written by Omarchy Agents.
library;

import 'dart:convert';
import 'dart:io';

String? omarchyUsageDirectory(String? stateRoot) {
  if (stateRoot == null) return null;
  var directory = stateRoot;
  for (final part in ['omarchy', 'agents', 'usage']) {
    directory = '$directory/$part';
    if (FileSystemEntity.typeSync(directory, followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
  }
  return directory;
}

typedef OmarchySummary = ({Map<String, dynamic>? record, String status});

/// Callers supply collector IDs from their fixed provider lists.
OmarchySummary readOmarchySummary(String? directory, String id) {
  if (directory == null) return (record: null, status: 'missing');
  const invalid = (record: null, status: 'invalid_record');
  if (!RegExp(r'^[a-z][a-z0-9-]{0,31}$').hasMatch(id)) return invalid;
  final file = File('$directory/$id.json');
  try {
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return (record: null, status: 'missing');
    }
    if (type != FileSystemEntityType.file) return invalid;
    final handle = file.openSync();
    try {
      final length = handle.lengthSync();
      if (length > 256 * 1024) return (record: null, status: 'oversize');
      final bytes = handle.readSync(length + 1);
      if (bytes.length != length) return invalid;
      final value = jsonDecode(utf8.decode(bytes));
      if (value is! Map<String, dynamic> ||
          value['schemaVersion'] is! int ||
          value['schemaVersion'] != 1 ||
          value['id'] != id) {
        return invalid;
      }
      return (record: value, status: 'reported');
    } finally {
      handle.closeSync();
    }
  } on FileSystemException {
    return (record: null, status: 'unreadable');
  } on FormatException {
    return invalid;
  }
}

// Omarchy emits UTC ISO timestamps. DateTime.tryParse alone normalizes invalid
// calendar dates and clock fields instead of rejecting them.
final _recordClock = RegExp(
  r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|\+00:00)$',
);

DateTime? omarchyUtcTime(Object? text) {
  if (text is! String || !_recordClock.hasMatch(text)) return null;
  final time = DateTime.tryParse(text);
  return time != null &&
          time.toIso8601String().startsWith(text.substring(0, 19))
      ? time
      : null;
}
