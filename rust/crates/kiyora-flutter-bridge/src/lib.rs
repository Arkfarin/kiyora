/// Direct native adapter over the shared backend and playback engine.
pub mod api;
mod credentials;
mod frb_generated;
mod local_overlay;

#[cfg(any(target_os = "linux", target_os = "windows"))]
mod desktop;

#[cfg(target_os = "android")]
mod android;
