use anyhow::Result;
use lazydeck_protocol::{MouseButtonAction, MouseButtonKind};

pub mod audio;
pub use audio::{
    AudioInputDevice, AudioInputError, AudioInputState, AudioSwitchOutcome, FallbackReason,
};

#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "windows")]
mod windows;
#[cfg(target_os = "windows")]
mod windows_audio;

#[derive(Debug, Clone)]
pub struct PermissionStatus {
    pub granted: bool,
    pub guidance: Option<String>,
}

/// Cross-platform OS input injection interface.
pub trait InputBackend: Send + Sync {
    fn check_permissions(&self) -> PermissionStatus;
    fn mouse_move(&self, dx: i16, dy: i16) -> Result<()>;
    fn mouse_button(&self, button: MouseButtonKind, action: MouseButtonAction) -> Result<()>;
    fn mouse_scroll(&self, dx: i16, dy: i16) -> Result<()>;
    fn send_hotkey(&self, keys: &[String]) -> Result<()>;
    fn send_media(&self, command: &str) -> Result<()>;
    fn send_text(&self, text: &str) -> Result<()>;
    fn list_audio_inputs(&self) -> Vec<String> {
        Vec::new()
    }
    fn list_audio_input_devices(&self) -> Vec<AudioInputDevice> {
        Vec::new()
    }
    fn set_audio_input(&self, _device_name: &str) -> Result<()> {
        Ok(())
    }
    fn set_audio_input_detailed(&self, device_name: &str) -> Result<AudioSwitchOutcome> {
        self.set_audio_input(device_name)?;
        Ok(AudioSwitchOutcome::KeptSystemDefault)
    }
}

/// Check configured shortcuts without sending keyboard or media events.
pub fn validate_hotkey(keys: &[String]) -> Result<()> {
    anyhow::ensure!(!keys.is_empty(), "hotkey needs at least one key");
    anyhow::ensure!(
        keys.iter().all(|k| !k.trim().is_empty()),
        "hotkey contains an empty key"
    );
    #[cfg(target_os = "macos")]
    macos::parse_hotkey(keys)?;
    Ok(())
}

pub fn validate_media(command: &str) -> Result<()> {
    anyhow::ensure!(!command.trim().is_empty(), "media command cannot be empty");
    #[cfg(target_os = "macos")]
    macos::parse_media(command)?;
    Ok(())
}

/// Create the platform-native input backend.
pub fn create_backend() -> Box<dyn InputBackend> {
    #[cfg(target_os = "macos")]
    {
        Box::new(macos::MacInputBackend::new())
    }
    #[cfg(target_os = "windows")]
    {
        Box::new(windows::WinInputBackend::new())
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        Box::new(StubInputBackend)
    }
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
struct StubInputBackend;

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
impl InputBackend for StubInputBackend {
    fn check_permissions(&self) -> PermissionStatus {
        PermissionStatus {
            granted: false,
            guidance: Some("Unsupported OS for input injection".into()),
        }
    }
    fn mouse_move(&self, _dx: i16, _dy: i16) -> Result<()> {
        Ok(())
    }
    fn mouse_button(&self, _b: MouseButtonKind, _a: MouseButtonAction) -> Result<()> {
        Ok(())
    }
    fn mouse_scroll(&self, _dx: i16, _dy: i16) -> Result<()> {
        Ok(())
    }
    fn send_hotkey(&self, _keys: &[String]) -> Result<()> {
        Ok(())
    }
    fn send_media(&self, _command: &str) -> Result<()> {
        Ok(())
    }
    fn send_text(&self, _text: &str) -> Result<()> {
        Ok(())
    }
}
