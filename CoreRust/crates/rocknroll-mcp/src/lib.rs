pub mod contracts;
#[cfg(target_os = "linux")]
pub mod linux_socket;
pub mod server;
pub mod validator;

pub use contracts::{native_tools, offline_tools, McpProfile, McpToolDef, MCP_PROTOCOL_VERSION, MCP_SERVER_VERSION};
#[cfg(target_os = "linux")]
pub use linux_socket::{default_mcp_socket_path, try_proxy_stdio_to_socket, verify_peer_same_uid, LinuxMcpSocketServer};
pub use server::{McpServer, McpToolError};
pub use validator::{validate_arguments, ValidationError};
