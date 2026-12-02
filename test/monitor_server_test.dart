// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:setlistmanager/services/monitor_client.dart';
import 'package:setlistmanager/services/monitor_server_io.dart';

/// A stand-in Ableton that records the `type` of every message it receives.
class FakeAbleton {
  late HttpServer server;
  final received = <String>[];
  final requestPaths = <String>[];
  final rawBytes = <int>[];

  Future<void> start(int port) async {
    server = await HttpServer.bind('127.0.0.1', port);
    server.listen((req) async {
      requestPaths.add(req.uri.toString());
      final ws = await WebSocketTransformer.upgrade(req);
      ws.add(jsonEncode({'type': 'hello', 'from': 'fake-ableton'}));
      ws.listen((m) {
        try {
          received.add((jsonDecode(m as String) as Map)['type'] as String);
        } catch (_) {
          received.add('<undecodable>');
        }
      });
    });
  }
}

Uint8List maskedFrame(int firstByte, List<int> payload) {
  final key = [0x11, 0x22, 0x33, 0x44];
  final b = BytesBuilder();
  b.addByte(firstByte);
  final len = payload.length;
  if (len < 126) {
    b.addByte(0x80 | len);
  } else {
    b.addByte(0x80 | 126);
    b.addByte(len >> 8);
    b.addByte(len & 0xFF);
  }
  b.add(key);
  for (var i = 0; i < len; i++) {
    b.addByte(payload[i] ^ key[i % 4]);
  }
  return b.toBytes();
}

Uint8List textFrame(String s, {bool fin = true}) =>
    maskedFrame((fin ? 0x80 : 0x00) | 0x1, utf8.encode(s));

void main() {
  late FakeAbleton fake;
  late MonitorServer monitor;
  const monitorPort = 18091, abletonPort = 18766;

  setUpAll(() async {
    fake = FakeAbleton();
    await fake.start(abletonPort);
    monitor = MonitorServer.custom(
      port: monitorPort,
      abletonPort: abletonPort,
      webRoot: Directory('build/web'),
    );
    expect(await monitor.start(), isTrue, reason: monitor.error);
  });

  tearDownAll(() async {
    await monitor.stop();
    await fake.server.close(force: true);
  });

  final haveWebBuild = File('build/web/index.html').existsSync();

  test('serves the web page and keeps files inside the web root', skip: haveWebBuild ? null : 'run flutter build web first', () async {
    final c = HttpClient();
    Future<HttpClientResponse> get(String path) async {
      final req = await c.getUrl(Uri.parse('http://127.0.0.1:$monitorPort$path'));
      return req.close();
    }

    final index = await get('/');
    expect(index.statusCode, 200);
    final body = await utf8.decodeStream(index);
    expect(body, contains('<html'));
    print('GET /               -> 200 (${body.length} bytes)');

    final js = await get('/main.dart.js');
    expect(js.statusCode, 200);
    expect(js.headers.contentType?.mimeType, 'application/javascript');
    await js.drain();
    print('GET /main.dart.js   -> 200 application/javascript');

    for (final evil in [
      '/../pubspec.yaml',
      '/%2e%2e/pubspec.yaml',
      '/..%5Cpubspec.yaml',
      '/..%2F..%2FWindows/win.ini',
      '/nope.html',
    ]) {
      final r = await get(evil);
      expect(r.statusCode, 404, reason: evil);
      await r.drain();
    }
    print('path traversal attempts (5) -> all 404');

    final post = await (await c.postUrl(Uri.parse('http://127.0.0.1:$monitorPort/')))
        .close();
    expect(post.statusCode, 405);
    await post.drain();
    print('POST /              -> 405');
    c.close();
  });

  test('phone can read, but no command ever reaches Ableton', () async {
    fake.received.clear();
    final ws = await WebSocket.connect('ws://127.0.0.1:$monitorPort');
    final fromAbleton = <String>[];
    ws.listen((m) => fromAbleton.add(m as String));

    // Ableton -> phone still works.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fromAbleton.any((m) => m.contains('fake-ableton')), isTrue);
    print('Ableton -> phone: received "hello" through the monitor');

    // Allowed queries.
    for (final t in ['get_state', 'get_locators', 'get_tracks', 'ping']) {
      ws.add(jsonEncode({'type': t}));
    }
    // Every command the app can send, plus some sneaky ones.
    final blocked = [
      'play', 'stop', 'record', 'set_bpm', 'set_setlist', 'set_active_song',
      'enable_loop', 'disable_loop', 'jump_to_bar', 'jump_to_locator',
      'mute_track', 'solo_track', 'set_master_volume', 'set_cue_volume',
      'set_track_volume', 'debug', 'set_midi_mappings', 'start_midi_learn',
      'set_midi_device', 'clear_debug_log',
      'get_midi_mappings', // a read, but not on the monitor's allow-list
      'GET_STATE', 'get_state ', ' get_state', 'get_state\u0000',
    ];
    for (final t in blocked) {
      ws.add(jsonEncode({'type': t, 'volume': 1.0, 'name': 'x', 'bar': 1}));
    }
    ws.add(jsonEncode({'no_type': true}));
    ws.add(jsonEncode({'type': 5}));
    ws.add(jsonEncode([1, 2, 3]));
    ws.add('not json at all');
    ws.add(Uint8List.fromList(utf8.encode(jsonEncode({'type': 'play'})))); // binary frame

    await Future<void>.delayed(const Duration(milliseconds: 600));
    await ws.close();

    print('reached Ableton: ${fake.received}');
    expect(fake.received, ['get_state', 'get_locators', 'get_tracks', 'ping']);
    print('${blocked.length + 5} command/odd messages sent -> 0 reached Ableton');
  });

  test('raw frames: fragmented, oversized and mixed are all handled safely',
      () async {
    fake.received.clear();
    final sock = await Socket.connect('127.0.0.1', monitorPort);
    final key = base64.encode(List<int>.generate(16, (_) => Random().nextInt(256)));
    sock.add(latin1.encode('GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n'
        'Connection: Upgrade\r\nSec-WebSocket-Key: $key\r\n'
        'Sec-WebSocket-Version: 13\r\n\r\n'));
    await Future<void>.delayed(const Duration(milliseconds: 400));

    // A command split into two fragments (FIN=0 text, then FIN=1 continuation).
    sock.add(textFrame('{"type":"pl', fin: false));
    sock.add(maskedFrame(0x80 | 0x0, utf8.encode('ay"}')));
    // An allowed query split across TCP packets (partial frame delivery).
    final q = textFrame('{"type":"get_state"}');
    sock.add(q.sublist(0, 5));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    sock.add(q.sublist(5));
    // Two frames in one packet: a command then a query.
    final both = BytesBuilder()
      ..add(textFrame('{"type":"stop"}'))
      ..add(textFrame('{"type":"get_tracks"}'));
    sock.add(both.toBytes());
    // Oversized frame (> 64 KB) with a command inside.
    sock.add(textFrame('{"type":"play","pad":"${'a' * 70000}"}'));

    await Future<void>.delayed(const Duration(milliseconds: 600));
    sock.destroy();
    print('reached Ableton: ${fake.received}');
    expect(fake.received, ['get_state', 'get_tracks']);
  });


  group('device names', () {
    const cases = {
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1':
          ('iPhone · Safari', DeviceKind.phone),
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CriOS/124.0.6367.88 Mobile/15E148 Safari/604.1':
          ('iPhone · Chrome', DeviceKind.phone),
      'Mozilla/5.0 (iPad; CPU OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1':
          ('iPad · Safari', DeviceKind.tablet),
      'Mozilla/5.0 (Linux; Android 13; SM-S908B) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36':
          ('Android phone (SM-S908B) · Chrome', DeviceKind.phone),
      'Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36':
          ('Android phone · Chrome', DeviceKind.phone),
      'Mozilla/5.0 (Linux; Android 13; SM-X700) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36':
          ('Android tablet (SM-X700) · Chrome', DeviceKind.tablet),
      'Mozilla/5.0 (Linux; Android 14; SAMSUNG SM-A546B) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/24.0 Chrome/117.0.0.0 Mobile Safari/537.36':
          ('Android phone (SAMSUNG SM-A546B) · Samsung Internet', DeviceKind.phone),
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36 Edg/124.0.0.0':
          ('Windows PC · Edge', DeviceKind.computer),
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15':
          ('Mac · Safari', DeviceKind.computer),
      'Mozilla/5.0 (X11; Linux x86_64; rv:125.0) Gecko/20100101 Firefox/125.0':
          ('Linux PC · Firefox', DeviceKind.computer),
      '': ('Unknown device', DeviceKind.unknown),
    };
    test('real browser strings are named sensibly', () {
      cases.forEach((ua, want) {
        expect(describeDevice(ua), want.$1, reason: ua);
        expect(deviceKind(ua), want.$2, reason: ua);
        print('  ${want.$1.padRight(52)} <- ${ua.isEmpty ? '(empty)' : ua.substring(0, ua.length.clamp(0, 52))}');
      });
      expect(describeDevice('anything', isThisPc: true), 'This PC');
    });

    test('"connected for" text', () {
      final t = DateTime(2026, 1, 1, 12);
      expect(connectedFor(t, t.add(const Duration(seconds: 3))), 'just now');
      expect(connectedFor(t, t.add(const Duration(seconds: 42))), '42 s');
      expect(connectedFor(t, t.add(const Duration(minutes: 7))), '7 min');
      expect(connectedFor(t, t.add(const Duration(hours: 1, minutes: 5))), '1 h 05 min');
    });
  });

  test('the server lists devices as they connect and leave', () async {
    final m = MonitorServer.custom(
        port: 18094, abletonPort: abletonPort, webRoot: Directory('build/web'));
    expect(await m.start(), isTrue);
    var changes = 0;
    final sub = m.changes.listen((_) => changes++);
    expect(m.clients, isEmpty);

    const iphone =
        'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1';
    const pixel =
        'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36';

    final a = await WebSocket.connect('ws://127.0.0.1:18094',
        headers: {'User-Agent': iphone});
    final b = await WebSocket.connect('ws://127.0.0.1:18094',
        headers: {'User-Agent': pixel});
    final c = await WebSocket.connect('ws://127.0.0.1:18094');
    for (final w in [a, b, c]) {
      w.listen((_) {});
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));

    print('connected: ${m.clients.map((x) => '${x.device} @ ${x.ip}').toList()}');
    expect(m.clients.length, 3);
    expect(m.clients.map((x) => x.device),
        containsAll(['This PC', 'This PC', 'This PC'])); // all from this machine
    expect(m.clients.every((x) => x.isThisPc), isTrue);
    expect(m.clients.map((x) => x.userAgent).toSet().length, 3);

    await a.close();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(m.clients.length, 2);
    print('one leaves -> ${m.clients.length} listed');

    await b.close();
    await c.close();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(m.clients, isEmpty);
    expect(changes, greaterThanOrEqualTo(6)); // 3 joins + 3 leaves
    print('all gone -> ${m.clients.length} listed; $changes change events');
    await sub.cancel();
    await m.stop();
  });


  group('phone control', () {
    const key = 'k3yfor8tests';
    const controlOk = [
      'play', 'stop', 'record', 'jump_to_locator', 'set_active_song',
      'enable_loop', 'disable_loop', 'set_master_volume', 'set_cue_volume',
    ];
    const stillBlocked = [
      'set_setlist', 'set_bpm', 'jump_to_bar', 'mute_track', 'solo_track',
      'set_track_volume', 'debug', 'set_midi_mappings', 'start_midi_learn',
      'set_midi_device', 'start_midi_monitor', 'clear_debug_log',
      'get_midi_mappings', 'get_debug_log', 'get_vol_label',
    ];

    late MonitorServer m;
    const port = 18095;

    setUp(() async {
      m = MonitorServer.custom(
          port: port, abletonPort: abletonPort, webRoot: Directory('build/web'));
      m.accessKey = key;
      expect(await m.start(), isTrue);
      fake.received.clear();
      fake.requestPaths.clear();
    });
    tearDown(() async => m.stop());

    /// Sends every command in [types] and returns what reached Ableton.
    Future<List<String>> send(String query, List<String> types,
        {bool unlock = true}) async {
      final ws = await WebSocket.connect('ws://127.0.0.1:$port/$query');
      ws.listen((_) {});
      if (unlock) ws.add(jsonEncode({'type': 'monitor_unlocked', 'value': true}));
      await Future<void>.delayed(const Duration(milliseconds: 250));
      fake.received.clear();
      for (final t in types) {
        ws.add(jsonEncode({'type': t, 'name': 'x', 'volume': 0.5}));
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await ws.close();
      return List.of(fake.received);
    }

    test('control OFF: even a phone with the key can only watch', () async {
      m.controlEnabled = false;
      expect(await send('?key=$key', [...controlOk, 'get_state']), ['get_state']);
      print('control off + key      -> only [get_state] reached Ableton');
    });

    test('control ON + key: exactly the control list passes', () async {
      m.controlEnabled = true;
      final got = await send('?key=$key', [...controlOk, ...stillBlocked, 'get_state']);
      expect(got, [...controlOk, 'get_state']);
      print('control on + key       -> ${controlOk.length} controls + get_state passed; '
          '${stillBlocked.length} others blocked');
    });

    test('control ON but no key / wrong key: still only watching', () async {
      m.controlEnabled = true;
      expect(await send('', [...controlOk, 'get_state']), ['get_state']);
      expect(await send('?key=wrong', [...controlOk, 'get_state']), ['get_state']);
      expect(await send('?key=${key}x', [...controlOk, 'get_state']), ['get_state']);
      expect(await send('?key=', [...controlOk, 'get_state']), ['get_state']);
      expect(await send('?KEY=$key', [...controlOk, 'get_state']), ['get_state']);
      print('control on, no/wrong key (5 variants) -> only [get_state] reached Ableton');
    });

    test('switching control off takes effect on an open connection', () async {
      m.controlEnabled = true;
      final ws = await WebSocket.connect('ws://127.0.0.1:$port/?key=$key');
      ws.listen((_) {});
      ws.add(jsonEncode({'type': 'monitor_unlocked', 'value': true}));
      await Future<void>.delayed(const Duration(milliseconds: 250));
      fake.received.clear();
      ws.add(jsonEncode({'type': 'play'}));
      await Future<void>.delayed(const Duration(milliseconds: 250));
      m.controlEnabled = false; // the PC user flips the switch
      ws.add(jsonEncode({'type': 'stop'}));
      ws.add(jsonEncode({'type': 'get_state'}));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await ws.close();
      expect(fake.received, ['play', 'get_state']);
      print('switch flipped mid-session -> [play] passed, later [stop] blocked');
    });

    test('the access key is not passed on to Ableton', () async {
      m.controlEnabled = true;
      await send('?key=$key', ['get_state']);
      expect(fake.requestPaths, isNotEmpty);
      expect(fake.requestPaths.every((p) => p == '/'), isTrue,
          reason: fake.requestPaths.toString());
      print('request line Ableton saw: ${fake.requestPaths.first}');
    });

    test('/api/status tells the page whether it may control', () async {
      Future<bool> status(String query) async {
        final c = HttpClient();
        final r = await (await c.getUrl(
                Uri.parse('http://127.0.0.1:$port/api/status$query')))
            .close();
        final body = jsonDecode(await utf8.decodeStream(r)) as Map;
        expect(r.headers.value('cache-control'), contains('no-store'));
        c.close();
        return body['control'] as bool;
      }

      m.controlEnabled = false;
      expect(await status('?key=$key'), isFalse);
      m.controlEnabled = true;
      expect(await status('?key=$key'), isTrue);
      expect(await status(''), isFalse);
      expect(await status('?key=nope'), isFalse);
      m.controlEnabled = false;
      expect(await status('?key=$key'), isFalse);
      print('/api/status: true only with switch ON and the right key');
    });

    test('a viewer and a controller side by side', () async {
      m.controlEnabled = true;
      final viewer = await WebSocket.connect('ws://127.0.0.1:$port/');
      final boss = await WebSocket.connect('ws://127.0.0.1:$port/?key=$key');
      viewer.listen((_) {});
      boss.listen((_) {});
      boss.add(jsonEncode({'type': 'monitor_unlocked', 'value': true}));
      viewer.add(jsonEncode({'type': 'monitor_unlocked', 'value': true})); // claims to be unlocked, but has no code
      await Future<void>.delayed(const Duration(milliseconds: 250));
      fake.received.clear();
      viewer.add(jsonEncode({'type': 'stop'}));
      boss.add(jsonEncode({'type': 'play'}));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(m.clients.where((c) => c.hasKey).length, 1);
      await viewer.close();
      await boss.close();
      expect(fake.received, ['play']);
      print('viewer sends stop -> dropped; controller sends play -> delivered');
    });

    group('scenes', () {
      final picked = <int>[];
      setUp(() {
        picked.clear();
        m.sceneSource = () => {
              'scenes': [
                {'name': 'Sunday', 'setlist': 'Main'},
                {'name': 'Youth', 'setlist': null},
              ],
              'active': 0,
            };
        m.onActivateScene = (i) async => picked.add(i);
      });

      Future<void> request(String query, Object index, {bool unlock = true}) async {
        final ws = await WebSocket.connect('ws://127.0.0.1:$port/$query');
        ws.listen((_) {});
        if (unlock) ws.add(jsonEncode({'type': 'monitor_unlocked', 'value': true}));
        await Future<void>.delayed(const Duration(milliseconds: 250));
        ws.add(jsonEncode({'type': 'monitor_scene', 'index': index}));
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await ws.close();
      }

      test('an unlocked phone with the code switches scene; Ableton never sees it',
          () async {
        await request('?key=$key', 1);
        expect(picked, [1]);
        expect(fake.received, isNot(contains('monitor_scene')));
      });

      test('no code, wrong code, or locked phone: ignored', () async {
        await request('', 1);
        await request('?key=wrong', 1);
        await request('?key=$key', 1, unlock: false);
        // a phone that reported "locked" explicitly
        final ws = await WebSocket.connect('ws://127.0.0.1:$port/?key=$key');
        ws.listen((_) {});
        ws.add(jsonEncode({'type': 'monitor_unlocked', 'value': false}));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        ws.add(jsonEncode({'type': 'monitor_scene', 'index': 0}));
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await ws.close();
        expect(picked.where((i) => i == 0), isEmpty);
        // (the unreported-lock phone is the old-page compat case: key only)
        expect(picked.length <= 1, isTrue);
      });

      test('a bad index is ignored', () async {
        await request('?key=$key', 'one');
        await request('?key=$key', -3);
        await request('?key=$key', 9999);
        await request('?key=$key', 1.5);
        expect(picked, isEmpty);
      });

      test('/api/status lists the scenes to every phone', () async {
        final c = HttpClient();
        final r = await (await c.getUrl(
                Uri.parse('http://127.0.0.1:$port/api/status')))
            .close();
        final body = jsonDecode(await utf8.decodeStream(r)) as Map;
        c.close();
        expect(body['control'], isFalse);
        expect(body['activeScene'], 0);
        expect((body['scenes'] as List).first,
            {'name': 'Sunday', 'setlist': 'Main'});
      });
    });
  });


  test('control is available by default, no switch needed', () async {
    final m = MonitorServer.custom(
        port: 18097, abletonPort: abletonPort, webRoot: Directory('build/web'));
    expect(m.controlEnabled, isTrue); // fresh server, nothing toggled
    m.accessKey = 'defaultkey99';
    expect(await m.start(), isTrue);
    fake.received.clear();

    final withKey = await WebSocket.connect('ws://127.0.0.1:18097/?key=defaultkey99');
    final noKey = await WebSocket.connect('ws://127.0.0.1:18097/');
    withKey.listen((_) {});
    noKey.listen((_) {});
    withKey.add(jsonEncode({'type': 'monitor_unlocked', 'value': true}));
    noKey.add(jsonEncode({'type': 'monitor_unlocked', 'value': true}));
    await Future<void>.delayed(const Duration(milliseconds: 250));
    fake.received.clear();
    withKey.add(jsonEncode({'type': 'play'}));
    noKey.add(jsonEncode({'type': 'stop'}));
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await withKey.close();
    await noKey.close();
    expect(fake.received, ['play']); // scanned phone controls; keyless one cannot
    print('default: scanned phone -> play delivered; keyless phone -> stop dropped');
    await m.stop();
  });


  test('"New code" revokes control from phones that are already connected', () async {
    final m = MonitorServer.custom(
        port: 18099, abletonPort: abletonPort, webRoot: Directory('build/web'));
    m.accessKey = 'oldkeyoldkey1';
    expect(await m.start(), isTrue);

    final ws = await WebSocket.connect('ws://127.0.0.1:18099/?key=oldkeyoldkey1');
    ws.listen((_) {});
    ws.add(jsonEncode({'type': 'monitor_unlocked', 'value': true}));
    final viewer = await WebSocket.connect('ws://127.0.0.1:18099/');
    viewer.listen((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(m.clients.where((c) => c.canControl).length, 1); // only the keyed, unlocked phone

    fake.received.clear();
    ws.add(jsonEncode({'type': 'play'}));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fake.received, ['play']);

    await m.resetAccessKey(); // the PC user presses "New code"
    expect(m.clients.where((c) => c.hasKey), isEmpty,
        reason: 'the tag must stop saying "can control" at once');

    fake.received.clear();
    ws.add(jsonEncode({'type': 'stop'}));
    ws.add(jsonEncode({'type': 'get_state'}));
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(fake.received, ['get_state'], reason: 'and control must really be gone');
    print('after New code: stop blocked, get_state still passes; tag cleared');

    // A phone that opens the NEW link gets control again.
    final fresh = await WebSocket.connect('ws://127.0.0.1:18099/?key=${m.accessKey}');
    fresh.listen((_) {});
    fresh.add(jsonEncode({'type': 'monitor_unlocked', 'value': true}));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    fake.received.clear();
    fresh.add(jsonEncode({'type': 'play'}));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fake.received, ['play']);
    expect(m.clients.where((c) => c.hasKey).length, 1);
    await ws.close();
    await viewer.close();
    await fresh.close();
    await m.stop();
  });


  test('a phone that has not unlocked is view-only, everywhere', () async {
    final m = MonitorServer.custom(
        port: 18100, abletonPort: abletonPort, webRoot: Directory('build/web'));
    m.accessKey = 'lockkey12345';
    expect(await m.start(), isTrue);
    final changes = <int>[];
    final sub = m.changes.listen((_) => changes.add(m.clients.where((c) => c.canControl).length));

    final ws = await WebSocket.connect('ws://127.0.0.1:18100/?key=lockkey12345');
    ws.listen((_) {});
    ws.add(jsonEncode({'type': 'monitor_unlocked', 'value': false})); // what the page does first: "I am locked"
    await Future<void>.delayed(const Duration(milliseconds: 300));

    // Holds the code but never unlocked: the PC shows view-only, commands dropped.
    expect(m.clients.single.hasKey, isTrue);
    expect(m.clients.single.canControl, isFalse);
    fake.received.clear();
    ws.add(jsonEncode({'type': 'play'}));
    ws.add(jsonEncode({'type': 'get_state'}));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fake.received, ['get_state']);
    print('code but locked      -> view only; play dropped');

    // Unlock: now it can control.
    ws.add(jsonEncode({'type': 'monitor_unlocked', 'value': true}));
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(m.clients.single.canControl, isTrue);
    fake.received.clear();
    ws.add(jsonEncode({'type': 'play'}));
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(fake.received, ['play']);
    print('unlocked             -> can control; play delivered');

    // Lock again (idle auto-lock / user): back to view-only, immediately.
    ws.add(jsonEncode({'type': 'monitor_unlocked', 'value': false}));
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(m.clients.single.canControl, isFalse);
    fake.received.clear();
    ws.add(jsonEncode({'type': 'stop'}));
    ws.add(jsonEncode({'type': 'get_state'}));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fake.received, ['get_state']);
    print('locked again         -> view only; stop dropped');

    // The lock messages are the PC's own business: none reached Ableton.
    expect(fake.received.contains('monitor_unlocked'), isFalse);
    expect(changes, containsAllInOrder([0, 1, 0]));
    print('tag history: $changes');

    await ws.close();
    await sub.cancel();
    await m.stop();
  });

  test('reconnecting phone: its first message decides; an old page still works', () async {
    final m = MonitorServer.custom(
        port: 18101, abletonPort: abletonPort, webRoot: Directory('build/web'));
    m.accessKey = 'startlocked99';
    expect(await m.start(), isTrue);

    // 1) a current page unlocks...
    final a = await WebSocket.connect('ws://127.0.0.1:18101/?key=startlocked99');
    a.listen((_) {});
    a.add(jsonEncode({'type': 'monitor_unlocked', 'value': true}));
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(m.clients.single.canControl, isTrue);
    await a.close();
    await Future<void>.delayed(const Duration(milliseconds: 300));

    // 2) ...reconnects (Wi-Fi blip) and reports "locked" first, as it always does:
    //    nothing carries over from the old connection.
    final b = await WebSocket.connect('ws://127.0.0.1:18101/?key=startlocked99');
    b.listen((_) {});
    b.add(jsonEncode({'type': 'monitor_unlocked', 'value': false}));
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(m.clients.single.canControl, isFalse);
    fake.received.clear();
    b.add(jsonEncode({'type': 'play'}));
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(fake.received, isEmpty);
    print('reconnect, reports locked -> view only; play dropped');
    await b.close();
    await Future<void>.delayed(const Duration(milliseconds: 300));

    // 3) an OLD page never reports. It holds the code, so it keeps working
    //    (its own screen does the locking) and the PC says it needs a reload.
    final old = await WebSocket.connect('ws://127.0.0.1:18101/?key=startlocked99');
    old.listen((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final c = m.clients.single;
    expect(c.reportedLock, isFalse);
    expect(c.needsReload(), isFalse, reason: 'not yet: give it a few seconds');
    expect(c.needsReload(DateTime.now().add(const Duration(seconds: 9))), isTrue);
    fake.received.clear();
    old.add(jsonEncode({'type': 'play'}));
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(fake.received, ['play']);
    print('old page (never reports) -> keeps working; flagged "reload the phone page"');
    await old.close();

    // A keyless viewer is never flagged: it has nothing to reload for.
    final viewer = await WebSocket.connect('ws://127.0.0.1:18101/');
    viewer.listen((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(m.clients.single.needsReload(DateTime.now().add(const Duration(minutes: 5))), isFalse);
    await viewer.close();
    await m.stop();
  });

  test('turning it off closes the port', () async {
    final m = MonitorServer.custom(
        port: 18092, abletonPort: abletonPort, webRoot: Directory('build/web'));
    expect(await m.start(), isTrue);
    await m.stop();
    expect(m.running, isFalse);
    expect(() => Socket.connect('127.0.0.1', 18092,
        timeout: const Duration(milliseconds: 500)), throwsA(anything));
    print('stopped -> port closed');
  });

  test('a busy port is reported, not a crash', () async {
    final blocker = await HttpServer.bind('0.0.0.0', 18093);
    final m = MonitorServer.custom(
        port: 18093, abletonPort: abletonPort, webRoot: Directory('build/web'));
    expect(await m.start(), isFalse);
    expect(m.error, contains('already in use'));
    print('busy port -> "${m.error}"');
    await blocker.close(force: true);
  });
}
