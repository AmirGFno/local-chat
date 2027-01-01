import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

/// Matches http(s):// links and bare www. links.
final RegExp _linkPattern = RegExp(r'(https?://[^\s<>"]+|www\.[^\s<>"]+)', caseSensitive: false);

/// Punctuation that usually ends a sentence, not the link.
const String _trailingPunctuation = '.,;:!?)]}';

/// Splits [text] into plain and link parts. Only called on decrypted text.
List<({String text, String? url})> splitLinks(String text) {
  final parts = <({String text, String? url})>[];
  var cursor = 0;
  for (final match in _linkPattern.allMatches(text)) {
    var raw = match.group(0)!;
    // Keep trailing punctuation out of the link.
    while (raw.isNotEmpty && _trailingPunctuation.contains(raw[raw.length - 1])) {
      raw = raw.substring(0, raw.length - 1);
    }
    if (raw.isEmpty) continue;
    if (match.start > cursor) {
      parts.add((text: text.substring(cursor, match.start), url: null));
    }
    parts.add((text: raw, url: raw.toLowerCase().startsWith('www.') ? 'https://$raw' : raw));
    cursor = match.start + raw.length;
  }
  if (cursor < text.length) {
    parts.add((text: text.substring(cursor), url: null));
  }
  return parts;
}

/// Opens an http or https URL in the system browser. Anything else is ignored.
Future<void> openExternalLink(String url) async {
  final uri = Uri.tryParse(url);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) return;
  await launchUrl(uri, mode: LaunchMode.externalApplication);
}

/// One piece of a message: plain text, a link, or an `@mention` of one of the
/// names in the room.
typedef TextPiece = ({String text, String? url, bool mention});

/// Splits [text] into links and mentions. Mentions only match [names], so a
/// stray `@` never highlights anything.
List<TextPiece> splitTextPieces(String text, Iterable<String> names) {
  final marks = <({int start, int end, String? url, bool mention})>[];
  for (final link in splitLinks(text)) {
    if (link.url == null) continue;
    final start = text.indexOf(link.text, marks.isEmpty ? 0 : marks.last.end);
    if (start < 0) continue;
    marks.add((start: start, end: start + link.text.length, url: link.url, mention: false));
  }
  for (final name in names) {
    if (name.trim().isEmpty) continue;
    final needle = '@$name';
    var from = 0;
    while (true) {
      final start = text.indexOf(needle, from);
      if (start < 0) break;
      from = start + 1;
      final end = start + needle.length;
      final insideLink = marks.any((m) => m.url != null && start >= m.start && end <= m.end);
      if (insideLink) continue;
      marks.add((start: start, end: end, url: null, mention: true));
    }
  }
  if (marks.isEmpty) return [(text: text, url: null, mention: false)];
  marks.sort((a, b) => a.start.compareTo(b.start));
  final pieces = <TextPiece>[];
  var cursor = 0;
  for (final mark in marks) {
    if (mark.start < cursor) continue;
    if (mark.start > cursor) {
      pieces.add((text: text.substring(cursor, mark.start), url: null, mention: false));
    }
    pieces.add((text: text.substring(mark.start, mark.end), url: mark.url, mention: mark.mention));
    cursor = mark.end;
  }
  if (cursor < text.length) {
    pieces.add((text: text.substring(cursor), url: null, mention: false));
  }
  return pieces;
}

/// Text with clickable links and highlighted `@mentions`. Create it only after
/// decryption: it never runs on stored ciphertext.
class LinkedText extends StatefulWidget {
  const LinkedText({
    super.key,
    required this.text,
    this.style,
    required this.linkColor,
    this.mentionNames = const <String>{},
    this.mentionColor,
  });

  final String text;
  final TextStyle? style;
  final Color linkColor;

  /// Names worth highlighting (the members of the room).
  final Iterable<String> mentionNames;

  /// Highlight colour for a mention. Falls back to [linkColor].
  final Color? mentionColor;

  @override
  State<LinkedText> createState() => _LinkedTextState();
}

class _LinkedTextState extends State<LinkedText> {
  final List<TapGestureRecognizer> _recognizers = [];

  @override
  void dispose() {
    for (final r in _recognizers) {
      r.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();

    final spans = <InlineSpan>[];
    final mentionColor = widget.mentionColor ?? widget.linkColor;
    for (final part in splitTextPieces(widget.text, widget.mentionNames)) {
      final url = part.url;
      if (url != null) {
        final recognizer = TapGestureRecognizer()..onTap = () => openExternalLink(url);
        _recognizers.add(recognizer);
        spans.add(TextSpan(
          text: part.text,
          recognizer: recognizer,
          style: TextStyle(color: widget.linkColor, decoration: TextDecoration.underline),
        ));
      } else if (part.mention) {
        spans.add(TextSpan(
          text: part.text,
          style: TextStyle(
            color: mentionColor,
            fontWeight: FontWeight.w700,
            backgroundColor: mentionColor.withValues(alpha: 0.12),
          ),
        ));
      } else {
        spans.add(TextSpan(text: part.text));
      }
    }
    return Text.rich(TextSpan(style: widget.style, children: spans));
  }
}
