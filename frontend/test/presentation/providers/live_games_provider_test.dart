import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/games/game.dart';
import 'package:frontend/presentation/providers/live_games_provider.dart';

import '../../support/games.dart';

void main() {
  late StreamController<Object?> published;
  late ProviderContainer container;

  setUp(() {
    published = StreamController<Object?>();
    container = ProviderContainer(
      overrides: [publishedGamesProvider.overrideWith((_) => published.stream)],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    addTearDown(published.close);
    container.listen(liveGameCatalogProvider, (_, _) {});
  });

  GameCatalog games() => container.read(liveGameCatalogProvider);

  test('uses the bundled games until some are published', () async {
    expect(games(), same(GameCatalog.bundled));
    published.add(null);
    await pumpEventQueue();
    expect(games(), same(GameCatalog.bundled));

    published.add(publishedWithStarter());
    await pumpEventQueue();
    expect(games().current('FRC').id, starterId);
  });

  test('keeps the published games when the connection fails', () async {
    published.add(publishedWithStarter());
    await pumpEventQueue();
    published.addError(Exception('unavailable'));
    await pumpEventQueue();
    expect(games().current('FRC').id, starterId);
  });

  // A scout must always get a form.
  test('uses the bundled games if it cannot read the published ones', () async {
    for (final broken in <Object>['{', '{"format": 99}', 3]) {
      published.add(broken);
      await pumpEventQueue();
      expect(games(), same(GameCatalog.bundled), reason: '$broken');
    }
  });
}
