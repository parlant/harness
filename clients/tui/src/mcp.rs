use std::ffi::OsString;
use std::io;
use std::process::Command;

pub fn run(args: &[OsString]) -> Result<(), String> {
    let executable = std::env::current_exe()
        .map_err(|e| e.to_string())?
        .canonicalize()
        .map_err(|e| e.to_string())?
        .with_file_name("h-daemon");
    if !executable.is_file() {
        return Err(
            "hi mcp requires the adjacent bundled h-daemon; use hi-mcp or a complete H bundle"
                .into(),
        );
    }
    let status = Command::new(executable)
        .arg("mcp")
        .args(args)
        .status()
        .map_err(|e: io::Error| format!("could not start MCP CLI: {e}"))?;
    if status.success() {
        Ok(())
    } else {
        std::process::exit(status.code().unwrap_or(1))
    }
}
