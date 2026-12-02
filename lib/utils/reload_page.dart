// Reloads the browser page (the phone monitor). No-op on desktop.
export 'reload_page_stub.dart' if (dart.library.js_interop) 'reload_page_web.dart';
