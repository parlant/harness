use crate::cli::generate_request_id;
use crate::client::{ClientError, DaemonClient, LoginProvider};
use crate::protocol::{
    ApprovalPolicy, CommandEnvelope, CommandReceipt, CreateSessionRequest, CreateSessionResponse,
    EntriesPageResponse, RunBudget, SessionParent, SessionSummary, SessionTreeResponse,
};
use crate::render::sanitize_single_line;
use serde_json::{json, Map, Value};
use std::thread;
use std::time::Duration;

const AMBIGUOUS_IO_MAX_ATTEMPTS: usize = 3;
const RETRY_BACKOFF: Duration = Duration::from_millis(25);
const DEFAULT_ENTRIES_LIMIT: u32 = 50;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    pub sid: String,
    pub cid: String,
    pub cwd: String,
    pub env_id: String,
    pub labels: SessionLabels,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionLabels {
    pub title: Option<String>,
    pub status: Option<String>,
    pub harness_id: Option<String>,
    pub parent: Option<SessionParent>,
    pub archived: bool,
    pub cwd_exists: bool,
    pub needs_attention: bool,
}

impl SessionLabels {
    pub fn is_imported_archive(&self) -> bool {
        self.status.as_deref() == Some("archived")
    }

    pub fn is_archived(&self) -> bool {
        self.archived || self.is_imported_archive()
    }
}

impl Default for SessionLabels {
    fn default() -> Self {
        Self {
            title: None,
            status: None,
            harness_id: None,
            parent: None,
            archived: false,
            cwd_exists: true,
            needs_attention: true,
        }
    }
}

impl From<&SessionSummary> for SessionLabels {
    fn from(session: &SessionSummary) -> Self {
        Self {
            title: session.title.clone(),
            status: session.status.clone(),
            harness_id: session.harness_id.clone(),
            parent: session.parent.clone(),
            archived: session.effective_archived(),
            cwd_exists: session.effective_cwd_exists(),
            needs_attention: session.effective_needs_attention(),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum Effect {
    Submit(CommandEnvelope),
    ForkAndSubmit(CommandEnvelope),
    Sessions,
    Models,
    LoginSources,
    LogoutSources,
    RemoveCodexAccount(String),
    KeyProfiles,
    KeyRemoveProfiles,
    UseKey(String, String),
    RemoveKey(String, String),
    AccountSources,
    ActivateAccount(String),
    AddAccount(String),
    Harnesses,
    NewWithHarness(String),
    Branches,
    Tree,
    Earlier(String),
    Attach(String),
    AttachConversation {
        sid: String,
        cid: Option<String>,
    },
    New,
    NewIn {
        env_id: String,
        cwd: String,
    },
    Fork(u64),
    ForkFrom {
        cid: u64,
        at_entry_id: u64,
    },
    Configure(String, String),
    ConfigureBudget(Option<RunBudget>),
    ConfigureApproval(ApprovalPolicy),
    ApproveTool {
        task_id: u64,
        decision: String,
        reason: Option<String>,
    },
    Abort {
        task_id: Option<u64>,
        reason: Option<String>,
    },
    WorkspaceWait {
        action: String,
        task_id: String,
        lease_id: String,
    },
    Continue,
    Environments,
    Branch(String),
    AttachBranch {
        sid: String,
        cid: String,
    },
    Export {
        last: String,
        path: String,
    },
    Files(String),
    AttachFile(String),
    WorkspaceFiles(String),
    ReadWorkspaceFile(String),
    ReadName,
    Rename(Option<String>),
    UserShell {
        command: String,
        include_in_context: bool,
    },
    Compact(Option<String>),
    TriageSession {
        sid: String,
        needs_attention: bool,
    },
    TriageBranch {
        sid: String,
        cid: String,
        title: Option<String>,
        archived: Option<bool>,
        needs_attention: Option<bool>,
    },
    StopSession {
        sid: String,
    },
    ArchiveSession {
        sid: String,
        archived: bool,
        stop: bool,
    },
    ArchiveCurrent {
        stop: bool,
    },
    ForkSessionCwd {
        cwd: String,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub enum Reply {
    Receipt(CommandReceipt),
    ForkSubmitted {
        target: Target,
        receipt: CommandReceipt,
    },
    Menu(String, Vec<(String, String)>),
    Tree(Box<SessionTreeResponse>),
    Page(EntriesPageResponse),
    Target(Target),
    Message(String),
    SessionName {
        title: Option<String>,
        note: String,
    },
    Attachment(String, Value),
    WorkspaceAttachment {
        path: String,
        env_id: String,
        truncated: bool,
        block: Value,
    },
    CatalogSession {
        session: Box<SessionSummary>,
        note: String,
    },
    ArchivedCurrent {
        sid: String,
    },
}

pub fn execute(
    client: &DaemonClient,
    target: &Target,
    seq: Option<u64>,
    effect: Effect,
) -> Result<Reply, String> {
    match effect {
        Effect::Export { last, path } => {
            super::export::export(client, &target.sid, &target.cid, &last, path.as_ref())
                .map(|n| Reply::Message(format!("Exported {n} entries to {path}")))
        }
        Effect::Files(prefix) => super::files::list(std::path::Path::new("."), &prefix)
            .map(|v| Reply::Menu("client files".into(), v))
            .map_err(|e| e.to_string()),
        Effect::AttachFile(path) => super::files::attach(std::path::Path::new("."), &path)
            .map(|v| Reply::Attachment(path, v))
            .map_err(|e| e.to_string()),
        Effect::Submit(envelope) => {
            if target.sid.trim().is_empty() {
                return Err("cannot submit command: missing session_id".to_string());
            }
            let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
            Ok(Reply::Receipt(receipt))
        }

        Effect::ForkAndSubmit(envelope) => {
            if target.sid.trim().is_empty() {
                return Err("cannot fork_and_submit: missing session_id".to_string());
            }
            if envelope.command != "fork_and_submit" {
                return Err(format!(
                    "cannot fork_and_submit: unexpected command '{}'",
                    sanitize_single_line(&envelope.command)
                ));
            }
            let cid_num = parse_cid(&target.cid)?;
            if envelope.conversation_id != cid_num {
                return Err(format!(
                    "cannot fork_and_submit: wrong branch (expected conversation #{}, got #{})",
                    cid_num, envelope.conversation_id
                ));
            }
            let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
            let new_cid = receipt
                .conversation_id
                .clone()
                .filter(|c| !c.trim().is_empty())
                .ok_or_else(|| "fork_and_submit receipt missing conversation_id".to_string())?;
            Ok(Reply::ForkSubmitted {
                target: Target {
                    sid: target.sid.clone(),
                    cid: new_cid,
                    cwd: target.cwd.clone(),
                    env_id: target.env_id.clone(),
                    labels: target.labels.clone(),
                },
                receipt,
            })
        }

        Effect::Sessions => {
            let env_filter = (!target.env_id.trim().is_empty()).then_some(target.env_id.as_str());
            let mut sessions = if target.cwd.trim().is_empty() {
                client.list_sessions(env_filter, None, None)
            } else {
                client.list_sessions(env_filter, Some(target.cwd.as_str()), Some(false))
            }
            .map_err(|e| format_client_error(&e))?;

            sort_sessions_latest_first(&mut sessions);
            sessions.sort_by_key(|s| s.is_subsession());

            let choices = sessions
                .into_iter()
                .map(|s| {
                    let marker = if s.session_id == target.sid { "* " } else { "" };
                    let title = s
                        .title
                        .as_deref()
                        .map(str::trim)
                        .filter(|t| !t.is_empty())
                        .map(sanitize_single_line)
                        .unwrap_or_else(|| "(untitled)".to_string());
                    let status = if s.status.as_deref() == Some("quarantined") {
                        "quarantined"
                    } else if s.effective_archived() {
                        "archived"
                    } else if s.active {
                        "active"
                    } else if s.effective_attention() == "error" {
                        "error"
                    } else {
                        "idle"
                    };
                    let role_badge = if s.is_subsession() {
                        format!(
                            " [{}]",
                            sanitize_single_line(s.role.as_deref().unwrap_or("subagent"))
                        )
                    } else {
                        String::new()
                    };
                    let label = format!(
                        "{marker}{} — {title} [{status}]{role_badge}",
                        sanitize_single_line(&s.session_id)
                    );
                    (s.session_id, label)
                })
                .collect();

            Ok(Reply::Menu("sessions".to_string(), choices))
        }

        Effect::KeyProfiles | Effect::KeyRemoveProfiles => {
            let removing = effect == Effect::KeyRemoveProfiles;
            let profiles = client.key_profiles().map_err(|e| format_client_error(&e))?;
            if removing {
                let choices: Vec<(String, String)> = profiles
                    .into_iter()
                    .filter(|p| super::login::source_id(&p.provider))
                    .flat_map(|p| {
                        p.sources
                            .into_iter()
                            .filter(|s| super::login::source_id(s))
                            .map(move |source| {
                                let active = if p.active.as_ref() == Some(&source) {
                                    " · active"
                                } else {
                                    ""
                                };
                                (
                                    format!("{}:{source}", p.provider),
                                    format!("{} / {source}{active}", p.provider),
                                )
                            })
                    })
                    .collect();
                if choices.is_empty() {
                    Ok(Reply::Message("No stored provider keys to remove.".into()))
                } else {
                    Ok(Reply::Menu("Remove provider key".into(), choices))
                }
            } else {
                let rows = profiles
                    .into_iter()
                    .filter(|p| super::login::source_id(&p.provider))
                    .flat_map(|p| {
                        if p.sources.is_empty() {
                            vec![(String::new(), format!("{} · no stored key", p.provider))]
                        } else {
                            p.sources
                                .iter()
                                .take(8)
                                .filter(|s| super::login::source_id(s))
                                .map(|source| {
                                    let active = if p.active.as_ref() == Some(source) {
                                        " · active"
                                    } else {
                                        ""
                                    };
                                    (String::new(), format!("{} / {source}{active}", p.provider))
                                })
                                .collect()
                        }
                    })
                    .collect();
                Ok(Reply::Menu(
                    "Provider keys · /key set or /key use".into(),
                    rows,
                ))
            }
        }
        Effect::UseKey(provider, source) => {
            client
                .use_api_key(&provider, &source)
                .map_err(|e| format_client_error(&e))?;
            Ok(Reply::Message(format!("Active {provider} key: {source}")))
        }
        Effect::RemoveKey(provider, source) => {
            client
                .remove_api_key(&provider, &source)
                .map_err(|e| format_client_error(&e))?;
            Ok(Reply::Message(format!("Removed {provider} key: {source}")))
        }
        Effect::LoginSources | Effect::AccountSources | Effect::LogoutSources => {
            let choosing = effect == Effect::AccountSources;
            let logging_out = effect == Effect::LogoutSources;
            let providers = client.login_providers().map_err(|_| {
                "Provider login is unavailable on this daemon. See docs/providers.md.".to_string()
            })?;
            let choices = format_codex_login_choices(&providers);
            if choices.is_empty() && logging_out {
                Ok(Reply::Message(
                    "No Codex accounts configured to log out.".into(),
                ))
            } else if choices.is_empty() && !choosing {
                Ok(Reply::Menu(
                    "Codex sources".into(),
                    vec![("default".into(), "Set up Codex device login".into())],
                ))
            } else if choices.is_empty() {
                Ok(Reply::Message(
                    "No accounts. Use /login or /account add <alias>.".into(),
                ))
            } else {
                let title = if logging_out {
                    "Log out Codex account"
                } else if choosing {
                    "Select stock Codex account"
                } else {
                    "Codex sources"
                };
                Ok(Reply::Menu(title.into(), choices))
            }
        }

        Effect::RemoveCodexAccount(source) => {
            client
                .remove_codex_account(&source)
                .map_err(|e| format_client_error(&e))?;
            Ok(Reply::Message(format!("Removed Codex account: {source}")))
        }

        Effect::ActivateAccount(source) => {
            client
                .activate_codex_account(&source)
                .map_err(|e| format_client_error(&e))?;
            Ok(Reply::Message(format!("Stock Codex account: {source}")))
        }

        Effect::AddAccount(source) => {
            client
                .add_codex_account(&source)
                .map_err(|e| format_client_error(&e))?;
            Ok(Reply::Message(format!(
                "Added {source}. Sign in with /login openai_codex {source}."
            )))
        }

        Effect::Harnesses => {
            let harnesses = client
                .list_harnesses()
                .map_err(|e| format_client_error(&e))?;
            if harnesses.is_empty() {
                return Ok(Reply::Message("No harnesses registered on daemon.".into()));
            }
            let current = target.labels.harness_id.as_deref();
            let choices = harnesses
                .into_iter()
                .map(|h| {
                    let marker = if current == Some(h.id.as_str()) {
                        "* "
                    } else {
                        ""
                    };
                    let id_clean = sanitize_single_line(&h.id);
                    let name_part = h
                        .name
                        .as_deref()
                        .map(str::trim)
                        .filter(|n| !n.is_empty() && *n != h.id)
                        .map(|n| format!(" ({})", sanitize_single_line(n)))
                        .unwrap_or_default();
                    let desc_part = h
                        .description
                        .as_deref()
                        .map(str::trim)
                        .filter(|d| !d.is_empty())
                        .map(|d| format!(" · {}", sanitize_single_line(d)))
                        .unwrap_or_default();
                    (h.id, format!("{marker}{id_clean}{name_part}{desc_part}"))
                })
                .collect();
            Ok(Reply::Menu("harnesses".into(), choices))
        }

        Effect::NewWithHarness(harness_id) => {
            create_new_session_with_harness(client, target, Some(harness_id))
        }

        Effect::Models => {
            let models = client.list_models().map_err(|e| format_client_error(&e))?;
            let choices = models
                .into_iter()
                .map(|m| {
                    let id_clean = sanitize_single_line(&m.id);
                    let name_part = m
                        .name
                        .as_deref()
                        .map(str::trim)
                        .filter(|n| !n.is_empty() && *n != m.id)
                        .map(|n| format!(" ({})", sanitize_single_line(n)))
                        .unwrap_or_default();
                    let provider_part = m
                        .provider_name
                        .as_deref()
                        .map(str::trim)
                        .filter(|p| !p.is_empty())
                        .or_else(|| {
                            m.provider
                                .as_deref()
                                .map(str::trim)
                                .filter(|p| !p.is_empty())
                        })
                        .map(|p| format!(" [{}]", sanitize_single_line(p)))
                        .unwrap_or_default();
                    let unavailable = m
                        .unavailable_reason
                        .as_deref()
                        .map(|reason| format!(" · {}", sanitize_single_line(reason)))
                        .unwrap_or_default();
                    let label = format!("{id_clean}{name_part}{provider_part}{unavailable}");
                    (m.id, label)
                })
                .collect();

            Ok(Reply::Menu("models".to_string(), choices))
        }

        Effect::Branches => {
            if target.sid.trim().is_empty() {
                return Err("cannot list branches: missing session_id".to_string());
            }
            let detail = client
                .get_session_detail(&target.sid)
                .map_err(|e| format_client_error(&e))?;

            let branch_labels = detail.session.branches;
            let choices = detail
                .conversations
                .into_iter()
                .map(|c| {
                    let marker = if c.id == target.cid { "*" } else { " " };
                    let parent = c
                        .parent
                        .as_ref()
                        .map(|p| {
                            format!(
                                " (forked from #{} @ #{})",
                                sanitize_single_line(&p.conversation_id),
                                sanitize_single_line(&p.at)
                            )
                        })
                        .unwrap_or_default();
                    let owner = c
                        .owner
                        .as_deref()
                        .filter(|o| *o != "ownerless")
                        .map(|o| format!(" [{}]", sanitize_single_line(o)))
                        .unwrap_or_default();
                    let label = format!(
                        "{marker} #{}{}{}{}{}",
                        sanitize_single_line(&c.id),
                        branch_labels
                            .iter()
                            .find(|branch| branch.id == c.id)
                            .and_then(|branch| branch.title.as_deref())
                            .map(|name| format!(" · {}", sanitize_single_line(name)))
                            .unwrap_or_default(),
                        if branch_labels
                            .iter()
                            .any(|branch| branch.id == c.id && branch.archived)
                        {
                            " [archived]"
                        } else {
                            ""
                        },
                        parent,
                        owner
                    );
                    (c.id, label)
                })
                .collect();

            Ok(Reply::Menu("branches".to_string(), choices))
        }

        Effect::Tree => {
            if target.sid.trim().is_empty() {
                return Err("cannot load session tree: missing session_id".to_string());
            }
            let tree = client
                .get_session_tree(&target.sid)
                .map_err(|e| format_client_error(&e))?;
            Ok(Reply::Tree(Box::new(tree)))
        }

        Effect::Earlier(cursor) => {
            if target.sid.trim().is_empty() || target.cid.trim().is_empty() {
                return Err(
                    "cannot load earlier entries: missing session or conversation".to_string(),
                );
            }
            if cursor.trim().is_empty() {
                return Err("no earlier entries cursor".to_string());
            }
            let page = client
                .get_entries(
                    &target.sid,
                    &target.cid,
                    Some("desc"),
                    Some(cursor.trim()),
                    Some(DEFAULT_ENTRIES_LIMIT),
                )
                .map_err(|e| format_client_error(&e))?;
            Ok(Reply::Page(page))
        }

        Effect::Attach(sid) => attach_session_target(client, &sid, None),
        Effect::AttachBranch { sid, cid } => attach_session_target(client, &sid, Some(&cid)),

        Effect::AttachConversation { sid, cid } => {
            attach_session_target(client, &sid, cid.as_deref())
        }

        Effect::New => create_new_session(client, target),

        Effect::NewIn { env_id, cwd } => {
            let ws_target = Target {
                sid: String::new(),
                cid: "1".to_string(),
                cwd,
                env_id,
                labels: SessionLabels::default(),
            };
            create_new_session(client, &ws_target)
        }

        Effect::Fork(at_entry_id) => {
            if target.sid.trim().is_empty() {
                return Err("cannot fork: missing session_id".to_string());
            }
            let cid_num = parse_cid(&target.cid)?;
            execute_fork(client, target, cid_num, at_entry_id)
        }

        Effect::ForkFrom { cid, at_entry_id } => {
            if target.sid.trim().is_empty() {
                return Err("cannot fork: missing session_id".to_string());
            }
            if cid == 0 {
                return Err("invalid conversation_id '0'".to_string());
            }
            execute_fork(client, target, cid, at_entry_id)
        }

        Effect::Configure(key, val) => {
            if target.sid.trim().is_empty() {
                return Err("cannot configure: missing session_id".to_string());
            }
            let cid_num = parse_cid(&target.cid)?;
            let envelope = build_configure_envelope(cid_num, seq, &key, &val)?;
            let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
            Ok(Reply::Receipt(receipt))
        }

        Effect::ConfigureBudget(budget) => {
            if target.sid.trim().is_empty() {
                return Err("cannot configure budget: missing session_id".to_string());
            }
            let cid_num = parse_cid(&target.cid)?;
            let mut envelope = CommandEnvelope::configure(
                generate_request_id(),
                cid_num,
                None,
                None,
                Some(budget),
                None,
            );
            if let Some(expected_seq) = seq {
                if let Some(obj) = envelope.args.as_object_mut() {
                    obj.insert(
                        "expected_seq".to_string(),
                        Value::Number(expected_seq.into()),
                    );
                }
            }
            let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
            Ok(Reply::Receipt(receipt))
        }

        Effect::ConfigureApproval(policy) => {
            if target.sid.trim().is_empty() {
                return Err("cannot configure approval_policy: missing session_id".to_string());
            }
            let cid_num = parse_cid(&target.cid)?;
            let mut envelope = CommandEnvelope::configure(
                generate_request_id(),
                cid_num,
                None,
                None,
                None,
                Some(policy),
            );
            if let Some(expected_seq) = seq {
                if let Some(obj) = envelope.args.as_object_mut() {
                    obj.insert(
                        "expected_seq".to_string(),
                        Value::Number(expected_seq.into()),
                    );
                }
            }
            let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
            Ok(Reply::Receipt(receipt))
        }

        Effect::ApproveTool {
            task_id,
            decision,
            reason,
        } => {
            if target.sid.trim().is_empty() {
                return Err("cannot approve tool: missing session_id".to_string());
            }
            let cid_num = parse_cid(&target.cid)?;
            let envelope = CommandEnvelope::approve_tool(
                generate_request_id(),
                cid_num,
                task_id,
                &decision,
                reason.as_deref(),
            );
            let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
            Ok(Reply::Receipt(receipt))
        }

        Effect::Abort { task_id, reason } => {
            if target.sid.trim().is_empty() {
                return Err("cannot abort: missing session_id".to_string());
            }
            let cid_num = parse_cid(&target.cid)?;
            let abort_reason = reason.as_deref().unwrap_or("user_abort");
            let envelope =
                CommandEnvelope::abort(generate_request_id(), cid_num, task_id, Some(abort_reason));
            let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
            Ok(Reply::Receipt(receipt))
        }

        Effect::WorkspaceWait {
            action,
            task_id,
            lease_id,
        } => {
            let envelope = CommandEnvelope {
                version: 1,
                request_id: generate_request_id(),
                conversation_id: parse_cid(&target.cid)?,
                command: "workspace_wait".to_string(),
                args: json!({"action": action, "task_id": task_id, "lease_id": lease_id}),
            };
            let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
            Ok(Reply::Receipt(receipt))
        }

        Effect::Continue => {
            if target.sid.trim().is_empty() {
                return Err("cannot continue: missing session_id".to_string());
            }
            let cid_num = parse_cid(&target.cid)?;
            let envelope = CommandEnvelope::submit_continue(generate_request_id(), cid_num);
            let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
            Ok(Reply::Receipt(receipt))
        }

        Effect::Environments => {
            let envs = client
                .get_environments()
                .map_err(|e| format_client_error(&e))?;
            let choices = envs
                .into_iter()
                .map(|env| {
                    let marker = if env.id == target.env_id { "* " } else { "" };
                    let label_part = env
                        .label
                        .as_deref()
                        .map(str::trim)
                        .filter(|l| !l.is_empty())
                        .map(|l| format!(" ({})", sanitize_single_line(l)))
                        .unwrap_or_default();
                    let kind_part = env
                        .kind
                        .as_deref()
                        .map(str::trim)
                        .filter(|k| !k.is_empty())
                        .map(|k| format!(" [{}]", sanitize_single_line(k)))
                        .unwrap_or_default();
                    let cwd_part = env
                        .default_cwd
                        .as_deref()
                        .map(str::trim)
                        .filter(|c| !c.is_empty())
                        .map(|c| format!(" cwd={}", sanitize_single_line(c)))
                        .unwrap_or_default();
                    let label = format!(
                        "{marker}{}{label_part}{kind_part}{cwd_part}",
                        sanitize_single_line(&env.id)
                    );
                    (env.id, label)
                })
                .collect();

            Ok(Reply::Menu("environments".to_string(), choices))
        }

        Effect::Branch(cid) => {
            if target.sid.trim().is_empty() {
                return Err("cannot switch branch: missing session_id".to_string());
            }
            let cid_trimmed = cid.trim();
            if cid_trimmed.is_empty() {
                return Err("cannot switch branch: missing conversation_id".to_string());
            }
            let detail = client
                .get_session_detail(&target.sid)
                .map_err(|e| format_client_error(&e))?;
            if detail.session.status.as_deref() == Some("quarantined") {
                return Err(format!(
                    "session {} is quarantined",
                    sanitize_single_line(&detail.session.session_id)
                ));
            }
            let found = detail
                .conversations
                .into_iter()
                .find(|c| c.id == cid_trimmed)
                .ok_or_else(|| {
                    format!(
                        "conversation #{} not found in session {}",
                        sanitize_single_line(cid_trimmed),
                        sanitize_single_line(&detail.session.session_id)
                    )
                })?;
            let env_id = detail
                .session
                .env_id
                .clone()
                .unwrap_or_else(|| target.env_id.clone());
            Ok(Reply::Target(Target {
                labels: SessionLabels::from(&detail.session),
                sid: detail.session.session_id,
                cid: found.id,
                cwd: detail.session.cwd,
                env_id,
            }))
        }

        Effect::WorkspaceFiles(query) => {
            if target.sid.trim().is_empty() {
                return Err("cannot list workspace files: missing session_id".to_string());
            }
            let q = query.trim();
            let resp = client
                .list_session_files(&target.sid, (!q.is_empty()).then_some(q), None)
                .map_err(|e| format_client_error(&e))?;
            let env_clean = sanitize_single_line(&resp.env_id);
            let mut choices: Vec<(String, String)> = resp
                .entries
                .into_iter()
                .filter_map(|entry| {
                    let clean_path = sanitize_single_line(&entry.path);
                    match entry.kind.as_str() {
                        "dir" => {
                            let dir_id = if entry.path.ends_with('/') {
                                entry.path
                            } else {
                                format!("{}/", entry.path)
                            };
                            let clean_dir = if clean_path.ends_with('/') {
                                clean_path
                            } else {
                                format!("{clean_path}/")
                            };
                            Some((dir_id, format!("{clean_dir} [dir · {env_clean}]")))
                        }
                        "file" => Some((
                            entry.path,
                            format!("{clean_path} [{env_clean} · {} B]", entry.size),
                        )),
                        _ => None,
                    }
                })
                .collect();
            choices.sort_by(|a, b| {
                let a_dir = a.0.ends_with('/');
                let b_dir = b.0.ends_with('/');
                b_dir.cmp(&a_dir).then_with(|| a.0.cmp(&b.0))
            });
            Ok(Reply::Menu("workspace files".to_string(), choices))
        }

        Effect::ReadWorkspaceFile(path) => {
            if target.sid.trim().is_empty() {
                return Err("cannot read workspace file: missing session_id".to_string());
            }
            let trimmed = path.trim();
            if trimmed.is_empty() {
                return Err("cannot read workspace file: missing path".to_string());
            }
            let resp = client
                .read_session_file(&target.sid, trimmed, None, None, None)
                .map_err(|e| format_client_error(&e))?;
            let truncated = resp.has_more || resp.truncated_by_bytes;
            let safe_path = escape_xml_attr(&resp.path);
            let safe_env = escape_xml_attr(&resp.env_id);
            let trunc_attr = if truncated { " truncated=\"true\"" } else { "" };
            let body = resp.lines.join("\n");
            let formatted = if body.is_empty() {
                format!(
                    "<workspace_file env_id=\"{safe_env}\" path=\"{safe_path}\"{trunc_attr}></workspace_file>"
                )
            } else {
                format!(
                    "<workspace_file env_id=\"{safe_env}\" path=\"{safe_path}\"{trunc_attr}>\n{body}\n</workspace_file>"
                )
            };
            let block = json!({
                "type": "text",
                "text": formatted,
            });
            if serde_json::to_vec(&block).map_or(true, |bytes| {
                bytes.len() > super::files::MAX_BLOCK_JSON_BYTES
            }) {
                return Err(format!(
                    "workspace file {} exceeds maximum block size",
                    sanitize_single_line(&resp.path)
                ));
            }
            Ok(Reply::WorkspaceAttachment {
                path: resp.path,
                env_id: resp.env_id,
                truncated,
                block,
            })
        }

        Effect::ReadName => {
            if target.sid.trim().is_empty() {
                return Err("cannot read session name: missing session_id".to_string());
            }
            let detail = client
                .get_session_detail(&target.sid)
                .map_err(|e| format_client_error(&e))?;
            let msg = match detail
                .session
                .title
                .as_deref()
                .map(str::trim)
                .filter(|t| !t.is_empty())
            {
                Some(title) => format!("Session name: {}", sanitize_single_line(title)),
                None => "Session name: (untitled)".to_string(),
            };
            Ok(Reply::SessionName {
                title: detail.session.title,
                note: msg,
            })
        }

        Effect::Rename(title) => {
            if target.sid.trim().is_empty() {
                return Err("cannot rename: missing session_id".to_string());
            }
            let cid_num = parse_cid(&target.cid)?;
            if title.as_ref().is_some_and(|t| t.contains('\0')) {
                return Err("session name cannot contain NUL bytes".to_string());
            }
            // A conversation cursor is not a session-wide rename guard.
            let envelope =
                CommandEnvelope::rename(generate_request_id(), cid_num, title.as_deref());
            let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
            let seq_str = receipt
                .seq
                .map(|s| format!(" · seq {s}"))
                .unwrap_or_default();
            let title = receipt.title;
            let msg = match title.as_deref() {
                Some(name) => format!("Renamed session to {}{seq_str}", sanitize_single_line(name)),
                None => format!("Cleared session name{seq_str}"),
            };
            Ok(Reply::SessionName { title, note: msg })
        }

        Effect::UserShell {
            command,
            include_in_context,
        } => {
            if target.sid.trim().is_empty() {
                return Err("cannot run user_shell: missing session_id".to_string());
            }
            if target.env_id.trim().is_empty()
                || target.cwd.trim().is_empty()
                || !target.cwd.starts_with('/')
            {
                return Err("cannot run user_shell: workspace is not bound".to_string());
            }
            let cid_num = parse_cid(&target.cid)?;
            let expected_seq =
                seq.ok_or_else(|| "cannot run user_shell: missing expected_seq".to_string())?;
            let envelope =
                build_user_shell_envelope(cid_num, expected_seq, &command, include_in_context)?;
            // Unsafe side effect: post once without blind retry or local fallback.
            match client.post_command(&target.sid, &envelope) {
                Ok(receipt) => Ok(Reply::Receipt(receipt)),
                Err(err) if is_ambiguous_io_error(&err) => Err(format!(
                    "user_shell outcome unknown (request_id={}): {}; check transcript before re-running",
                    sanitize_single_line(&envelope.request_id),
                    sanitize_single_line(&err.to_string())
                )),
                Err(err) => Err(format_client_error(&err)),
            }
        }

        Effect::Compact(instructions) => {
            if target.sid.trim().is_empty() {
                return Err("cannot compact: missing session_id".to_string());
            }
            let cid_num = parse_cid(&target.cid)?;
            let expected_seq =
                seq.ok_or_else(|| "cannot compact: missing expected_seq".to_string())?;
            let envelope = build_compact_envelope(cid_num, expected_seq, instructions.as_deref())?;
            let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
            Ok(Reply::Receipt(receipt))
        }

        Effect::TriageSession {
            sid,
            needs_attention,
        } => {
            if sid.trim().is_empty() {
                return Err("cannot triage session: missing session_id".to_string());
            }
            let session = client
                .triage_session(&sid, needs_attention)
                .map_err(|e| format_client_error(&e))?;
            let note = if session.effective_needs_attention() {
                "Marked as needing attention".to_string()
            } else {
                "Marked as not needing attention".to_string()
            };
            Ok(Reply::CatalogSession {
                session: Box::new(session),
                note,
            })
        }

        Effect::TriageBranch {
            sid,
            cid,
            title,
            archived,
            needs_attention,
        } => {
            let session = client
                .triage_branch(&sid, &cid, title.as_deref(), archived, needs_attention)
                .map_err(|e| format_client_error(&e))?;
            Ok(Reply::CatalogSession {
                session: Box::new(session),
                note: format!("Updated branch #{}", sanitize_single_line(&cid)),
            })
        }

        Effect::StopSession { sid } => {
            if sid.trim().is_empty() {
                return Err("cannot stop session: missing session_id".to_string());
            }
            let session = client
                .stop_session(&sid, Some("user_stop"))
                .map_err(|e| format_client_error(&e))?;
            let note = format!("Stopped {}", sanitize_single_line(&session.session_id));
            Ok(Reply::CatalogSession {
                session: Box::new(session),
                note,
            })
        }

        Effect::ArchiveSession {
            sid,
            archived,
            stop,
        } => {
            if sid.trim().is_empty() {
                return Err("cannot archive session: missing session_id".to_string());
            }
            let session = client
                .archive_session(&sid, archived, stop)
                .map_err(|e| format_archive_error(&e))?;
            let note = if session.effective_archived() {
                format!("Archived {}", sanitize_single_line(&session.session_id))
            } else {
                format!("Unarchived {}", sanitize_single_line(&session.session_id))
            };
            Ok(Reply::CatalogSession {
                session: Box::new(session),
                note,
            })
        }

        Effect::ArchiveCurrent { stop } => {
            if target.sid.trim().is_empty() {
                return Err("cannot archive: missing session_id".to_string());
            }
            let session = client
                .archive_session(&target.sid, true, stop)
                .map_err(|e| format_archive_error(&e))?;
            Ok(Reply::ArchivedCurrent {
                sid: session.session_id,
            })
        }

        Effect::ForkSessionCwd { cwd } => {
            if target.sid.trim().is_empty() {
                return Err("cannot fork session: missing session_id".to_string());
            }
            let env_id = (!target.env_id.trim().is_empty()).then_some(target.env_id.as_str());
            let cid = (!target.cid.trim().is_empty()).then_some(target.cid.as_str());
            let forked = client
                .fork_session(&target.sid, &cwd, env_id, cid, None)
                .map_err(|e| format_client_error(&e))?;
            if forked.session.status.as_deref() == Some("quarantined") {
                return Err(format!(
                    "forked session {} is quarantined",
                    sanitize_single_line(&forked.session.session_id)
                ));
            }
            let labels = SessionLabels::from(&forked.session);
            let actual_env_id = forked
                .session
                .env_id
                .unwrap_or_else(|| target.env_id.clone());
            let new_cid = forked
                .session
                .root_conversation_id
                .unwrap_or_else(|| "1".to_string());
            Ok(Reply::Target(Target {
                sid: forked.session.session_id,
                cid: new_cid,
                cwd: forked.session.cwd,
                env_id: actual_env_id,
                labels,
            }))
        }
    }
}

fn execute_fork(
    client: &DaemonClient,
    target: &Target,
    source_cid: u64,
    at_entry_id: u64,
) -> Result<Reply, String> {
    let envelope = CommandEnvelope::fork(generate_request_id(), source_cid, at_entry_id);
    let receipt = post_command_with_retry(client, &target.sid, &envelope)?;
    let new_cid = receipt
        .conversation_id
        .filter(|c| !c.trim().is_empty())
        .ok_or_else(|| "fork receipt missing conversation_id".to_string())?;
    Ok(Reply::Target(Target {
        sid: target.sid.clone(),
        cid: new_cid,
        cwd: target.cwd.clone(),
        env_id: target.env_id.clone(),
        labels: target.labels.clone(),
    }))
}

fn format_codex_login_choices(providers: &[LoginProvider]) -> Vec<(String, String)> {
    let mut choices = Vec::new();
    for provider in providers
        .iter()
        .filter(|p| p.id == "openai_codex" && p.interaction == "device_code_v1")
    {
        for s in provider
            .sources
            .iter()
            .take(8)
            .filter(|s| super::login::source_id(&s.id))
        {
            let state = match s.state.as_str() {
                "available" => "signed in",
                "refreshing" => "refreshing",
                "refresh_needed" => "refresh needed",
                "reauth_required" => "sign-in required",
                _ => "not signed in",
            };
            let mut tags = vec![state.to_string()];
            if let Some(note) = s
                .status_note
                .as_deref()
                .map(str::trim)
                .filter(|n| !n.is_empty())
            {
                tags.push(sanitize_single_line(note));
            }
            if s.active {
                tags.push("stock active".to_string());
            }
            choices.push((s.id.clone(), format!("{}  [{}]", s.id, tags.join(" · "))));
        }
    }
    choices
}

fn attach_session_target(
    client: &DaemonClient,
    sid: &str,
    preferred_cid: Option<&str>,
) -> Result<Reply, String> {
    if sid.trim().is_empty() {
        return Err("cannot attach: missing session_id".to_string());
    }
    let detail = client
        .get_session_detail(sid)
        .map_err(|e| format_client_error(&e))?;
    if detail.session.status.as_deref() == Some("quarantined") {
        return Err(format!(
            "session {} is quarantined",
            sanitize_single_line(&detail.session.session_id)
        ));
    }
    let preferred = preferred_cid
        .map(str::trim)
        .filter(|c| !c.is_empty())
        .filter(|c| {
            detail.conversations.is_empty() || detail.conversations.iter().any(|conv| conv.id == *c)
        });
    let cid = preferred
        .or_else(|| detail.session.default_conversation_id())
        .or_else(|| detail.conversations.first().map(|c| c.id.as_str()))
        .unwrap_or("1")
        .to_owned();
    let env_id = detail
        .session
        .env_id
        .clone()
        .unwrap_or_else(|| "host".to_string());
    Ok(Reply::Target(Target {
        labels: SessionLabels::from(&detail.session),
        sid: detail.session.session_id,
        cid,
        cwd: detail.session.cwd,
        env_id,
    }))
}

fn create_new_session(client: &DaemonClient, target: &Target) -> Result<Reply, String> {
    create_new_session_with_harness(client, target, None)
}

fn create_new_session_with_harness(
    client: &DaemonClient,
    target: &Target,
    harness_id: Option<String>,
) -> Result<Reply, String> {
    if target.cwd.trim().is_empty() {
        return Err("cannot create session: missing cwd".to_string());
    }
    let expected_env_id = if target.env_id.trim().is_empty() {
        "host".to_string()
    } else {
        target.env_id.clone()
    };
    let stable_sid = generate_request_id();
    let req = CreateSessionRequest {
        version: 1,
        request_id: generate_request_id(),
        env_id: expected_env_id.clone(),
        harness_id,
        cwd: target.cwd.clone(),
        session_id: Some(stable_sid.clone()),
        title: None,
        agent: None,
        parent: None,
        role: None,
    };

    let created = create_session_with_retry(client, &req)?;
    verify_created_target(created, &stable_sid, &expected_env_id, &target.cwd)
}

fn verify_created_target(
    created: CreateSessionResponse,
    expected_sid: &str,
    expected_env_id: &str,
    expected_cwd: &str,
) -> Result<Reply, String> {
    if created.session.session_id != expected_sid {
        return Err(format!(
            "created session id mismatch: expected {}, got {}",
            sanitize_single_line(expected_sid),
            sanitize_single_line(&created.session.session_id)
        ));
    }
    if created.session.status.as_deref() == Some("quarantined") {
        return Err(format!(
            "created session {} is quarantined",
            sanitize_single_line(&created.session.session_id)
        ));
    }
    let labels = SessionLabels::from(&created.session);
    let actual_env_id = created.session.env_id.unwrap_or_else(|| "host".to_string());
    if actual_env_id != expected_env_id {
        return Err(format!(
            "created session env_id mismatch: expected {}, got {}",
            sanitize_single_line(expected_env_id),
            sanitize_single_line(&actual_env_id)
        ));
    }
    if normalize_cwd(&created.session.cwd) != normalize_cwd(expected_cwd) {
        return Err(format!(
            "created session cwd mismatch: expected {}, got {}",
            sanitize_single_line(expected_cwd),
            sanitize_single_line(&created.session.cwd)
        ));
    }
    let cid = created
        .session
        .root_conversation_id
        .unwrap_or_else(|| "1".to_string());

    Ok(Reply::Target(Target {
        sid: created.session.session_id,
        cid,
        cwd: created.session.cwd,
        env_id: actual_env_id,
        labels,
    }))
}

fn normalize_cwd(path: &str) -> &str {
    if path == "/" {
        "/"
    } else {
        path.trim_end_matches('/')
    }
}

fn escape_xml_attr(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for ch in value.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '"' => out.push_str("&quot;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            _ => out.push(ch),
        }
    }
    out
}

fn build_user_shell_envelope(
    conversation_id: u64,
    expected_seq: u64,
    command: &str,
    include_in_context: bool,
) -> Result<CommandEnvelope, String> {
    let trimmed = command.trim();
    if trimmed.is_empty() {
        return Err("shell command cannot be empty".to_string());
    }
    if trimmed.contains('\0') {
        return Err("shell command cannot contain NUL bytes".to_string());
    }
    Ok(CommandEnvelope {
        version: 1,
        request_id: generate_request_id(),
        command: "user_shell".to_string(),
        conversation_id,
        args: json!({
            "command": trimmed,
            "include_in_context": include_in_context,
            "expected_seq": expected_seq,
        }),
    })
}

fn build_compact_envelope(
    conversation_id: u64,
    expected_seq: u64,
    instructions: Option<&str>,
) -> Result<CommandEnvelope, String> {
    let mut args = Map::new();
    args.insert(
        "expected_seq".to_string(),
        Value::Number(expected_seq.into()),
    );
    if let Some(inst) = instructions.map(str::trim).filter(|s| !s.is_empty()) {
        if inst.contains('\0') {
            return Err("compact instructions cannot contain NUL bytes".to_string());
        }
        args.insert("instructions".to_string(), Value::String(inst.to_string()));
    }
    Ok(CommandEnvelope {
        version: 1,
        request_id: generate_request_id(),
        command: "compact".to_string(),
        conversation_id,
        args: Value::Object(args),
    })
}

fn build_configure_envelope(
    conversation_id: u64,
    expected_seq: Option<u64>,
    key: &str,
    val: &str,
) -> Result<CommandEnvelope, String> {
    let mut args = Map::new();
    match key.trim() {
        "model" => {
            if val.trim().is_empty() {
                return Err("configure model cannot be empty".to_string());
            }
            args.insert("model".to_string(), Value::String(val.to_string()));
        }
        "thinking" => {
            if val.trim().is_empty() {
                return Err("configure thinking cannot be empty".to_string());
            }
            args.insert("thinking".to_string(), Value::String(val.to_string()));
        }
        "system_prompt" => {
            args.insert("system_prompt".to_string(), Value::String(val.to_string()));
        }
        "instructions" => {
            args.insert("instructions".to_string(), Value::String(val.to_string()));
        }
        "tools" => {
            let trimmed = val.trim();
            let list: Vec<Value> = if trimmed.starts_with('[') {
                let parsed: Vec<String> = serde_json::from_str(trimmed).map_err(|e| {
                    format!(
                        "invalid tools list: {}",
                        sanitize_single_line(&e.to_string())
                    )
                })?;
                parsed.into_iter().map(Value::String).collect()
            } else if trimmed.is_empty() {
                Vec::new()
            } else {
                trimmed
                    .split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|s| Value::String(s.to_string()))
                    .collect()
            };
            args.insert("tools".to_string(), Value::Array(list));
        }
        other => {
            return Err(format!(
                "unsupported configure key '{}'",
                sanitize_single_line(other)
            ));
        }
    }

    if let Some(seq) = expected_seq {
        args.insert("expected_seq".to_string(), Value::Number(seq.into()));
    }

    Ok(CommandEnvelope {
        version: 1,
        request_id: generate_request_id(),
        command: "configure".to_string(),
        conversation_id,
        args: Value::Object(args),
    })
}

fn post_command_with_retry(
    client: &DaemonClient,
    session_id: &str,
    envelope: &CommandEnvelope,
) -> Result<CommandReceipt, String> {
    for attempt in 0..AMBIGUOUS_IO_MAX_ATTEMPTS {
        match client.post_command(session_id, envelope) {
            Ok(receipt) => return Ok(receipt),
            Err(err) if is_ambiguous_io_error(&err) => {
                if attempt + 1 < AMBIGUOUS_IO_MAX_ATTEMPTS {
                    thread::sleep(RETRY_BACKOFF);
                    continue;
                }
                return Err(format!(
                    "command outcome unknown (request_id={}): {}",
                    sanitize_single_line(&envelope.request_id),
                    sanitize_single_line(&err.to_string())
                ));
            }
            Err(err) => return Err(format_client_error(&err)),
        }
    }
    unreachable!("retry loop always returns")
}

fn create_session_with_retry(
    client: &DaemonClient,
    req: &CreateSessionRequest,
) -> Result<CreateSessionResponse, String> {
    for attempt in 0..AMBIGUOUS_IO_MAX_ATTEMPTS {
        match client.create_session(req) {
            Ok(resp) => return Ok(resp),
            Err(err) if is_ambiguous_io_error(&err) => {
                if attempt + 1 < AMBIGUOUS_IO_MAX_ATTEMPTS {
                    thread::sleep(RETRY_BACKOFF);
                    continue;
                }
                let sid = req.session_id.as_deref().unwrap_or("");
                return Err(format!(
                    "create session outcome unknown (session_id={}): {}",
                    sanitize_single_line(sid),
                    sanitize_single_line(&err.to_string())
                ));
            }
            Err(err) => return Err(format_client_error(&err)),
        }
    }
    unreachable!("retry loop always returns")
}

fn is_ambiguous_io_error(err: &ClientError) -> bool {
    match err {
        ClientError::Io(_) => true,
        ClientError::InvalidResponse(msg) => {
            msg.contains("unexpected EOF") || msg.contains("missing CRLF after HTTP chunk")
        }
        ClientError::InvalidInput(_)
        | ClientError::ConnectionFailed { .. }
        | ClientError::RedirectDisabled { .. }
        | ClientError::HttpStatus { .. } => false,
    }
}

fn format_archive_error(err: &ClientError) -> String {
    match err {
        ClientError::HttpStatus {
            status: 409,
            message,
        } if message.contains("session_busy") => {
            "Session is busy; stop first (s / Esc) or force archive (X / /archive force)"
                .to_string()
        }
        other => format_client_error(other),
    }
}

fn format_client_error(err: &ClientError) -> String {
    match err {
        ClientError::HttpStatus {
            status: 409,
            message,
        } => {
            format!("conflict: {}", sanitize_single_line(message))
        }
        other => sanitize_single_line(&other.to_string()),
    }
}

fn parse_cid(cid: &str) -> Result<u64, String> {
    cid.trim()
        .parse::<u64>()
        .ok()
        .filter(|&n| n > 0)
        .ok_or_else(|| format!("invalid conversation_id '{}'", sanitize_single_line(cid)))
}

fn sort_sessions_latest_first(sessions: &mut [SessionSummary]) {
    sessions.sort_by(|a, b| {
        let a_arch = a.effective_archived();
        let b_arch = b.effective_archived();
        let ta = a.updated_at.or(a.created_at).unwrap_or(0);
        let tb = b.updated_at.or(b.created_at).unwrap_or(0);
        a_arch
            .cmp(&b_arch)
            .then_with(|| tb.cmp(&ta))
            .then_with(|| a.session_id.cmp(&b.session_id))
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{DaemonTarget, SecretToken};
    use crate::protocol::{WhenBusy, WhenIdle};
    use serde_json::json;
    use std::io::{Read, Write};
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::path::PathBuf;
    use std::sync::{Arc, Mutex};
    use std::time::{SystemTime, UNIX_EPOCH};

    fn test_target() -> Target {
        Target {
            sid: "sess-1".to_string(),
            cid: "1".to_string(),
            cwd: "/tmp/proj".to_string(),
            env_id: "host".to_string(),
            labels: SessionLabels::default(),
        }
    }

    fn bind_test_socket(tag: &str) -> (PathBuf, UnixListener, DaemonClient) {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let sock_path = PathBuf::from(format!("/tmp/hi-actions-{tag}-{nanos}.sock"));
        let _ = std::fs::remove_file(&sock_path);
        let listener = UnixListener::bind(&sock_path).unwrap();
        let client = DaemonClient::new(
            DaemonTarget::UnixSocket(sock_path.clone()),
            SecretToken::new("tok-actions-test").unwrap(),
        );
        (sock_path, listener, client)
    }

    fn read_http_request(stream: &mut UnixStream) -> (String, String) {
        let mut buf = Vec::new();
        let mut tmp = [0u8; 1024];
        loop {
            let n = stream.read(&mut tmp).unwrap();
            if n == 0 {
                break;
            }
            buf.extend_from_slice(&tmp[..n]);
            if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                let head_end = pos + 4;
                let head_str = String::from_utf8_lossy(&buf[..head_end]).to_string();
                let content_len = head_str
                    .lines()
                    .find_map(|l| {
                        let (k, v) = l.split_once(':')?;
                        if k.eq_ignore_ascii_case("content-length") {
                            v.trim().parse::<usize>().ok()
                        } else {
                            None
                        }
                    })
                    .unwrap_or(0);
                while buf.len() < head_end + content_len {
                    let m = stream.read(&mut tmp).unwrap();
                    if m == 0 {
                        break;
                    }
                    buf.extend_from_slice(&tmp[..m]);
                }
                let body =
                    String::from_utf8_lossy(&buf[head_end..head_end + content_len]).to_string();
                return (head_str, body);
            }
        }
        (String::from_utf8_lossy(&buf).to_string(), String::new())
    }

    fn write_json_response(stream: &mut UnixStream, status: &str, body: &str) {
        write!(
            stream,
            "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        )
        .unwrap();
        stream.flush().unwrap();
    }

    #[test]
    fn submit_retries_ambiguous_io_with_identical_id_and_payload() {
        let (sock_path, listener, client) = bind_test_socket("submit-retry");
        let captured = Arc::new(Mutex::new(Vec::<Value>::new()));
        let captured_srv = Arc::clone(&captured);

        let handle = thread::spawn(move || {
            // Attempt 1: read request, drop socket without response (ambiguous I/O EOF)
            let (mut s1, _) = listener.accept().unwrap();
            let (_head1, body1) = read_http_request(&mut s1);
            captured_srv
                .lock()
                .unwrap()
                .push(serde_json::from_str(&body1).unwrap());
            drop(s1);

            // Attempt 2: return 200 receipt
            let (mut s2, _) = listener.accept().unwrap();
            let (head2, body2) = read_http_request(&mut s2);
            assert!(head2.starts_with("POST /api/v1/sessions/sess-1/commands HTTP/1.1"));
            captured_srv
                .lock()
                .unwrap()
                .push(serde_json::from_str(&body2).unwrap());
            let receipt = r#"{"version":1,"request_id":"req-fixed","seq":7,"submission_id":"sub-1","status":"placed"}"#;
            write_json_response(&mut s2, "200 OK", receipt);
        });

        let env = CommandEnvelope::submit_input(
            "req-fixed",
            1,
            "hello",
            WhenBusy::Steer,
            WhenIdle::Start,
        );
        let reply = execute(
            &client,
            &test_target(),
            Some(6),
            Effect::Submit(env.clone()),
        )
        .unwrap();
        match reply {
            Reply::Receipt(r) => {
                assert_eq!(r.request_id, "req-fixed");
                assert_eq!(r.seq, Some(7));
            }
            other => panic!("unexpected reply: {other:?}"),
        }

        handle.join().unwrap();
        let reqs = captured.lock().unwrap();
        assert_eq!(reqs.len(), 2);
        assert_eq!(reqs[0], reqs[1]);
        assert_eq!(reqs[0]["request_id"], "req-fixed");
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn submit_reports_unknown_when_ambiguous_io_exhausts_retries() {
        let (sock_path, listener, client) = bind_test_socket("submit-unknown");
        let attempts = Arc::new(Mutex::new(0usize));
        let attempts_srv = Arc::clone(&attempts);

        let handle = thread::spawn(move || {
            for _ in 0..3 {
                let (mut s, _) = listener.accept().unwrap();
                let (_head, body) = read_http_request(&mut s);
                let v: Value = serde_json::from_str(&body).unwrap();
                assert_eq!(v["request_id"], "req-ambig");
                *attempts_srv.lock().unwrap() += 1;
                drop(s);
            }
        });

        let env = CommandEnvelope::submit_input(
            "req-ambig",
            1,
            "draft stays",
            WhenBusy::FollowUp,
            WhenIdle::Start,
        );
        let err = execute(&client, &test_target(), None, Effect::Submit(env)).unwrap_err();
        assert!(err.contains("outcome unknown"), "err={err}");
        assert!(err.contains("req-ambig"), "err={err}");

        handle.join().unwrap();
        assert_eq!(*attempts.lock().unwrap(), 3);
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn submit_does_not_retry_http_rejection() {
        let (sock_path, listener, client) = bind_test_socket("submit-422");
        let attempts = Arc::new(Mutex::new(0usize));
        let attempts_srv = Arc::clone(&attempts);

        let handle = thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let _ = read_http_request(&mut s);
            *attempts_srv.lock().unwrap() += 1;
            write_json_response(
                &mut s,
                "422 Unprocessable Entity",
                r#"{"error":"content cannot be empty"}"#,
            );
        });

        let env =
            CommandEnvelope::submit_input("req-bad", 1, "x", WhenBusy::FollowUp, WhenIdle::Start);
        let err = execute(&client, &test_target(), None, Effect::Submit(env)).unwrap_err();
        assert!(!err.contains("outcome unknown"), "err={err}");
        assert!(err.contains("422"), "err={err}");

        handle.join().unwrap();
        assert_eq!(*attempts.lock().unwrap(), 1);
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn menus_return_exact_titles_and_sanitized_labels() {
        let (sock_path, listener, client) = bind_test_socket("menus");

        let handle = thread::spawn(move || {
            // 1. Sessions
            let (mut s1, _) = listener.accept().unwrap();
            let (h1, _) = read_http_request(&mut s1);
            assert!(h1.starts_with(
                "GET /api/v1/sessions?env_id=host&cwd=%2Ftmp%2Fproj&subtree=false HTTP/1.1"
            ));
            write_json_response(
                &mut s1,
                "200 OK",
                r#"{"sessions":[
                    {"session_id":"s-old","title":"older","env_id":"host","cwd":"/tmp/proj","updated_at":10,"active":false},
                    {"session_id":"sess-1","title":"evil\u001b[31mtitle","env_id":"host","cwd":"/tmp/proj","updated_at":20,"active":true}
                ]}"#,
            );

            // 2. Models
            let (mut s2, _) = listener.accept().unwrap();
            let (h2, _) = read_http_request(&mut s2);
            assert!(h2.starts_with("GET /api/v1/models HTTP/1.1"));
            write_json_response(
                &mut s2,
                "200 OK",
                r#"{"models":[{"id":"openai/gpt-5.4","name":"GPT 5.4","provider":"openai"},
                    {"id":"example-router:vendor/Example-Vision","name":"Example Vision Model","provider":"example-router",
                     "provider_name":"Example Model Router","unavailable_reason":"API key required"}]}"#,
            );

            // 3. Branches
            let (mut s3, _) = listener.accept().unwrap();
            let (h3, _) = read_http_request(&mut s3);
            assert!(h3.starts_with("GET /api/v1/sessions/sess-1 HTTP/1.1"));
            write_json_response(
                &mut s3,
                "200 OK",
                r#"{"session":{"session_id":"sess-1","cwd":"/tmp/proj","root_conversation_id":"1","branches":[{"id":"2","title":"Review fix","archived":true} ]},"conversations":[{"id":"1","owner":"ownerless"},{"id":"2","parent":{"conversation_id":"1","at":"5"},"owner":"ownerless"}],"tasks":[]}"#,
            );

            // 4. Environments
            let (mut s4, _) = listener.accept().unwrap();
            let (h4, _) = read_http_request(&mut s4);
            assert!(h4.starts_with("GET /api/v1/environments HTTP/1.1"));
            write_json_response(
                &mut s4,
                "200 OK",
                r#"{"environments":[{"id":"host","kind":"host","label":"Local","default_cwd":"/tmp"}]}"#,
            );
        });

        let target = test_target();

        match execute(&client, &target, None, Effect::Sessions).unwrap() {
            Reply::Menu(title, items) => {
                assert_eq!(title, "sessions");
                assert_eq!(items.len(), 2);
                assert_eq!(items[0].0, "sess-1");
                assert!(!items[0].1.contains('\x1b'));
                assert!(items[0].1.contains("\\x1b[31m"));
                assert_eq!(items[1].0, "s-old");
            }
            other => panic!("unexpected: {other:?}"),
        }

        match execute(&client, &target, None, Effect::Models).unwrap() {
            Reply::Menu(title, items) => {
                assert_eq!(title, "models");
                assert_eq!(items[0].0, "openai/gpt-5.4");
                assert!(items[0].1.contains("GPT 5.4"));
                assert_eq!(items[1].0, "example-router:vendor/Example-Vision");
                assert!(items[1].1.contains("[Example Model Router]"));
                assert!(items[1].1.contains("API key required"));
            }
            other => panic!("unexpected: {other:?}"),
        }

        match execute(&client, &target, None, Effect::Branches).unwrap() {
            Reply::Menu(title, items) => {
                assert_eq!(title, "branches");
                assert_eq!(items.len(), 2);
                assert_eq!(items[0].0, "1");
                assert!(items[0].1.starts_with("* #1"));
                assert_eq!(items[1].0, "2");
                assert!(items[1].1.contains("Review fix"));
                assert!(items[1].1.contains("[archived]"));
                assert!(items[1].1.contains("forked from #1 @ #5"));
            }
            other => panic!("unexpected: {other:?}"),
        }

        match execute(&client, &target, None, Effect::Environments).unwrap() {
            Reply::Menu(title, items) => {
                assert_eq!(title, "environments");
                assert_eq!(items[0].0, "host");
                assert!(items[0].1.contains("Local"));
            }
            other => panic!("unexpected: {other:?}"),
        }

        handle.join().unwrap();
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn new_uses_stable_session_id_across_retry_and_checks_returned_target() {
        let (sock_path, listener, client) = bind_test_socket("new-retry");
        let seen_reqs = Arc::new(Mutex::new(Vec::<Value>::new()));
        let seen_srv = Arc::clone(&seen_reqs);

        let handle = thread::spawn(move || {
            // Attempt 1: ambiguous EOF
            let (mut s1, _) = listener.accept().unwrap();
            let (_h1, b1) = read_http_request(&mut s1);
            seen_srv
                .lock()
                .unwrap()
                .push(serde_json::from_str(&b1).unwrap());
            drop(s1);

            // Attempt 2: returns matching session
            let (mut s2, _) = listener.accept().unwrap();
            let (h2, b2) = read_http_request(&mut s2);
            assert!(h2.starts_with("POST /api/v1/sessions HTTP/1.1"));
            let v2: Value = serde_json::from_str(&b2).unwrap();
            let sid = v2["session_id"].as_str().unwrap().to_string();
            seen_srv.lock().unwrap().push(v2);
            let resp = json!({
                "session": {
                    "session_id": sid,
                    "env_id": "host",
                    "cwd": "/tmp/proj",
                    "root_conversation_id": "1",
                    "status": "ok"
                },
                "seq": 1
            })
            .to_string();
            write_json_response(&mut s2, "200 OK", &resp);

            // Second call: daemon returns mismatched workspace cwd -> must fail check
            let (mut s3, _) = listener.accept().unwrap();
            let (_h3, b3) = read_http_request(&mut s3);
            let v3: Value = serde_json::from_str(&b3).unwrap();
            let sid3 = v3["session_id"].as_str().unwrap().to_string();
            let bad_resp = json!({
                "session": {
                    "session_id": sid3,
                    "env_id": "host",
                    "cwd": "/tmp/other-workspace",
                    "root_conversation_id": "1",
                    "status": "ok"
                },
                "seq": 1
            })
            .to_string();
            write_json_response(&mut s3, "200 OK", &bad_resp);
        });

        let target = test_target();
        let reply = execute(&client, &target, None, Effect::New).unwrap();
        let reqs = seen_reqs.lock().unwrap();
        assert_eq!(reqs.len(), 2);
        assert_eq!(reqs[0], reqs[1]);
        let stable_sid = reqs[0]["session_id"].as_str().unwrap();
        assert!(!stable_sid.is_empty());
        assert_eq!(
            reply,
            Reply::Target(Target {
                sid: stable_sid.to_string(),
                cid: "1".to_string(),
                cwd: "/tmp/proj".to_string(),
                env_id: "host".to_string(),
                labels: SessionLabels {
                    status: Some("ok".into()),
                    ..SessionLabels::default()
                },
            })
        );
        drop(reqs);

        let err = execute(&client, &target, None, Effect::New).unwrap_err();
        assert!(err.contains("cwd mismatch"), "err={err}");

        handle.join().unwrap();
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn configure_sends_expected_seq_and_surfaces_conflict() {
        let (sock_path, listener, client) = bind_test_socket("configure");

        let handle = thread::spawn(move || {
            // 1. model with expected_seq=12 -> 200
            let (mut s1, _) = listener.accept().unwrap();
            let (_h1, b1) = read_http_request(&mut s1);
            let v1: Value = serde_json::from_str(&b1).unwrap();
            assert_eq!(v1["command"], "configure");
            assert_eq!(v1["conversation_id"], 1);
            assert_eq!(v1["args"]["model"], "example-router:vendor/Example-Vision");
            assert_eq!(v1["args"]["expected_seq"], 12);
            write_json_response(
                &mut s1,
                "200 OK",
                r#"{"version":1,"request_id":"r1","seq":13,"status":"done"}"#,
            );

            // 2. stale expected_seq=12 -> 409 conflict (no retry)
            let (mut s2, _) = listener.accept().unwrap();
            let (_h2, b2) = read_http_request(&mut s2);
            let v2: Value = serde_json::from_str(&b2).unwrap();
            assert_eq!(v2["args"]["thinking"], "high");
            assert_eq!(v2["args"]["expected_seq"], 12);
            write_json_response(
                &mut s2,
                "409 Conflict",
                r#"{"error":"expected_seq mismatch"}"#,
            );
        });

        let target = test_target();
        let ok_reply = execute(
            &client,
            &target,
            Some(12),
            Effect::Configure(
                "model".to_string(),
                "example-router:vendor/Example-Vision".to_string(),
            ),
        )
        .unwrap();
        assert!(matches!(ok_reply, Reply::Receipt(r) if r.seq == Some(13)));

        let err = execute(
            &client,
            &target,
            Some(12),
            Effect::Configure("thinking".to_string(), "high".to_string()),
        )
        .unwrap_err();
        assert!(err.contains("conflict"), "err={err}");
        assert!(err.contains("expected_seq mismatch"), "err={err}");

        handle.join().unwrap();
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn fork_attach_earlier_abort_continue_and_branch() {
        let (sock_path, listener, client) = bind_test_socket("misc");

        let handle = thread::spawn(move || {
            // 1. Fork(42)
            let (mut s1, _) = listener.accept().unwrap();
            let (_h1, b1) = read_http_request(&mut s1);
            let v1: Value = serde_json::from_str(&b1).unwrap();
            assert_eq!(v1["command"], "fork");
            assert_eq!(v1["args"]["at_entry_id"], 42);
            write_json_response(
                &mut s1,
                "200 OK",
                r#"{"version":1,"request_id":"rf","seq":9,"conversation_id":"2","status":"done"}"#,
            );

            // 2. Earlier("40")
            let (mut s2, _) = listener.accept().unwrap();
            let (h2, _) = read_http_request(&mut s2);
            assert!(h2.starts_with(
                "GET /api/v1/sessions/sess-1/conversations/1/entries?order=desc&cursor=40&limit=50 HTTP/1.1"
            ));
            write_json_response(
                &mut s2,
                "200 OK",
                r#"{"items":[{"id":"39","kind":"user","data":{"text":"hi"}}],"next_cursor":"38"}"#,
            );

            // 3. Attach("sess-2")
            let (mut s3, _) = listener.accept().unwrap();
            let (h3, _) = read_http_request(&mut s3);
            assert!(h3.starts_with("GET /api/v1/sessions/sess-2 HTTP/1.1"));
            write_json_response(
                &mut s3,
                "200 OK",
                r#"{"session":{"session_id":"sess-2","env_id":"vm-1","cwd":"/work","root_conversation_id":"3","status":"ok"},"conversations":[],"tasks":[]}"#,
            );

            // 4. Abort
            let (mut s4, _) = listener.accept().unwrap();
            let (_h4, b4) = read_http_request(&mut s4);
            let v4: Value = serde_json::from_str(&b4).unwrap();
            assert_eq!(v4["command"], "abort");
            write_json_response(
                &mut s4,
                "200 OK",
                r#"{"version":1,"request_id":"ra","seq":10,"status":"done"}"#,
            );

            // 5. Continue
            let (mut s5, _) = listener.accept().unwrap();
            let (_h5, b5) = read_http_request(&mut s5);
            let v5: Value = serde_json::from_str(&b5).unwrap();
            assert_eq!(v5["command"], "submit");
            assert_eq!(v5["args"]["type"], "continue");
            write_json_response(
                &mut s5,
                "200 OK",
                r#"{"version":1,"request_id":"rc","seq":11,"submission_id":"sub-c","status":"started"}"#,
            );

            // 6. Branch("2")
            let (mut s6, _) = listener.accept().unwrap();
            let (h6, _) = read_http_request(&mut s6);
            assert!(h6.starts_with("GET /api/v1/sessions/sess-1 HTTP/1.1"));
            write_json_response(
                &mut s6,
                "200 OK",
                r#"{"session":{"session_id":"sess-1","env_id":"host","cwd":"/tmp/proj","root_conversation_id":"1"},"conversations":[{"id":"1"},{"id":"2"}],"tasks":[]}"#,
            );
        });

        let target = test_target();

        let forked = execute(&client, &target, None, Effect::Fork(42)).unwrap();
        assert_eq!(
            forked,
            Reply::Target(Target {
                sid: "sess-1".to_string(),
                cid: "2".to_string(),
                cwd: "/tmp/proj".to_string(),
                env_id: "host".to_string(),
                labels: SessionLabels::default(),
            })
        );

        let page = execute(&client, &target, None, Effect::Earlier("40".to_string())).unwrap();
        match page {
            Reply::Page(p) => {
                assert_eq!(p.items.len(), 1);
                assert_eq!(p.next_cursor.as_deref(), Some("38"));
            }
            other => panic!("unexpected: {other:?}"),
        }

        let attached =
            execute(&client, &target, None, Effect::Attach("sess-2".to_string())).unwrap();
        assert_eq!(
            attached,
            Reply::Target(Target {
                sid: "sess-2".to_string(),
                cid: "3".to_string(),
                cwd: "/work".to_string(),
                env_id: "vm-1".to_string(),
                labels: SessionLabels {
                    status: Some("ok".into()),
                    ..SessionLabels::default()
                },
            })
        );

        let aborted = execute(
            &client,
            &target,
            None,
            Effect::Abort {
                task_id: None,
                reason: None,
            },
        )
        .unwrap();
        assert!(matches!(aborted, Reply::Receipt(r) if r.seq == Some(10)));

        let continued = execute(&client, &target, None, Effect::Continue).unwrap();
        assert!(matches!(continued, Reply::Receipt(r) if r.seq == Some(11)));

        let branched = execute(&client, &target, None, Effect::Branch("2".to_string())).unwrap();
        assert_eq!(
            branched,
            Reply::Target(Target {
                sid: "sess-1".to_string(),
                cid: "2".to_string(),
                cwd: "/tmp/proj".to_string(),
                env_id: "host".to_string(),
                labels: SessionLabels::default(),
            })
        );

        handle.join().unwrap();
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn validation_and_target_mismatch_checks() {
        let client = DaemonClient::new(
            DaemonTarget::UnixSocket(PathBuf::from("/tmp/does-not-exist-hi-actions.sock")),
            SecretToken::new("tok").unwrap(),
        );
        let target = test_target();

        assert!(
            execute(&client, &target, None, Effect::Earlier("".to_string()))
                .unwrap_err()
                .contains("no earlier entries cursor")
        );

        assert!(execute(
            &client,
            &target,
            None,
            Effect::Configure("unknown_key".to_string(), "v".to_string()),
        )
        .unwrap_err()
        .contains("unsupported configure key"));

        // verify_created_target rejects sid mismatch, env_id mismatch, quarantined
        let mismatch_sid = CreateSessionResponse {
            session: SessionSummary {
                branches: vec![],
                session_id: "wrong-sid".to_string(),
                title: None,
                env_id: Some("host".to_string()),
                harness_id: None,
                cwd: "/tmp/proj".to_string(),
                root_conversation_id: Some("1".to_string()),
                resume_conversation_id: None,
                created_at: None,
                updated_at: None,
                active: false,
                attention: None,
                activity_kind: None,
                activity_label: None,
                queued_count: 0,
                next_wake_at: None,
                status: Some("ok".to_string()),
                parent: None,
                role: None,
                needs_attention: None,
                archived: false,
                loaded: None,
                cwd_exists: None,
            },
            seq: 1,
        };
        assert!(
            verify_created_target(mismatch_sid, "expected-sid", "host", "/tmp/proj")
                .unwrap_err()
                .contains("id mismatch")
        );

        let mismatch_env = CreateSessionResponse {
            session: SessionSummary {
                branches: vec![],
                session_id: "expected-sid".to_string(),
                title: None,
                env_id: Some("remote".to_string()),
                harness_id: None,
                cwd: "/tmp/proj".to_string(),
                root_conversation_id: Some("1".to_string()),
                resume_conversation_id: None,
                created_at: None,
                updated_at: None,
                active: false,
                attention: None,
                activity_kind: None,
                activity_label: None,
                queued_count: 0,
                next_wake_at: None,
                status: Some("ok".to_string()),
                parent: None,
                role: None,
                needs_attention: None,
                archived: false,
                loaded: None,
                cwd_exists: None,
            },
            seq: 1,
        };
        assert!(
            verify_created_target(mismatch_env, "expected-sid", "host", "/tmp/proj")
                .unwrap_err()
                .contains("env_id mismatch")
        );
    }

    #[test]
    fn fork_and_submit_posts_atomic_command_and_guards_wrong_branch() {
        let (sock_path, listener, client) = bind_test_socket("fork-and-submit");
        let captured = Arc::new(Mutex::new(Vec::<Value>::new()));
        let captured_srv = Arc::clone(&captured);

        let handle = thread::spawn(move || {
            // 1. Attempt 1 drops socket (ambiguous I/O -> retries with same request_id)
            let (mut s1, _) = listener.accept().unwrap();
            let (_h1, b1) = read_http_request(&mut s1);
            captured_srv
                .lock()
                .unwrap()
                .push(serde_json::from_str(&b1).unwrap());
            drop(s1);

            // 2. Attempt 2 succeeds
            let (mut s2, _) = listener.accept().unwrap();
            let (h2, b2) = read_http_request(&mut s2);
            assert!(h2.starts_with("POST /api/v1/sessions/sess-1/commands HTTP/1.1"));
            captured_srv
                .lock()
                .unwrap()
                .push(serde_json::from_str(&b2).unwrap());
            write_json_response(
                &mut s2,
                "200 OK",
                r#"{"version":1,"request_id":"req-fs-1","seq":15,"conversation_id":"2","submission_id":"sub-9","status":"placed"}"#,
            );

            // 3. Definite 400 entry_not_visible (no retry)
            let (mut s3, _) = listener.accept().unwrap();
            let (_h3, b3) = read_http_request(&mut s3);
            captured_srv
                .lock()
                .unwrap()
                .push(serde_json::from_str(&b3).unwrap());
            write_json_response(
                &mut s3,
                "400 Bad Request",
                r#"{"error":"entry_not_visible"}"#,
            );
        });

        let target = test_target();

        // Wrong branch conversation_id fails before hitting socket
        let wrong_branch_env = CommandEnvelope::fork_and_submit(
            "req-wrong",
            99,
            11,
            "edited",
            WhenBusy::Steer,
            WhenIdle::Start,
        );
        let wrong_err = execute(
            &client,
            &target,
            None,
            Effect::ForkAndSubmit(wrong_branch_env),
        )
        .unwrap_err();
        assert!(wrong_err.contains("wrong branch"), "err={wrong_err}");

        // Matching branch retries ambiguous I/O with identical envelope and switches target
        let fs_env = CommandEnvelope::fork_and_submit(
            "req-fs-1",
            1,
            11,
            "edited prompt",
            WhenBusy::Steer,
            WhenIdle::Start,
        );
        let reply = execute(&client, &target, None, Effect::ForkAndSubmit(fs_env)).unwrap();
        assert_eq!(
            reply,
            Reply::ForkSubmitted {
                target: Target {
                    sid: "sess-1".to_string(),
                    cid: "2".to_string(),
                    cwd: "/tmp/proj".to_string(),
                    env_id: "host".to_string(),
                    labels: SessionLabels::default(),
                },
                receipt: CommandReceipt {
                    version: Some(1),
                    request_id: "req-fs-1".to_string(),
                    seq: Some(15),
                    submission_id: Some("sub-9".to_string()),
                    conversation_id: Some("2".to_string()),
                    status: Some("placed".to_string()),
                    title: None,
                    withdrawn: Vec::new(),
                    reason: None,
                },
            }
        );

        // 400 entry_not_visible is not retried
        let bad_env = CommandEnvelope::fork_and_submit(
            "req-fs-bad",
            1,
            77,
            "stale",
            WhenBusy::FollowUp,
            WhenIdle::Start,
        );
        let err = execute(&client, &target, None, Effect::ForkAndSubmit(bad_env)).unwrap_err();
        assert!(err.contains("entry_not_visible"), "err={err}");

        handle.join().unwrap();
        let reqs = captured.lock().unwrap();
        assert_eq!(reqs.len(), 3);
        assert_eq!(reqs[0], reqs[1]);
        assert_eq!(reqs[0]["command"], "fork_and_submit");
        assert_eq!(reqs[0]["args"]["at_entry_id"], 11);
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn rename_and_read_name_use_the_session_api_and_surface_conflicts() {
        let (sock_path, listener, client) = bind_test_socket("rename");

        let handle = thread::spawn(move || {
            // 1. ReadName -> GET /sessions/sess-1
            let (mut s1, _) = listener.accept().unwrap();
            let (h1, _) = read_http_request(&mut s1);
            assert!(h1.starts_with("GET /api/v1/sessions/sess-1 HTTP/1.1"));
            write_json_response(
                &mut s1,
                "200 OK",
                r#"{"session":{"session_id":"sess-1","title":"Initial Title","cwd":"/tmp/proj","root_conversation_id":"1"},"conversations":[],"tasks":[]}"#,
            );

            // 2. Rename sets the title, regardless of the branch cursor.
            let (mut s2, _) = listener.accept().unwrap();
            let (_h2, b2) = read_http_request(&mut s2);
            let v2: Value = serde_json::from_str(&b2).unwrap();
            assert_eq!(v2["command"], "rename");
            assert_eq!(v2["conversation_id"], 1);
            assert_eq!(v2["args"], serde_json::json!({"title": "New\tName"}));
            write_json_response(
                &mut s2,
                "200 OK",
                r#"{"version":1,"request_id":"r1","seq":13,"status":"done","title":"New Name"}"#,
            );

            // 3. Other conflicts, such as an archived session, still reach the user.
            let (mut s3, _) = listener.accept().unwrap();
            let (_h3, b3) = read_http_request(&mut s3);
            let v3: Value = serde_json::from_str(&b3).unwrap();
            assert_eq!(v3["command"], "rename");
            assert_eq!(v3["args"], serde_json::json!({"title": "Other Name"}));
            write_json_response(
                &mut s3,
                "409 Conflict",
                r#"{"error":"session is archived"}"#,
            );
        });

        let target = test_target();

        let read_reply = execute(&client, &target, Some(12), Effect::ReadName).unwrap();
        assert_eq!(
            read_reply,
            Reply::SessionName {
                title: Some("Initial Title".into()),
                note: "Session name: Initial Title".into()
            }
        );

        let rename_reply = execute(
            &client,
            &target,
            Some(12),
            Effect::Rename(Some("New\tName".to_string())),
        )
        .unwrap();
        assert_eq!(
            rename_reply,
            Reply::SessionName {
                title: Some("New Name".into()),
                note: "Renamed session to New Name · seq 13".into()
            }
        );

        let conflict = execute(
            &client,
            &target,
            Some(12),
            Effect::Rename(Some("Other Name".to_string())),
        )
        .unwrap_err();
        assert!(conflict.contains("conflict"), "err={conflict}");
        assert!(conflict.contains("session is archived"), "err={conflict}");

        handle.join().unwrap();
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn workspace_files_and_read_never_fallback_to_local_on_failure() {
        let (sock_path, listener, client) = bind_test_socket("workspace-files");

        let handle = thread::spawn(move || {
            // 1. WorkspaceFiles("src") -> 200
            let (mut s1, _) = listener.accept().unwrap();
            let (h1, _) = read_http_request(&mut s1);
            assert!(
                h1.starts_with("GET /api/v1/sessions/sess-1/files?query=src HTTP/1.1"),
                "h1={h1}"
            );
            write_json_response(
                &mut s1,
                "200 OK",
                r#"{"env_id":"vm-1","cwd":"/remote","entries":[{"path":"src","type":"dir","size":0},{"path":"src/main.rs","type":"file","size":88},{"path":"evil_link","type":"symlink","size":5}],"truncated":false}"#,
            );

            // 2. ReadWorkspaceFile("src/main.rs") -> 200 (truncated)
            let (mut s2, _) = listener.accept().unwrap();
            let (h2, _) = read_http_request(&mut s2);
            assert!(
                h2.starts_with("GET /api/v1/sessions/sess-1/file?path=src%2Fmain.rs HTTP/1.1"),
                "h2={h2}"
            );
            write_json_response(
                &mut s2,
                "200 OK",
                r#"{"env_id":"vm-1","cwd":"/remote","path":"src/main.rs","lines":["fn main() {}"],"start_line":1,"total_lines_read":1,"has_more":true,"truncated_by_bytes":false}"#,
            );

            // 3. WorkspaceFiles failure (503) -> must fail without local fallback
            let (mut s3, _) = listener.accept().unwrap();
            let _ = read_http_request(&mut s3);
            write_json_response(
                &mut s3,
                "503 Service Unavailable",
                r#"{"error":"workspace unavailable"}"#,
            );

            // 4. ReadWorkspaceFile failure (403) -> must fail without local fallback (even for Cargo.toml!)
            let (mut s4, _) = listener.accept().unwrap();
            let _ = read_http_request(&mut s4);
            write_json_response(
                &mut s4,
                "403 Forbidden",
                r#"{"error":"symlinks are not followed"}"#,
            );
        });

        let target = test_target();

        match execute(
            &client,
            &target,
            None,
            Effect::WorkspaceFiles("src".to_string()),
        )
        .unwrap()
        {
            Reply::Menu(title, items) => {
                assert_eq!(title, "workspace files");
                assert_eq!(items.len(), 2); // symlink filtered out
                assert_eq!(items[0].0, "src/");
                assert!(items[0].1.contains("[dir · vm-1]"));
                assert_eq!(items[1].0, "src/main.rs");
                assert!(items[1].1.contains("[vm-1 · 88 B]"));
            }
            other => panic!("unexpected reply: {other:?}"),
        }

        match execute(
            &client,
            &target,
            None,
            Effect::ReadWorkspaceFile("src/main.rs".to_string()),
        )
        .unwrap()
        {
            Reply::WorkspaceAttachment {
                path,
                env_id,
                truncated,
                block,
            } => {
                assert_eq!(path, "src/main.rs");
                assert_eq!(env_id, "vm-1");
                assert!(truncated);
                let text = block["text"].as_str().unwrap();
                assert!(text.contains(
                    "<workspace_file env_id=\"vm-1\" path=\"src/main.rs\" truncated=\"true\">"
                ));
                assert!(text.contains("fn main() {}"));
            }
            other => panic!("unexpected reply: {other:?}"),
        }

        let err_list = execute(
            &client,
            &target,
            None,
            Effect::WorkspaceFiles(String::new()),
        )
        .unwrap_err();
        assert!(err_list.contains("503"), "err={err_list}");

        // Cargo.toml exists locally in clients/tui, so succeeding would mean local fallback happened!
        let err_read = execute(
            &client,
            &target,
            None,
            Effect::ReadWorkspaceFile("Cargo.toml".to_string()),
        )
        .unwrap_err();
        assert!(err_read.contains("403"), "err={err_read}");

        handle.join().unwrap();
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn user_shell_requires_seq_and_bound_workspace_and_never_blind_retries() {
        let (sock_path, listener, client) = bind_test_socket("user-shell");
        let calls = Arc::new(Mutex::new(Vec::<Value>::new()));
        let calls_srv = Arc::clone(&calls);

        let handle = thread::spawn(move || {
            // 1. Valid !cmd -> 200 receipt
            let (mut s1, _) = listener.accept().unwrap();
            let (_h1, b1) = read_http_request(&mut s1);
            let v1: Value = serde_json::from_str(&b1).unwrap();
            calls_srv.lock().unwrap().push(v1);
            write_json_response(
                &mut s1,
                "200 OK",
                r#"{"version":1,"request_id":"u1","seq":10,"submission_id":"sub-u1","status":"placed"}"#,
            );

            // 2. Ambiguous I/O drop on !!cmd -> must NOT retry!
            let (mut s2, _) = listener.accept().unwrap();
            let (_h2, b2) = read_http_request(&mut s2);
            let v2: Value = serde_json::from_str(&b2).unwrap();
            calls_srv.lock().unwrap().push(v2);
            drop(s2);

            // 3. Conflict 409 -> no retry, no fallback
            let (mut s3, _) = listener.accept().unwrap();
            let (_h3, b3) = read_http_request(&mut s3);
            let v3: Value = serde_json::from_str(&b3).unwrap();
            calls_srv.lock().unwrap().push(v3);
            write_json_response(
                &mut s3,
                "409 Conflict",
                r#"{"error":"expected_seq mismatch"}"#,
            );
        });

        let target = test_target();

        // Missing expected_seq fails before network I/O
        let no_seq = execute(
            &client,
            &target,
            None,
            Effect::UserShell {
                command: "echo hi".into(),
                include_in_context: true,
            },
        )
        .unwrap_err();
        assert!(no_seq.contains("expected_seq"), "err={no_seq}");

        // Unbound workspace fails before network I/O
        let unbound = Target {
            cwd: "relative/path".into(),
            ..target.clone()
        };
        let unbound_err = execute(
            &client,
            &unbound,
            Some(9),
            Effect::UserShell {
                command: "echo hi".into(),
                include_in_context: true,
            },
        )
        .unwrap_err();
        assert!(unbound_err.contains("not bound"), "err={unbound_err}");

        // 1. Valid !cmd
        let ok = execute(
            &client,
            &target,
            Some(9),
            Effect::UserShell {
                command: "echo hi".into(),
                include_in_context: true,
            },
        )
        .unwrap();
        assert!(matches!(ok, Reply::Receipt(r) if r.seq == Some(10)));

        // 2. Ambiguous I/O fails immediately without retry
        let ambig = execute(
            &client,
            &target,
            Some(10),
            Effect::UserShell {
                command: "touch /tmp/once".into(),
                include_in_context: false,
            },
        )
        .unwrap_err();
        assert!(ambig.contains("outcome unknown"), "err={ambig}");
        assert!(ambig.contains("check transcript"), "err={ambig}");

        // 3. 409 conflict
        let conflict = execute(
            &client,
            &target,
            Some(10),
            Effect::UserShell {
                command: "ls".into(),
                include_in_context: true,
            },
        )
        .unwrap_err();
        assert!(conflict.contains("conflict"), "err={conflict}");

        handle.join().unwrap();
        let reqs = calls.lock().unwrap();
        assert_eq!(reqs.len(), 3, "must not auto-retry user_shell");
        assert_eq!(reqs[0]["command"], "user_shell");
        assert_eq!(reqs[0]["args"]["command"], "echo hi");
        assert_eq!(reqs[0]["args"]["include_in_context"], true);
        assert_eq!(reqs[0]["args"]["expected_seq"], 9);
        assert_eq!(reqs[1]["command"], "user_shell");
        assert_eq!(reqs[1]["args"]["include_in_context"], false);
        assert_eq!(reqs[1]["args"]["expected_seq"], 10);
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn compact_sends_expected_seq_and_optional_instructions() {
        let (sock_path, listener, client) = bind_test_socket("compact");

        let handle = thread::spawn(move || {
            let (mut s1, _) = listener.accept().unwrap();
            let (_h1, b1) = read_http_request(&mut s1);
            let v1: Value = serde_json::from_str(&b1).unwrap();
            assert_eq!(v1["command"], "compact");
            assert_eq!(v1["conversation_id"], 1);
            assert_eq!(v1["args"], json!({"expected_seq": 20}));
            write_json_response(
                &mut s1,
                "200 OK",
                r#"{"version":1,"request_id":"c1","seq":21,"status":"started"}"#,
            );

            let (mut s2, _) = listener.accept().unwrap();
            let (_h2, b2) = read_http_request(&mut s2);
            let v2: Value = serde_json::from_str(&b2).unwrap();
            assert_eq!(v2["command"], "compact");
            assert_eq!(
                v2["args"],
                json!({"expected_seq": 21, "instructions": "keep paths"})
            );
            write_json_response(
                &mut s2,
                "409 Conflict",
                r#"{"error":"expected_seq mismatch"}"#,
            );
        });

        let target = test_target();
        assert!(execute(&client, &target, None, Effect::Compact(None))
            .unwrap_err()
            .contains("expected_seq"));

        let r1 = execute(&client, &target, Some(20), Effect::Compact(None)).unwrap();
        assert!(matches!(r1, Reply::Receipt(r) if r.seq == Some(21)));

        let r2 = execute(
            &client,
            &target,
            Some(21),
            Effect::Compact(Some("keep paths".into())),
        )
        .unwrap_err();
        assert!(r2.contains("conflict"), "err={r2}");

        handle.join().unwrap();
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn sessions_menu_sorts_roots_before_subsessions_with_badge_and_attach_conversation_switches_branch(
    ) {
        let (sock_path, listener, client) = bind_test_socket("subsession-actions");

        let handle = thread::spawn(move || {
            // 1. GET /api/v1/sessions
            let (mut s1, _) = listener.accept().unwrap();
            let (h1, _) = read_http_request(&mut s1);
            assert!(h1.starts_with("GET /api/v1/sessions?"));
            write_json_response(
                &mut s1,
                "200 OK",
                r#"{"sessions":[
                    {"session_id":"sub-new","title":"Worker","env_id":"host","cwd":"/tmp/proj","updated_at":900,"active":false,"parent":{"session_id":"root-1","conversation_id":"2","at_entry_id":"10","depth":1},"role":"subagent"},
                    {"session_id":"root-1","title":"Main","env_id":"host","cwd":"/tmp/proj","updated_at":500,"active":false}
                ]}"#,
            );

            // 2. GET /api/v1/sessions/root-1 for AttachConversation { sid: "root-1", cid: Some("2") }
            let (mut s2, _) = listener.accept().unwrap();
            let (h2, _) = read_http_request(&mut s2);
            assert!(h2.starts_with("GET /api/v1/sessions/root-1 HTTP/1.1"));
            write_json_response(
                &mut s2,
                "200 OK",
                r#"{"session":{"session_id":"root-1","title":"Main","env_id":"host","cwd":"/tmp/proj","root_conversation_id":"1","status":"ok"},"conversations":[{"id":"1"},{"id":"2"}],"tasks":[]}"#,
            );
        });

        let target = test_target();
        match execute(&client, &target, None, Effect::Sessions).unwrap() {
            Reply::Menu(title, choices) => {
                assert_eq!(title, "sessions");
                assert_eq!(choices.len(), 2);
                assert_eq!(choices[0].0, "root-1");
                assert!(!choices[0].1.contains("[subagent]"));
                assert_eq!(choices[1].0, "sub-new");
                assert!(choices[1].1.contains("[subagent]"));
            }
            other => panic!("expected sessions menu, got {other:?}"),
        }

        match execute(
            &client,
            &target,
            None,
            Effect::AttachConversation {
                sid: "root-1".into(),
                cid: Some("2".into()),
            },
        )
        .unwrap()
        {
            Reply::Target(t) => {
                assert_eq!(t.sid, "root-1");
                assert_eq!(t.cid, "2");
                assert_eq!(t.labels.title.as_deref(), Some("Main"));
            }
            other => panic!("expected target reply, got {other:?}"),
        }

        handle.join().unwrap();
        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn codex_login_choices_include_sanitized_source_status_notes() {
        let providers: Vec<LoginProvider> = serde_json::from_value(json!([
            {
                "id": "openai_codex",
                "interaction": "device_code_v1",
                "status_note": "Managed externally",
                "sources": [
                    {"id": "personal", "state": "available", "active": true, "status_note": "ready · tier A"},
                    {"id": "work", "state": "available", "active": false, "status_note": "busy\u{001b}[31m\nnext"},
                    {"id": "backup", "state": "not_signed_in", "active": false}
                ]
            }
        ]))
        .unwrap();

        let choices = format_codex_login_choices(&providers);
        assert_eq!(
            choices,
            vec![
                (
                    "personal".to_string(),
                    "personal  [signed in · ready · tier A · stock active]".to_string()
                ),
                (
                    "work".to_string(),
                    "work  [signed in · busy\\x1b[31m\\nnext]".to_string()
                ),
                ("backup".to_string(), "backup  [not signed in]".to_string()),
            ]
        );
    }

    #[test]
    fn r6b1_effects_cover_logout_key_remove_harnesses_approval_budget_and_task_abort() {
        let (sock_path, listener, client) = bind_test_socket("r6b1-actions");
        let posted = Arc::new(Mutex::new(Vec::<Value>::new()));
        let posted_srv = Arc::clone(&posted);

        let handle = thread::spawn(move || {
            // 1. GET /api/v1/provider-logins -> LogoutSources
            let (mut s1, _) = listener.accept().unwrap();
            let (h1, _) = read_http_request(&mut s1);
            assert!(h1.starts_with("GET /api/v1/provider-logins HTTP/1.1"));
            write_json_response(
                &mut s1,
                "200 OK",
                r#"{"providers":[{"id":"openai_codex","interaction":"device_code_v1","sources":[{"id":"work","state":"available","active":true}]}]}"#,
            );

            // 2. POST /api/v1/provider-accounts/remove -> RemoveCodexAccount
            let (mut s2, _) = listener.accept().unwrap();
            let (h2, b2) = read_http_request(&mut s2);
            assert!(h2.starts_with("POST /api/v1/provider-accounts/remove HTTP/1.1"));
            assert_eq!(
                serde_json::from_str::<Value>(&b2).unwrap(),
                json!({"source": "work"})
            );
            write_json_response(&mut s2, "200 OK", r#"{"removed":"work"}"#);

            // 3. GET /api/v1/provider-keys -> KeyRemoveProfiles
            let (mut s3, _) = listener.accept().unwrap();
            let (h3, _) = read_http_request(&mut s3);
            assert!(h3.starts_with("GET /api/v1/provider-keys HTTP/1.1"));
            write_json_response(
                &mut s3,
                "200 OK",
                r#"{"providers":[{"provider":"openai","active":"work","sources":["work","personal"]}]}"#,
            );

            // 4. POST /api/v1/provider-keys/remove -> RemoveKey
            let (mut s4, _) = listener.accept().unwrap();
            let (h4, b4) = read_http_request(&mut s4);
            assert!(h4.starts_with("POST /api/v1/provider-keys/remove HTTP/1.1"));
            assert_eq!(
                serde_json::from_str::<Value>(&b4).unwrap(),
                json!({"provider": "openai", "source": "work"})
            );
            write_json_response(&mut s4, "200 OK", r#"{"removed":true}"#);

            // 5. GET /api/v1/harnesses -> Harnesses
            let (mut s5, _) = listener.accept().unwrap();
            let (h5, _) = read_http_request(&mut s5);
            assert!(h5.starts_with("GET /api/v1/harnesses HTTP/1.1"));
            write_json_response(
                &mut s5,
                "200 OK",
                r#"{"harnesses":[{"id":"coding","name":"Coding","description":"Default"}]}"#,
            );

            // 6. POST /api/v1/sessions -> NewWithHarness("coding")
            let (mut s6, _) = listener.accept().unwrap();
            let (h6, b6) = read_http_request(&mut s6);
            assert!(h6.starts_with("POST /api/v1/sessions HTTP/1.1"));
            let v6: Value = serde_json::from_str(&b6).unwrap();
            assert_eq!(v6["harness_id"], "coding");
            let sid = v6["session_id"].as_str().unwrap().to_string();
            write_json_response(
                &mut s6,
                "200 OK",
                &json!({
                    "seq": 1,
                    "session": {
                        "session_id": sid,
                        "env_id": "host",
                        "harness_id": "coding",
                        "cwd": "/tmp/proj",
                        "root_conversation_id": "1"
                    }
                })
                .to_string(),
            );

            // 7..10: ConfigureBudget, ConfigureApproval, ApproveTool, Abort(task_id)
            for seq in 10..=13 {
                let (mut s, _) = listener.accept().unwrap();
                let (_h, b) = read_http_request(&mut s);
                let val: Value = serde_json::from_str(&b).unwrap();
                let req_id = val["request_id"].as_str().unwrap().to_string();
                posted_srv.lock().unwrap().push(val);
                write_json_response(
                    &mut s,
                    "200 OK",
                    &json!({"version":1,"request_id":req_id,"seq":seq,"status":"ok"}).to_string(),
                );
            }
        });

        let mut target = Target {
            sid: "sess-1".into(),
            cid: "1".into(),
            cwd: "/tmp/proj".into(),
            env_id: "host".into(),
            labels: SessionLabels::default(),
        };
        target.labels.harness_id = Some("coding".into());

        match execute(&client, &target, Some(9), Effect::LogoutSources).unwrap() {
            Reply::Menu(title, items) => {
                assert_eq!(title, "Log out Codex account");
                assert_eq!(items[0].0, "work");
            }
            other => panic!("unexpected: {other:?}"),
        }
        assert!(matches!(
            execute(&client, &target, Some(9), Effect::RemoveCodexAccount("work".into())).unwrap(),
            Reply::Message(m) if m.contains("Removed Codex account: work")
        ));
        match execute(&client, &target, Some(9), Effect::KeyRemoveProfiles).unwrap() {
            Reply::Menu(title, items) => {
                assert_eq!(title, "Remove provider key");
                assert_eq!(items[0].0, "openai:work");
            }
            other => panic!("unexpected: {other:?}"),
        }
        assert!(matches!(
            execute(&client, &target, Some(9), Effect::RemoveKey("openai".into(), "work".into())).unwrap(),
            Reply::Message(m) if m.contains("Removed openai key: work")
        ));
        match execute(&client, &target, Some(9), Effect::Harnesses).unwrap() {
            Reply::Menu(title, items) => {
                assert_eq!(title, "harnesses");
                assert!(items[0].1.starts_with("* coding"));
            }
            other => panic!("unexpected: {other:?}"),
        }
        match execute(
            &client,
            &target,
            Some(9),
            Effect::NewWithHarness("coding".into()),
        )
        .unwrap()
        {
            Reply::Target(t) => assert_eq!(t.labels.harness_id.as_deref(), Some("coding")),
            other => panic!("unexpected: {other:?}"),
        }

        execute(
            &client,
            &target,
            Some(9),
            Effect::ConfigureBudget(Some(RunBudget {
                max_turns: Some(5),
                max_cost_usd: Some(0.5),
                max_elapsed_ms: Some(30_000),
            })),
        )
        .unwrap();
        execute(
            &client,
            &target,
            Some(10),
            Effect::ConfigureApproval(ApprovalPolicy::Tools(vec!["bash".into()])),
        )
        .unwrap();
        execute(
            &client,
            &target,
            Some(11),
            Effect::ApproveTool {
                task_id: 77,
                decision: "deny".into(),
                reason: Some("unsafe".into()),
            },
        )
        .unwrap();
        execute(
            &client,
            &target,
            Some(12),
            Effect::Abort {
                task_id: Some(77),
                reason: Some("stop tool".into()),
            },
        )
        .unwrap();

        let cmds = posted.lock().unwrap();
        assert_eq!(cmds[0]["command"], "configure");
        assert_eq!(cmds[0]["args"]["budget"]["max_turns"], 5);
        assert_eq!(cmds[0]["args"]["budget"]["max_elapsed_ms"], 30_000);
        assert_eq!(cmds[1]["command"], "configure");
        assert_eq!(cmds[1]["args"]["approval_policy"], json!(["bash"]));
        assert_eq!(cmds[2]["command"], "approve_tool");
        assert_eq!(cmds[2]["args"]["task_id"], 77);
        assert_eq!(cmds[2]["args"]["decision"], "deny");
        assert_eq!(cmds[2]["args"]["reason"], "unsafe");
        assert_eq!(cmds[3]["command"], "abort");
        assert_eq!(cmds[3]["args"]["task_id"], 77);
        assert_eq!(cmds[3]["args"]["reason"], "stop tool");

        handle.join().unwrap();
        let _ = std::fs::remove_file(&sock_path);
    }
}
