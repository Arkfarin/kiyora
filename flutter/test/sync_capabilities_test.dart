import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/vault.dart' as vault;
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/state/sync_capabilities.dart';

void main() {
  test('shared edits require ONLINE_READY but do not clear local session', () {
    const session = api.Session(
      sessionId: 'test-session',
      profileId: 'test-profile',
      vaultId: 'test-vault',
    );
    final backend = BackendController()..session = session;
    for (final mode in [
      vault.Mode.authRequired,
      vault.Mode.discovering,
      vault.Mode.syncing,
      vault.Mode.reconnecting,
      vault.Mode.degradedReadonly,
    ]) {
      backend.runtime = vault.Status(session: session, mode: mode);
      expect(canWriteSharedLibrary(backend), isFalse, reason: '$mode');
      expect(canEditLocalVersioned(backend), isTrue, reason: '$mode');
      expect(backend.session?.profileId, session.profileId);
    }
    backend.runtime = const vault.Status(
      session: session,
      mode: vault.Mode.onlineReady,
    );
    expect(canWriteSharedLibrary(backend), isTrue);
    backend.busy = true;
    expect(canWriteSharedLibrary(backend), isFalse);
    expect(canEditLocalVersioned(backend), isTrue);
    backend.session = null;
    expect(canEditLocalVersioned(backend), isFalse);
  });
}
