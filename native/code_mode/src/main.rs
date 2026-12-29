use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::io::{self, BufRead, Read, Write};
use std::sync::mpsc;
use std::time::{Duration, Instant};
use wasmtime::{Config, Engine, Linker, Module, Store, StoreLimits, StoreLimitsBuilder};

const GUEST: &[u8] = include_bytes!(env!("HI_CODE_MODE_GUEST"));
const INPUT_LIMIT: usize = 1_048_575; // newline brings total to 1 MiB
const OUTPUT_LIMIT: usize = 1_048_575; // newline brings total to 1 MiB
const SOURCE_LIMIT: usize = 32_768;
const FUEL: u64 = 400_000_000;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    version: u8,
    source: String,
    input: Value,
    capabilities: Vec<String>,
}

#[derive(Clone, Copy, Debug)]
enum Failure {
    InvalidRequest,
    InputLimit,
    SourceLimit,
    Runtime,
    GuestLimit,
    PendingPromise,
    OutputLimit,
    InvalidResult,
    Timeout,
    Protocol,
}

impl Failure {
    fn code(self) -> &'static str {
        match self {
            Self::InvalidRequest => "invalid_request",
            Self::InputLimit => "input_limit",
            Self::SourceLimit => "source_limit",
            Self::Runtime => "runtime_error",
            Self::GuestLimit => "guest_limit",
            Self::PendingPromise => "pending_promise",
            Self::OutputLimit => "output_limit",
            Self::InvalidResult => "invalid_result",
            Self::Timeout => "timeout",
            Self::Protocol => "protocol_error",
        }
    }

    fn response(self) -> Value {
        json!({"ok": false, "error": {"code": self.code(), "message": format!("Code Mode {}", self.code())}})
    }
}

fn validate(bytes: &[u8]) -> Result<Request, Failure> {
    if bytes.len() > INPUT_LIMIT {
        return Err(Failure::InputLimit);
    }
    let request: Request = serde_json::from_slice(bytes).map_err(|_| Failure::InvalidRequest)?;
    if request.version != 2 || request.capabilities.len() > 10_000 {
        return Err(Failure::InvalidRequest);
    }
    if request.source.len() > SOURCE_LIMIT {
        return Err(Failure::SourceLimit);
    }
    if request.capabilities.iter().any(|name| {
        name.is_empty()
            || name.len() > 128
            || !name
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c))
    }) {
        return Err(Failure::InvalidRequest);
    }
    // Values are used only as JSON; serde's recursion limit also bounds parsing.
    let _ = &request.input;
    Ok(request)
}

fn engine() -> Result<Engine, Failure> {
    let mut config = Config::new();
    config.consume_fuel(true);
    config.max_wasm_stack(512 * 1024);
    config.wasm_multi_memory(false);
    config.wasm_memory64(false);
    Engine::new(&config).map_err(|_| Failure::Runtime)
}

fn run(
    bytes: &[u8],
    replies: &mpsc::Receiver<Result<Vec<u8>, Failure>>,
    events: &mpsc::SyncSender<Event>,
) -> Result<Value, Failure> {
    let request = validate(bytes)?;
    let engine = engine()?;
    // Compile only the embedded, source-built interpreter. No AOT deserialization,
    // user modules, filesystem cache, or model-supplied QuickJS bytecode.
    let module = Module::new(&engine, GUEST).map_err(|_| Failure::Runtime)?;
    let mut linker: Linker<StoreLimits> = Linker::new(&engine);
    // libc may retain these unreachable WASI imports. Every one traps: even
    // compromised JS within guest memory cannot acquire ambient host authority.
    for import in module.imports() {
        if import.module() != "wasi_snapshot_preview1"
            || !matches!(
                import.name(),
                "fd_close" | "fd_seek" | "fd_write" | "poll_oneoff"
            )
        {
            return Err(Failure::Runtime);
        }
    }
    linker
        .define_unknown_imports_as_traps(&module)
        .map_err(|_| Failure::Runtime)?;
    let limits = StoreLimitsBuilder::new()
        .memory_size(64 * 1024 * 1024)
        .memories(1)
        .instances(1)
        .tables(1)
        .table_elements(4096)
        .trap_on_grow_failure(true)
        .build();
    let mut store = Store::new(&engine, limits);
    store.limiter(|limits| limits);
    store.set_fuel(FUEL).map_err(|_| Failure::Runtime)?;
    let instance = linker
        .instantiate(&mut store, &module)
        .map_err(|_| Failure::GuestLimit)?;
    let initialize = instance
        .get_typed_func::<(), ()>(&mut store, "_initialize")
        .map_err(|_| Failure::Runtime)?;
    initialize
        .call(&mut store, ())
        .map_err(|_| Failure::GuestLimit)?;
    let memory = instance
        .get_memory(&mut store, "memory")
        .ok_or(Failure::Runtime)?;
    let request_ptr = instance
        .get_typed_func::<(), u32>(&mut store, "request_ptr")
        .map_err(|_| Failure::Runtime)?;
    let offset = request_ptr
        .call(&mut store, ())
        .map_err(|_| Failure::GuestLimit)?;
    memory
        .write(&mut store, offset as usize, bytes)
        .map_err(|_| Failure::Runtime)?;
    let run = instance
        .get_typed_func::<u32, i32>(&mut store, "run")
        .map_err(|_| Failure::Runtime)?;
    guest_status(
        run.call(&mut store, bytes.len() as u32)
            .map_err(|_| Failure::GuestLimit)?,
    )?;
    let step = instance
        .get_typed_func::<(), i32>(&mut store, "step")
        .map_err(|_| Failure::Runtime)?;
    let reply = instance
        .get_typed_func::<u32, i32>(&mut store, "reply")
        .map_err(|_| Failure::Runtime)?;
    let output_ptr = instance
        .get_typed_func::<(), u32>(&mut store, "output_ptr")
        .map_err(|_| Failure::Runtime)?;
    let output_len = instance
        .get_typed_func::<(), u32>(&mut store, "output_len")
        .map_err(|_| Failure::Runtime)?;
    let mut pending = HashSet::new();
    let mut total = 0;
    loop {
        let status = step.call(&mut store, ()).map_err(|_| Failure::GuestLimit)?;
        if status == 7 {
            if pending.is_empty() {
                return Err(Failure::PendingPromise);
            }
            let bytes = replies.recv().map_err(|_| Failure::Protocol)??;
            let id = validate_reply(&bytes)?;
            if !pending.remove(&id) {
                return Err(Failure::Protocol);
            }
            memory
                .write(&mut store, offset as usize, &bytes)
                .map_err(|_| Failure::Runtime)?;
            guest_status(
                reply
                    .call(&mut store, bytes.len() as u32)
                    .map_err(|_| Failure::GuestLimit)?,
            )?;
            continue;
        }
        if status != 6 {
            guest_status(status)?;
        }
        let out_offset = output_ptr
            .call(&mut store, ())
            .map_err(|_| Failure::GuestLimit)? as usize;
        let length = output_len
            .call(&mut store, ())
            .map_err(|_| Failure::GuestLimit)? as usize;
        if length > OUTPUT_LIMIT {
            return Err(Failure::OutputLimit);
        }
        let mut output = vec![0; length];
        memory
            .read(&store, out_offset, &mut output)
            .map_err(|_| Failure::Runtime)?;
        if status == 6 {
            let call: Call = serde_json::from_slice(&output).map_err(|_| Failure::InvalidResult)?;
            total += 1;
            if total > 256
                || call.call != total
                || pending.len() >= 32
                || !call.arguments.is_object()
                || (call.function != "$discover" && !request.capabilities.contains(&call.function))
                || !pending.insert(call.call)
            {
                return Err(Failure::Protocol);
            }
            events
                .send(Event::Call(output))
                .map_err(|_| Failure::Protocol)?;
        } else {
            let response = serde_json::from_slice(&output).map_err(|_| Failure::InvalidResult)?;
            validate_response(&response, pending.len())?;
            return Ok(response);
        }
    }
}

fn guest_status(status: i32) -> Result<(), Failure> {
    match status {
        0 => Ok(()),
        1 => Err(Failure::InvalidRequest),
        3 => Err(Failure::Runtime),
        4 => Err(Failure::PendingPromise),
        5 => Err(Failure::OutputLimit),
        _ => Err(Failure::GuestLimit),
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Call {
    call: u32,
    function: String,
    arguments: Value,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SuccessReply {
    call: u32,
    ok: bool,
    value: Value,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ErrorReply {
    call: u32,
    ok: bool,
    error: HostError,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HostError {
    code: String,
    message: String,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Reply {
    Success(SuccessReply),
    Error(ErrorReply),
}

fn validate_reply(bytes: &[u8]) -> Result<u32, Failure> {
    match serde_json::from_slice(bytes).map_err(|_| Failure::Protocol)? {
        Reply::Success(reply) if reply.ok => {
            let _ = reply.value;
            Ok(reply.call)
        }
        Reply::Error(reply) if !reply.ok => {
            let _ = (reply.error.code, reply.error.message);
            Ok(reply.call)
        }
        _ => Err(Failure::Protocol),
    }
}

fn validate_response(value: &Value, pending: usize) -> Result<(), Failure> {
    let obj = value.as_object().ok_or(Failure::InvalidResult)?;
    match obj.get("ok").and_then(Value::as_bool) {
        Some(true) if obj.len() == 2 && obj.contains_key("value") => {
            if pending == 0 {
                Ok(())
            } else {
                Err(Failure::Protocol)
            }
        }
        // A terminal error ends ownership even with outstanding wire calls.
        // The parent owns callback cleanup; success must still drain all calls.
        Some(false) if obj.len() == 2 => {
            let error = obj
                .get("error")
                .and_then(Value::as_object)
                .ok_or(Failure::InvalidResult)?;
            if error.len() == 2
                && error
                    .get("code")
                    .and_then(Value::as_str)
                    .is_some_and(|s| s.len() <= 80)
                && error
                    .get("message")
                    .and_then(Value::as_str)
                    .is_some_and(|s| s.len() <= 8192)
            {
                Ok(())
            } else {
                Err(Failure::InvalidResult)
            }
        }
        _ => Err(Failure::InvalidResult),
    }
}

fn read_frame(reader: &mut impl BufRead) -> Result<Vec<u8>, Failure> {
    let mut bytes = Vec::new();
    reader
        .take((INPUT_LIMIT + 2) as u64)
        .read_until(b'\n', &mut bytes)
        .map_err(|_| Failure::InvalidRequest)?;
    if bytes.last() != Some(&b'\n') {
        return Err(if bytes.len() > INPUT_LIMIT {
            Failure::InputLimit
        } else {
            Failure::InvalidRequest
        });
    }
    bytes.pop();
    if bytes.len() > INPUT_LIMIT {
        return Err(Failure::InputLimit);
    }
    Ok(bytes)
}

enum Event {
    Call(Vec<u8>),
    Final(Result<Value, Failure>),
}

fn write_frame(bytes: &[u8]) -> io::Result<()> {
    let mut stdout = io::stdout().lock();
    stdout.write_all(bytes)?;
    stdout.write_all(b"\n")?;
    stdout.flush()
}

fn main() {
    let deadline = Instant::now() + Duration::from_secs(120);
    // Covers blocked stdout/compiler/native runtime. Parent owns 125s cleanup.
    std::thread::spawn(|| {
        std::thread::sleep(Duration::from_secs(121));
        std::process::exit(124);
    });
    let (sender, frames) = mpsc::sync_channel(32);
    std::thread::spawn(move || {
        let stdin = io::stdin();
        let mut reader = stdin.lock();
        loop {
            // EOF at any point is cancellation. Never restart/replay an effect.
            match reader.fill_buf() {
                Ok([]) | Err(_) => std::process::exit(0),
                Ok(_) => (),
            }
            let frame = read_frame(&mut reader);
            let invalid = frame.is_err();
            if sender.try_send(frame).is_err() || invalid {
                break;
            }
        }
    });
    let (events, receiver) = mpsc::sync_channel(32);
    std::thread::spawn(move || {
        let outcome = frames
            .recv()
            .map_err(|_| Failure::InvalidRequest)
            .and_then(|frame| frame)
            .and_then(|frame| run(&frame, &frames, &events));
        let _ = events.send(Event::Final(outcome));
    });
    // Only this thread can emit frames. A worker cannot emit a call after the
    // deadline or after final output, even while guest execution is unwinding.
    let outcome = loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        let event = receiver.recv_timeout(remaining);
        if Instant::now() >= deadline {
            break Err(Failure::Timeout);
        }
        match event {
            Ok(Event::Call(bytes)) => {
                if write_frame(&bytes).is_err() {
                    std::process::exit(0);
                }
            }
            Ok(Event::Final(outcome)) => break outcome,
            Err(_) => break Err(Failure::Timeout),
        }
    };
    let response = outcome.unwrap_or_else(Failure::response);
    let bytes = serde_json::to_vec(&response).expect("JSON response");
    let bytes = if bytes.len() > OUTPUT_LIMIT {
        serde_json::to_vec(&Failure::OutputLimit.response()).expect("fixed error JSON")
    } else {
        bytes
    };
    let _ = write_frame(&bytes);
    std::process::exit(0);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bounded_first_line_not_eof() {
        let mut input = io::Cursor::new(b"{}\nsecond\n");
        assert_eq!(read_frame(&mut input).unwrap(), b"{}");
        assert_eq!(input.position(), 3);
        assert!(read_frame(&mut io::Cursor::new(vec![b'x'; INPUT_LIMIT + 2])).is_err());
    }

    #[test]
    fn embedded_guest_executes_and_enforces_fuel() {
        let frame = |source: &str| {
            serde_json::to_vec(&json!({
                "version": 2, "source": source, "input": [2,3], "capabilities": []
            }))
            .unwrap()
        };
        let (_sender, replies) = mpsc::sync_channel(1);
        let (events, _receiver) = mpsc::sync_channel(32);
        assert_eq!(
            run(&frame("return input.map(x=>x*2);"), &replies, &events).unwrap(),
            json!({"ok":true,"value":[4,6]})
        );
        assert!(matches!(
            run(&frame("while(true){}"), &replies, &events),
            Err(Failure::GuestLimit)
        ));
        assert_eq!(
            run(&frame("return undefined;"), &replies, &events).unwrap()["error"]["code"],
            "invalid_result"
        );
    }

    #[test]
    fn request_validation() {
        let mut request =
            json!({"version":2,"source":"return input;","input":null,"capabilities":[]});
        assert!(validate(&serde_json::to_vec(&request).unwrap()).is_ok());
        assert!(validate(b"{}").is_err());
        assert!(validate(b"{\"version\":2,\"version\":2}").is_err());
        request["capabilities"] = json!(
            (0..10_000)
                .map(|i| format!("fixture.tool_{i}"))
                .collect::<Vec<_>>()
        );
        assert!(validate(&serde_json::to_vec(&request).unwrap()).is_ok());
        request["capabilities"]
            .as_array_mut()
            .unwrap()
            .push(json!("extra.tool"));
        assert!(validate(&serde_json::to_vec(&request).unwrap()).is_err());
        request["capabilities"] = json!([]);
        request["source"] = Value::String("x".repeat(SOURCE_LIMIT + 1));
        assert!(matches!(
            validate(&serde_json::to_vec(&request).unwrap()),
            Err(Failure::SourceLimit)
        ));
    }

    #[test]
    fn public_error_byte_limits() {
        let error = |code: String, message: String| {
            json!({
                "ok": false, "error": {"code": code, "message": message}
            })
        };
        assert!(validate_response(&error("c".repeat(80), "m".repeat(8192)), 0).is_ok());
        assert!(validate_response(&error("c".repeat(81), "message".into()), 0).is_err());
        assert!(validate_response(&error("code".into(), "☃".repeat(2731)), 0).is_err());
    }

    #[test]
    fn only_valid_errors_can_finish_with_pending_calls() {
        let success = json!({"ok": true, "value": null});
        let error = json!({"ok": false, "error": {"code": "failed", "message": "root failed"}});
        assert!(validate_response(&success, 0).is_ok());
        assert!(matches!(
            validate_response(&success, 1),
            Err(Failure::Protocol)
        ));
        assert!(validate_response(&error, 32).is_ok());
        for invalid in [
            json!({"ok": false}),
            json!({"ok": false, "value": null}),
            json!({"ok": false, "error": {"code": "failed"}}),
            json!({"ok": false, "error": {"code": "x".repeat(81), "message": "bad"}}),
            json!({"ok": false, "error": {"code": "failed", "message": "bad"}, "extra": 0}),
        ] {
            assert!(matches!(
                validate_response(&invalid, 1),
                Err(Failure::InvalidResult)
            ));
        }
    }

    #[test]
    fn strict_reply_validation() {
        assert_eq!(
            validate_reply(br#"{"call":1,"ok":true,"value":null}"#).unwrap(),
            1
        );
        assert_eq!(
            validate_reply(br#"{"call":2,"ok":false,"error":{"code":"denied","message":"no"}}"#)
                .unwrap(),
            2
        );
        for bad in [
            r#"{"call":1,"call":1,"ok":true,"value":0}"#,
            r#"{"call":1,"ok":false,"value":0}"#,
            r#"{"call":1,"ok":true}"#,
            r#"{"call":1,"ok":true,"value":0,"extra":0}"#,
            r#"{"call":1,"ok":false,"error":{"code":"x"}}"#,
        ] {
            assert!(validate_reply(bad.as_bytes()).is_err(), "{bad}");
        }
    }
}
