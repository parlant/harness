use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{Map, Value};
use std::fmt;

fn de_string_or_u64<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: Deserializer<'de>,
{
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum StrOrNum {
        Str(String),
        Num(u64),
        Int(i64),
    }

    match StrOrNum::deserialize(deserializer)? {
        StrOrNum::Str(s) => Ok(s),
        StrOrNum::Num(n) => Ok(n.to_string()),
        StrOrNum::Int(n) => Ok(n.to_string()),
    }
}

fn de_opt_string_or_u64<'de, D>(deserializer: D) -> Result<Option<String>, D::Error>
where
    D: Deserializer<'de>,
{
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum OptStrOrNum {
        Str(String),
        Num(u64),
        Int(i64),
    }

    match Option::<OptStrOrNum>::deserialize(deserializer)? {
        None => Ok(None),
        Some(OptStrOrNum::Str(s)) => {
            if s.is_empty() {
                Ok(None)
            } else {
                Ok(Some(s))
            }
        }
        Some(OptStrOrNum::Num(n)) => Ok(Some(n.to_string())),
        Some(OptStrOrNum::Int(n)) => Ok(Some(n.to_string())),
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct EnvironmentInfo {
    pub id: String,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub default_cwd: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct EnvironmentsResponse {
    pub environments: Vec<EnvironmentInfo>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct ModelInfo {
    pub id: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unavailable_reason: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct HarnessDescriptor {
    pub id: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub aliases: Vec<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct HarnessesResponse {
    pub harnesses: Vec<HarnessDescriptor>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct ExtensionStatusResponse {
    #[serde(default)]
    pub version: Option<u32>,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default, deserialize_with = "de_opt_string_or_u64")]
    pub conversation_id: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub max_age_ms: Option<u64>,
    #[serde(default)]
    pub extensions: std::collections::BTreeMap<String, std::collections::BTreeMap<String, Value>>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct RunBudget {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_turns: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_cost_usd: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_elapsed_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(untagged)]
pub enum ApprovalPolicy {
    Mode(String),
    Tools(Vec<String>),
}

impl ApprovalPolicy {
    pub fn never() -> Self {
        Self::Mode("never".to_string())
    }

    pub fn mutating() -> Self {
        Self::Mode("mutating".to_string())
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct ModelsResponse {
    pub models: Vec<ModelInfo>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct SessionParent {
    pub session_id: String,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "de_opt_string_or_u64"
    )]
    pub conversation_id: Option<String>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "de_opt_string_or_u64"
    )]
    pub at_entry_id: Option<String>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "de_opt_string_or_u64"
    )]
    pub task_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub depth: Option<u32>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct BranchSummary {
    #[serde(deserialize_with = "de_string_or_u64")]
    pub id: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub attention: Option<String>,
    #[serde(default)]
    pub activity_label: Option<String>,
    #[serde(default)]
    pub needs_attention: bool,
    #[serde(default)]
    pub archived: bool,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize, PartialEq, Eq)]
pub struct SessionSummary {
    pub session_id: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub env_id: Option<String>,
    #[serde(default)]
    pub harness_id: Option<String>,
    pub cwd: String,
    #[serde(default, deserialize_with = "de_opt_string_or_u64")]
    pub root_conversation_id: Option<String>,
    #[serde(default)]
    pub resume_conversation_id: Option<String>,
    #[serde(default)]
    pub branches: Vec<BranchSummary>,
    #[serde(default)]
    pub created_at: Option<i64>,
    #[serde(default)]
    pub updated_at: Option<i64>,
    #[serde(default)]
    pub active: bool,
    #[serde(default)]
    pub attention: Option<String>,
    #[serde(default)]
    pub activity_kind: Option<String>,
    #[serde(default)]
    pub activity_label: Option<String>,
    #[serde(default)]
    pub queued_count: u64,
    #[serde(default)]
    pub next_wake_at: Option<i64>,
    #[serde(default)]
    pub status: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent: Option<SessionParent>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    #[serde(default)]
    pub needs_attention: Option<bool>,
    #[serde(default)]
    pub archived: bool,
    #[serde(default)]
    pub loaded: Option<bool>,
    #[serde(default)]
    pub cwd_exists: Option<bool>,
}

impl SessionSummary {
    /// Conversation to open when the user selected only a session.
    pub fn default_conversation_id(&self) -> Option<&str> {
        self.resume_conversation_id
            .as_deref()
            .or(self.root_conversation_id.as_deref())
    }

    pub fn is_subsession(&self) -> bool {
        self.parent.is_some()
    }

    pub fn is_root_session(&self) -> bool {
        self.parent.is_none()
    }

    /// Returns the effective attention state for this session, falling back
    /// cleanly for older/minimal payloads that omit `attention`.
    pub fn effective_attention(&self) -> &str {
        match self.status.as_deref() {
            Some("quarantined") => return "quarantined",
            Some("archived") => return "archived",
            _ => (),
        }
        if self.archived {
            return "archived";
        }
        match self.attention.as_deref() {
            Some(
                "idle" | "running" | "sleeping" | "retrying" | "error" | "quarantined" | "archived",
            ) => self.attention.as_deref().unwrap(),
            _ if self.active => "running",
            _ => "idle",
        }
    }

    pub fn effective_archived(&self) -> bool {
        self.archived || self.status.as_deref() == Some("archived")
    }

    pub fn effective_needs_attention(&self) -> bool {
        if self.effective_archived() {
            false
        } else if let Some(na) = self.needs_attention {
            na
        } else {
            !matches!(
                self.effective_attention(),
                "running" | "sleeping" | "retrying" | "archived"
            )
        }
    }

    pub fn effective_loaded(&self) -> bool {
        self.loaded.unwrap_or(!self.effective_archived())
    }

    pub fn effective_cwd_exists(&self) -> bool {
        self.cwd_exists.unwrap_or(true)
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct CatalogSnapshotFrame {
    #[serde(default)]
    pub version: Option<u32>,
    pub seq: u64,
    #[serde(default)]
    pub sessions: Vec<SessionSummary>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum CatalogEventKind {
    Upsert { session: Box<SessionSummary> },
    Removed { session_id: String },
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct CatalogEventFrame {
    #[serde(default)]
    pub version: Option<u32>,
    pub seq: u64,
    #[serde(flatten)]
    pub kind: CatalogEventKind,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CatalogFrame {
    Snapshot(CatalogSnapshotFrame),
    Event(CatalogEventFrame),
    Unknown { event: Option<String>, data: String },
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct SessionsResponse {
    pub sessions: Vec<SessionSummary>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CreateSessionRequest {
    pub version: u32,
    pub request_id: String,
    pub env_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harness_id: Option<String>,
    pub cwd: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent: Option<SessionParent>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct CreateSessionResponse {
    pub session: SessionSummary,
    pub seq: u64,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct ConversationParent {
    #[serde(deserialize_with = "de_string_or_u64")]
    pub conversation_id: String,
    #[serde(deserialize_with = "de_string_or_u64")]
    pub at: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct ConversationInfo {
    #[serde(deserialize_with = "de_string_or_u64")]
    pub id: String,
    #[serde(default)]
    pub parent: Option<ConversationParent>,
    #[serde(default)]
    pub owner: Option<String>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "de_opt_string_or_u64"
    )]
    pub leaf_entry_id: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct TreeNode {
    #[serde(deserialize_with = "de_string_or_u64")]
    pub id: String,
    #[serde(default, deserialize_with = "de_opt_string_or_u64")]
    pub parent_id: Option<String>,
    #[serde(deserialize_with = "de_string_or_u64")]
    pub conversation_id: String,
    pub kind: String,
    #[serde(default)]
    pub preview: String,
    #[serde(default)]
    pub has_text: bool,
    #[serde(default)]
    pub tool_name: Option<String>,
    #[serde(default)]
    pub aborted: bool,
    #[serde(default)]
    pub is_error: bool,
    #[serde(default)]
    pub error: bool,
    #[serde(default)]
    pub created_at: Option<i64>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct SessionTreeResponse {
    pub session: SessionSummary,
    #[serde(default)]
    pub conversations: Vec<ConversationInfo>,
    #[serde(default)]
    pub nodes: Vec<TreeNode>,
    #[serde(default)]
    pub truncated: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct SessionDetailResponse {
    pub session: SessionSummary,
    #[serde(default)]
    pub conversations: Vec<ConversationInfo>,
    #[serde(default)]
    pub tasks: Vec<Value>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct TranscriptEntry {
    #[serde(deserialize_with = "de_string_or_u64")]
    pub id: String,
    #[serde(default, deserialize_with = "de_opt_string_or_u64")]
    pub conversation_id: Option<String>,
    #[serde(default)]
    pub seq: Option<u64>,
    pub kind: String,
    #[serde(default)]
    pub data: Value,
    #[serde(default)]
    pub created_at: Option<i64>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct EntriesPageResponse {
    pub items: Vec<TranscriptEntry>,
    #[serde(default, deserialize_with = "de_opt_string_or_u64")]
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TextContentBlock {
    #[serde(rename = "type")]
    pub kind: String,
    pub text: String,
}

impl TextContentBlock {
    pub fn text(text: impl Into<String>) -> Self {
        Self {
            kind: "text".to_string(),
            text: text.into(),
        }
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum WhenBusy {
    FollowUp,
    Steer,
    Reject,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum WhenIdle {
    Start,
    Reject,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CommandEnvelope {
    pub version: u32,
    pub request_id: String,
    pub command: String,
    pub conversation_id: u64,
    pub args: Value,
}

impl CommandEnvelope {
    pub fn submit_input(
        request_id: impl Into<String>,
        conversation_id: u64,
        text: impl Into<String>,
        when_busy: WhenBusy,
        when_idle: WhenIdle,
    ) -> Self {
        Self {
            version: 1,
            request_id: request_id.into(),
            command: "submit".to_string(),
            conversation_id,
            args: serde_json::json!({
                "type": "input",
                "content": [TextContentBlock::text(text)],
                "when_busy": when_busy,
                "when_idle": when_idle,
            }),
        }
    }

    pub fn submit_continue(request_id: impl Into<String>, conversation_id: u64) -> Self {
        Self {
            version: 1,
            request_id: request_id.into(),
            command: "submit".to_string(),
            conversation_id,
            args: serde_json::json!({
                "type": "continue"
            }),
        }
    }

    pub fn abort(
        request_id: impl Into<String>,
        conversation_id: u64,
        task_id: Option<u64>,
        reason: Option<&str>,
    ) -> Self {
        let mut args = Map::new();
        if let Some(tid) = task_id {
            args.insert("task_id".to_string(), Value::Number(tid.into()));
        }
        if let Some(r) = reason {
            args.insert("reason".to_string(), Value::String(r.to_string()));
        }
        Self {
            version: 1,
            request_id: request_id.into(),
            command: "abort".to_string(),
            conversation_id,
            args: Value::Object(args),
        }
    }

    pub fn approve_tool(
        request_id: impl Into<String>,
        conversation_id: u64,
        task_id: u64,
        decision: &str,
        reason: Option<&str>,
    ) -> Self {
        let mut args = Map::new();
        args.insert("task_id".to_string(), Value::Number(task_id.into()));
        args.insert("decision".to_string(), Value::String(decision.to_string()));
        if let Some(r) = reason {
            args.insert("reason".to_string(), Value::String(r.to_string()));
        }
        Self {
            version: 1,
            request_id: request_id.into(),
            command: "approve_tool".to_string(),
            conversation_id,
            args: Value::Object(args),
        }
    }

    pub fn fork(request_id: impl Into<String>, conversation_id: u64, at_entry_id: u64) -> Self {
        Self {
            version: 1,
            request_id: request_id.into(),
            command: "fork".to_string(),
            conversation_id,
            args: serde_json::json!({
                "at_entry_id": at_entry_id
            }),
        }
    }

    pub fn fork_and_submit(
        request_id: impl Into<String>,
        conversation_id: u64,
        at_entry_id: u64,
        text: impl Into<String>,
        when_busy: WhenBusy,
        when_idle: WhenIdle,
    ) -> Self {
        Self {
            version: 1,
            request_id: request_id.into(),
            command: "fork_and_submit".to_string(),
            conversation_id,
            args: serde_json::json!({
                "at_entry_id": at_entry_id,
                "content": [TextContentBlock::text(text)],
                "when_busy": when_busy,
                "when_idle": when_idle,
            }),
        }
    }

    pub fn configure(
        request_id: impl Into<String>,
        conversation_id: u64,
        model: Option<&str>,
        thinking: Option<&str>,
        budget: Option<Option<RunBudget>>,
        approval_policy: Option<ApprovalPolicy>,
    ) -> Self {
        let mut args = Map::new();
        if let Some(m) = model {
            args.insert("model".to_string(), Value::String(m.to_string()));
        }
        if let Some(t) = thinking {
            args.insert("thinking".to_string(), Value::String(t.to_string()));
        }
        if let Some(b) = budget {
            let val = match b {
                Some(inner) => serde_json::to_value(inner).unwrap_or(Value::Null),
                None => Value::Null,
            };
            args.insert("budget".to_string(), val);
        }
        if let Some(policy) = approval_policy {
            if let Ok(val) = serde_json::to_value(policy) {
                args.insert("approval_policy".to_string(), val);
            }
        }
        Self {
            version: 1,
            request_id: request_id.into(),
            command: "configure".to_string(),
            conversation_id,
            args: Value::Object(args),
        }
    }
    pub fn rename(
        request_id: impl Into<String>,
        conversation_id: u64,
        title: Option<&str>,
    ) -> Self {
        let mut args = Map::new();
        args.insert(
            "title".to_string(),
            match title {
                Some(t) => Value::String(t.to_string()),
                None => Value::Null,
            },
        );
        Self {
            version: 1,
            request_id: request_id.into(),
            command: "rename".to_string(),
            conversation_id,
            args: Value::Object(args),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct CommandReceipt {
    #[serde(default)]
    pub version: Option<u32>,
    pub request_id: String,
    #[serde(default)]
    pub seq: Option<u64>,
    #[serde(default, deserialize_with = "de_opt_string_or_u64")]
    pub submission_id: Option<String>,
    #[serde(default, deserialize_with = "de_opt_string_or_u64")]
    pub conversation_id: Option<String>,
    #[serde(default)]
    pub status: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default)]
    pub withdrawn: Vec<Value>,
    #[serde(default)]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Deserialize, PartialEq)]
pub struct ErrorResponse {
    #[serde(default)]
    pub error: Option<String>,
    #[serde(default)]
    pub reason: Option<Value>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct SnapshotFrame {
    #[serde(default)]
    pub version: Option<u32>,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default, deserialize_with = "de_opt_string_or_u64")]
    pub conversation_id: Option<String>,
    pub seq: u64,
    #[serde(default, deserialize_with = "de_opt_string_or_u64")]
    pub before_entry_id: Option<String>,
    #[serde(default)]
    pub has_more: Option<bool>,
    #[serde(default)]
    pub entries: Vec<TranscriptEntry>,
    #[serde(default)]
    pub docs: Option<Value>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct CommitFrame {
    #[serde(default)]
    pub version: Option<u32>,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default, deserialize_with = "de_opt_string_or_u64")]
    pub conversation_id: Option<String>,
    #[serde(default)]
    pub prev_seq: Option<u64>,
    pub seq: u64,
    #[serde(default)]
    pub appended_entries: Vec<TranscriptEntry>,
    #[serde(default)]
    pub doc_ops: Option<Map<String, Value>>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct EphemeralFrame {
    #[serde(default)]
    pub version: Option<u32>,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default, deserialize_with = "de_opt_string_or_u64")]
    pub conversation_id: Option<String>,
    pub base_seq: u64,
    #[serde(default)]
    pub doc_ops: Option<Map<String, Value>>,
    #[serde(default)]
    pub ops: Option<Vec<Value>>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ServerFrame {
    Snapshot(SnapshotFrame),
    Commit(CommitFrame),
    Ephemeral(EphemeralFrame),
    Unknown { event: Option<String>, data: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SseEvent {
    pub id: Option<String>,
    pub event: Option<String>,
    pub data: String,
}

#[derive(Debug, PartialEq, Eq)]
pub enum FrameDecodeError {
    InvalidJson(String),
}

impl fmt::Display for FrameDecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FrameDecodeError::InvalidJson(msg) => write!(f, "invalid SSE frame JSON: {msg}"),
        }
    }
}

impl std::error::Error for FrameDecodeError {}

impl SseEvent {
    pub fn decode_frame(&self) -> Result<ServerFrame, FrameDecodeError> {
        match self.event.as_deref() {
            Some("snapshot") => {
                let frame: SnapshotFrame = serde_json::from_str(&self.data)
                    .map_err(|e| FrameDecodeError::InvalidJson(e.to_string()))?;
                Ok(ServerFrame::Snapshot(frame))
            }
            Some("commit") => {
                let frame: CommitFrame = serde_json::from_str(&self.data)
                    .map_err(|e| FrameDecodeError::InvalidJson(e.to_string()))?;
                Ok(ServerFrame::Commit(frame))
            }
            Some("ephemeral") => {
                let frame: EphemeralFrame = serde_json::from_str(&self.data)
                    .map_err(|e| FrameDecodeError::InvalidJson(e.to_string()))?;
                Ok(ServerFrame::Ephemeral(frame))
            }
            _ => Ok(ServerFrame::Unknown {
                event: self.event.clone(),
                data: self.data.clone(),
            }),
        }
    }

    pub fn decode_catalog_frame(&self) -> Result<CatalogFrame, FrameDecodeError> {
        match self.event.as_deref() {
            Some("snapshot") => {
                let frame: CatalogSnapshotFrame = serde_json::from_str(&self.data)
                    .map_err(|e| FrameDecodeError::InvalidJson(e.to_string()))?;
                Ok(CatalogFrame::Snapshot(frame))
            }
            Some("catalog") => {
                let frame: CatalogEventFrame = serde_json::from_str(&self.data)
                    .map_err(|e| FrameDecodeError::InvalidJson(e.to_string()))?;
                Ok(CatalogFrame::Event(frame))
            }
            _ => Ok(CatalogFrame::Unknown {
                event: self.event.clone(),
                data: self.data.clone(),
            }),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SseLimitError {
    LineTooLarge { max_bytes: usize },
    EventTooLarge { max_bytes: usize },
}

impl fmt::Display for SseLimitError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SseLimitError::LineTooLarge { max_bytes } => {
                write!(f, "SSE line exceeds {max_bytes} byte limit")
            }
            SseLimitError::EventTooLarge { max_bytes } => {
                write!(f, "SSE event exceeds {max_bytes} byte limit")
            }
        }
    }
}

impl std::error::Error for SseLimitError {}

pub const DEFAULT_MAX_SSE_LINE_BYTES: usize = 16 * 1024 * 1024;
pub const DEFAULT_MAX_SSE_EVENT_BYTES: usize = 32 * 1024 * 1024;
const MAX_SSE_META_BYTES: usize = 4096;

#[derive(Debug)]
pub struct SseParser {
    line_buf: Vec<u8>,
    event_name: Option<String>,
    event_id: Option<String>,
    data_lines: Vec<String>,
    has_fields: bool,
    event_bytes: usize,
    max_line_bytes: usize,
    max_event_bytes: usize,
}

impl Default for SseParser {
    fn default() -> Self {
        Self::with_limits(DEFAULT_MAX_SSE_LINE_BYTES, DEFAULT_MAX_SSE_EVENT_BYTES)
    }
}

impl SseParser {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_limits(max_line_bytes: usize, max_event_bytes: usize) -> Self {
        Self {
            line_buf: Vec::new(),
            event_name: None,
            event_id: None,
            data_lines: Vec::new(),
            has_fields: false,
            event_bytes: 0,
            max_line_bytes: max_line_bytes.max(1),
            max_event_bytes: max_event_bytes.max(1),
        }
    }

    pub fn push_bytes(&mut self, bytes: &[u8]) -> Vec<SseEvent> {
        self.try_push_bytes(bytes).unwrap_or_default()
    }

    pub fn try_push_bytes(&mut self, bytes: &[u8]) -> Result<Vec<SseEvent>, SseLimitError> {
        let mut out = Vec::new();
        for &b in bytes {
            if b == b'\n' {
                if self.line_buf.last() == Some(&b'\r') {
                    self.line_buf.pop();
                }
                let line = String::from_utf8_lossy(&self.line_buf).into_owned();
                self.line_buf.clear();
                if let Some(ev) = self.process_line(&line)? {
                    out.push(ev);
                }
            } else {
                if self.line_buf.len() >= self.max_line_bytes {
                    self.reset_state();
                    return Err(SseLimitError::LineTooLarge {
                        max_bytes: self.max_line_bytes,
                    });
                }
                self.line_buf.push(b);
            }
        }
        Ok(out)
    }

    pub fn finish(&mut self) -> Option<SseEvent> {
        self.try_finish().ok().flatten()
    }

    pub fn try_finish(&mut self) -> Result<Option<SseEvent>, SseLimitError> {
        if !self.line_buf.is_empty() {
            if self.line_buf.last() == Some(&b'\r') {
                self.line_buf.pop();
            }
            let line = String::from_utf8_lossy(&self.line_buf).into_owned();
            self.line_buf.clear();
            if let Some(ev) = self.process_line(&line)? {
                return Ok(Some(ev));
            }
        }
        Ok(self.flush_event())
    }

    fn reset_state(&mut self) {
        self.line_buf.clear();
        self.event_name = None;
        self.event_id = None;
        self.data_lines.clear();
        self.has_fields = false;
        self.event_bytes = 0;
    }

    fn process_line(&mut self, line: &str) -> Result<Option<SseEvent>, SseLimitError> {
        if line.is_empty() {
            return Ok(self.flush_event());
        }
        if line.starts_with(':') {
            return Ok(None);
        }
        let (field, raw_val) = match line.split_once(':') {
            Some((f, v)) => (f, v.strip_prefix(' ').unwrap_or(v)),
            None => (line, ""),
        };

        match field {
            "event" => {
                if raw_val.len() > MAX_SSE_META_BYTES.min(self.max_event_bytes) {
                    self.reset_state();
                    return Err(SseLimitError::EventTooLarge {
                        max_bytes: self.max_event_bytes,
                    });
                }
                let prev_len = self.event_name.as_ref().map_or(0, String::len);
                let next_bytes = self
                    .event_bytes
                    .saturating_sub(prev_len)
                    .saturating_add(raw_val.len());
                if next_bytes > self.max_event_bytes {
                    self.reset_state();
                    return Err(SseLimitError::EventTooLarge {
                        max_bytes: self.max_event_bytes,
                    });
                }
                self.event_bytes = next_bytes;
                self.event_name = Some(raw_val.to_string());
                self.has_fields = true;
            }
            "id" => {
                if !raw_val.contains('\0') {
                    if raw_val.len() > MAX_SSE_META_BYTES.min(self.max_event_bytes) {
                        self.reset_state();
                        return Err(SseLimitError::EventTooLarge {
                            max_bytes: self.max_event_bytes,
                        });
                    }
                    let prev_len = self.event_id.as_ref().map_or(0, String::len);
                    let next_bytes = self
                        .event_bytes
                        .saturating_sub(prev_len)
                        .saturating_add(raw_val.len());
                    if next_bytes > self.max_event_bytes {
                        self.reset_state();
                        return Err(SseLimitError::EventTooLarge {
                            max_bytes: self.max_event_bytes,
                        });
                    }
                    self.event_bytes = next_bytes;
                    self.event_id = Some(raw_val.to_string());
                    self.has_fields = true;
                }
            }
            "data" => {
                let sep = usize::from(!self.data_lines.is_empty());
                let next_bytes = self
                    .event_bytes
                    .saturating_add(raw_val.len())
                    .saturating_add(sep);
                if next_bytes > self.max_event_bytes {
                    self.reset_state();
                    return Err(SseLimitError::EventTooLarge {
                        max_bytes: self.max_event_bytes,
                    });
                }
                self.event_bytes = next_bytes;
                self.data_lines.push(raw_val.to_string());
                self.has_fields = true;
            }
            _ => {}
        }
        Ok(None)
    }

    fn flush_event(&mut self) -> Option<SseEvent> {
        if !self.has_fields && self.data_lines.is_empty() {
            self.event_name = None;
            self.event_id = None;
            self.event_bytes = 0;
            return None;
        }
        let event = self.event_name.take();
        let id = self.event_id.take();
        let data = self.data_lines.join("\n");
        self.data_lines.clear();
        self.has_fields = false;
        self.event_bytes = 0;
        Some(SseEvent { id, event, data })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn command_envelope_serializes_v1_shape() {
        let env = CommandEnvelope::submit_input(
            "req-1",
            1,
            "hello world",
            WhenBusy::FollowUp,
            WhenIdle::Start,
        );
        let val = serde_json::to_value(&env).unwrap();
        assert_eq!(val["version"], 1);
        assert_eq!(val["request_id"], "req-1");
        assert_eq!(val["command"], "submit");
        assert_eq!(val["conversation_id"], 1);
        assert_eq!(val["args"]["type"], "input");
        assert_eq!(val["args"]["when_busy"], "follow_up");
        assert_eq!(val["args"]["when_idle"], "start");
        assert_eq!(val["args"]["content"][0]["type"], "text");
        assert_eq!(val["args"]["content"][0]["text"], "hello world");
    }

    #[test]
    fn fork_and_submit_envelope_serializes_v1_shape_distinct_from_fork() {
        let fork_env = CommandEnvelope::fork("req-fork", 1, 12);
        let fork_val = serde_json::to_value(&fork_env).unwrap();
        assert_eq!(fork_val["command"], "fork");
        assert_eq!(fork_val["conversation_id"], 1);
        assert_eq!(fork_val["args"], serde_json::json!({"at_entry_id": 12}));

        let fs_env = CommandEnvelope::fork_and_submit(
            "req-fs",
            1,
            11,
            "edited prompt",
            WhenBusy::Steer,
            WhenIdle::Start,
        );
        let fs_val = serde_json::to_value(&fs_env).unwrap();
        assert_eq!(fs_val["version"], 1);
        assert_eq!(fs_val["request_id"], "req-fs");
        assert_eq!(fs_val["command"], "fork_and_submit");
        assert_eq!(fs_val["conversation_id"], 1);
        assert_eq!(fs_val["args"]["at_entry_id"], 11);
        assert_eq!(fs_val["args"]["when_busy"], "steer");
        assert_eq!(fs_val["args"]["when_idle"], "start");
        assert_eq!(fs_val["args"]["content"][0]["type"], "text");
        assert_eq!(fs_val["args"]["content"][0]["text"], "edited prompt");

        let receipt: CommandReceipt = serde_json::from_str(
            r#"{"version":1,"request_id":"req-fs","seq":19,"conversation_id":"2","submission_id":"sub-9","status":"placed"}"#,
        )
        .unwrap();
        assert_eq!(receipt.conversation_id.as_deref(), Some("2"));
        assert_eq!(receipt.submission_id.as_deref(), Some("sub-9"));
        assert_eq!(receipt.status.as_deref(), Some("placed"));
        assert_eq!(receipt.seq, Some(19));
    }

    #[test]
    fn sse_parser_handles_chunked_frames_comments_and_multiline_data() {
        let mut parser = SseParser::new();

        let stream = concat!(
            ": keepalive\n\n",
            "id: 4\r\n",
            "event: snapshot\r\n",
            "data: {\"seq\":4,\"entries\":[],\"docs\":{}}\r\n\r\n",
            "event: ephemeral\n",
            "data: {\"base_seq\":4,\n",
            "data: \"ops\":[[\"set\",[\"x\"],1]]}\n\n"
        );

        let mut events = Vec::new();
        for chunk in stream.as_bytes().chunks(7) {
            events.extend(parser.push_bytes(chunk));
        }
        assert_eq!(events.len(), 2);

        assert_eq!(events[0].id.as_deref(), Some("4"));
        assert_eq!(events[0].event.as_deref(), Some("snapshot"));
        match events[0].decode_frame().unwrap() {
            ServerFrame::Snapshot(s) => assert_eq!(s.seq, 4),
            other => panic!("unexpected frame: {other:?}"),
        }

        assert_eq!(events[1].id, None);
        assert_eq!(events[1].event.as_deref(), Some("ephemeral"));
        match events[1].decode_frame().unwrap() {
            ServerFrame::Ephemeral(e) => {
                assert_eq!(e.base_seq, 4);
                assert!(e.ops.is_some());
            }
            other => panic!("unexpected frame: {other:?}"),
        }
    }

    #[test]
    fn session_and_entry_deserialize_numeric_or_string_ids() {
        let json = r#"{
            "session_id": "proj-1",
            "cwd": "/tmp/proj",
            "root_conversation_id": 1,
            "active": true
        }"#;
        let sess: SessionSummary = serde_json::from_str(json).unwrap();
        assert_eq!(sess.root_conversation_id.as_deref(), Some("1"));
        assert!(sess.active);

        let entry_json =
            r#"{"id": 12, "conversation_id": 1, "kind": "assistant", "data": {"text": "ok"}}"#;
        let entry: TranscriptEntry = serde_json::from_str(entry_json).unwrap();
        assert_eq!(entry.id, "12");
        assert_eq!(entry.conversation_id.as_deref(), Some("1"));
    }

    #[test]
    fn sse_parser_enforces_line_and_event_bounds() {
        let mut line_parser = SseParser::with_limits(16, 128);
        let err = line_parser
            .try_push_bytes(b"data: 0123456789abcdef")
            .unwrap_err();
        assert_eq!(err, SseLimitError::LineTooLarge { max_bytes: 16 });

        // State is clean after error and can parse a valid bounded event.
        let ok = line_parser
            .try_push_bytes(b"event: commit\ndata: ok\n\n")
            .unwrap();
        assert_eq!(ok.len(), 1);
        assert_eq!(ok[0].data, "ok");

        let mut ev_parser = SseParser::with_limits(64, 20);
        let err = ev_parser
            .try_push_bytes(b"data: 1234567890\ndata: 1234567890\n\n")
            .unwrap_err();
        assert_eq!(err, SseLimitError::EventTooLarge { max_bytes: 20 });

        let ok2 = ev_parser.try_push_bytes(b"data: small\n\n").unwrap();
        assert_eq!(ok2.len(), 1);
        assert_eq!(ok2[0].data, "small");
    }

    #[test]
    fn session_summary_attention_and_catalog_frames_decode() {
        let minimal: SessionSummary =
            serde_json::from_str(r#"{"session_id":"s1","cwd":"/tmp/a","active":false}"#).unwrap();
        assert_eq!(minimal.attention, None);
        assert_eq!(minimal.queued_count, 0);
        assert_eq!(minimal.effective_attention(), "idle");

        let minimal_active: SessionSummary =
            serde_json::from_str(r#"{"session_id":"s2","cwd":"/tmp/a","active":true}"#).unwrap();
        assert_eq!(minimal_active.effective_attention(), "running");

        let quarantined: SessionSummary = serde_json::from_str(
            r#"{"session_id":"s3","cwd":"/tmp/a","active":false,"status":"quarantined","attention":"idle"}"#,
        )
        .unwrap();
        assert_eq!(quarantined.effective_attention(), "quarantined");

        // Verify backward-compatible lifecycle defaults & helpers
        assert!(minimal.effective_needs_attention());
        assert!(!minimal.effective_archived());
        assert!(minimal.effective_loaded());
        assert!(minimal.effective_cwd_exists());

        assert!(!minimal_active.effective_needs_attention());
        assert!(quarantined.effective_needs_attention());

        let archived_user: SessionSummary = serde_json::from_str(
            r#"{"session_id":"s4","cwd":"/tmp/a","active":false,"attention":"idle","needs_attention":true,"archived":true,"loaded":false,"cwd_exists":false}"#,
        )
        .unwrap();
        assert!(archived_user.effective_archived());
        assert!(!archived_user.effective_needs_attention());
        assert!(!archived_user.effective_loaded());
        assert!(!archived_user.effective_cwd_exists());

        let archived_import: SessionSummary = serde_json::from_str(
            r#"{"session_id":"s5","cwd":"/tmp/a","active":false,"status":"archived","attention":"archived"}"#,
        )
        .unwrap();
        assert!(archived_import.effective_archived());
        assert!(!archived_import.effective_needs_attention());
        assert!(!archived_import.effective_loaded());

        let snap_ev = SseEvent {
            id: Some("4".into()),
            event: Some("snapshot".into()),
            data: r#"{"version":1,"seq":4,"sessions":[{"session_id":"s1","cwd":"/tmp/a","active":true,"attention":"running","activity_kind":"tool","activity_label":"bash","queued_count":2}]}"#.into(),
        };
        match snap_ev.decode_catalog_frame().unwrap() {
            CatalogFrame::Snapshot(snap) => {
                assert_eq!(snap.seq, 4);
                assert_eq!(snap.sessions.len(), 1);
                assert_eq!(snap.sessions[0].effective_attention(), "running");
                assert_eq!(snap.sessions[0].activity_kind.as_deref(), Some("tool"));
                assert_eq!(snap.sessions[0].activity_label.as_deref(), Some("bash"));
                assert_eq!(snap.sessions[0].queued_count, 2);
            }
            other => panic!("expected catalog snapshot, got {other:?}"),
        }

        let upsert_ev = SseEvent {
            id: Some("5".into()),
            event: Some("catalog".into()),
            data: r#"{"version":1,"seq":5,"type":"upsert","session":{"session_id":"s1","cwd":"/tmp/a","attention":"error","activity_label":"model_error"}}"#.into(),
        };
        match upsert_ev.decode_catalog_frame().unwrap() {
            CatalogFrame::Event(CatalogEventFrame {
                seq: 5,
                kind: CatalogEventKind::Upsert { session },
                ..
            }) => {
                assert_eq!(session.effective_attention(), "error");
                assert_eq!(session.activity_label.as_deref(), Some("model_error"));
            }
            other => panic!("expected upsert, got {other:?}"),
        }

        let removed_ev = SseEvent {
            id: Some("6".into()),
            event: Some("catalog".into()),
            data: r#"{"version":1,"seq":6,"type":"removed","session_id":"s1"}"#.into(),
        };
        match removed_ev.decode_catalog_frame().unwrap() {
            CatalogFrame::Event(CatalogEventFrame {
                seq: 6,
                kind: CatalogEventKind::Removed { session_id },
                ..
            }) => assert_eq!(session_id, "s1"),
            other => panic!("expected removed, got {other:?}"),
        }
    }

    #[test]
    fn session_default_conversation_prefers_resume_id_and_accepts_null_or_omitted() {
        for (resume, expected) in [
            (None, "1"),
            (Some(Value::Null), "1"),
            (Some(Value::from("2")), "2"),
        ] {
            let mut wire =
                serde_json::json!({"session_id":"s1", "cwd":"/tmp/a", "root_conversation_id":"1"});
            if let Some(resume) = resume {
                wire["resume_conversation_id"] = resume;
            }
            let summary: SessionSummary = serde_json::from_value(wire).unwrap();
            assert_eq!(summary.default_conversation_id(), Some(expected));
        }
    }

    #[test]
    fn session_parent_and_role_round_trip_and_backward_compat() {
        // Omitted / null parent and role deserialize cleanly as root sessions
        let root_omitted: SessionSummary =
            serde_json::from_str(r#"{"session_id":"root-1","cwd":"/tmp/a"}"#).unwrap();
        assert!(root_omitted.is_root_session());
        assert!(!root_omitted.is_subsession());
        assert_eq!(root_omitted.parent, None);
        assert_eq!(root_omitted.role, None);

        let root_null: SessionSummary = serde_json::from_str(
            r#"{"session_id":"root-2","cwd":"/tmp/a","parent":null,"role":null}"#,
        )
        .unwrap();
        assert!(root_null.is_root_session());
        assert_eq!(root_null.parent, None);

        // Numeric and string IDs inside SessionParent both deserialize cleanly
        let sub_numeric: SessionSummary = serde_json::from_str(
            r#"{
                "session_id": "sub-1",
                "cwd": "/private/tmp/wt-1",
                "parent": {
                    "session_id": "root-1",
                    "conversation_id": 2,
                    "at_entry_id": 42,
                    "task_id": 43,
                    "depth": 1
                },
                "role": "subagent"
            }"#,
        )
        .unwrap();
        assert!(sub_numeric.is_subsession());
        assert!(!sub_numeric.is_root_session());
        assert_eq!(sub_numeric.role.as_deref(), Some("subagent"));
        assert_eq!(
            sub_numeric.parent,
            Some(SessionParent {
                session_id: "root-1".to_string(),
                conversation_id: Some("2".to_string()),
                at_entry_id: Some("42".to_string()),
                task_id: Some("43".to_string()),
                depth: Some(1),
            })
        );

        let sub_string_json = serde_json::to_string(&sub_numeric).unwrap();
        let sub_roundtrip: SessionSummary = serde_json::from_str(&sub_string_json).unwrap();
        assert_eq!(sub_roundtrip, sub_numeric);

        // CreateSessionRequest serializes parent & role when present, omits when None
        let req_with_parent = CreateSessionRequest {
            version: 1,
            request_id: "req-sub".to_string(),
            env_id: "host".to_string(),
            harness_id: Some("coding".to_string()),
            cwd: "/private/tmp/wt-1".to_string(),
            session_id: Some("sub-1".to_string()),
            title: Some("Worker".to_string()),
            agent: Some(serde_json::json!({"model": "google:gemini-4-neon", "thinking": "high"})),
            parent: Some(SessionParent {
                session_id: "root-1".to_string(),
                conversation_id: Some("1".to_string()),
                at_entry_id: Some("42".to_string()),
                task_id: None,
                depth: None,
            }),
            role: Some("subagent".to_string()),
        };
        let req_val = serde_json::to_value(&req_with_parent).unwrap();
        assert_eq!(req_val["parent"]["session_id"], "root-1");
        assert_eq!(req_val["parent"]["conversation_id"], "1");
        assert_eq!(req_val["parent"]["at_entry_id"], "42");
        assert!(req_val["parent"].get("task_id").is_none());
        assert!(req_val["parent"].get("depth").is_none());
        assert_eq!(req_val["role"], "subagent");
        assert_eq!(req_val["harness_id"], "coding");
        let req_back: CreateSessionRequest = serde_json::from_value(req_val).unwrap();
        assert_eq!(req_back, req_with_parent);

        let req_root = CreateSessionRequest {
            version: 1,
            request_id: "req-root".to_string(),
            env_id: "host".to_string(),
            harness_id: None,
            cwd: "/tmp/a".to_string(),
            session_id: None,
            title: None,
            agent: None,
            parent: None,
            role: None,
        };
        let root_val = serde_json::to_value(&req_root).unwrap();
        assert!(root_val.get("parent").is_none());
        assert!(root_val.get("role").is_none());
        assert!(root_val.get("harness_id").is_none());
    }

    #[test]
    fn configure_approve_tool_and_abort_envelopes_serialize_new_fields() {
        let cfg_omit = CommandEnvelope::configure("req-1", 1, Some("fake/m"), None, None, None);
        let v_omit = serde_json::to_value(&cfg_omit).unwrap();
        assert_eq!(v_omit["args"]["model"], "fake/m");
        assert!(v_omit["args"].get("budget").is_none());
        assert!(v_omit["args"].get("approval_policy").is_none());

        let cfg_clear = CommandEnvelope::configure(
            "req-2",
            1,
            None,
            None,
            Some(None),
            Some(ApprovalPolicy::Tools(vec!["bash".to_string()])),
        );
        let v_clear = serde_json::to_value(&cfg_clear).unwrap();
        assert_eq!(v_clear["args"]["budget"], Value::Null);
        assert_eq!(
            v_clear["args"]["approval_policy"],
            serde_json::json!(["bash"])
        );

        let cfg_set = CommandEnvelope::configure(
            "req-3",
            2,
            None,
            Some("high"),
            Some(Some(RunBudget {
                max_turns: Some(12),
                max_cost_usd: Some(1.5),
                max_elapsed_ms: Some(60_000),
            })),
            Some(ApprovalPolicy::mutating()),
        );
        let v_set = serde_json::to_value(&cfg_set).unwrap();
        assert_eq!(v_set["args"]["thinking"], "high");
        assert_eq!(v_set["args"]["budget"]["max_turns"], 12);
        assert_eq!(v_set["args"]["budget"]["max_cost_usd"], 1.5);
        assert_eq!(v_set["args"]["budget"]["max_elapsed_ms"], 60_000);
        assert_eq!(v_set["args"]["approval_policy"], "mutating");

        let approve =
            CommandEnvelope::approve_tool("req-app", 1, 77, "allow", Some("trusted command"));
        let v_app = serde_json::to_value(&approve).unwrap();
        assert_eq!(v_app["command"], "approve_tool");
        assert_eq!(v_app["args"]["task_id"], 77);
        assert_eq!(v_app["args"]["decision"], "allow");
        assert_eq!(v_app["args"]["reason"], "trusted command");

        let abort_task = CommandEnvelope::abort("req-ab", 1, Some(99), Some("cancel_tool"));
        let v_ab = serde_json::to_value(&abort_task).unwrap();
        assert_eq!(v_ab["command"], "abort");
        assert_eq!(v_ab["args"]["task_id"], 99);
        assert_eq!(v_ab["args"]["reason"], "cancel_tool");
    }

    #[test]
    fn harness_descriptor_and_extension_status_decode() {
        let harnesses: HarnessesResponse = serde_json::from_str(
            r#"{"harnesses":[{"id":"coding","name":"Coding","description":"Default coding harness","aliases":["pi"]}]}"#,
        )
        .unwrap();
        assert_eq!(harnesses.harnesses.len(), 1);
        assert_eq!(harnesses.harnesses[0].id, "coding");
        assert_eq!(harnesses.harnesses[0].aliases, vec!["pi"]);

        let status: ExtensionStatusResponse = serde_json::from_str(
            r#"{"version":1,"session_id":"s1","conversation_id":2,"model":"openai_codex:gpt-5","max_age_ms":5000,"extensions":{"account_pool":{"eligible_sources":3,"cooling_sources":1}}}"#,
        )
        .unwrap();
        assert_eq!(status.version, Some(1));
        assert_eq!(status.conversation_id.as_deref(), Some("2"));
        assert_eq!(status.max_age_ms, Some(5000));
        assert_eq!(
            status.extensions["account_pool"]["eligible_sources"],
            serde_json::json!(3)
        );
    }
}
