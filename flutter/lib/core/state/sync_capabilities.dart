import '../bridge/generated/api/vault.dart' as vault;
import 'backend_controller.dart';

/// Shared Telegram metadata is only mutable after the native sync coordinator
/// reports ONLINE_READY. Playback, local cache and read-only browsing remain
/// usable in every mode that supports those operations.
bool canWriteSharedLibrary(BackendController backend) =>
    backend.hasLibrary &&
    backend.runtime?.mode == vault.Mode.onlineReady &&
    !backend.busy;

/// Revision-checked metadata, playlist membership and cover removal are
/// stored as durable local intents and can be queued without Telegram.
bool canEditLocalVersioned(BackendController backend) =>
    backend.hasLibrary && backend.session != null && !backend.switchingProfile;

/// Favorites show an immediate local overlay. Other queued edits retain the
/// authoritative projection until their remote revision is reconciled.
bool canEditLocalFavorite(BackendController backend) =>
    backend.hasLibrary && backend.session != null && !backend.switchingProfile;

const sharedLibraryOfflineHint =
    'Для этого действия требуется подключение к хранилищу';
