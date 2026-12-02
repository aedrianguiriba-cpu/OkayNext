import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Color;
import 'package:http/http.dart' as http;
import '../utils/reload_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/ableton_state.dart';
import '../services/ableton_service.dart';

class AbletonProvider extends ChangeNotifier {
  final AbletonService _service;

  AbletonState _state = const AbletonState();
  String _host = '';
  int _port = 9000;

  // Performance navigation — which locator is selected by the user
  int? _selectedIndex;

  // When the user explicitly navigates (Next/Previous/tap), we lock the
  // selection to this name until Ableton confirms the jump. This prevents
  // a late-arriving position broadcast (still reporting the old locator)
  // from overwriting the explicit choice before the jump lands.
  String? _pendingLocatorName;

  // Custom display order — list of locator names in user-defined sequence
  List<String> _locatorOrder = [];

  // Songs excluded from the active setlist (see LocatorGroupsProvider)
  Set<String> _hiddenNames = {};

  // Read-only monitor (browser): the setlist the PC app published to Ableton.
  // When set, only these songs are shown, in this order.
  Set<String>? _remoteVisible;

  // Last setlist sent to Python (to avoid redundant sends)
  List<String> _lastSentSetlist = [];

  // Safety timer: clears _pendingLocatorName if Ableton never confirms the jump
  Timer? _pendingClearTimer;

  // Set to true when Flutter's stop() is pressed. Python's stop handler jumps
  // the playhead back to _active_name (possibly a different song) within
  // milliseconds; _postStopTimer releases the block after 800 ms so that
  // session-view clips, a subsequent Ableton play, or any other advance still
  // triggers auto-follow without waiting for Flutter's play button.
  bool _blockAutoFollowWhenStopped = false;
  Timer? _postStopTimer;

  // Optimistic states — set immediately on tap, cleared once server confirms
  bool? _localLoopEnabled;
  bool? _localIsPlaying;

  AbletonProvider(this._service) {
    _service.stateStream.listen(_onStateUpdate);
    if (_service.readOnly) {
      _service.setlistStream.listen(_onRemoteSetlist);
      _service.onControlSent = _touchControl;
      _startControlStatusPolling();
    }
    _init();
  }

  // ── Phone page: control permission ────────────────────────────────────────

  bool _controlAllowed = false;
  bool _controlUnlocked = false;

  /// Which build of the page this tab loaded (as reported by the PC). If the
  /// PC later reports a different one, this tab is out of date and reloads.
  String? _pageBuild;

  /// Scenes the PC app offers: each {name, setlist}; and the one that is on.
  List<({String name, String? setlist})> _scenes = const [];
  int? _activeScene;
  List<({String name, String? setlist})> get scenes => _scenes;
  int? get activeScene => _activeScene;

  /// Phone: switch the PC app to scene [index] (needs the controls unlocked).
  void selectScene(int index) {
    if (!_controlUnlocked || index < 0 || index >= _scenes.length) return;
    if (_scenes[index].setlist == null) return; // nothing assigned
    _touchControl();
    _service.selectScene(index);
    _activeScene = index; // shown at once; the PC's answer confirms it
    notifyListeners();
    Future<void>.delayed(const Duration(milliseconds: 700), _checkControlAllowed);
    Future<void>.delayed(const Duration(milliseconds: 2000), _checkControlAllowed);
  }

  /// Folder colors of songs, as set on the PC (name -> color).
  Map<String, Color> _songColors = const {};
  Color? remoteSongColor(String name) => _songColors[name];

  Timer? _statusTimer;
  Timer? _relockTimer;

  /// The PC app allows this phone to control (switch on + this page came from
  /// the QR link).
  bool get controlAllowed => _controlAllowed;

  /// The user has unlocked the controls on this phone.
  bool get controlUnlocked => _controlUnlocked;

  void _startControlStatusPolling() {
    // The first check runs from _init, once the access key is known.
    _statusTimer = Timer.periodic(
        const Duration(seconds: 5), (_) => _checkControlAllowed());
  }

  Future<void> _checkControlAllowed() async {
    var allowed = false;
    try {
      final key = _service.accessKey ?? '';
      final uri = Uri.base.replace(
        path: '/api/status',
        queryParameters: key.isEmpty ? null : {'key': key},
        fragment: '',
      );
      final r = await http.get(uri).timeout(const Duration(seconds: 4));
      final body = jsonDecode(r.body) as Map;
      allowed = r.statusCode == 200 && body['control'] == true;
      _readScenes(body);
      final build = body['build']?.toString();
      if (build != null && build != '0') {
        if (_pageBuild == null) {
          _pageBuild = build;
        } else if (build != _pageBuild) {
          reloadPage(); // the PC has a newer page than this tab is running
        }
      }
    } catch (_) {}
    if (allowed != _controlAllowed) {
      _controlAllowed = allowed;
      if (!allowed) _setUnlocked(false);
      notifyListeners();
    }
  }

  void _readScenes(Map body) {
    final raw = body['scenes'];
    final list = <({String name, String? setlist})>[];
    if (raw is List) {
      for (final e in raw) {
        if (e is Map) {
          list.add((
            name: e['name']?.toString() ?? '',
            setlist: e['setlist']?.toString(),
          ));
        }
      }
    }
    final sc = body['songColors'];
    final colors = <String, Color>{};
    if (sc is Map) {
      sc.forEach((k, v) {
        if (v is int) colors[k.toString()] = Color(v);
      });
    }
    var colorsChanged = colors.length != _songColors.length;
    for (final e in colors.entries) {
      if (_songColors[e.key] != e.value) colorsChanged = true;
    }
    if (colorsChanged) {
      _songColors = colors;
      notifyListeners();
    }
    final a = body['activeScene'];
    final active = a is int ? a : null;
    var changed = active != _activeScene || list.length != _scenes.length;
    for (var i = 0; !changed && i < list.length; i++) {
      changed = list[i] != _scenes[i];
    }
    if (changed) {
      _scenes = list;
      _activeScene = active;
      notifyListeners();
    }
  }

  void _setUnlocked(bool unlock) {
    _controlUnlocked = unlock;
    _service.controlUnlocked = unlock;
    _relockTimer?.cancel();
    _relockTimer = null; // stays unlocked until the user locks it
  }

  /// Lock/unlock the phone's controls. Unlocking only works when allowed, and
  /// stays unlocked until it is locked again (or the control switch goes off).
  void setControlUnlocked(bool unlock) {
    if (unlock && !_controlAllowed) return;
    _setUnlocked(unlock);
    notifyListeners();
  }

  void _touchControl() {
    if (_controlUnlocked) _setUnlocked(true); // restarts the idle timer
  }

  /// Browser monitor: follow the PC app's setlist (songs and order) instead
  /// of Ableton's raw locator order.
  void _onRemoteSetlist(List<String> names) {
    if (names.isEmpty) return;
    _locatorOrder = List<String>.from(names);
    _remoteVisible = names.toSet();
    notifyListeners();
  }

  void _onStateUpdate(AbletonState s) {
    final prevProject = _state.projectName;
    _state = s;

    if (s.projectName != null && s.projectName != prevProject) {
      _selectedIndex = null;
      _locatorOrder = [];
      _lastSentSetlist = [];
    }
    _syncOrder(s.locators);

    final orderedNames = locators.map((l) => l.name).toList();
    if (!_listEquals(orderedNames, _lastSentSetlist)) {
      _lastSentSetlist = orderedNames;
      _service.setSetlist(orderedNames);
    }

    // Follow Ableton's position, but honour explicit user navigation:
    // if the user pressed Next/Previous, hold the selection until Ableton
    // confirms the jump (currentLocatorName matches what we jumped to).
    // _blockAutoFollowWhenStopped is set by stop() and cleared by play(); it
    // blocks the one or two position messages Python sends after stop (jump-back
    // to _active_name) without blocking session-view clips or MIDI-triggered
    // advances.
    if (s.isPlaying) _blockAutoFollowWhenStopped = false;
    if (s.currentLocatorName != null) {
      if (_pendingLocatorName != null) {
        if (s.currentLocatorName == _pendingLocatorName) {
          _pendingClearTimer?.cancel();
          _pendingClearTimer = null;
          _pendingLocatorName = null; // jump confirmed, resume auto-follow
        }
        // else: still waiting for confirmation — don't touch _selectedIndex
      } else if (!_blockAutoFollowWhenStopped) {
        // Auto-follow: update the display whenever the locator changes and we're
        // not in the post-stop window (where Python jumps back to _active_name).
        final idx = locators.indexWhere((l) => l.name == s.currentLocatorName);
        if (idx != -1) _selectedIndex = idx;
      }
    }

    if (_selectedIndex == null &&
        s.currentLocatorName == null &&
        locators.isNotEmpty) {
      _selectedIndex = 0;
      // A phone never picks the active song on its own, only on a tap.
      if (!_service.readOnly) _service.setActiveSong(locators[0].name);
    }

    if (_localLoopEnabled != null && s.loopEnabled == _localLoopEnabled) {
      _localLoopEnabled = null;
    }
    if (_localIsPlaying != null && s.isPlaying == _localIsPlaying) {
      _localIsPlaying = null;
    }

    notifyListeners();
  }

  bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _syncOrder(List<AbletonLocator> incoming) {
    if (_locatorOrder.isEmpty) return;
    _locatorOrder = _locatorOrder
        .where((n) => incoming.any((l) => l.name == n))
        .toList();
    for (final loc in incoming) {
      if (!_locatorOrder.contains(loc.name)) _locatorOrder.add(loc.name);
    }
  }

  AbletonState get state => _state;
  bool get loopEnabled => _localLoopEnabled ?? _state.loopEnabled;
  bool get isPlaying => _localIsPlaying ?? _state.isPlaying;
  String get host => _host;
  int get port => _port;
  bool get isConnected => _state.connectionStatus == ConnectionStatus.connected;

  List<AbletonLocator> get locators {
    final raw = _state.locators
        .where((l) =>
            !_hiddenNames.contains(l.name) &&
            (_remoteVisible == null || _remoteVisible!.contains(l.name)))
        .toList();
    if (_locatorOrder.isEmpty) return raw;
    final ordered = <AbletonLocator>[];
    for (final name in _locatorOrder) {
      try {
        ordered.add(raw.firstWhere((l) => l.name == name));
      } catch (_) {}
    }
    for (final loc in raw) {
      if (!ordered.any((l) => l.name == loc.name)) ordered.add(loc);
    }
    return ordered;
  }

  List<AbletonTrack> get tracks => _state.tracks;

  /// Directly set the locator order (e.g. after group reorder).
  /// [hidden] are songs excluded from the active setlist; they're dropped from
  /// [locators] and never sent to Ableton's navigation list.
  void setLocatorOrder(List<String> orderedNames,
      {Set<String> hidden = const {}}) {
    // When songs are added/removed from the setlist the indices shift, so
    // keep the same song selected by name rather than by position.
    final hiddenChanged = !setEquals(_hiddenNames, hidden);
    final keepName =
        hiddenChanged && _selectedIndex != null ? selectedLocator?.name : null;
    _hiddenNames = Set<String>.of(hidden);

    _locatorOrder = List<String>.from(orderedNames);
    _lastSentSetlist = _locatorOrder;
    _service.setSetlist(_locatorOrder);
    if (hiddenChanged && _selectedIndex != null) {
      final i =
          keepName == null ? -1 : locators.indexWhere((l) => l.name == keepName);
      _selectedIndex = i == -1 ? 0 : i;
    }
    // The initialization fallback in _onStateUpdate runs before groups load,
    // so it may have told Python the wrong active song (Ableton's first
    // locator by position rather than the user's first group song).
    // When the correct order arrives for the first time and the display is
    // still at the default position (index 0), re-send the correct first song
    // so Python's _active_name is updated before the user presses play.
    if (_selectedIndex == 0 && orderedNames.isNotEmpty) {
      _service.setActiveSong(orderedNames[0]);
    }
    notifyListeners();
  }

  /// Called after switching setlists: select the song Ableton is on if it's in
  /// the new setlist, otherwise its first song, and tell Ableton.
  void selectStartOfSetlist() {
    _pendingClearTimer?.cancel();
    _pendingClearTimer = null;
    _pendingLocatorName = null;
    final list = locators;
    if (list.isEmpty) {
      _selectedIndex = null;
    } else {
      _selectedIndex = currentLocatorIndex ?? 0;
      _service.setActiveSong(list[_selectedIndex!].name);
    }
    notifyListeners();
  }

  void reorderLocators(int oldIndex, int newIndex) {
    if (newIndex > oldIndex) newIndex--;
    final current = List<AbletonLocator>.from(locators);
    final moved = current.removeAt(oldIndex);
    current.insert(newIndex, moved);
    _locatorOrder = current.map((l) => l.name).toList();
    if (_selectedIndex == oldIndex) {
      _selectedIndex = newIndex;
    } else if (_selectedIndex != null) {
      if (oldIndex < _selectedIndex! && newIndex >= _selectedIndex!) {
        _selectedIndex = _selectedIndex! - 1;
      } else if (oldIndex > _selectedIndex! && newIndex <= _selectedIndex!) {
        _selectedIndex = _selectedIndex! + 1;
      }
    }
    final orderedNames = locators.map((l) => l.name).toList();
    _lastSentSetlist = orderedNames;
    _service.setSetlist(orderedNames);
    notifyListeners();
  }

  int? get currentLocatorIndex {
    final name = _state.currentLocatorName;
    if (name == null) return null;
    final idx = locators.indexWhere((l) => l.name == name);
    return idx == -1 ? null : idx;
  }

  int? get selectedIndex => _selectedIndex ?? currentLocatorIndex;

  AbletonLocator? get selectedLocator {
    final idx = selectedIndex;
    if (idx == null || idx >= locators.length) return null;
    return locators[idx];
  }

  /// Time signature parsed from the active locator's name, e.g. "Verse 6/8"
  /// returns (6, 8). Returns null if the name contains no N/D pattern.
  /// This is the only reliable source for per-section time signatures because
  /// Ableton's Python API does not update signature_numerator from arrangement
  /// Time Signature Markers during playback.
  (int, int)? get locatorTimeSig {
    final name = selectedLocator?.name ?? _state.currentLocatorName;
    return _sigFromName(name);
  }

  static (int, int)? _sigFromName(String? name) {
    if (name == null) return null;
    final m = RegExp(r'(\d+)/(\d+)').firstMatch(name);
    if (m == null) return null;
    final n = int.tryParse(m.group(1)!);
    final d = int.tryParse(m.group(2)!);
    if (n != null && n > 0 && d != null && d > 0) return (n, d);
    return null;
  }

  /// The time signature to show and count beats in. Priority:
  ///  1. the signature the user set for the active locator ([userSig]),
  ///  2. one written in the locator's name ("Verse 6/8"),
  ///  3. Ableton's live signature.
  /// While playing, the locator that is actually playing is the active one;
  /// otherwise it is the selected locator.
  (int, int) effectiveTimeSig((int, int)? Function(String?) userSig) {
    final name = (isPlaying ? _state.currentLocatorName : null) ??
        selectedLocator?.name ??
        _state.currentLocatorName;
    return userSig(name) ??
        _sigFromName(name) ??
        (_state.timeSigNumerator, _state.timeSigDenominator);
  }

  AbletonLocator? get nextLocator {
    final idx = selectedIndex;
    if (idx == null) return locators.isNotEmpty ? locators[0] : null;
    if (idx + 1 >= locators.length) return null;
    return locators[idx + 1];
  }

  AbletonLocator? get previousLocator {
    final idx = selectedIndex;
    if (idx == null || idx == 0) return null;
    return locators[idx - 1];
  }

  void selectLocator(int index) {
    _selectedIndex = index;
    final name = locators[index].name;
    _pendingLocatorName = name; // hold selection until Ableton confirms jump
    _pendingClearTimer?.cancel();
    // If Ableton never confirms the jump (e.g. race condition), release the
    // guard after 1.5 s so auto-follow can resume normally during playback.
    _pendingClearTimer = Timer(const Duration(milliseconds: 1500), () {
      if (_pendingLocatorName != null) {
        _pendingLocatorName = null;
        notifyListeners();
      }
    });
    notifyListeners();
    _service.jumpToLocator(name);
    _service.setActiveSong(name);
  }

  bool goToNext() {
    final idx = selectedIndex ?? -1;
    final next = idx + 1;
    if (next >= locators.length) return false;
    selectLocator(next);
    return true;
  }

  bool goToPrevious() {
    final idx = selectedIndex ?? 0;
    if (idx <= 0) return false;
    selectLocator(idx - 1);
    return true;
  }

  // ── Connection ────────────────────────────────────────────────────────

  Future<void> _init() async {
    final prefs = await SharedPreferences.getInstance();
    if (kIsWeb) {
      // The monitor: the page's own address is where Ableton is reached (the
      // monitor server forwards the connection). ?host=…&port=… overrides it.
      // Saved values are ignored so a stale entry can't break a fresh scan.
      final q = Uri.base.queryParameters;
      // The QR link carries the access key. Remember it on this phone, so
      // opening the page later without it (home-screen shortcut, bookmark of
      // the bare address) keeps working. A newer link replaces the old key.
      var key = q['key'];
      try {
        if (key != null && key.isNotEmpty) {
          await prefs.setString('monitor_access_key', key);
        } else {
          key = prefs.getString('monitor_access_key');
        }
      } catch (_) {}
      _service.accessKey = key;
      _host = q['host'] ?? _defaultHost;
      _port = int.tryParse(q['port'] ?? '') ?? _defaultPort;
    } else {
      _host = prefs.getString('ableton_host') ?? _defaultHost;
      _port = prefs.getInt('ableton_port') ?? 9000;
    }
    notifyListeners();
    _service.connect(_host, _port);
    if (_service.readOnly) _checkControlAllowed();
  }

  /// In a browser the app is served by the same PC that runs Ableton, so the
  /// page's own host is the right default (not 127.0.0.1, which on a phone
  /// would mean the phone itself).
  static String get _defaultHost {
    if (kIsWeb && Uri.base.host.isNotEmpty) return Uri.base.host;
    return '127.0.0.1';
  }

  /// In a browser, the port the page was served from (the monitor server also
  /// forwards the Ableton connection there); otherwise Ableton's own 9000.
  static int get _defaultPort {
    if (kIsWeb && Uri.base.hasPort && Uri.base.port > 0) return Uri.base.port;
    return 9000;
  }

  Future<void> _saveSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ableton_host', _host);
    await prefs.setInt('ableton_port', _port);
  }

  Future<void> saveSettings(String host, int port) async {
    _host = host;
    _port = port;
    notifyListeners();
    if (!kIsWeb) await _saveSettings(); // the monitor never persists these
    _service.connect(_host, _port);
  }

  void connect() => _service.connect(_host, _port);
  void disconnect() => _service.disconnect();
  void play() {
    _postStopTimer?.cancel();
    _postStopTimer = null;
    _blockAutoFollowWhenStopped = false; // resume auto-follow on play
    _localIsPlaying = true;
    notifyListeners();
    // Sync Python's active locator before playing so it doesn't jump back to
    // a stale position (e.g. after clicking Next while playing).
    final sel = selectedLocator;
    if (sel != null) _service.setActiveSong(sel.name);
    _service.play();
  }
  void stop() {
    // Guard: if already stopped, don't send another stop — Ableton would
    // reset the playhead to position 0 on a second stop command.
    final alreadyStopped = !(_localIsPlaying ?? _state.isPlaying);
    if (alreadyStopped) return;
    _localIsPlaying = false;
    // Block auto-follow briefly. Python's stop handler jumps the playhead to
    // _active_name (may be a different song); the 800 ms timer lets that
    // jump-back position land and be ignored, then releases the block so that
    // any subsequent Ableton play or session-view clip triggers auto-follow.
    _postStopTimer?.cancel();
    _blockAutoFollowWhenStopped = true;
    _postStopTimer = Timer(const Duration(milliseconds: 800), () {
      _blockAutoFollowWhenStopped = false;
      _postStopTimer = null;
      notifyListeners();
    });
    _pendingClearTimer?.cancel();
    _pendingClearTimer = null;
    _pendingLocatorName = null;
    notifyListeners();
    _service.stop();
  }
  void record() => _service.record();
  void setBpm(double bpm) => _service.setBpm(bpm);
  void setLoop(bool enabled) {
    _localLoopEnabled = enabled;
    notifyListeners();
    _service.setLoop(enabled);
  }
  void sendDebug() => _service.sendDebug();
  Stream<Map<String, dynamic>> get debugStream => _service.debugStream;
  Stream<Map<String, dynamic>> get volLabelStream => _service.volLabelStream;
  Stream<String> get masterVolLabelStream => _service.masterVolLabelStream;
  Stream<String> get cueVolLabelStream => _service.cueVolLabelStream;
  void setMasterVolume(double volume) => _service.setMasterVolume(volume);
  void setCueVolume(double volume) => _service.setCueVolume(volume);
  void getVolLabel(int index, double volume) => _service.getVolLabel(index, volume);
  void muteTrack(int index) => _service.muteTrack(index);
  void setTrackVolume(int index, double volume) =>
      _service.setTrackVolume(index, volume);
  void soloTrack(int index) => _service.soloTrack(index);
  void refresh() => _service.refreshState();
  void jumpToBar(int bar) => _service.jumpToBar(bar);

  @override
  void dispose() {
    _statusTimer?.cancel();
    _relockTimer?.cancel();
    _pendingClearTimer?.cancel();
    _postStopTimer?.cancel();
    _service.dispose();
    super.dispose();
  }
}
