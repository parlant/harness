use serde::Deserialize;
use serde_json::{Value, json};
use std::io::{self, BufRead, Read, Write};
use std::sync::mpsc;
use std::time::Duration;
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
    results: Vec<Value>,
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
    if request.version != 1 || request.capabilities.len() > 10_000 || request.results.len() > 128 {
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

fn run(bytes: &[u8]) -> Result<Value, Failure> {
    validate(bytes)?;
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
    match run
        .call(&mut store, bytes.len() as u32)
        .map_err(|_| Failure::GuestLimit)?
    {
        0 => (),
        1 => return Err(Failure::InvalidRequest),
        4 => return Err(Failure::PendingPromise),
        5 => return Err(Failure::OutputLimit),
        _ => return Err(Failure::GuestLimit),
    }
    let output_ptr = instance
        .get_typed_func::<(), u32>(&mut store, "output_ptr")
        .map_err(|_| Failure::Runtime)?;
    let output_len = instance
        .get_typed_func::<(), u32>(&mut store, "output_len")
        .map_err(|_| Failure::Runtime)?;
    let offset = output_ptr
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
        .read(&store, offset, &mut output)
        .map_err(|_| Failure::Runtime)?;
    let response: Value = serde_json::from_slice(&output).map_err(|_| Failure::InvalidResult)?;
    validate_response(&response)?;
    Ok(response)
}

fn validate_response(value: &Value) -> Result<(), Failure> {
    let obj = value.as_object().ok_or(Failure::InvalidResult)?;
    match obj.get("ok").and_then(Value::as_bool) {
        Some(true) if obj.len() == 2 && obj.contains_key("value") => Ok(()),
        Some(false) if obj.len() == 2 => {
            let error = obj
                .get("error")
                .and_then(Value::as_object)
                .ok_or(Failure::InvalidResult)?;
            if error.len() == 2
                && error.get("code").is_some_and(Value::is_string)
                && error.get("message").is_some_and(Value::is_string)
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

fn main() {
    // Hard fallback also covers blocked stdin/stdout, compilation, and native
    // runtime failure to cooperate. Parent must still reap and bound concurrency.
    std::thread::spawn(|| {
        std::thread::sleep(Duration::from_secs(9));
        std::process::exit(124);
    });
    let (sender, receiver) = mpsc::sync_channel(1);
    std::thread::spawn(move || {
        let stdin = io::stdin();
        let mut reader = stdin.lock();
        let frame = read_frame(&mut reader);
        let valid_frame = frame.is_ok();
        let _ = sender.send(frame);
        if valid_frame {
            // Port leaves stdin open. EOF is cancellation, not request framing.
            // Any second frame is also a protocol violation; never execute it.
            let mut byte = [0];
            let _ = reader.read(&mut byte);
            std::process::exit(0);
        }
    });
    let (done, result) = mpsc::sync_channel(1);
    std::thread::spawn(move || {
        let outcome = receiver
            .recv()
            .map_err(|_| Failure::InvalidRequest)
            .and_then(|frame| frame)
            .and_then(|frame| run(&frame));
        let _ = done.send(outcome);
    });
    let response = result
        .recv_timeout(Duration::from_secs(8))
        .unwrap_or(Err(Failure::Timeout))
        .unwrap_or_else(Failure::response);
    let bytes = serde_json::to_vec(&response).unwrap_or_else(|_| b"{\"ok\":false,\"error\":{\"code\":\"invalid_result\",\"message\":\"serialization failed\"}}".to_vec());
    let bytes = if bytes.len() > OUTPUT_LIMIT {
        serde_json::to_vec(&Failure::OutputLimit.response()).expect("fixed error JSON")
    } else {
        bytes
    };
    let mut stdout = io::stdout().lock();
    let _ = stdout
        .write_all(&bytes)
        .and_then(|()| stdout.write_all(b"\n"))
        .and_then(|()| stdout.flush());
    // Do not wait for blocked reader, compiler, or guest threads.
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
                "version": 1, "source": source, "input": [2,3],
                "results": [], "capabilities": []
            }))
            .unwrap()
        };
        assert_eq!(
            run(&frame("return input.map(x=>x*2); ")).unwrap(),
            json!({"ok":true,"value":[4,6]})
        );
        assert!(matches!(
            run(&frame("while(true){}")),
            Err(Failure::GuestLimit)
        ));
        assert_eq!(
            run(&frame("return undefined;")).unwrap()["error"]["code"],
            "invalid_result"
        );
    }

    #[test]
    fn large_catalogue_is_bounded_and_extension_ids_build_descriptors() {
        let mut request = json!({
            "version": 1,
            "source": "return h.plan([h.call('editor.buffer_summary', {path: 'a', expected_revision: 'r1'})]);",
            "input": null, "results": [],
            "capabilities": ["editor.buffer_summary"]
        });
        assert_eq!(
            run(&serde_json::to_vec(&request).unwrap()).unwrap()["value"]["operations"][0]["function"],
            "editor.buffer_summary"
        );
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
        assert!(matches!(
            validate(&serde_json::to_vec(&request).unwrap()),
            Err(Failure::InvalidRequest)
        ));
    }

    #[test]
    fn request_validation() {
        let request = json!({"version":1,"source":"return input;","input":null,"results":[],"capabilities":[]});
        assert!(validate(&serde_json::to_vec(&request).unwrap()).is_ok());
        assert!(validate(b"{}").is_err());
        assert!(validate(b"{\"version\":1,\"version\":1}").is_err());
        let mut request = request;
        request["source"] = Value::String("x".repeat(SOURCE_LIMIT + 1));
        assert!(matches!(
            validate(&serde_json::to_vec(&request).unwrap()),
            Err(Failure::SourceLimit)
        ));
    }
}
