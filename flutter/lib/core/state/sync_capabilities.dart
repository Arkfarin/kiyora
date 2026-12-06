import '../bridge/generated/api/vault.dart' as vault;
import 'backend_controller.dart';

/// Shared Telegram metadata is only mutable after the native sync coordinator
/// reports ONLINE_READY. Playback, local cache and read-only browsing remain
/// usable in every mode that supports those operations.
bool canWriteSharedLibrary(BackendController backend) =>
    backend.hasLibrary &&
    backend.runtime?.mode == vault.Mode.onlineReady &&
    !backend.busy;

/// A favorite is a device-local optimistic edit until Rust confirms that it
/// can submit the exact operation to Telegram. Other shared edits still need
/// ONLINE_READY because they may depend on playlist order or metadata revisions.
bool canEditLocalFavorite(BackendController backend) =>
    backend.hasLibrary &&
    backend.session != null &&
    !backend.switchingProfile;

const sharedLibraryOfflineHint =
    'Дождитесь подключения к хранилищу для изменения медиатеки';
