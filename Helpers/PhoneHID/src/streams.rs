use crate::{DisplayServiceClient, ReadWrite, Result, Uuid};
use plist::Value;
use sha2::{Digest, Sha256};
use std::time::Duration;
use tokio::time::{sleep, timeout};

type Display = DisplayServiceClient<Box<dyn ReadWrite>>;

fn field<'a>(mut value: &'a Value, path: &str) -> Option<&'a Value> {
    for key in path.split('/') {
        value = value.as_dictionary()?.get(key)?;
    }
    Some(value)
}

fn configs(value: &Value) -> usize {
    match value {
        Value::Dictionary(d) => d
            .iter()
            .map(|(k, v)| if k == "streamConfig" { 1 } else { configs(v) })
            .sum(),
        Value::Array(a) => a.iter().map(configs).sum(),
        _ => 0,
    }
}

#[derive(Debug)]
struct Snapshot {
    owner: Option<Uuid>,
    fingerprint: String,
    audio: usize,
    video: usize,
    seconds: Option<u64>,
}

impl Snapshot {
    // Never infer ownership or inactivity from age. Unknown layouts are read-only.
    fn inspect(value: &Value) -> Result<Option<Self>> {
        let count = configs(value);
        if count == 0 {
            return Ok(None);
        }
        let rows = field(value, "sessions")
            .and_then(Value::as_array)
            .ok_or("BUSY")?;
        if rows.len() != count {
            return Err("BUSY".into());
        }
        let mut streams = Vec::new();
        let mut audio = 0;
        let mut seconds = None;
        for row in rows {
            field(row, "connection/streamConfig").ok_or("BUSY")?;
            let raw = field(
                row,
                "connection/options/avcMediaStreamOptionClientSessionID/uuid",
            )
            .ok_or("BUSY")?;
            let id = match raw {
                Value::String(s) => Uuid::parse_str(s),
                Value::Data(d) => Uuid::from_slice(d),
                _ => return Err("BUSY".into()),
            }
            .map_err(|_| "BUSY")?;
            if id.is_nil() {
                return Err("BUSY".into());
            }
            let kind = match field(row, "connection/type").and_then(Value::as_string) {
                Some("audio") => {
                    audio += 1;
                    0
                }
                Some("video") => 1,
                _ => return Err("BUSY".into()),
            };
            streams.push((id, kind));
            seconds = seconds
                .max(field(row, "status/runDurationSeconds").and_then(Value::as_unsigned_integer));
        }
        // Reordering or an advancing clock is not a new session. A changed client or track is.
        streams.sort_unstable();
        let first = streams[0].0;
        let owner = streams.iter().all(|(id, _)| *id == first).then_some(first);
        let mut hash = Sha256::new();
        for (id, kind) in streams {
            hash.update(id.as_bytes());
            hash.update([kind]);
        }
        Ok(Some(Self {
            owner,
            fingerprint: format!("{:x}", hash.finalize()),
            audio,
            video: count - audio,
            seconds,
        }))
    }

    fn busy(&self) -> Box<dyn std::error::Error> {
        let seconds = self
            .seconds
            .map_or_else(|| "-".to_string(), |s| s.to_string());
        let owner = self
            .owner
            .map_or_else(|| "-".to_string(), |id| id.to_string());
        format!(
            "BUSY {} {} {} {seconds} {owner}",
            self.fingerprint, self.audio, self.video
        )
        .into()
    }
}

trait StreamServer {
    async fn status(&mut self) -> Result<Value>;
    async fn stop_all(&mut self) -> Result<()>;
}

impl StreamServer for Display {
    async fn status(&mut self) -> Result<Value> {
        Ok(self.get_media_stream_server_status().await?)
    }
    async fn stop_all(&mut self) -> Result<()> {
        self.stop_media_stream()
            .await
            .map_err(|_| "RELEASE_FAILED")?;
        Ok(())
    }
}

enum Release<'a> {
    Connect(Option<&'a str>),
    Closing(Uuid),
}

async fn release(server: &mut impl StreamServer, request: Release<'_>) -> Result<()> {
    let status = server.status().await?;
    release_checked(server, request, &status).await
}

async fn release_checked(
    server: &mut impl StreamServer,
    request: Release<'_>,
    status: &Value,
) -> Result<()> {
    let Some(current) = Snapshot::inspect(status)? else {
        return Ok(());
    };
    // stopAll is the only primitive. Never retry it after a client change.
    match request {
        Release::Connect(Some(fingerprint)) if fingerprint == current.fingerprint => (),
        Release::Closing(id) if current.owner == Some(id) => (),
        _ => return Err(current.busy()),
    }
    server.stop_all().await?;
    for _ in 0..15 {
        sleep(Duration::from_millis(150)).await;
        let Some(next) = Snapshot::inspect(&server.status().await?)? else {
            return Ok(());
        };
        if next.fingerprint != current.fingerprint {
            return Err(next.busy());
        }
    }
    Err("RELEASE_PENDING".into())
}

pub async fn ensure_idle(display: &mut Display, confirmed: Option<&str>) -> Result<()> {
    release(display, Release::Connect(confirmed)).await
}

// Held outside the connection timeout so a partial audio/video handshake is cleaned up too.
pub struct OwnedStream {
    pub display: Display,
    pub id: Uuid,
}

impl OwnedStream {
    pub async fn finish(mut self, serial: &str, endpoints: &[String]) {
        let _ = timeout(Duration::from_secs(3), async {
            let closing = Release::Closing(self.id);
            match timeout(Duration::from_secs(1), self.display.status()).await {
                Ok(Ok(status)) => release_checked(&mut self.display, closing, &status).await,
                _ => {
                    // A dead tunnel cannot query or clean up its own stream. Reopen
                    // only for the initial status check, never retry a stop request.
                    if !endpoints.is_empty() {
                        return Ok(());
                    }
                    // macOS temporarily removes the USB device when it changes from
                    // screen capture to normal operation. Wait for the same serial.
                    loop {
                        sleep(Duration::from_millis(350)).await;
                        if let Ok(mut link) = crate::Link::open(serial, endpoints).await
                            && let Ok(mut display) = link.service::<Display>().await
                        {
                            return release(&mut display, closing).await;
                        }
                    }
                }
            }
        })
        .await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn row(id: Uuid, kind: &str, age: u64) -> Value {
        plist::from_bytes(format!(r#"<?xml version="1.0"?><plist version="1.0"><dict>
        <key>connection</key><dict><key>type</key><string>{kind}</string>
        <key>streamConfig</key><dict/><key>options</key><dict>
        <key>avcMediaStreamOptionClientSessionID</key><dict><key>uuid</key><string>{id}</string></dict>
        </dict></dict><key>status</key><dict><key>runDurationSeconds</key><integer>{age}</integer></dict>
        </dict></plist>"#).as_bytes()).unwrap()
    }
    fn report(rows: Vec<Value>) -> Value {
        let mut d = plist::Dictionary::new();
        d.insert("sessions".into(), Value::Array(rows));
        d.into()
    }
    #[test]
    fn clock_and_order_do_not_invalidate_confirmation() {
        let id = Uuid::new_v4();
        let a = Snapshot::inspect(&report(vec![
            row(id, "audio", 2537),
            row(id, "video", 2538),
        ]))
        .unwrap()
        .unwrap();
        let b = Snapshot::inspect(&report(vec![
            row(id, "video", 2550),
            row(id, "audio", 2550),
        ]))
        .unwrap()
        .unwrap();
        assert_eq!(a.owner, Some(id));
        assert_eq!(a.fingerprint, b.fingerprint);
        assert_eq!(
            a.busy().to_string(),
            format!("BUSY {} 1 1 2538 {id}", a.fingerprint)
        );
    }
    #[test]
    fn partial_handshake_and_other_clients() {
        let id = Uuid::new_v4();
        let a = Snapshot::inspect(&report(vec![row(id, "audio", 0)]))
            .unwrap()
            .unwrap();
        let b = Snapshot::inspect(&report(vec![
            row(id, "audio", 5),
            row(Uuid::new_v4(), "video", 0),
        ]))
        .unwrap()
        .unwrap();
        let c = Snapshot::inspect(&report(vec![row(Uuid::new_v4(), "audio", 0)]))
            .unwrap()
            .unwrap();
        assert_eq!(a.owner, Some(id));
        assert_eq!(b.owner, None);
        assert_ne!(a.fingerprint, b.fingerprint);
        assert_ne!(a.fingerprint, c.fingerprint);
    }
    #[test]
    fn unknown_owner_cannot_be_released() {
        assert!(Snapshot::inspect(&report(vec![])).unwrap().is_none());
        assert!(Snapshot::inspect(&report(vec![row(Uuid::nil(), "video", 1)])).is_err());
        let mut d = plist::Dictionary::new();
        d.insert("streamConfig".into(), true.into());
        assert!(Snapshot::inspect(&Value::Array(vec![d.into()])).is_err());
    }

    #[derive(Default)]
    struct Fake {
        replies: std::collections::VecDeque<Value>,
        stops: usize,
    }
    impl StreamServer for Fake {
        async fn status(&mut self) -> Result<Value> {
            Ok(self.replies.pop_front().unwrap())
        }
        async fn stop_all(&mut self) -> Result<()> {
            self.stops += 1;
            Ok(())
        }
    }
    #[tokio::test]
    async fn no_implicit_release_or_reuse_of_stale_consent() {
        let ours = Uuid::new_v4();
        let theirs = Uuid::new_v4();
        let mixed = report(vec![row(ours, "video", 10), row(theirs, "audio", 3)]);
        let mut server = Fake::default();
        for request in [
            Release::Connect(None),
            Release::Connect(Some("outdated")),
            Release::Closing(ours),
        ] {
            server.replies.push_back(mixed.clone());
            assert!(
                release(&mut server, request)
                    .await
                    .unwrap_err()
                    .to_string()
                    .starts_with("BUSY ")
            );
        }
        server.replies.push_back(report(vec![]));
        release(&mut server, Release::Connect(Some("outdated")))
            .await
            .unwrap();
        assert_eq!(server.stops, 0);
    }
    #[tokio::test]
    async fn confirmed_release_waits_and_never_repeats_stop_all() {
        let id = Uuid::new_v4();
        let current = report(vec![row(id, "audio", 2538), row(id, "video", 2538)]);
        let signature = Snapshot::inspect(&current).unwrap().unwrap().fingerprint;
        let mut server = Fake::default();
        server
            .replies
            .extend([current.clone(), current.clone(), report(vec![])]);
        release(&mut server, Release::Connect(Some(&signature)))
            .await
            .unwrap();
        assert!(server.replies.is_empty());
        assert_eq!(server.stops, 1);
        server
            .replies
            .extend([current, report(vec![row(Uuid::new_v4(), "video", 1)])]);
        assert!(release(&mut server, Release::Closing(id)).await.is_err());
        assert_eq!(server.stops, 2);
    }
}
