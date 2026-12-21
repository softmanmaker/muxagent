import 'package:flutter/material.dart';
import 'package:muxagent/config/app_typography.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

import '../../../config/theme.dart';
import '../../../domain/enums.dart';
import '../../../domain/message.dart';
import 'code_block.dart';
import 'file_link.dart';
import 'package:url_launcher/url_launcher.dart';

class ChatMessageBubble extends StatelessWidget {
  final List<MessagePart> parts;
  final bool isUser;
  final bool isStreaming;
  final void Function(BuildContext, String)? onDownload;

  const ChatMessageBubble({
    super.key,
    required this.parts,
    required this.isUser,
    this.isStreaming = false,
    this.onDownload,
  });

  @override
  Widget build(BuildContext context) {
    if (isUser) {
      return _buildUserBubble();
    }
    // Agent: render text parts only (images not expected from agent)
    final text = parts
        .where((p) => p.type == PartType.text && p.text != null)
        .map((p) => p.text!)
        .join();
    if (text.isEmpty) return const SizedBox.shrink();
    return _buildAgentText(context, text);
  }

  Widget _buildUserBubble() {
    final imageParts = parts
        .where((p) => p.type == PartType.media && p.media != null)
        .toList();
    final text = parts
        .where((p) => p.type == PartType.text && p.text != null)
        .map((p) => p.text!)
        .join()
        .replaceAllMapped(
          RegExp(
            r'^Attached file: "[^\r\n"]*[\\/]muxagent-upload-\d+[\\/]([^\\/\r\n"]+)"$',
            multiLine: true,
          ),
          (match) => '📎 ${match[1]}',
        );

    return Align(
      alignment: Alignment.centerRight,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 300),
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
        decoration: BoxDecoration(
          color: AppTheme.surfaceMuted,
          borderRadius: BorderRadius.circular(2),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (imageParts.isNotEmpty) ...[
              _buildImageRow(imageParts),
              if (text.isNotEmpty) const SizedBox(height: 8),
            ],
            if (text.isNotEmpty)
              SelectableText(
                text,
                style: AppTypography.sans(
                  fontSize: 14,
                  fontWeight: FontWeight.w400,
                  color: AppTheme.textPrimary,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildImageRow(List<MessagePart> imageParts) {
    if (imageParts.length == 1) {
      return _buildImageWidget(imageParts.first.media!);
    }
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: imageParts
          .map(
            (p) => SizedBox(
              width: 120,
              height: 120,
              child: _buildImageWidget(p.media!),
            ),
          )
          .toList(),
    );
  }

  Widget _buildImageWidget(MediaPart media) {
    final bytes = media.decodedBytes;
    if (bytes != null && bytes.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(2),
        child: Image.memory(bytes, fit: BoxFit.cover, gaplessPlayback: true),
      );
    }
    // Fallback placeholder for loaded sessions
    return Container(
      height: 60,
      decoration: BoxDecoration(
        color: AppTheme.surfaceMuted,
        borderRadius: BorderRadius.circular(2),
        border: Border.all(color: AppTheme.border),
      ),
      child: const Center(
        child: Icon(
          Icons.image_outlined,
          color: AppTheme.textTertiary,
          size: 24,
        ),
      ),
    );
  }

  Widget _buildAgentText(BuildContext context, String text) {
    final markdown = GptMarkdown(
      text,
      inlineComponents: [
        FileAwareLink(),
        ...MarkdownComponent.inlineComponents,
      ],
      onLinkTap: (href, _) async {
        final path = downloadPath(href);
        if (path != null) {
          onDownload?.call(context, path);
          return;
        }
        final uri = Uri.tryParse(href);
        if (uri != null && (uri.scheme == 'https' || uri.scheme == 'http')) {
          await launchUrl(uri);
        }
      },
      linkBuilder: (context, label, href, style) {
        final isFile = downloadPath(href) != null;
        final color = Theme.of(context).colorScheme.primary;
        return Text.rich(
          TextSpan(
            children: [
              if (isFile)
                WidgetSpan(
                  alignment: PlaceholderAlignment.middle,
                  child: Icon(Icons.download_outlined, size: 18, color: color),
                ),
              TextSpan(
                children: [label],
                style: style.copyWith(
                  color: color,
                  decoration: TextDecoration.underline,
                  decorationColor: color,
                ),
              ),
            ],
          ),
        );
      },
      style: AppTypography.sans(
        fontSize: 14,
        fontWeight: FontWeight.w400,
        color: AppTheme.textPrimary,
        height: 1.5,
      ),
      codeBuilder: (context, name, code, closed) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: CodeBlock(text: code),
      ),
    );
    // Skip SelectionArea while streaming — Flutter's SelectableRegion crashes
    // with a RangeError when selectables change mid-notification dispatch.
    return SizedBox(
      width: double.infinity,
      child: isStreaming ? markdown : SelectionArea(child: markdown),
    );
  }
}
