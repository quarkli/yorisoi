import 'dart:convert';

import 'package:flutter/material.dart';

enum VoiceDetailKind {
  phone(Icons.phone_outlined, '電話'),
  address(Icons.place_outlined, '地址'),
  person(Icons.person_outline, '人名'),
  place(Icons.location_city_outlined, '地名'),
  business(Icons.storefront_outlined, '場所');

  const VoiceDetailKind(this.icon, this.label);
  final IconData icon;
  final String label;
}

typedef VoiceDetail = ({VoiceDetailKind kind, String text});

const maxVoiceDetails = 6;

/// The tool the assistant uses to put names, places and numbers on screen.
/// Mirrors `showDetailsTool` in relay/voice_tools.mjs, so a reply to a tool
/// result can offer it without the rest of the session's tools.
const Map<String, Object?> voiceDetailsTool = {
  'type': 'function',
  'name': 'show_details',
  'description': '把回答中提到的電話、地址、人名、地名、場所或店家名稱顯示在陪伴平板上，方便對方看清楚。'
      '先口頭回答，再呼叫這個工具；它不會念出內容。',
  'parameters': {
    'type': 'object', 'required': ['items'], 'additionalProperties': false,
    'properties': {
      'items': {
        'type': 'array', 'maxItems': maxVoiceDetails,
        'description': '回答中出現的項目，依提到的順序，照原樣寫出完整名稱、地址或號碼。',
        'items': {
          'type': 'object', 'required': ['kind', 'text'], 'additionalProperties': false,
          'properties': {
            'kind': {'type': 'string', 'enum': ['phone', 'address', 'person', 'place', 'business']},
            'text': {'type': 'string', 'description': '繁體中文，最多 80 字。'},
          },
        },
      },
    },
  },
};

/// Reads the assistant's show_details arguments, keeping only short plain items.
List<VoiceDetail>? parseVoiceDetails(Object? arguments) {
  Object? decoded;
  try {
    decoded = arguments is String ? jsonDecode(arguments) : arguments;
  } on FormatException {
    return null;
  }
  if (decoded is! Map || decoded['items'] is! List) return null;
  final details = <VoiceDetail>[];
  for (final item in (decoded['items'] as List).whereType<Map>()) {
    final kind = VoiceDetailKind.values.asNameMap()[item['kind']];
    final text = item['text'];
    if (kind == null || text is! String) continue;
    final trimmed = text.trim();
    if (trimmed.isEmpty || trimmed.runes.length > 80 ||
        RegExp(r'[\u0000-\u001f\u007f-\u009f]').hasMatch(trimmed)) continue;
    if (details.any((detail) => detail.kind == kind && detail.text == trimmed)) continue;
    details.add((kind: kind, text: trimmed));
    if (details.length == maxVoiceDetails) break;
  }
  return details;
}

class VoiceDetailList extends StatelessWidget {
  const VoiceDetailList({super.key, required this.details});

  final List<VoiceDetail> details;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        children: [
          for (final detail in details)
            Semantics(
              label: detail.kind.label,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(detail.kind.icon, color: theme.colorScheme.primary),
                    const SizedBox(width: 12),
                    Expanded(
                      child: SelectableText(
                        detail.text,
                        style: theme.textTheme.titleLarge?.copyWith(
                          letterSpacing: detail.kind == VoiceDetailKind.phone ? 1.2 : null,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
