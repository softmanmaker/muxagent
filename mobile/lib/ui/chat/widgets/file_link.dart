import 'package:gpt_markdown/gpt_markdown.dart';

// The default expression rejects spaces and can swallow adjacent links.
// Keep the Markdown parser's handling of emphasis, code and link labels.
class FileAwareLink extends ATagMd {
  @override
  RegExp get exp => RegExp(r'(?<!!)\[[^\]\n]+\]\((?:[^()\n]|\([^()\n]*\))+\)');
}

String? downloadPath(String href) {
  var value = href.trim();
  if (value.startsWith('<') && value.endsWith('>')) {
    value = value.substring(1, value.length - 1);
  }
  if (value.startsWith('sandbox:')) {
    value = value.substring(8);
  } else if (value.startsWith('file:')) {
    final uri = Uri.tryParse(value);
    if (uri == null || uri.authority.isNotEmpty) return null;
    value = uri.path;
  } else if (RegExp(r'^[a-zA-Z][\w+.\-]*:').hasMatch(value) &&
      !RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(value)) {
    return null;
  }
  value = value.split(RegExp(r'[?#]')).first;
  try {
    value = value
        .replaceAllMapped(
          RegExp(r'(?:%[0-9a-fA-F]{2})+'),
          (m) => Uri.decodeComponent(m[0]!),
        )
        .replaceAll('\\', '/');
  } on ArgumentError {
    return null;
  } on FormatException {
    return null;
  }
  if (RegExp(r'^/[a-zA-Z]:/').hasMatch(value)) value = value.substring(1);
  if (value.startsWith('//') ||
      value.endsWith('/') ||
      RegExp(r'[\x00-\x1f]').hasMatch(value) ||
      value.split('/').contains('..') ||
      (!value.contains('/') && !value.contains('.'))) {
    return null;
  }
  final name = value.split('/').last;
  return name.isEmpty || name == '.' ? null : value;
}
