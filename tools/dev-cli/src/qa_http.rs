use std::collections::BTreeMap;
use std::io::{self, Read, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

pub struct LoopbackServer {
    pub base_url: String,
    shutdown: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl LoopbackServer {
    pub fn start<F>(thread_name: &str, handler: F) -> io::Result<Self>
    where
        F: Fn(TcpStream) + Send + 'static,
    {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        listener.set_nonblocking(true)?;
        let address = listener.local_addr()?;
        let shutdown = Arc::new(AtomicBool::new(false));
        let thread_shutdown = Arc::clone(&shutdown);
        let server_thread =
            thread::Builder::new()
                .name(thread_name.to_string())
                .spawn(move || {
                    while !thread_shutdown.load(Ordering::Relaxed) {
                        match listener.accept() {
                            Ok((stream, _)) => {
                                let _ = stream.set_nonblocking(false);
                                handler(stream);
                            }
                            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                                thread::sleep(Duration::from_millis(10));
                            }
                            Err(_) => break,
                        }
                    }
                })?;
        Ok(Self {
            base_url: format!("http://{address}"),
            shutdown,
            thread: Some(server_thread),
        })
    }
}

impl Drop for LoopbackServer {
    fn drop(&mut self) {
        self.shutdown.store(true, Ordering::Relaxed);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

#[derive(Debug)]
pub struct HttpRequest {
    pub method: String,
    pub path: String,
    pub headers: BTreeMap<String, String>,
    pub body: Vec<u8>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum HttpReadError {
    TooLarge,
    Malformed,
    Io,
}

pub fn read_http_headers<R: Read>(reader: &mut R, max_bytes: usize) -> io::Result<Vec<u8>> {
    let mut request = Vec::new();
    let mut chunk = [0_u8; 1024];
    while request.len() < max_bytes {
        let limit = (max_bytes - request.len()).min(chunk.len());
        let read = reader.read(&mut chunk[..limit])?;
        if read == 0 {
            break;
        }
        request.extend_from_slice(&chunk[..read]);
        if request.windows(4).any(|window| window == b"\r\n\r\n") {
            break;
        }
    }
    Ok(request)
}

pub fn read_json_request<R: Read>(
    stream: &mut R,
    max_headers: usize,
    max_body: usize,
) -> Result<HttpRequest, HttpReadError> {
    let mut bytes = read_http_headers(stream, max_headers).map_err(|_| HttpReadError::Io)?;
    let Some(header_end) = bytes
        .windows(4)
        .position(|window| window == b"\r\n\r\n")
        .map(|index| index + 4)
    else {
        return Err(HttpReadError::Malformed);
    };
    let header_text = String::from_utf8_lossy(&bytes[..header_end]);
    let mut lines = header_text.lines();
    let request_line = lines.next().ok_or(HttpReadError::Malformed)?;
    let mut parts = request_line.split_whitespace();
    let method = parts.next().ok_or(HttpReadError::Malformed)?.to_string();
    let path = parts
        .next()
        .ok_or(HttpReadError::Malformed)?
        .split('?')
        .next()
        .unwrap_or_default()
        .to_string();
    let headers: BTreeMap<String, String> = lines
        .filter_map(|line| {
            let (name, value) = line.split_once(':')?;
            Some((name.trim().to_ascii_lowercase(), value.trim().to_string()))
        })
        .collect();
    let content_length = match headers.get("content-length") {
        Some(value) => value
            .parse::<usize>()
            .map_err(|_| HttpReadError::Malformed)?,
        None => 0,
    };
    if content_length > max_body {
        return Err(HttpReadError::TooLarge);
    }
    let body_start = header_end;
    let mut body = bytes.split_off(body_start);
    bytes.clear();
    if body.len() > content_length {
        body.truncate(content_length);
    }
    let mut chunk = [0_u8; 4096];
    while body.len() < content_length {
        let read = stream.read(&mut chunk).map_err(|_| HttpReadError::Io)?;
        if read == 0 {
            return Err(HttpReadError::Malformed);
        }
        body.extend_from_slice(&chunk[..read]);
    }
    body.truncate(content_length);
    Ok(HttpRequest {
        method,
        path,
        headers,
        body,
    })
}

pub fn write_json_response<W: Write>(stream: &mut W, status: u16, body: &str) {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        404 => "Not Found",
        413 => "Payload Too Large",
        415 => "Unsupported Media Type",
        _ => "Error",
    };
    let response = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(response.as_bytes());
    let _ = stream.flush();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn request_reader_waits_for_fragmented_headers() {
        struct FragmentedReader {
            bytes: Vec<u8>,
            offset: usize,
            max_chunk: usize,
        }

        impl Read for FragmentedReader {
            fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
                let remaining = self.bytes.len().saturating_sub(self.offset);
                let count = remaining.min(output.len()).min(self.max_chunk);
                output[..count].copy_from_slice(&self.bytes[self.offset..self.offset + count]);
                self.offset += count;
                Ok(count)
            }
        }

        let request = b"GET /api/dev/workouts/today HTTP/1.1\r\nHost: localhost\r\n\r\n";
        let mut reader = FragmentedReader {
            bytes: request.to_vec(),
            offset: 0,
            max_chunk: 3,
        };
        assert_eq!(read_http_headers(&mut reader, 8192).unwrap(), request);
        assert_eq!(reader.offset, request.len());
    }

    #[test]
    fn request_reader_stops_at_eof_and_limit() {
        let mut empty = io::Cursor::new(Vec::<u8>::new());
        assert!(read_http_headers(&mut empty, 8192).unwrap().is_empty());
        let mut partial = io::Cursor::new(b"GET / HTTP/1.1\r\n".to_vec());
        let bytes = read_http_headers(&mut partial, 8).unwrap();
        assert_eq!(bytes, b"GET / HT");
    }

    #[test]
    fn json_request_reads_headers_query_and_bounded_body() {
        let raw = b"POST /v1/traces?source=qa HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}extra";
        let mut stream = io::Cursor::new(raw.to_vec());
        let request = read_json_request(&mut stream, 1024, 16).unwrap();
        assert_eq!(request.method, "POST");
        assert_eq!(request.path, "/v1/traces");
        assert_eq!(
            request.headers.get("content-type").map(String::as_str),
            Some("application/json")
        );
        assert_eq!(request.body, b"{}");

        let mut no_length = io::Cursor::new(b"DELETE /v1/all HTTP/1.1\r\nHost: x\r\n\r\n".to_vec());
        let request = read_json_request(&mut no_length, 1024, 16).unwrap();
        assert_eq!(request.method, "DELETE");
        assert!(request.body.is_empty());
    }

    #[test]
    fn json_request_rejects_malformed_oversized_and_truncated_input() {
        let mut missing_headers = io::Cursor::new(b"POST / HTTP/1.1\r\n".to_vec());
        assert_eq!(
            read_json_request(&mut missing_headers, 1024, 16).unwrap_err(),
            HttpReadError::Malformed
        );

        let mut bad_length =
            io::Cursor::new(b"POST / HTTP/1.1\r\nContent-Length: nope\r\n\r\n".to_vec());
        assert_eq!(
            read_json_request(&mut bad_length, 1024, 16).unwrap_err(),
            HttpReadError::Malformed
        );

        let mut too_large =
            io::Cursor::new(b"POST / HTTP/1.1\r\nContent-Length: 17\r\n\r\n".to_vec());
        assert_eq!(
            read_json_request(&mut too_large, 1024, 16).unwrap_err(),
            HttpReadError::TooLarge
        );

        let mut truncated =
            io::Cursor::new(b"POST / HTTP/1.1\r\nContent-Length: 4\r\n\r\n{}".to_vec());
        assert_eq!(
            read_json_request(&mut truncated, 1024, 16).unwrap_err(),
            HttpReadError::Malformed
        );
    }

    #[test]
    fn json_response_writes_expected_statuses() {
        for (status, reason) in [
            (200, "OK"),
            (400, "Bad Request"),
            (404, "Not Found"),
            (413, "Payload Too Large"),
            (415, "Unsupported Media Type"),
            (500, "Error"),
        ] {
            let mut output = Vec::new();
            write_json_response(&mut output, status, "{}");
            let text = String::from_utf8(output).unwrap();
            assert!(text.starts_with(&format!("HTTP/1.1 {status} {reason}\r\n")));
            assert!(text.ends_with("\r\n\r\n{}"));
        }
    }
}
