import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderException;

void main() {
  test('firestoreRepositoryProvider throws until it is overridden', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    // Riverpod 3 wraps a provider's synchronous throw in a ProviderException;
    // unwrap it to assert on the underlying error.
    expect(
      () => container.read(firestoreRepositoryProvider),
      throwsA(
        isA<ProviderException>().having(
          (e) => e.exception,
          'exception',
          isA<UnimplementedError>(),
        ),
      ),
    );
  });
}
