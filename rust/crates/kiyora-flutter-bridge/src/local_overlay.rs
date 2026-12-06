//! Presentation-only overlay for durable, not-yet-reconciled versioned edits.
//!
//! This must never update SQLite's authoritative projection or fabricate a
//! Telegram message order. A remote revision mismatch suppresses the preview:
//! the server's reducer is still the sole judge of whether an edit applies.
use std::collections::BTreeMap;
use uuid::Uuid;
use vault_db::{Command, CommandStatus};
use vault_domain::{Action, MetadataPatch, PlaylistPatch};

#[derive(Default)]
pub(super) struct LocalOverlay {
    // More than one durable edit may await a remote receipt at the same
    // authoritative revision. Preserve the outbox order: taking only the last
    // patch would silently hide unrelated fields from earlier local edits.
    tracks: BTreeMap<Uuid, Vec<MetadataPatch>>,
    playlists: BTreeMap<Uuid, Vec<PlaylistPatch>>,
}

impl LocalOverlay {
    pub(super) async fn load(
        reader: &vault_sync::ProjectionReader,
    ) -> Result<Self, crate::api::BridgeError> {
        Ok(Self::from_pending(
            reader
                .pending_local_edits()
                .await
                .map_err(vault_core::ApiError::from)?,
        ))
    }

    pub(super) fn from_pending(commands: Vec<Command>) -> Self {
        let mut overlay = Self::default();
        for command in commands {
            // The production reader only returns active intents, but keep the
            // transformation safe when fed a stale or terminal command.
            if !matches!(
                command.status,
                CommandStatus::Created
                    | CommandStatus::Sending
                    | CommandStatus::ServerAck
                    | CommandStatus::Reconciling
                    | CommandStatus::UnknownOnTimeout
            ) {
                continue;
            }
            match command.intent.action {
                Action::TrackMetadataUpdate { patch } if patch.expected_order.is_some() => {
                    overlay
                        .tracks
                        .entry(command.intent.entity_id)
                        .or_default()
                        .push(patch);
                }
                Action::PlaylistMetadataUpdate { patch } if patch.expected_order.is_some() => {
                    overlay
                        .playlists
                        .entry(command.intent.entity_id)
                        .or_default()
                        .push(patch);
                }
                // Membership changes require a separately paged occurrence
                // overlay; never corrupt pagination by rewriting a page here.
                _ => {}
            }
        }
        overlay
    }

    pub(super) fn track(&self, track: &mut vault_domain::Track) {
        let Some(patches) = self.tracks.get(&track.track_id) else {
            return;
        };
        for patch in patches {
            if patch.expected_order == Some(track.updated_order) {
                patch.apply_to(&mut track.metadata);
            }
        }
        // Keep the real remote updated_order. The user cannot submit a new
        // optimistic edit pretending an unacknowledged order exists.
    }

    pub(super) fn playlist(&self, playlist: &mut vault_domain::Playlist) {
        let Some(patches) = self.playlists.get(&playlist.playlist_id) else {
            return;
        };
        for patch in patches {
            if patch.expected_order != Some(playlist.updated_order) {
                continue;
            }
            if let Some(title) = &patch.title {
                playlist.title.clone_from(title);
            }
            if patch.clear_artwork {
                playlist.artwork = None;
            }
            if let Some(artwork) = &patch.artwork {
                playlist.artwork = Some(artwork.clone());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use vault_domain::{Event, MessageId, Metadata, Playlist, Track};

    fn command(entity_id: Uuid, action: Action, status: CommandStatus) -> Command {
        Command {
            intent: Event {
                vault_id: Uuid::new_v4(),
                op_id: Uuid::new_v4(),
                entity_id,
                device_id: "local".into(),
                base_generation: 0,
                action,
            },
            status,
            server_message_id: None,
            outcome: None,
        }
    }

    #[test]
    fn pending_track_edit_changes_display_only_at_matching_revision() {
        let id = Uuid::new_v4();
        let revision = MessageId::new(12).unwrap();
        let patch = MetadataPatch {
            expected_order: Some(revision),
            title: Some("local title".into()),
            performer: Some("local artist".into()),
            clear_artwork: true,
            ..Default::default()
        };
        let overlay = LocalOverlay::from_pending(vec![command(
            id,
            Action::TrackMetadataUpdate { patch },
            CommandStatus::UnknownOnTimeout,
        )]);
        let mut track = Track {
            track_id: id,
            metadata: Metadata {
                title: "remote title".into(),
                performer: "remote artist".into(),
                ..Default::default()
            },
            sources: Default::default(),
            preferred_source_id: None,
            updated_order: revision,
        };
        overlay.track(&mut track);
        assert_eq!(track.metadata.title, "local title");
        assert_eq!(track.metadata.performer, "local artist");
        assert_eq!(track.updated_order, revision);
        track.metadata.title = "changed remotely".into();
        track.updated_order = MessageId::new(13).unwrap();
        overlay.track(&mut track);
        assert_eq!(track.metadata.title, "changed remotely");
    }

    #[test]
    fn pending_playlist_cover_removal_reverts_on_terminal_or_remote_conflict() {
        let id = Uuid::new_v4();
        let revision = MessageId::new(2).unwrap();
        let patch = PlaylistPatch {
            expected_order: Some(revision),
            title: Some("renamed offline".into()),
            clear_artwork: true,
            ..Default::default()
        };
        let pending = command(
            id,
            Action::PlaylistMetadataUpdate {
                patch: patch.clone(),
            },
            CommandStatus::Created,
        );
        let rejected = command(
            id,
            Action::PlaylistMetadataUpdate { patch },
            CommandStatus::RejectedByReducer,
        );
        let original = Playlist {
            playlist_id: id,
            title: "remote".into(),
            artwork: Some(vault_domain::Artwork {
                sha256: "hash".into(),
                mime_type: "image/png".into(),
                source: None,
            }),
            created_order: revision,
            updated_order: revision,
        };
        let mut active = original.clone();
        LocalOverlay::from_pending(vec![pending]).playlist(&mut active);
        assert_eq!(active.title, "renamed offline");
        assert!(active.artwork.is_none());
        let mut denied = original.clone();
        LocalOverlay::from_pending(vec![rejected]).playlist(&mut denied);
        assert_eq!(denied, original);
        denied.updated_order = MessageId::new(3).unwrap();
        let overlay = LocalOverlay::from_pending(vec![command(
            id,
            Action::PlaylistMetadataUpdate {
                patch: PlaylistPatch {
                    title: Some("not applied".into()),
                    expected_order: Some(revision),
                    ..Default::default()
                },
            },
            CommandStatus::Reconciling,
        )]);
        overlay.playlist(&mut denied);
        assert_eq!(denied.title, "remote");
    }

    #[test]
    fn consecutive_pending_metadata_edits_preserve_unrelated_local_fields_in_order() {
        let id = Uuid::new_v4();
        let revision = MessageId::new(9).unwrap();
        let commands = vec![
            command(
                id,
                Action::TrackMetadataUpdate {
                    patch: MetadataPatch {
                        expected_order: Some(revision),
                        title: Some("queued title".into()),
                        ..Default::default()
                    },
                },
                CommandStatus::Created,
            ),
            command(
                id,
                Action::TrackMetadataUpdate {
                    patch: MetadataPatch {
                        expected_order: Some(revision),
                        performer: Some("queued artist".into()),
                        ..Default::default()
                    },
                },
                CommandStatus::Sending,
            ),
            command(
                id,
                Action::TrackMetadataUpdate {
                    patch: MetadataPatch {
                        expected_order: Some(revision),
                        title: Some("latest title".into()),
                        ..Default::default()
                    },
                },
                CommandStatus::UnknownOnTimeout,
            ),
            command(
                id,
                Action::TrackMetadataUpdate {
                    patch: MetadataPatch {
                        expected_order: Some(MessageId::new(10).unwrap()),
                        performer: Some("stale later revision".into()),
                        ..Default::default()
                    },
                },
                CommandStatus::Created,
            ),
        ];
        let overlay = LocalOverlay::from_pending(commands);
        let mut track = Track {
            track_id: id,
            metadata: Metadata {
                title: "remote".into(),
                performer: "remote".into(),
                ..Default::default()
            },
            sources: Default::default(),
            preferred_source_id: None,
            updated_order: revision,
        };
        overlay.track(&mut track);
        assert_eq!(track.metadata.title, "latest title");
        assert_eq!(track.metadata.performer, "queued artist");
        assert_eq!(track.updated_order, revision);
        let mut confirmed = track;
        confirmed.updated_order = MessageId::new(11).unwrap();
        confirmed.metadata.title = "server wins".into();
        overlay.track(&mut confirmed);
        assert_eq!(confirmed.metadata.title, "server wins");
    }

    #[test]
    fn pending_playlist_title_and_cover_clear_are_composed_at_same_revision() {
        let id = Uuid::new_v4();
        let rev = MessageId::new(4).unwrap();
        let overlay = LocalOverlay::from_pending(vec![
            command(
                id,
                Action::PlaylistMetadataUpdate {
                    patch: PlaylistPatch {
                        title: Some("Offline title".into()),
                        expected_order: Some(rev),
                        ..Default::default()
                    },
                },
                CommandStatus::Created,
            ),
            command(
                id,
                Action::PlaylistMetadataUpdate {
                    patch: PlaylistPatch {
                        clear_artwork: true,
                        expected_order: Some(rev),
                        ..Default::default()
                    },
                },
                CommandStatus::Reconciling,
            ),
        ]);
        let mut playlist = Playlist {
            playlist_id: id,
            title: "Remote title".into(),
            artwork: Some(vault_domain::Artwork {
                sha256: "sha".into(),
                mime_type: "image/png".into(),
                source: None,
            }),
            created_order: rev,
            updated_order: rev,
        };
        overlay.playlist(&mut playlist);
        assert_eq!(playlist.title, "Offline title");
        assert_eq!(playlist.artwork, None);
        assert_eq!(playlist.updated_order, rev);
    }
}
