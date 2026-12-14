import 'dart:convert';

import 'package:flutter/material.dart';

enum ProfileGender {
  unspecified('不指定'),
  male('男'),
  female('女');

  const ProfileGender(this.label);
  final String label;
}

/// The companion's own details, kept on the tablet. The voice assistant only
/// receives them when [shareWithVoice] is on.
class CompanionProfile {
  const CompanionProfile({
    this.name = '',
    this.gender = ProfileGender.unspecified,
    this.address = '',
    this.phone = '',
    this.shareWithVoice = true,
  });

  static const storageKey = 'companion.profile.v1';
  static const maxName = 24;
  static const maxAddress = 80;
  static const maxPhone = 24;

  final String name;
  final ProfileGender gender;
  final String address;
  final String phone;
  final bool shareWithVoice;

  bool get isEmpty => name.isEmpty && gender == ProfileGender.unspecified &&
      address.isEmpty && phone.isEmpty;

  String get summary {
    if (isEmpty) return '尚未填寫';
    return [
      if (name.isNotEmpty) name,
      if (gender != ProfileGender.unspecified) gender.label,
      if (address.isNotEmpty) address,
      if (phone.isNotEmpty) phone,
    ].join('・');
  }

  /// The fields sent to the voice assistant, or null when sharing is off.
  Map<String, String>? get forVoice {
    if (!shareWithVoice || isEmpty) return null;
    return {
      if (name.isNotEmpty) 'name': name,
      if (gender != ProfileGender.unspecified) 'gender': gender.name,
      if (address.isNotEmpty) 'address': address,
      if (phone.isNotEmpty) 'phone': phone,
    };
  }

  /// Returns a problem to show the user, or null when every field is usable.
  static String? problem({required String name, required String address, required String phone}) {
    bool plain(String value) => !RegExp(r'[\u0000-\u001f\u007f-\u009f]').hasMatch(value);
    if (name.runes.length > maxName || !plain(name)) return '姓名請在 $maxName 字以內。';
    if (address.runes.length > maxAddress || !plain(address)) return '住址請在 $maxAddress 字以內。';
    if (phone.isNotEmpty && !RegExp(r'^[0-9+#*()\- ]{3,24}$').hasMatch(phone)) {
      return '電話只能包含數字、空格和 + - ( )。';
    }
    return null;
  }

  String encode() => jsonEncode({
    'name': name, 'gender': gender.name, 'address': address, 'phone': phone,
    'shareWithVoice': shareWithVoice,
  });

  static CompanionProfile decode(String? stored) {
    if (stored == null) return const CompanionProfile();
    try {
      final value = jsonDecode(stored);
      if (value is! Map) return const CompanionProfile();
      String text(String key) => value[key] is String ? (value[key] as String).trim() : '';
      final profile = CompanionProfile(
        name: text('name'),
        gender: ProfileGender.values.asNameMap()[value['gender']] ?? ProfileGender.unspecified,
        address: text('address'),
        phone: text('phone'),
        shareWithVoice: value['shareWithVoice'] != false,
      );
      return problem(name: profile.name, address: profile.address, phone: profile.phone) == null
          ? profile : const CompanionProfile();
    } on FormatException {
      return const CompanionProfile();
    }
  }
}

class CompanionProfileDialog extends StatefulWidget {
  const CompanionProfileDialog({super.key, required this.initial});

  final CompanionProfile initial;

  @override
  State<CompanionProfileDialog> createState() => _CompanionProfileDialogState();
}

class _CompanionProfileDialogState extends State<CompanionProfileDialog> {
  late final _name = TextEditingController(text: widget.initial.name);
  late final _address = TextEditingController(text: widget.initial.address);
  late final _phone = TextEditingController(text: widget.initial.phone);
  late ProfileGender _gender = widget.initial.gender;
  late bool _share = widget.initial.shareWithVoice;
  String? _problem;

  @override
  void dispose() {
    _name.dispose();
    _address.dispose();
    _phone.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    final address = _address.text.trim();
    final phone = _phone.text.trim();
    final problem = CompanionProfile.problem(name: name, address: address, phone: phone);
    if (problem != null) {
      setState(() => _problem = problem);
      return;
    }
    Navigator.pop(context, CompanionProfile(
      name: name, gender: _gender, address: address, phone: phone, shareWithVoice: _share,
    ));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('個人資料'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _name,
            maxLength: CompanionProfile.maxName,
            decoration: const InputDecoration(labelText: '姓名'),
          ),
          const SizedBox(height: 4),
          const Text('性別'),
          const SizedBox(height: 4),
          SegmentedButton<ProfileGender>(
            segments: [
              for (final gender in ProfileGender.values)
                ButtonSegment(value: gender, label: Text(gender.label)),
            ],
            selected: {_gender},
            showSelectedIcon: false,
            onSelectionChanged: (selection) => setState(() => _gender = selection.first),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _address,
            maxLength: CompanionProfile.maxAddress,
            minLines: 1,
            maxLines: 3,
            decoration: const InputDecoration(labelText: '住址'),
          ),
          TextField(
            controller: _phone,
            maxLength: CompanionProfile.maxPhone,
            keyboardType: TextInputType.phone,
            decoration: const InputDecoration(labelText: '電話'),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('讓語音助理參考'),
            subtitle: const Text('開啟後，語音對話時會把這些資料傳給 OpenAI 語音服務，'
                '用來回答「我住哪裡」或查附近的地方。'),
            value: _share,
            onChanged: (value) => setState(() => _share = value),
          ),
          if (_problem case final problem?)
            Text(problem, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      FilledButton(onPressed: _save, child: const Text('儲存')),
    ],
  );
}
