part of '../pairing_page.dart';

/// Weather city, slideshow and diagnostics on the companion.
extension _CompanionExtras on _PairingPageState {
  Future<String?> _chooseWeatherPlace() async {
    var query = '';
    final search = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('搜尋天氣城市'),
        content: TextField(
          onChanged: (text) => query = text.trim(),
          onSubmitted: (text) => Navigator.pop(dialogContext, text.trim()),
          decoration: const InputDecoration(hintText: '輸入平板所在城市，例如東京'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, query), child: const Text('搜尋')),
        ],
      ),
    );
    if (!mounted || !_settingsOpen || search == null) return null;
    if (search.length < 2 || search.length > 80) return '請輸入 2 到 80 個字元的城市名稱。';
    final places = await findWeatherPlaces(search);
    if (!mounted || !_settingsOpen) return null;
    if (places.isEmpty) return '找不到這個城市，請試試附近城市或英文名稱。';
    final place = await showDialog<WeatherPlace>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('選擇天氣城市'),
        children: [
          for (final place in places)
            SimpleDialogOption(onPressed: () => Navigator.pop(context, place), child: Text(place.name)),
        ],
      ),
    );
    if (!mounted || !_settingsOpen || place == null) return null;
    await _storage.write(key: _PairingPageState._weatherPlaceKey, value: jsonEncode(place.toJson()));
    if (mounted) _setState(() => _weatherPlace = place);
    return '';
  }

  Future<void> _readSlideshow([String method = 'slideshowSettings', Object? arguments]) async {
    try {
      final raw = await CompanionPortal.channel.invokeMapMethod<Object?, Object?>(method, arguments);
      if (!mounted || raw == null) return;
      final photos = (raw['photos'] as List<Object?>).cast<String>();
      _setState(() {
        _slideshow = SlideshowSettings.fromMap(raw);
        if (!listEquals(_slideshowPhotos, photos)) {
          _slideshowPhotos = photos;
        }
        _slideshowDocked = raw['docked'] == true;
        _slideshowCanWake = raw['canAutoWake'] == true;
        _slideshowExactAlarmAllowed = raw['exactAlarmAllowed'] == true;
      });
    } on MissingPluginException {
      if (method != 'slideshowSettings') rethrow;
    } on PlatformException {
      if (method != 'slideshowSettings') rethrow;
    }
  }

  Future<void> _reportSlideshow(String operation, [Object? value]) async {
    try {
      await CompanionPortal.channel.invokeMethod<void>(operation, value);
    } on PlatformException {
      // The activity can detach before reporting the slideshow change.
    } on MissingPluginException {
      // The background engine has no slideshow window.
    }
  }

  Future<String?> _pickSlideshowPhotos() async {
    Map<String, int>? result;
    try {
      result = await CompanionPortal.channel.invokeMapMethod<String, int>('pickSlideshowPhotos');
    } on PlatformException {
      return '無法匯入照片。請確認網路連線，或試試平板上的照片。';
    }
    if (result == null || !mounted) return null;
    await _readSlideshow();
    final saved = result['saved'];
    final selected = result['selected'];
    return saved == selected ? '' : '已匯入 $saved 張照片，共選取 $selected 張。';
  }

  Future<String?> _clearSlideshowPhotos() async {
    final clear = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清除幻燈片播放清單？'),
        content: const Text('會移除我在的播放副本，Google 相簿及原始照片會保留。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('清除')),
        ],
      ),
    );
    if (clear != true || !mounted || !_settingsOpen) return null;
    await _readSlideshow('clearSlideshowPhotos');
    return null;
  }

  Future<void> _showWakeDiagnostics() async {
    String? trace;
    try {
      trace = await _PairingPageState._incomingCallChannel.invokeMethod<String>('wakeDiagnostics');
    } on PlatformException {
      trace = '無法讀取來電紀錄。';
    }
    if (!mounted || !_settingsOpen) return;
    String? recovery;
    try {
      recovery = await CompanionPortal.channel.invokeMethod<String>('recoveryTrace')
          .timeout(const Duration(seconds: 3));
    } catch (_) {
      // Older or unattached Android hosts may not expose the native trace.
    }
    if (!mounted || !_settingsOpen) return;
    final message = [
      if (trace?.isNotEmpty == true) trace!,
      if (recovery?.isNotEmpty == true) '最近啟動與更新紀錄\n$recovery',
    ].join('\n\n');
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('陪伴端診斷'),
        content: SingleChildScrollView(
          child: SelectableText(
            message.isEmpty ? '尚無背景來電紀錄。' : message,
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('關閉')),
        ],
      ),
    );
  }

  Future<void> _showFamilyDiagnostics() async {
    var text = '尚無 Android 異常結束紀錄。';
    try {
      final snapshot = await CompanionPortal.channel.invokeMapMethod<String, dynamic>(
        'diagnosticSnapshot', {'afterAnr': 0},
      ).timeout(const Duration(seconds: 5));
      final exits = (snapshot?['exits'] as List? ?? const []).whereType<Map>();
      final anr = snapshot?['anr'];
      final lines = <String>[];
      for (final exit in exits) {
        final time = exit['time'];
        if (time is! int) continue;
        final kind = exit['kind'];
        final date = DateTime.fromMillisecondsSinceEpoch(time).toLocal();
        lines.add('${date.toString().split('.').first} · $kind');
        if (anr is Map && anr['time'] == time) lines.add('  分類 ${anr['stage']}');
      }
      if (lines.isNotEmpty) text = lines.join('\n');
      final trace = snapshot?['familyCallTrace'];
      if (trace is String && trace.isNotEmpty) {
        text = '$text\n\n最近掛斷紀錄\n$trace';
      }
    } catch (_) {
      text = '暫時無法讀取 Android 診斷，請稍後再試。';
    }
    if (!mounted || !_settingsOpen) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('家人端診斷'),
        content: SingleChildScrollView(child: SelectableText(text)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('關閉')),
        ],
      ),
    );
  }
}
