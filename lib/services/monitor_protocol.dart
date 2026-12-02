// What a phone may send to Ableton through the monitor.
//
// Shared by the phone page (which won't send anything else) and by the PC app's
// monitor server (which refuses anything else), so the two can't drift apart.

/// The phone tells the PC app whether its controls are unlocked. The monitor
/// server consumes this message itself (it never reaches Ableton) and only
/// accepts control commands from a phone that says it is unlocked.
const String kMonitorLockType = 'monitor_unlocked';

/// A phone asks the PC app to switch to a scene: {"type": "monitor_scene",
/// "index": N}. Like the lock message it is consumed by the monitor server and
/// never reaches Ableton, but it counts as CONTROL: it needs the code and an
/// unlocked phone.
const String kMonitorSceneType = 'monitor_scene';

/// Pure queries: always allowed.
const Set<String> kMonitorViewTypes = {
  'ping',
  'get_state',
  'get_locators',
  'get_tracks',
};

/// Control: only for a phone that opened the page from the QR code (it carries
/// the access key), and only while "Allow phones to control Ableton" is on.
///
/// Deliberately short: transport, song selection, loop and the two faders (what
/// the PC sidebar has). Setlist writes, MIDI mappings, mute/solo, tempo, debug
/// and everything else stay blocked.
const Set<String> kMonitorControlTypes = {
  'play',
  'stop',
  'record',
  'jump_to_locator',
  'set_active_song',
  'enable_loop',
  'disable_loop',
  'set_master_volume',
  'set_cue_volume',
  kMonitorSceneType,
};
