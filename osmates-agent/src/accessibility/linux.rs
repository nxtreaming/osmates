// AT-SPI through zbus in the session helper (ADR-0146): a batch's calls all go out before any reply is awaited, and
// tree/atspi/replies.rs decodes their bodies; atspi's proxies carry the calls that act. places.rs asks the desktop
// where its windows are.

mod places;

use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use atspi::ScrollType;
use atspi::proxy::action::ActionProxy;
use atspi::proxy::bus::BusProxy;
use atspi::proxy::component::ComponentProxy;
use atspi::proxy::editable_text::EditableTextProxy;
use atspi::proxy::selection::SelectionProxy;
use atspi::proxy::table::TableProxy;
use atspi::proxy::value::ValueProxy;
use osmates_agent::tree::atspi::places::Places;
use osmates_agent::tree::atspi::replies::Body;
use osmates_agent::tree::atspi::source::{
    Act, Acted, Answer, Args, Ask, Bus, DISCONNECTED, Failure,
};
use zbus::proxy::CacheProperties;
use zbus::zvariant::Endian;
use zbus::{Connection, DBusError, Message};

use crate::protocol::RpcError;

// The two connections and GetAddress, which a session answers in about a millisecond.
const CONNECT_WAIT: Duration = Duration::from_secs(5);
const SCREEN_WAIT: Duration = Duration::from_secs(2);
const NO_BUS: &str = "the desktop has no accessibility bus; at-spi2-core is not installed";
const SERVICE_UNKNOWN: &str = "org.freedesktop.DBus.Error.ServiceUnknown";
// An error zbus gives without a name from the bus.
const FAILED: &str = "org.freedesktop.DBus.Error.Failed";

pub struct ZbusBus {
    connection: Connection,
    // The session bus, which KWin and GNOME Shell answer on.
    session: Connection,
    desktop: places::Desktop,
}

type Pending<'f, T> = Pin<Box<dyn Future<Output = T> + 'f>>;

// Polls every future before any is awaited, so all of a batch's calls are on the bus at once; the outputs in order.
struct JoinAll<'f, T> {
    pending: Vec<Option<Pending<'f, T>>>,
    done: Vec<Option<T>>,
}

impl<T> Future for JoinAll<'_, T> {
    type Output = Vec<T>;

    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Vec<T>> {
        let this = self.get_mut();
        let mut waiting = false;
        for (slot, done) in this.pending.iter_mut().zip(this.done.iter_mut()) {
            if let Some(future) = slot {
                match future.as_mut().poll(context) {
                    Poll::Ready(value) => {
                        *done = Some(value);
                        *slot = None;
                    }
                    Poll::Pending => waiting = true,
                }
            }
        }
        if waiting {
            Poll::Pending
        } else {
            Poll::Ready(this.done.iter_mut().filter_map(Option::take).collect())
        }
    }
}

impl<T> Unpin for JoinAll<'_, T> {}

fn join_all<'f, T>(futures: Vec<Pending<'f, T>>) -> JoinAll<'f, T> {
    let done = futures.iter().map(|_| None).collect();
    JoinAll {
        pending: futures.into_iter().map(Some).collect(),
        done,
    }
}

async fn bounded<T>(
    wait: Duration,
    future: impl Future<Output = Result<T, Failure>>,
) -> Result<T, Failure> {
    futures_lite::future::or(future, async move {
        async_io::Timer::after(wait).await;
        Err(Failure::TimedOut)
    })
    .await
}

fn failure(connection: &Connection, error: zbus::Error) -> Failure {
    Failure::Named(match error {
        zbus::Error::MethodError(name, _, _) => name.to_string(),
        zbus::Error::FDO(error) => error.name().to_string(),
        _ if connection.is_closed() => DISCONNECTED.to_string(),
        _ => FAILED.to_string(),
    })
}

fn body(message: &Message) -> Body {
    let body = message.body();
    Body {
        signature: body.signature().to_string_no_parens(),
        bytes: body.data().bytes().to_vec(),
        big_endian: body.data().context().endian() == Endian::Big,
    }
}

async fn call(connection: &Connection, asked: &Ask) -> Answer {
    let (to, path, interface, method) = (
        Some(&*asked.to),
        &*asked.path,
        Some(asked.interface),
        asked.method,
    );
    let reply = match &asked.args {
        Args::None => {
            connection
                .call_method(to, path, interface, method, &())
                .await
        }
        Args::Text(text) => {
            connection
                .call_method(to, path, interface, method, &(*text,))
                .await
        }
        Args::Texts(first, second) => {
            connection
                .call_method(to, path, interface, method, &(*first, *second))
                .await
        }
        Args::Name(name) => {
            connection
                .call_method(to, path, interface, method, &(&**name,))
                .await
        }
        Args::Index(index) => {
            connection
                .call_method(to, path, interface, method, &(*index,))
                .await
        }
        Args::Span(start, end) => {
            connection
                .call_method(to, path, interface, method, &(*start, *end))
                .await
        }
        Args::Coords(kind) => {
            connection
                .call_method(to, path, interface, method, &(*kind,))
                .await
        }
    };
    reply
        .map(|message| body(&message))
        .map_err(|error| failure(connection, error))
}

macro_rules! proxy {
    ($proxy:ident, $connection:expr, $to:expr, $path:expr) => {
        $proxy::builder($connection)
            .destination($to)
            .and_then(|builder| builder.path($path))
            .map_err(|error| failure($connection, error))?
            .cache_properties(CacheProperties::No)
            .build()
            .await
            .map_err(|error| failure($connection, error))?
    };
}

async fn act(connection: &Connection, to: &str, path: &str, act: &Act) -> Result<Acted, Failure> {
    let acted = match act {
        Act::Do(index) => proxy!(ActionProxy, connection, to, path)
            .do_action(*index)
            .await
            .map(Acted::Yes),
        Act::GrabFocus => proxy!(ComponentProxy, connection, to, path)
            .grab_focus()
            .await
            .map(Acted::Yes),
        Act::ScrollTo => proxy!(ComponentProxy, connection, to, path)
            .scroll_to(ScrollType::Anywhere)
            .await
            .map(Acted::Yes),
        Act::SetText(text) => proxy!(EditableTextProxy, connection, to, path)
            .set_text_contents(text)
            .await
            .map(Acted::Yes),
        Act::SetNumber(number) => proxy!(ValueProxy, connection, to, path)
            .set_current_value(*number)
            .await
            .map(|()| Acted::Done),
        Act::SelectChild(index) => proxy!(SelectionProxy, connection, to, path)
            .select_child(*index)
            .await
            .map(Acted::Yes),
        Act::RowAt(index) => proxy!(TableProxy, connection, to, path)
            .get_row_at_index(*index)
            .await
            .map(Acted::Row),
        Act::AddRowSelection(row) => proxy!(TableProxy, connection, to, path)
            .add_row_selection(*row)
            .await
            .map(Acted::Yes),
    };
    acted.map_err(|error| failure(connection, error))
}

fn unreachable_bus(step: &str, error: impl std::fmt::Display) -> RpcError {
    RpcError::failed(format!("cannot {step}: {error}"))
}

// The session bus, which the helper's environment names, then the accessibility bus at the address it gives.
pub fn connect(wayland: bool) -> Result<ZbusBus, RpcError> {
    let connecting = async {
        let session = zbus::connection::Builder::session()
            .map_err(|error| unreachable_bus("find the session bus", error))?
            .build()
            .await
            .map_err(|error| unreachable_bus("connect to the session bus", error))?;
        let bus = BusProxy::builder(&session)
            .cache_properties(CacheProperties::No)
            .build()
            .await
            .map_err(|error| unreachable_bus("ask the session bus", error))?;
        let address = bus
            .get_address()
            .await
            .map_err(|error| match failure(&session, error) {
                Failure::Named(name) if name == SERVICE_UNKNOWN => RpcError::unavailable(NO_BUS),
                Failure::Named(name) => {
                    unreachable_bus("ask for the accessibility bus's address", name)
                }
                Failure::TimedOut => {
                    unreachable_bus("ask for the accessibility bus's address", "no answer")
                }
            })?;
        let connection = zbus::connection::Builder::address(address.as_str())
            .map_err(|error| unreachable_bus("read the accessibility bus's address", error))?
            .build()
            .await
            .map_err(|error| unreachable_bus("connect to the accessibility bus", error))?;
        Ok(ZbusBus {
            connection,
            session,
            desktop: places::Desktop::of(wayland),
        })
    };
    async_io::block_on(futures_lite::future::or(connecting, async {
        async_io::Timer::after(CONNECT_WAIT).await;
        Err(unreachable_bus(
            "reach the accessibility bus",
            "no answer in 5 seconds",
        ))
    }))
}

impl Bus for ZbusBus {
    fn now(&mut self) -> Instant {
        Instant::now()
    }

    fn ask(&mut self, asks: &[Ask], wait: Duration) -> Vec<Answer> {
        let connection = &self.connection;
        let calls: Vec<Pending<'_, Answer>> = asks
            .iter()
            .map(|asked| Box::pin(bounded(wait, call(connection, asked))) as Pending<'_, Answer>)
            .collect();
        async_io::block_on(join_all(calls))
    }

    fn act(&mut self, to: &str, path: &str, acted: &Act, wait: Duration) -> Result<Acted, Failure> {
        async_io::block_on(bounded(wait, act(&self.connection, to, path, acted)))
    }

    // The executable's file name, else the process's name, which /proc gives for another user's process too.
    fn executable(&mut self, pid: u32) -> Option<String> {
        if let Ok(path) = std::fs::read_link(format!("/proc/{pid}/exe"))
            && let Some(name) = path.file_name()
        {
            return Some(name.to_string_lossy().into_owned());
        }
        std::fs::read_to_string(format!("/proc/{pid}/comm"))
            .ok()
            .map(|name| name.trim_end().to_string())
            .filter(|name| !name.is_empty())
    }

    fn screen(&mut self) -> Result<(u32, u32), String> {
        let output =
            crate::desktop::run_within(&["xrandr", "--current"], Instant::now() + SCREEN_WAIT)
                .map_err(|error| error.message)?;
        crate::display::xrandr_screen(&output)
            .ok_or_else(|| "xrandr names no screen size".to_string())
    }

    fn places(&mut self) -> Result<Places, String> {
        places::read(self.desktop, &self.session)
    }

    fn closed(&mut self) -> bool {
        self.connection.is_closed()
    }
}
