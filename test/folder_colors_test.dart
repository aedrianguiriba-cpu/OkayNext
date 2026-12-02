import 'dart:convert';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:setlistmanager/providers/locator_groups_provider.dart';
import 'package:setlistmanager/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<LocatorGroupsProvider> load(Map<String, Object> prefs) async {
  SharedPreferences.setMockInitialValues(prefs);
  final p = LocatorGroupsProvider();
  await Future<void>.delayed(const Duration(milliseconds: 100)); // async load
  return p;
}

void main() {
  test('folders saved before colors existed each get a different color', () async {
    final p = await load({
      'locator_groups_v1': jsonEncode([
        {'name': 'A', 'locators': ['a1', 'a2']},
        {'name': 'B', 'locators': ['b1']},
        {'name': 'C', 'locators': ['c1']},
      ]),
    });
    final colors = p.groups.map((g) => g.colorIndex).toList();
    expect(colors, [0, 1, 2]);
    expect(colors.toSet().length, 3);
  });

  test('a folder that already has a color keeps it; others avoid it', () async {
    final p = await load({
      'setlists_v1': jsonEncode({
        'active': 'default',
        'lists': [
          {
            'id': 'default',
            'name': 'Main',
            'groups': [
              {'name': 'Old', 'locators': ['x'], 'color': 0},
              {'name': 'Blue', 'locators': ['y'], 'color': 2},
              {'name': 'New', 'locators': ['z']}, // no color yet
            ],
            'order': <String>[],
            'hidden': <String>[],
          },
        ],
      }),
    });
    final byName = {for (final g in p.groups) g.name: g.colorIndex};
    expect(byName['Old'], 0);
    expect(byName['Blue'], 2);
    expect(byName['New'], 1, reason: 'lowest color not already taken');
  });

  test('a new folder takes the next unused color', () async {
    final p = await load({});
    await p.createGroup('One', ['s1', 's2']);
    await p.createGroup('Two', ['s3']);
    await p.createGroup('Three', ['s4']);
    expect(p.groups.map((g) => g.colorIndex), [0, 1, 2]);

    // Free up the middle color: the next folder reuses it.
    await p.deleteGroup('Two');
    await p.createGroup('Four', ['s5']);
    expect(p.groups.firstWhere((g) => g.name == 'Four').colorIndex, 1);
  });

  test('changing a folder color is saved and survives a restart', () async {
    final p = await load({});
    await p.createGroup('Verse', ['v1', 'v2']);
    await p.setGroupColor('Verse', 7);
    expect(p.groups.single.colorIndex, 7);

    // "Restart": a fresh provider reads what was saved.
    final prefs = await SharedPreferences.getInstance();
    final saved = <String, Object>{
      for (final k in prefs.getKeys()) k: prefs.get(k)!,
    };
    final p2 = await load(saved);
    expect(p2.groups.single.name, 'Verse');
    expect(p2.groups.single.colorIndex, 7);
  });

  test('renaming or regrouping a folder does not change its color', () async {
    final p = await load({});
    await p.createGroup('Intro', ['i1']);
    await p.setGroupColor('Intro', 5);
    await p.renameGroup('Intro', 'Opening');
    await p.addToGroup('Opening', ['i2']);
    expect(p.groups.single.name, 'Opening');
    expect(p.groups.single.colorIndex, 5);
  });

  test('a duplicated setlist keeps its folders\' colors', () async {
    final p = await load({});
    await p.createGroup('G', ['g1', 'g2']);
    await p.setGroupColor('G', 3);
    await p.duplicateSetlist(p.activeSetlistId, 'Copy');
    expect(p.groups.single.colorIndex, 3);
  });

  test('performance mode: a song in a folder gets its shade, others none', () async {
    final p = await load({});
    await p.createGroup('Verse', ['v1', 'v2', 'v3']);
    final shades = [for (final n in ['v1', 'v2', 'v3']) p.folderShadeFor(n)!];
    expect(shades[0], AppTheme.groupShade(AppTheme.groupColor(p.groups.single.colorIndex), 0, 3));
    expect(shades.toSet().length, 3, reason: 'three different shades');
    expect(p.folderShadeFor('loose'), isNull);
  });

  group('shades for songs inside a folder', () {
    test('a ramp of shades of the folder color: deepest first, lightest last', () {
      for (var colorIndex = 0; colorIndex < AppTheme.songColors.length; colorIndex++) {
        final base = AppTheme.groupColor(colorIndex);
        final baseHue = HSLColor.fromColor(base).hue;
        for (final count in [1, 2, 3, 5, 10]) {
          final shades = [
            for (var i = 0; i < count; i++) AppTheme.groupShade(base, i, count),
          ];
          final lightness = [for (final c in shades) HSLColor.fromColor(c).lightness];
          for (final c in shades) {
            final hue = HSLColor.fromColor(c).hue;
            final diff = (hue - baseHue).abs();
            expect(diff < 3 || diff > 357, isTrue,
                reason: 'stays the folder\'s color (color $colorIndex)');
          }
          for (var i = 1; i < count; i++) {
            expect(lightness[i], greaterThan(lightness[i - 1]),
                reason: 'each song is a lighter shade than the one before '
                    '(color $colorIndex, $count songs)');
          }
          // readable on both light and dark backgrounds
          expect(lightness.first, greaterThanOrEqualTo(0.33));
          expect(lightness.last, lessThanOrEqualTo(0.83));
        }
      }
    });

    test('three songs in a blue folder: three clearly different blues', () {
      final blue = AppTheme.groupColor(1); // sky blue
      final s = [for (var i = 0; i < 3; i++) AppTheme.groupShade(blue, i, 3)];
      final l = [for (final c in s) HSLColor.fromColor(c).lightness];
      // ignore: avoid_print
      print('blue folder, 3 songs -> lightness ${l.map((x) => x.toStringAsFixed(2)).toList()}');
      expect(l[1] - l[0], greaterThan(0.12));
      expect(l[2] - l[1], greaterThan(0.12));
    });

    test('group color wraps around the palette and tolerates null', () {
      final n = AppTheme.songColors.length;
      expect(AppTheme.groupColor(0), AppTheme.songColors[0]);
      expect(AppTheme.groupColor(n), AppTheme.songColors[0]);
      expect(AppTheme.groupColor(null), AppTheme.songColors[0]);
      expect(AppTheme.groupColor(-1), AppTheme.songColors[n - 1]);
    });
  });
}
