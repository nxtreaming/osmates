// The ScreenCast portal on the session bus (ADR-0246). The agent registers as a host program with its desktop entry
// first, so the dialog names OSMates Agent and the grant is kept for it; a portal without the registry, before
// xdg-desktop-portal 1.19.4, takes it as an unnamed host program. Each request's Response is followed from before the
// call, on the path its handle token makes, so an answer is never missed.

use std::collections::HashMap;
use std::future::Future;
use std::os::fd::OwnedFd;
use std::time::Duration;

use futures_lite::StreamExt;
use zbus::message::Type;
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};
use zbus::{Connection, MatchRule, MessageStream};

use super::platform::APP_ID;
use super::{Answer, Portal, PortalError, PortalInfo};

const DESKTOP: &str = "org.freedesktop.portal.Desktop";
const PATH: &str = "/org/freedesktop/portal/desktop";
const SCREEN_CAST: &str = "org.freedesktop.portal.ScreenCast";
const REQUEST: &str = "org.freedesktop.portal.Request";
const SESSION: &str = "org.freedesktop.portal.Session";
const REGISTRY: &str = "org.freedesktop.host.portal.Registry";
const PROPERTIES: &str = "org.freedesktop.DBus.Properties";

const CALL_WAIT: Duration = Duration::from_secs(10);
// What the portal gives SelectSources.
const MONITOR: u32 = 1;
const HIDDEN: u32 = 1;
const PERSISTENT: u32 = 2;

fn block<T>(
    wait: Duration,
    future: impl Future<Output = Result<T, PortalError>>,
) -> Result<T, PortalError> {
    async_io::block_on(futures_lite::future::or(future, async move {
        async_io::Timer::after(wait).await;
        Err(PortalError::Failed("no answer in time".into()))
    }))
}

fn failed(error: zbus::Error) -> PortalError {
    match error {
        zbus::Error::MethodError(name, _, _)
            if matches!(
                name.as_str(),
                "org.freedesktop.DBus.Error.ServiceUnknown"
                    | "org.freedesktop.DBus.Error.UnknownInterface"
                    | "org.freedesktop.DBus.Error.UnknownProperty"
                    | "org.freedesktop.DBus.Error.UnknownMethod"
            ) =>
        {
            PortalError::Missing
        }
        error => PortalError::Failed(error.to_string()),
    }
}

type Options<'a> = HashMap<&'a str, Value<'a>>;

pub struct Bus {
    connection: Connection,
    // The connection's unique name as request and session paths spell it.
    sender: String,
    session: Option<OwnedObjectPath>,
    // The session's Closed signal, followed from its creation.
    closed: Option<MessageStream>,
    start: Option<(OwnedObjectPath, MessageStream)>,
}

impl Bus {
    pub fn connect() -> Result<Bus, String> {
        block(CALL_WAIT, async {
            let connection = zbus::connection::Builder::session()
                .map_err(failed)?
                .build()
                .await
                .map_err(failed)?;
            let sender = connection
                .unique_name()
                .ok_or_else(|| PortalError::Failed("the session bus gave no name".into()))?
                .trim_start_matches(':')
                .replace('.', "_");
            if let Err(error) = connection
                .call_method(
                    Some(DESKTOP),
                    PATH,
                    Some(REGISTRY),
                    "Register",
                    &(APP_ID, Options::new()),
                )
                .await
            {
                eprintln!(
                    "The portal didn't register OSMates Agent, which it then takes unnamed: {error}"
                );
            }
            Ok(Bus {
                connection,
                sender,
                session: None,
                closed: None,
                start: None,
            })
        })
        .map_err(|error| format!("{error:?}"))
    }

    fn request_path(&self, token: &str) -> Result<OwnedObjectPath, PortalError> {
        ObjectPath::try_from(format!("{PATH}/request/{}/{token}", self.sender))
            .map(OwnedObjectPath::from)
            .map_err(|error| PortalError::Failed(error.to_string()))
    }

    // The request's Response stream, followed before `method` is called.
    async fn request(
        &self,
        token: &str,
        method: &str,
        body: &(impl serde::Serialize + zbus::zvariant::DynamicType + Sync),
    ) -> Result<(OwnedObjectPath, MessageStream), PortalError> {
        let path = self.request_path(token)?;
        let rule = MatchRule::builder()
            .msg_type(Type::Signal)
            .interface(REQUEST)
            .map_err(failed)?
            .member("Response")
            .map_err(failed)?
            .path(path.clone())
            .map_err(failed)?
            .build();
        let stream = MessageStream::for_match_rule(rule, &self.connection, None)
            .await
            .map_err(failed)?;
        self.connection
            .call_method(Some(DESKTOP), PATH, Some(SCREEN_CAST), method, body)
            .await
            .map_err(failed)?;
        Ok((path, stream))
    }

    async fn response(
        stream: &mut MessageStream,
    ) -> Result<(u32, HashMap<String, OwnedValue>), PortalError> {
        let message = stream
            .next()
            .await
            .ok_or_else(|| PortalError::Failed("the session bus closed".into()))?
            .map_err(failed)?;
        message
            .body()
            .deserialize::<(u32, HashMap<String, OwnedValue>)>()
            .map_err(|error| PortalError::Failed(error.to_string()))
    }

    fn property(&self, name: &str) -> Result<u32, PortalError> {
        block(CALL_WAIT, async {
            let reply = self
                .connection
                .call_method(
                    Some(DESKTOP),
                    PATH,
                    Some(PROPERTIES),
                    "Get",
                    &(SCREEN_CAST, name),
                )
                .await
                .map_err(failed)?;
            let value: OwnedValue = reply
                .body()
                .deserialize()
                .map_err(|error| PortalError::Failed(error.to_string()))?;
            match &*value {
                Value::U32(number) => Ok(*number),
                _ => Err(PortalError::Failed(format!("{name} is not a number"))),
            }
        })
    }

    // The session's PipeWire remote, and a pipe that ends once the portal closes the session.
    pub fn remote(&mut self) -> Result<(OwnedFd, OwnedFd), String> {
        let session = self.session.clone().ok_or("there is no session")?;
        let mut closed = self
            .closed
            .take()
            .ok_or("the session's end isn't followed")?;
        let remote = block(CALL_WAIT, async {
            let reply = self
                .connection
                .call_method(
                    Some(DESKTOP),
                    PATH,
                    Some(SCREEN_CAST),
                    "OpenPipeWireRemote",
                    &(&session, Options::new()),
                )
                .await
                .map_err(failed)?;
            reply
                .body()
                .deserialize::<zbus::zvariant::OwnedFd>()
                .map(OwnedFd::from)
                .map_err(|error| PortalError::Failed(error.to_string()))
        })
        .map_err(|error| format!("{error:?}"))?;
        let (reader, writer) = std::io::pipe().map_err(|error| error.to_string())?;
        std::thread::Builder::new()
            .name("portal session".into())
            .spawn(move || {
                async_io::block_on(closed.next());
                drop(writer);
            })
            .map_err(|error| error.to_string())?;
        Ok((remote, OwnedFd::from(reader)))
    }

    pub fn close_session(&mut self) {
        self.closed = None;
        if let Some(session) = self.session.take() {
            let _ = block(CALL_WAIT, async {
                self.connection
                    .call_method(Some(DESKTOP), &session, Some(SESSION), "Close", &())
                    .await
                    .map_err(failed)
            });
        }
    }
}

// Each stream's PipeWire node, from Start's `streams`, a(ua{sv}).
fn nodes(results: &HashMap<String, OwnedValue>) -> Vec<u32> {
    let Some(Value::Array(streams)) = results.get("streams").map(|value| &**value) else {
        return Vec::new();
    };
    streams
        .iter()
        .filter_map(|stream| match stream {
            Value::Structure(fields) => match fields.fields().first() {
                Some(Value::U32(node)) => Some(*node),
                _ => None,
            },
            _ => None,
        })
        .collect()
}

fn text(results: &HashMap<String, OwnedValue>, key: &str) -> Option<String> {
    match results.get(key).map(|value| &**value) {
        Some(Value::Str(text)) => Some(text.to_string()),
        Some(Value::ObjectPath(path)) => Some(path.to_string()),
        _ => None,
    }
}

impl Portal for Bus {
    fn info(&mut self) -> Result<PortalInfo, PortalError> {
        Ok(PortalInfo {
            version: self.property("version")?,
            source_types: self.property("AvailableSourceTypes")?,
            cursor_modes: self.property("AvailableCursorModes")?,
        })
    }

    fn ask(&mut self, token: Option<&str>) -> Result<(), PortalError> {
        let (session, closed) = block(CALL_WAIT, async {
            let options: Options = HashMap::from([
                ("handle_token", Value::from("osmates_create")),
                ("session_handle_token", Value::from("osmates")),
            ]);
            let (_, mut stream) = self
                .request("osmates_create", "CreateSession", &(options,))
                .await?;
            let (code, results) = Self::response(&mut stream).await?;
            let session = match (code, text(&results, "session_handle")) {
                (0, Some(session)) => OwnedObjectPath::try_from(session)
                    .map_err(|error| PortalError::Failed(error.to_string()))?,
                _ => {
                    return Err(PortalError::Failed(format!(
                        "CreateSession answered {code}"
                    )));
                }
            };
            let rule = MatchRule::builder()
                .msg_type(Type::Signal)
                .interface(SESSION)
                .and_then(|rule| rule.member("Closed"))
                .and_then(|rule| rule.path(session.clone()))
                .map_err(failed)?
                .build();
            let closed = MessageStream::for_match_rule(rule, &self.connection, None)
                .await
                .map_err(failed)?;
            Ok((session, closed))
        })?;
        self.session = Some(session.clone());
        self.closed = Some(closed);
        let start = block(CALL_WAIT, async {
            let mut options: Options = HashMap::from([
                ("handle_token", Value::from("osmates_select")),
                ("types", Value::from(MONITOR)),
                ("multiple", Value::from(false)),
                ("cursor_mode", Value::from(HIDDEN)),
                ("persist_mode", Value::from(PERSISTENT)),
            ]);
            if let Some(token) = token {
                options.insert("restore_token", Value::from(token));
            }
            let (_, mut stream) = self
                .request("osmates_select", "SelectSources", &(&session, options))
                .await?;
            match Self::response(&mut stream).await? {
                (0, _) => {}
                (code, _) => {
                    return Err(PortalError::Failed(format!(
                        "SelectSources answered {code}"
                    )));
                }
            }
            let options: Options = HashMap::from([("handle_token", Value::from("osmates_start"))]);
            self.request("osmates_start", "Start", &(&session, "", options))
                .await
        })?;
        self.start = Some(start);
        Ok(())
    }

    fn answer(&mut self, wait: Duration) -> Result<Option<Answer>, PortalError> {
        let Some((_, stream)) = self.start.as_mut() else {
            return Err(PortalError::Failed("nothing was asked".into()));
        };
        let answered = async_io::block_on(futures_lite::future::or(
            async { Some(Self::response(stream).await) },
            async {
                async_io::Timer::after(wait).await;
                None
            },
        ));
        let Some(answered) = answered else {
            return Ok(None);
        };
        self.start = None;
        let (code, results) = answered?;
        Ok(Some(Answer::of(
            code,
            &nodes(&results),
            text(&results, "restore_token"),
        )))
    }

    fn close(&mut self) {
        if let Some((request, _)) = self.start.take() {
            let _ = block(CALL_WAIT, async {
                self.connection
                    .call_method(Some(DESKTOP), &request, Some(REQUEST), "Close", &())
                    .await
                    .map_err(failed)
            });
        }
        self.close_session();
    }
}
