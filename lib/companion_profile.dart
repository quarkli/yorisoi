import 'dart:convert';

import 'package:flutter/material.dart';

enum ProfileGender {
  unspecified('不指定'),
  male('男'),
  female('女');

  const ProfileGender(this.label);
  final String label;
}

typedef ProfileContact = ({String name, String relation, String phone});

final _phonePattern = RegExp(r'^[0-9+#*()\- ]{3,24}$');
final _controlCharacters = RegExp(r'[\u0000-\u001f\u007f-\u009f]');

/// The companion's own details, kept on the tablet. The voice assistant only
/// receives them when [shareWithVoice] is on.
class CompanionProfile {
  const CompanionProfile({
    this.name = '',
    this.gender = ProfileGender.unspecified,
    this.address = '',
    this.phone = '',
    this.mobile = '',
    this.spouse = '',
    this.spouseNickname = '',
    this.interests = '',
    this.contacts = const [],
    this.diet = '',
    this.health = '',
    this.medication = '',
    this.shareWithVoice = true,
  });

  static const storageKey = 'companion.profile.v1';
  static const maxContacts = 8;

  /// Character limits shared with relay/voice_tools.mjs.
  static const limits = {
    'name': 24, 'address': 80, 'spouse': 24, 'spouseNickname': 24,
    'interests': 120, 'diet': 120, 'health': 200, 'medication': 200,
    'contactName': 24, 'relation': 12,
  };

  final String name;
  final ProfileGender gender;
  final String address;
  final String phone;
  final String mobile;
  final String spouse;
  final String spouseNickname;
  final String interests;
  final List<ProfileContact> contacts;
  final String diet;
  final String health;
  final String medication;
  final bool shareWithVoice;

  Map<String, String> get _texts => {
    'name': name, 'address': address, 'phone': phone, 'mobile': mobile,
    'spouse': spouse, 'spouseNickname': spouseNickname, 'interests': interests,
    'diet': diet, 'health': health, 'medication': medication,
  };

  bool get isEmpty => gender == ProfileGender.unspecified && contacts.isEmpty &&
      _texts.values.every((value) => value.isEmpty);

  String get summary {
    if (isEmpty) return '尚未填寫';
    final filled = [
      if (name.isNotEmpty) name,
      if (address.isNotEmpty) address,
      if (mobile.isNotEmpty) mobile else if (phone.isNotEmpty) phone,
      if (contacts.isNotEmpty) '${contacts.length} 位聯絡人',
    ];
    return filled.isEmpty ? '已填寫' : filled.join('・');
  }

  /// The fields sent to the voice assistant, or null when sharing is off.
  Map<String, Object>? get forVoice {
    if (!shareWithVoice || isEmpty) return null;
    return {
      for (final MapEntry(:key, :value) in _texts.entries)
        if (value.isNotEmpty) key: value,
      if (gender != ProfileGender.unspecified) 'gender': gender.name,
      if (contacts.isNotEmpty)
        'contacts': [
          for (final contact in contacts)
            {
              'name': contact.name,
              if (contact.relation.isNotEmpty) 'relation': contact.relation,
              if (contact.phone.isNotEmpty) 'phone': contact.phone,
            },
        ],
    };
  }

  /// Returns a problem to show the user, or null when every field is usable.
  String? get problem {
    String? tooLong(String key, String value, String label) {
      final limit = limits[key]!;
      if (value.runes.length > limit) return '$label請在 $limit 字以內。';
      if (_controlCharacters.hasMatch(value)) return '$label有無法使用的字元。';
      return null;
    }
    String? badPhone(String value, String label) =>
        value.isEmpty || _phonePattern.hasMatch(value) ? null : '$label只能包含數字、空格和 + - ( )。';
    final checks = [
      tooLong('name', name, '姓名'),
      tooLong('address', address, '住址'),
      badPhone(phone, '住家電話'),
      badPhone(mobile, '手機'),
      tooLong('spouse', spouse, '配偶姓名'),
      tooLong('spouseNickname', spouseNickname, '配偶暱稱'),
      tooLong('interests', interests, '興趣'),
      tooLong('diet', diet, '飲食習慣'),
      tooLong('health', health, '健康備註'),
      tooLong('medication', medication, '用藥備註'),
      if (contacts.length > maxContacts) '聯絡人最多 $maxContacts 位。',
      for (final contact in contacts) ...[
        if (contact.name.isEmpty) '每位聯絡人都要填姓名或稱呼。',
        tooLong('contactName', contact.name, '聯絡人姓名'),
        tooLong('relation', contact.relation, '關係'),
        badPhone(contact.phone, '聯絡人電話'),
      ],
    ];
    return checks.whereType<String>().firstOrNull;
  }

  String encode() => jsonEncode({
    ..._texts,
    'gender': gender.name,
    'contacts': [
      for (final contact in contacts)
        {'name': contact.name, 'relation': contact.relation, 'phone': contact.phone},
    ],
    'shareWithVoice': shareWithVoice,
  });

  static CompanionProfile decode(String? stored) {
    if (stored == null) return const CompanionProfile();
    try {
      final value = jsonDecode(stored);
      if (value is! Map) return const CompanionProfile();
      String text(Map source, String key) =>
          source[key] is String ? (source[key] as String).trim() : '';
      final profile = CompanionProfile(
        name: text(value, 'name'),
        gender: ProfileGender.values.asNameMap()[value['gender']] ?? ProfileGender.unspecified,
        address: text(value, 'address'),
        phone: text(value, 'phone'),
        mobile: text(value, 'mobile'),
        spouse: text(value, 'spouse'),
        spouseNickname: text(value, 'spouseNickname'),
        interests: text(value, 'interests'),
        contacts: [
          for (final contact in (value['contacts'] as List? ?? const []).whereType<Map>())
            (name: text(contact, 'name'), relation: text(contact, 'relation'),
                phone: text(contact, 'phone')),
        ],
        diet: text(value, 'diet'),
        health: text(value, 'health'),
        medication: text(value, 'medication'),
        shareWithVoice: value['shareWithVoice'] != false,
      );
      return profile.problem == null ? profile : const CompanionProfile();
    } on FormatException {
      return const CompanionProfile();
    } on TypeError {
      return const CompanionProfile();
    }
  }
}

class _ContactFields {
  _ContactFields([ProfileContact? contact])
      : name = TextEditingController(text: contact?.name),
        relation = TextEditingController(text: contact?.relation),
        phone = TextEditingController(text: contact?.phone);

  final TextEditingController name;
  final TextEditingController relation;
  final TextEditingController phone;

  ProfileContact get value =>
      (name: name.text.trim(), relation: relation.text.trim(), phone: phone.text.trim());

  bool get isBlank => value.name.isEmpty && value.relation.isEmpty && value.phone.isEmpty;

  void dispose() {
    name.dispose();
    relation.dispose();
    phone.dispose();
  }
}

/// A full page for the companion's profile; pops with the saved profile.
class CompanionProfilePage extends StatefulWidget {
  const CompanionProfilePage({super.key, required this.initial});

  final CompanionProfile initial;

  @override
  State<CompanionProfilePage> createState() => _CompanionProfilePageState();
}

class _CompanionProfilePageState extends State<CompanionProfilePage> {
  late final _fields = {
    for (final MapEntry(:key, :value) in widget.initial._texts.entries)
      key: TextEditingController(text: value),
  };
  late final _contacts = [for (final contact in widget.initial.contacts) _ContactFields(contact)];
  late ProfileGender _gender = widget.initial.gender;
  late bool _share = widget.initial.shareWithVoice;
  String? _problem;
  bool _changed = false;

  @override
  void initState() {
    super.initState();
    for (final controller in _fields.values) {
      controller.addListener(_markChanged);
    }
    for (final contact in _contacts) {
      _listen(contact);
    }
  }

  @override
  void dispose() {
    for (final controller in _fields.values) {
      controller.dispose();
    }
    for (final contact in _contacts) {
      contact.dispose();
    }
    super.dispose();
  }

  void _markChanged() => _changed = true;

  void _listen(_ContactFields contact) {
    contact.name.addListener(_markChanged);
    contact.relation.addListener(_markChanged);
    contact.phone.addListener(_markChanged);
  }

  CompanionProfile get _profile {
    String text(String key) => _fields[key]!.text.trim();
    return CompanionProfile(
      name: text('name'), gender: _gender, address: text('address'),
      phone: text('phone'), mobile: text('mobile'),
      spouse: text('spouse'), spouseNickname: text('spouseNickname'),
      interests: text('interests'),
      contacts: [for (final contact in _contacts) if (!contact.isBlank) contact.value],
      diet: text('diet'), health: text('health'), medication: text('medication'),
      shareWithVoice: _share,
    );
  }

  void _save() {
    final profile = _profile;
    final problem = profile.problem;
    if (problem != null) {
      setState(() => _problem = problem);
      return;
    }
    Navigator.pop(context, profile);
  }

  Future<void> _leave() async {
    final discard = !_changed || await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('還沒儲存'),
        content: const Text('要放棄這次的修改嗎？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('繼續編輯')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('放棄')),
        ],
      ),
    ) == true;
    if (discard && mounted) Navigator.pop(context);
  }

  Widget _section(String title) => Padding(
    padding: const EdgeInsets.only(top: 24, bottom: 4),
    child: Text(title, style: Theme.of(context).textTheme.titleMedium?.copyWith(
      color: Theme.of(context).colorScheme.primary,
    )),
  );

  Widget _text(String key, String label, {
    String? hint, TextInputType? keyboard, bool multiline = false,
  }) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: TextField(
      controller: _fields[key],
      maxLength: CompanionProfile.limits[key] ?? 24,
      keyboardType: keyboard ?? (multiline ? TextInputType.multiline : null),
      minLines: 1,
      maxLines: multiline ? 4 : 1,
      decoration: InputDecoration(labelText: label, hintText: hint, border: const OutlineInputBorder()),
    ),
  );

  Widget _contact(int index) {
    final contact = _contacts[index];
    return Card(
      margin: const EdgeInsets.only(top: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                children: [
                  Row(
                    children: [
                      Expanded(flex: 3, child: TextField(
                        controller: contact.name,
                        maxLength: CompanionProfile.limits['contactName'],
                        decoration: const InputDecoration(labelText: '姓名或稱呼'),
                      )),
                      const SizedBox(width: 12),
                      Expanded(flex: 2, child: TextField(
                        controller: contact.relation,
                        maxLength: CompanionProfile.limits['relation'],
                        decoration: const InputDecoration(labelText: '關係', hintText: '例如兒子'),
                      )),
                    ],
                  ),
                  TextField(
                    controller: contact.phone,
                    maxLength: 24,
                    keyboardType: TextInputType.phone,
                    decoration: const InputDecoration(labelText: '電話'),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: '刪除這位聯絡人',
              icon: const Icon(Icons.delete_outline),
              onPressed: () => setState(() {
                _contacts.removeAt(index).dispose();
                _changed = true;
              }),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) _leave();
    },
    child: Scaffold(
      appBar: AppBar(
        title: const Text('個人資料'),
        actions: [TextButton(onPressed: _save, child: const Text('儲存'))],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
          children: [
            _section('基本資料'),
            _text('name', '姓名'),
            const SizedBox(height: 8),
            const Text('性別'),
            const SizedBox(height: 4),
            SegmentedButton<ProfileGender>(
              segments: [
                for (final gender in ProfileGender.values)
                  ButtonSegment(value: gender, label: Text(gender.label)),
              ],
              selected: {_gender},
              showSelectedIcon: false,
              onSelectionChanged: (selection) => setState(() {
                _gender = selection.first;
                _changed = true;
              }),
            ),
            _text('address', '住址', hint: '找附近的地方時會以這裡為中心', multiline: true),
            _text('phone', '住家電話', keyboard: TextInputType.phone),
            _text('mobile', '手機', keyboard: TextInputType.phone),
            _section('配偶'),
            _text('spouse', '配偶姓名'),
            _text('spouseNickname', '配偶暱稱', hint: '平常怎麼稱呼'),
            _section('家人與聯絡方式'),
            for (var index = 0; index < _contacts.length; index++) _contact(index),
            if (_contacts.length < CompanionProfile.maxContacts)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => setState(() {
                    final contact = _ContactFields();
                    _listen(contact);
                    _contacts.add(contact);
                    _changed = true;
                  }),
                  icon: const Icon(Icons.person_add_alt_outlined),
                  label: const Text('新增聯絡人'),
                ),
              ),
            _section('生活'),
            _text('interests', '興趣', hint: '例如園藝、聽老歌、散步', multiline: true),
            _text('diet', '飲食習慣', hint: '例如少鹽、吃素、不吃牛', multiline: true),
            _section('健康'),
            _text('health', '健康備註', hint: '例如高血壓、膝蓋不好', multiline: true),
            _text('medication', '用藥備註', hint: '例如早餐後一顆降血壓藥', multiline: true),
            const SizedBox(height: 16),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('讓語音助理參考'),
              subtitle: const Text('開啟後，語音對話時會把以上資料（包含健康和用藥備註）傳給 OpenAI 語音服務，'
                  '讓回答和查詢配合使用者的住處和生活背景。找附近的地方時，網路搜尋只會帶到住址的路段（不含巷弄門牌），不會帶姓名、電話或病名。'),
              value: _share,
              onChanged: (value) => setState(() {
                _share = value;
                _changed = true;
              }),
            ),
            if (_problem case final problem?)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(problem, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ),
            const SizedBox(height: 16),
            FilledButton(onPressed: _save, child: const Text('儲存')),
          ],
        ),
      ),
    ),
  );
}
