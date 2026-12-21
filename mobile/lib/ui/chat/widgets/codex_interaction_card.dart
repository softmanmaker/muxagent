import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../../domain/approval.dart';
import '../../../i18n/tx.dart';

const _start = '<send_user_message_question_reply>';
const _end = '</send_user_message_question_reply>';

List<Map<String, dynamic>> _objects(Object? data) => data is List
    ? data.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList()
    : [];

Map<String, dynamic> _map(Object? value) =>
    value is Map ? Map<String, dynamic>.from(value) : {};

List<Map<String, dynamic>> questionReplies(String? text) {
  if (text == null ||
      !text.startsWith(_start) ||
      !text.trimRight().endsWith(_end)) {
    return [];
  }
  try {
    final raw = jsonDecode(
      text.substring(_start.length, text.lastIndexOf(_end)),
    );
    return _objects(raw is Map ? [raw] : raw)
        .where(
          (e) =>
              e['questionItemId'] is String &&
              e['question'] is String &&
              e['answer'] is String,
        )
        .toList();
  } on FormatException {
    return [];
  }
}

class CodexInteractionCard extends StatefulWidget {
  final ApprovalRequest? approval;
  final String? questionJson;
  final String? itemId;
  final Map<String, String> replies;
  final Future<bool> Function(String) submit;
  final bool enabled;
  const CodexInteractionCard({
    super.key,
    this.approval,
    this.questionJson,
    this.itemId,
    this.replies = const {},
    required this.submit,
    required this.enabled,
  });

  @override
  State<CodexInteractionCard> createState() => _CodexInteractionCardState();
}

class _CodexInteractionCardState extends State<CodexInteractionCard> {
  final _answers = <String, dynamic>{};
  final _form = GlobalKey<FormState>();
  bool _sending = false;
  bool _sent = false;
  bool get _enabled => widget.enabled && !_sending && !_sent;

  Future<void> _send(String value) async {
    if (!_enabled) return;
    setState(() => _sending = true);
    final ok = await widget.submit(value);
    if (mounted) {
      setState(() {
        _sending = false;
        _sent = ok;
      });
    }
  }

  List<Map<String, dynamic>> _questions() {
    try {
      final list = _objects(jsonDecode(widget.questionJson!));
      return [
        for (final (i, q) in list.indexed)
          {
            ...q,
            'id': jsonEncode(['request_user_input_async', widget.itemId, i]),
            'question': q['title'],
          },
      ];
    } on FormatException {
      return [];
    }
  }

  Widget _field(String id, Map<String, dynamic> schema, bool mandatory) {
    final label = (schema['question'] ?? schema['title'] ?? id).toString();
    final secret = schema['isSecret'] == true || schema['format'] == 'password';
    final type = schema['type'] ?? 'string';
    final many = type == 'array';
    final spec = many ? _map(schema['items']) : schema;
    final choices =
        spec['options'] ?? spec['enum'] ?? spec['oneOf'] ?? spec['anyOf'];
    final labels = spec['enumNames'];
    final value = _answers[id];
    final previous = widget.replies[id];
    final fixed =
        type == 'boolean' ||
        many ||
        spec['enum'] != null ||
        spec['oneOf'] != null ||
        schema['isOther'] == false && choices is List && choices.isNotEmpty;
    final entries = <String, String>{};
    if (choices is List) {
      for (final (i, choice) in choices.indexed) {
        final item = _map(choice);
        final key = (item['const'] ?? item['label'] ?? choice).toString();
        entries[key] =
            (item['title'] ??
                    (labels is List && labels.length > i ? labels[i] : key))
                .toString();
      }
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (schema['header'] != null)
            Text(
              schema['header'].toString(),
              style: Theme.of(context).textTheme.labelMedium,
            ),
          Text(
            label + (mandatory ? ' *' : ''),
            style: Theme.of(context).textTheme.titleSmall,
          ),
          if (schema['description'] != null)
            Text(schema['description'].toString()),
          if (previous != null)
            Text(previous)
          else ...[
            if (type == 'boolean')
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text((value ?? false).toString()),
                value: value == true,
                onChanged: _enabled
                    ? (v) => setState(() => _answers[id] = v)
                    : null,
              ),
            for (final (i, entry) in entries.entries.indexed)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  (many
                          ? value is List && value.contains(entry.key)
                          : value == entry.key)
                      ? Icons.check_circle
                      : Icons.circle_outlined,
                ),
                title: Text(entry.value),
                subtitle:
                    choices is List && _map(choices[i])['description'] != null
                    ? Text(_map(choices[i])['description'].toString())
                    : null,
                onTap: !_enabled
                    ? null
                    : () => setState(() {
                        if (many) {
                          final selected = List<String>.of(
                            (value as List?)?.cast<String>() ?? [],
                          );
                          if (!selected.remove(entry.key)) {
                            selected.add(entry.key);
                          }
                          _answers[id] = selected;
                        } else {
                          _answers[id] = entry.key;
                        }
                      }),
              ),
            if (!fixed)
              TextFormField(
                key: ValueKey((id, entries.containsKey(value))),
                enabled: _enabled,
                obscureText: secret,
                enableSuggestions: !secret,
                autocorrect: !secret,
                minLines: 1,
                maxLines: secret ? 1 : 4,
                initialValue: entries.containsKey(value)
                    ? ''
                    : value?.toString(),
                decoration: InputDecoration(hintText: Tx.chatTypeMessage.tr),
                keyboardType: type == 'integer' || type == 'number'
                    ? const TextInputType.numberWithOptions(
                        decimal: true,
                        signed: true,
                      )
                    : TextInputType.multiline,
                onChanged: (v) => setState(() {
                  if (v.trim().isEmpty) {
                    _answers.remove(id);
                    return;
                  }
                  _answers[id] = type == 'integer'
                      ? int.tryParse(v)
                      : type == 'number'
                      ? num.tryParse(v)
                      : v;
                }),
                validator: (_) {
                  final v = _answers[id];
                  if (v == null) {
                    return mandatory || _answers.containsKey(id)
                        ? Tx.commonError.tr
                        : null;
                  }
                  if (v is num &&
                      (!v.isFinite ||
                          schema['minimum'] is num && v < schema['minimum'] ||
                          schema['maximum'] is num && v > schema['maximum'])) {
                    return Tx.commonError.tr;
                  }
                  if (v is String &&
                      (schema['minLength'] is int &&
                              v.length < schema['minLength'] ||
                          schema['maxLength'] is int &&
                              v.length > schema['maxLength'])) {
                    return Tx.commonError.tr;
                  }
                  return null;
                },
              ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.approval;
    final data = a?.interaction ?? {};
    final isAsync = widget.questionJson != null;
    final form = a?.kind == 'form';
    final schema = _map(data['requestedSchema']);
    final requiredKeys = schema['required'];
    final fields = <String, Map<String, dynamic>>{};
    if (form) {
      for (final e in _map(schema['properties']).entries) {
        fields[e.key] = _map(e.value);
      }
    } else {
      for (final q in isAsync ? _questions() : _objects(data['questions'])) {
        if (q['id'] is String) fields[q['id'] as String] = q;
      }
    }
    final pending = fields.keys
        .where((id) => !widget.replies.containsKey(id))
        .toList();
    bool requiredField(String id) =>
        !form || requiredKeys is List && requiredKeys.contains(id);
    for (final e in fields.entries) {
      if (e.value['type'] == 'boolean') {
        _answers.putIfAbsent(e.key, () => e.value['default'] == true);
      }
    }
    final ready = pending.every((id) {
      final v = _answers[id];
      return !requiredField(id) || v != null && !(v is List && v.isEmpty);
    });
    final details = {
      for (final key in [
        'grantRoot',
        'permissions',
        'additionalPermissions',
        'networkApprovalContext',
        'fileChanges',
        'commandActions',
      ])
        if (data[key] != null) key: data[key],
    };
    final desktop =
        a?.kind == 'deviceVerification' ||
        a?.kind == 'desktopOnly' ||
        (isAsync || a?.kind == 'input') && fields.isEmpty;
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Form(
          key: _form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (a != null)
                Text(
                  a.title.isEmpty ? Tx.permissionRequired.tr : a.title,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              for (final text in [
                a?.reason,
                a?.commandText,
                a?.cwd,
                data['message'],
              ])
                if (text is String && text.isNotEmpty) SelectableText(text),
              if (details.isNotEmpty)
                SelectableText(
                  const JsonEncoder.withIndent('  ').convert(details),
                ),
              if (desktop) Text(Tx.desktopRequired.tr),
              for (final field in fields.entries)
                _field(field.key, field.value, requiredField(field.key)),
              if (_sent)
                Text(Tx.commonDone.tr)
              else ...[
                if (!desktop && (form || pending.isNotEmpty))
                  FilledButton(
                    onPressed: !_enabled || !ready
                        ? null
                        : () {
                            if (!_form.currentState!.validate()) return;
                            if (isAsync) {
                              final replies = [
                                for (final key in pending)
                                  {
                                    'questionItemId': key,
                                    'question': fields[key]!['question'],
                                    'answer': _answers[key],
                                  },
                              ];
                              _send('$_start\n${jsonEncode(replies)}\n$_end');
                            } else {
                              _send('input:${jsonEncode(_answers)}');
                            }
                          },
                    child: Text(Tx.chatSendMessage.tr),
                  ),
                if (a != null)
                  for (final option in a.options)
                    OutlinedButton(
                      onPressed: _enabled ? () => _send(option.optionId) : null,
                      child: Text(option.name),
                    ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
