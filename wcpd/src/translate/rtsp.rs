//! RTSP/1.0 (and HTTP/1.1) messages as AirPlay uses them: a start line, headers, `Content-Length` body.
//! Both directions on every connection (the car is the server on the control connection and the client on
//! the event connection), so requests and responses share one type.

#[derive(Clone, Debug, PartialEq)]
pub struct Msg {
    /// Request line ("POST /command RTSP/1.0") or status line ("RTSP/1.0 200 OK").
    pub start: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

pub const MAX_BODY: usize = 4 << 20;

fn find(h: &[u8], n: &[u8]) -> Option<usize> {
    h.windows(n.len()).position(|w| w == n)
}

impl Msg {
    /// One whole message off the front of `buf`: Ok(None) = need more bytes, Err = not a message.
    pub fn take(buf: &mut Vec<u8>) -> Result<Option<Msg>, String> {
        let Some(end) = find(buf, b"\r\n\r\n") else {
            if buf.len() > 64 * 1024 {
                return Err("header too long".into());
            }
            return Ok(None);
        };
        let head = String::from_utf8_lossy(&buf[..end]).to_string();
        let mut lines = head.split("\r\n");
        let start = lines.next().unwrap_or("").to_string();
        let ok_start = start.starts_with("RTSP/") || start.starts_with("HTTP/") || start.ends_with("RTSP/1.0") || start.ends_with("HTTP/1.1") || start.ends_with("HTTP/1.0");
        if !ok_start {
            return Err(format!("not RTSP/HTTP: {:?}", start.chars().take(60).collect::<String>()));
        }
        let headers: Vec<(String, String)> = lines.filter_map(|l| l.split_once(':')).map(|(k, v)| (k.trim().to_string(), v.trim().to_string())).collect();
        let len: usize = headers.iter().find(|(k, _)| k.eq_ignore_ascii_case("content-length")).and_then(|(_, v)| v.parse().ok()).unwrap_or(0);
        if len > MAX_BODY {
            return Err(format!("body too long: {len}"));
        }
        if buf.len() < end + 4 + len {
            return Ok(None);
        }
        let body = buf[end + 4..end + 4 + len].to_vec();
        buf.drain(..end + 4 + len);
        Ok(Some(Msg { start, headers, body }))
    }

    pub fn request(method: &str, path: &str, headers: Vec<(String, String)>, body: Vec<u8>) -> Msg {
        Msg { start: format!("{method} {path} RTSP/1.0"), headers, body }
    }

    pub fn is_response(&self) -> bool {
        self.start.starts_with("RTSP/") || self.start.starts_with("HTTP/")
    }
    pub fn method(&self) -> &str {
        if self.is_response() { "" } else { self.start.split(' ').next().unwrap_or("") }
    }
    /// The path without `?query`.
    pub fn path(&self) -> &str {
        let p = self.start.split(' ').nth(1).unwrap_or("");
        p.split('?').next().unwrap_or(p)
    }
    pub fn protocol(&self) -> &str {
        if self.is_response() { self.start.split(' ').next().unwrap_or("RTSP/1.0") } else { self.start.rsplit(' ').next().unwrap_or("RTSP/1.0") }
    }
    pub fn status(&self) -> u16 {
        if self.is_response() { self.start.split(' ').nth(1).and_then(|s| s.parse().ok()).unwrap_or(0) } else { 0 }
    }
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }
    pub fn set_header(&mut self, name: &str, value: &str) {
        match self.headers.iter_mut().find(|(k, _)| k.eq_ignore_ascii_case(name)) {
            Some(h) => h.1 = value.to_string(),
            None => self.headers.push((name.to_string(), value.to_string())),
        }
    }
    pub fn cseq(&self) -> Option<&str> {
        self.header("CSeq")
    }

    /// A response to this request: same protocol, its CSeq, the given status and body.
    pub fn reply(&self, status: u16, reason: &str, content_type: Option<&str>, body: Vec<u8>) -> Msg {
        let mut headers = Vec::new();
        if let Some(c) = self.cseq() {
            headers.push(("CSeq".to_string(), c.to_string()));
        }
        if let (Some(t), false) = (content_type, body.is_empty()) {
            headers.push(("Content-Type".to_string(), t.to_string()));
        }
        Msg { start: format!("{} {status} {reason}", self.protocol()), headers, body }
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        let mut s = format!("{}\r\n", self.start);
        for (k, v) in &self.headers {
            if !k.eq_ignore_ascii_case("content-length") {
                s.push_str(&format!("{k}: {v}\r\n"));
            }
        }
        if !self.body.is_empty() || !self.is_response() || self.status() != 0 {
            s.push_str(&format!("Content-Length: {}\r\n", self.body.len()));
        }
        s.push_str("\r\n");
        let mut o = s.into_bytes();
        o.extend_from_slice(&self.body);
        o
    }

    pub fn summary(&self) -> String {
        format!("{} ({} body bytes{})", self.start, self.body.len(), self.header("Content-Type").map(|t| format!(", {t}")).unwrap_or_default())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn parses_pipelined_and_partial() {
        let mut b = b"POST /command RTSP/1.0\r\nCSeq: 4\r\nContent-Length: 3\r\n\r\nabcGET /info RTSP/1.0\r\nCSeq: 5\r\n\r\nRTSP/1.0 200 OK\r\nCSeq: 6\r\nContent-Le".to_vec();
        let m = Msg::take(&mut b).unwrap().unwrap();
        assert_eq!((m.method(), m.path(), m.body.as_slice(), m.cseq()), ("POST", "/command", &b"abc"[..], Some("4")));
        let m = Msg::take(&mut b).unwrap().unwrap();
        assert_eq!((m.method(), m.path()), ("GET", "/info"));
        assert!(Msg::take(&mut b).unwrap().is_none());
        b.extend_from_slice(b"ngth: 0\r\n\r\n");
        let m = Msg::take(&mut b).unwrap().unwrap();
        assert!(m.is_response());
        assert_eq!(m.status(), 200);
        assert!(b.is_empty());
    }
    #[test]
    fn reply_keeps_protocol_and_cseq() {
        let mut b = b"GET /info?txtAirPlay HTTP/1.1\r\nCSeq: 9\r\n\r\n".to_vec();
        let m = Msg::take(&mut b).unwrap().unwrap();
        assert_eq!(m.path(), "/info");
        let r = m.reply(404, "Not Found", None, Vec::new());
        assert_eq!(String::from_utf8(r.to_bytes()).unwrap(), "HTTP/1.1 404 Not Found\r\nCSeq: 9\r\nContent-Length: 0\r\n\r\n");
        assert!(Msg::take(&mut vec![0x11, 0, 0x9a, b'\r', b'\n', b'\r', b'\n']).is_err());
    }
}
