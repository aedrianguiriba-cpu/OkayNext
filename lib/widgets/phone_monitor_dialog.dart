import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../services/monitor_server.dart';
import '../theme/app_theme.dart';
import '../utils/lan_info.dart';

/// Port that `serve_web.bat` serves the phone monitor page on.
const int kMonitorPort = 8090;

/// Shows a QR code that opens the phone monitor page when scanned.
Future<void> showPhoneMonitorDialog(BuildContext context) => showDialog<void>(
  context: context,
  builder: (_) => const PhoneMonitorDialog(),
);

class PhoneMonitorDialog extends StatefulWidget {
  /// Lookups are parameters so tests can simulate network changes.
  final Future<LanAddress?> Function() fetchAddress;
  final MonitorServer? server;
  final Duration pollEvery;

  const PhoneMonitorDialog({
    super.key,
    this.fetchAddress = primaryLanAddress,
    this.server,
    this.pollEvery = const Duration(seconds: 3),
  });

  @override
  State<PhoneMonitorDialog> createState() => _PhoneMonitorDialogState();
}

class _PhoneMonitorDialogState extends State<PhoneMonitorDialog> {
  LanAddress? _addr;
  bool _loading = true;
  bool _addressChanged = false;
  StreamSubscription<void>? _serverSub;

  MonitorServer get _server => widget.server ?? MonitorServer.instance;
  Timer? _poll;
  Timer? _noticeTimer;

  /// Shown on screen (short, no secret).
  String? get _url =>
      _addr == null ? null : 'http://${_addr!.ip}:$kMonitorPort';

  /// What the QR code and "Copy link" hold: the same address plus the access
  /// key, which is what lets a phone control (when control is switched on).
  String? get _linkUrl {
    final u = _url;
    if (u == null) return null;
    final k = _server.accessKey;
    return k.isEmpty ? u : '$u/?key=$k';
  }

  @override
  void initState() {
    super.initState();
    _refresh();
    _serverSub = _server.changes.listen((_) {
      if (mounted) setState(() {});
    });
    // Follow the network: if the PC's address changes (Wi-Fi switched, cable
    // plugged in, router gave a new lease) the QR code updates by itself.
    _poll = Timer.periodic(widget.pollEvery, (_) => _pollNetwork());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _noticeTimer?.cancel();
    _serverSub?.cancel();
    super.dispose();
  }

  /// Quiet background check; no spinner.
  bool _polling = false;

  Future<void> _pollNetwork() async {
    if (_polling) return; // the previous check is still running
    _polling = true;
    try {
      await _pollOnce();
    } finally {
      _polling = false;
    }
  }

  Future<void> _pollOnce() async {
    final addr = await widget.fetchAddress();
    if (!mounted) return;
    final changed = addr != _addr;
    final oldUrl = _url;
    // Always rebuild: keeps the "connected for ..." times current.
    setState(() {
      if (changed) _addr = addr;
    });
    if (changed && _url != oldUrl) {
      setState(() => _addressChanged = true);
      _noticeTimer?.cancel();
      _noticeTimer = Timer(const Duration(seconds: 5), () {
        if (mounted) setState(() => _addressChanged = false);
      });
    }
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    final addr = await widget.fetchAddress();
    if (!mounted) return;
    setState(() {
      _addr = addr;
      _loading = false;
    });
  }

  /// QR code, address and which network it is on.
  Widget _qrBlock(AppColors col, String url, String link) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        // QR codes need a light background to scan reliably. The animated
        // outline sits outside the white card, never over the code.
        _RotatingOutline(
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
            ),
            child: QrImageView(
              key: ValueKey(link),
              data: link,
              size: 200,
              backgroundColor: Colors.white,
              eyeStyle: const QrEyeStyle(
                eyeShape: QrEyeShape.square,
                color: Colors.black,
              ),
              dataModuleStyle: const QrDataModuleStyle(
                dataModuleShape: QrDataModuleShape.square,
                color: Colors.black,
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        SelectableText(
          url,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: col.textPrimary,
            fontSize: 15,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'via ${_addr!.interfaceName}',
          textAlign: TextAlign.center,
          style: TextStyle(color: col.textMuted, fontSize: 12),
        ),
        if (_addressChanged) ...[
          const SizedBox(height: 10),
          const Text(
            'Network changed. The link and code were updated.',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: AppTheme.accent,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ],
    );
  }

  /// Monitor status, connected devices and the how-to note.
  Widget _infoBlock(AppColors col, {required bool wide}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ServerStatus(server: _server),
        const SizedBox(height: 12),
        _DevicesList(clients: _server.clients),
        const SizedBox(height: 10),
        Text(
          'Phone and PC must be on the same Wi-Fi. Scan with the phone '
          'camera. Any number of phones can watch and control at once.',
          textAlign: wide ? TextAlign.start : TextAlign.center,
          style: TextStyle(color: col.textMuted, fontSize: 11, height: 1.4),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final col = context.col;
    final url = _url;
    final link = _linkUrl;
    // Landscape layout needs room; below this it falls back to stacked.
    final wide = MediaQuery.sizeOf(context).width >= 760;

    return AlertDialog(
      backgroundColor: col.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      contentPadding: const EdgeInsets.fromLTRB(28, 28, 28, 8),
      content: SizedBox(
        width: wide ? 660 : 320,
        // Scrolls on short windows. Done here rather than with
        // AlertDialog(scrollable: true), which breaks the layout of this
        // content and leaves the dialog blank.
        child: SingleChildScrollView(
          child: _loading
              ? const SizedBox(
                  height: 200,
                  child: Center(child: CircularProgressIndicator()),
                )
              : url == null
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    "Couldn't find this PC's network address. Connect to "
                    'Wi-Fi or Ethernet and try again.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: col.textSecondary),
                  ),
                )
              : wide
              // Landscape: QR code on the left, everything else beside it.
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(width: 250, child: _qrBlock(col, url, link!)),
                    const SizedBox(width: 28),
                    Expanded(child: _infoBlock(col, wide: true)),
                  ],
                )
              // Narrow window: stacked, as before.
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _qrBlock(col, url, link!),
                    const SizedBox(height: 14),
                    _infoBlock(col, wide: false),
                  ],
                ),
        ),
      ),
      actions: [
        if (url != null)
          TextButton.icon(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: link ?? url));
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                const SnackBar(
                  content: Text('Link copied'),
                  duration: Duration(seconds: 2),
                ),
              );
            },
            icon: const Icon(Icons.copy_rounded, size: 16),
            label: const Text('Copy link'),
          ),
        // Cuts off every link handed out so far (e.g. one shared by mistake).
        TextButton(
          onPressed: () async {
            await _server.resetAccessKey();
            if (context.mounted) {
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                const SnackBar(
                  content: Text(
                    'New code. Phones using the old code can only watch now.',
                  ),
                  duration: Duration(seconds: 4),
                ),
              );
            }
          },
          child: const Text('New code'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close', style: TextStyle(color: AppTheme.accent)),
        ),
      ],
    );
  }
}

/// On/off switch for the built-in phone monitor, with what it's doing.
class _ServerStatus extends StatelessWidget {
  final MonitorServer server;
  const _ServerStatus({required this.server});

  @override
  Widget build(BuildContext context) {
    final col = context.col;
    final (color, text) = server.running
        ? (AppTheme.success, 'Phone monitor is on')
        : server.enabled
        ? (AppTheme.warning, server.error ?? 'Starting the phone monitor…')
        : (col.textMuted, 'Phone monitor is off');
    return Container(
      padding: const EdgeInsets.only(left: 12, right: 4, top: 2, bottom: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Row(
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                color: color,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Switch(
            value: server.enabled,
            activeThumbColor: AppTheme.accent,
            onChanged: server.setEnabled,
          ),
        ],
      ),
    );
  }
}

/// Who is watching right now.
class _DevicesList extends StatelessWidget {
  final List<MonitorClient> clients;
  const _DevicesList({required this.clients});

  IconData _icon(DeviceKind k) => switch (k) {
    DeviceKind.phone => Icons.smartphone_rounded,
    DeviceKind.tablet => Icons.tablet_android_rounded,
    DeviceKind.computer => Icons.computer_rounded,
    DeviceKind.unknown => Icons.devices_other_rounded,
  };

  @override
  Widget build(BuildContext context) {
    final col = context.col;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              'CONNECTED DEVICES',
              style: TextStyle(
                color: col.textMuted,
                fontSize: 10,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.2,
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
              decoration: BoxDecoration(
                color: clients.isEmpty
                    ? col.surfaceElevated
                    : AppTheme.accent.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text(
                '${clients.length}',
                style: TextStyle(
                  color: clients.isEmpty ? col.textMuted : AppTheme.accent,
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (clients.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              'No devices connected yet. Scan the code with a phone.',
              style: TextStyle(color: col.textMuted, fontSize: 12),
            ),
          )
        else
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 200),
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final c in clients)
                  Container(
                    margin: const EdgeInsets.only(bottom: 6),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: col.surfaceVariant,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: col.border),
                    ),
                    child: Row(
                      children: [
                        Icon(_icon(c.kind), size: 18, color: AppTheme.accent),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                c.device,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: col.textPrimary,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Text.rich(
                                TextSpan(
                                  children: [
                                    TextSpan(
                                      text:
                                          c.ip,
                                    ),
                                    // "can control" only while the phone holds the
                                    // current code AND has unlocked its controls.
                                    if (c.needsReload())
                                      const TextSpan(
                                        text:
                                            '  ·  view only  ·  reload the phone page',
                                        style: TextStyle(
                                          color: AppTheme.warning,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      )
                                    else
                                      TextSpan(
                                        text: c.canControl
                                            ? '  ·  can control'
                                            : '  ·  view only',
                                        style: c.canControl
                                            ? const TextStyle(
                                                color: AppTheme.accent,
                                                fontWeight: FontWeight.w700,
                                              )
                                            : null,
                                      ),
                                  ],
                                ),
                                style: TextStyle(
                                  color: col.textMuted,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Container(
                          width: 7,
                          height: 7,
                          decoration: const BoxDecoration(
                            color: AppTheme.success,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// A glowing arc that travels around [child], over a faint static ring.
class _RotatingOutline extends StatefulWidget {
  final Widget child;
  const _RotatingOutline({required this.child});

  @override
  State<_RotatingOutline> createState() => _RotatingOutlineState();
}

class _RotatingOutlineState extends State<_RotatingOutline>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 3),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (_, child) => CustomPaint(
        painter: _OutlinePainter(_c.value),
        child: Padding(padding: const EdgeInsets.all(9), child: child),
      ),
      child: widget.child,
    );
  }
}

class _OutlinePainter extends CustomPainter {
  final double t; // 0..1, one full turn
  _OutlinePainter(this.t);

  @override
  void paint(Canvas canvas, Size size) {
    const radius = Radius.circular(20);
    final rrect = RRect.fromRectAndRadius(
      (Offset.zero & size).deflate(1.5),
      radius,
    );

    // Faint static ring, so the frame is always there.
    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = AppTheme.accent.withValues(alpha: 0.22),
    );

    // Comet: bright head, tail fading out behind it, turning once per cycle.
    final sweep = SweepGradient(
      colors: [
        AppTheme.accent.withValues(alpha: 0),
        AppTheme.accent.withValues(alpha: 0),
        AppTheme.accent,
      ],
      stops: const [0.0, 0.55, 1.0],
      transform: GradientRotation(t * 2 * 3.141592653589793),
    );
    final shader = sweep.createShader(Offset.zero & size);
    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..strokeCap = StrokeCap.round
        ..shader = shader,
    );
  }

  @override
  bool shouldRepaint(_OutlinePainter old) => old.t != t;
}
