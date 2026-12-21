import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

import '../../../data/repositories/file_download.dart';
import '../../../i18n/tx.dart';

const _channel = MethodChannel('muxagent/download');
bool _busy = false;

Future<void> saveDownload(
  BuildContext context,
  String path,
  Stream<DownloadChunk> Function(String) download,
) async {
  if (_busy) return;
  _busy = true;
  final messenger = ScaffoldMessenger.of(context);
  final name = path.split('/').last;
  var opened = false;
  try {
    opened = await _channel.invokeMethod<bool>('pick', name) == true;
    if (!opened || !context.mounted) return;
    final saved = await showDialog<bool>(
      barrierDismissible: false,
      context: context,
      builder: (_) => _DownloadDialog(name, download(path)),
    );
    if (saved == null) return;
    if (!saved) throw const FormatException('Download failed');
    opened = false;
    if (messenger.mounted) {
      messenger.showSnackBar(
        SnackBar(content: Text('${Tx.downloadSaved.tr} · $name')),
      );
    }
  } catch (_) {
    if (messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(Tx.downloadFailed.tr)));
    }
  } finally {
    if (opened) {
      try {
        await _channel.invokeMethod<void>('abort');
      } on PlatformException {
        /* best effort cleanup */
      }
    }
    _busy = false;
  }
}

class _DownloadDialog extends StatefulWidget {
  const _DownloadDialog(this.name, this.stream);
  final String name;
  final Stream<DownloadChunk> stream;
  @override
  State<_DownloadDialog> createState() => _DownloadDialogState();
}

class _DownloadDialogState extends State<_DownloadDialog> {
  double? progress;
  bool finishing = false;
  bool cancelled = false;
  @override
  void initState() {
    super.initState();
    _transfer();
  }

  Future<void> _transfer() async {
    try {
      await for (final chunk in widget.stream) {
        if (!mounted || cancelled) return;
        await _channel.invokeMethod<void>('write', chunk.data);
        if (!mounted || cancelled) return;
        setState(
          () => progress = chunk.total == 0 ? 1 : chunk.received / chunk.total,
        );
      }
      if (!mounted || cancelled) return;
      setState(() => finishing = true);
      await _channel.invokeMethod<void>('finish');
      if (mounted) Navigator.pop(context, true);
    } catch (_) {
      if (mounted && !cancelled) Navigator.pop(context, false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: AlertDialog(
      title: Text(widget.name, maxLines: 2, overflow: TextOverflow.ellipsis),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          LinearProgressIndicator(value: progress),
          if (progress != null) Text('${(progress! * 100).floor()}%'),
        ],
      ),
      actions: [
        TextButton(
          onPressed: finishing
              ? null
              : () {
                  cancelled = true;
                  Navigator.pop(context);
                },
          child: Text(Tx.commonCancel.tr),
        ),
      ],
    ),
  );
}
