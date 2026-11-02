// AX's source for the walk (ADR-0081): the roots from the window list, each element from one read of its attributes,
// its children in chunks within the element budget, and the calls of its actions, over a System.

use std::collections::HashSet;
use std::rc::Rc;
use std::time::Instant;

use super::{
    CgWindow, Container, Detail, Frame, PROBE, Parent, Screen, Settable, Setting, Value, action,
    attribute, choose, clips, closes_on_focus, content, detail, error, intersect, is_password,
    locked, marks, name, native, needs_title_element, parent_of, pixels, raw, role, same_frame,
    settable_checks, shows_windows, takes, timeout, to_pixels,
};
use crate::accessibility::walk::{
    Bounds, Check, Fault, Pattern, Props, Rect, Refusal, Root, Source,
};
use crate::accessibility::{Action, Scope};
use crate::protocol::RpcError;

pub use super::Call;

const CHUNK: usize = 64;

// What the source needs of macOS: AX, CoreGraphics' window list and display modes, and processes.
pub trait System {
    type Element: Clone;

    fn now(&mut self) -> Instant;
    // AX's messaging timeout for the process, set on the system-wide element.
    fn set_timeout(&mut self, seconds: f32);
    fn system_wide(&mut self) -> Self::Element;
    fn application(&mut self, pid: i32) -> Self::Element;
    // One AXUIElementCopyMultipleAttributeValues: a value for each attribute, or why it has none.
    fn read(
        &mut self,
        element: &Self::Element,
        attributes: &[&'static str],
    ) -> Result<Vec<Value<Self::Element>>, i32>;
    fn actions(&mut self, element: &Self::Element) -> Result<Vec<String>, i32>;
    fn settable(&mut self, element: &Self::Element, attribute: &'static str) -> Result<bool, i32>;
    // AXUIElementCopyAttributeValues: at most `most` of an array attribute's elements from `start`.
    fn children(
        &mut self,
        element: &Self::Element,
        attribute: &'static str,
        start: usize,
        most: usize,
    ) -> Result<Vec<Self::Element>, i32>;
    fn perform(&mut self, element: &Self::Element, action: &'static str) -> Result<(), i32>;
    fn set(
        &mut self,
        element: &Self::Element,
        attribute: &'static str,
        value: Setting<Self::Element>,
    ) -> Result<(), i32>;
    fn pid(&mut self, element: &Self::Element) -> Option<i32>;
    fn same(&mut self, one: &Self::Element, other: &Self::Element) -> bool;
    // On-screen windows, front to back, without the desktop's.
    fn windows(&mut self) -> Vec<CgWindow>;
    fn screen(&mut self) -> Option<Screen>;
    fn shielding_level(&mut self) -> i32;
    fn user_of(&mut self, pid: i32) -> Option<u32>;
    fn path_of(&mut self, pid: i32) -> Option<String>;
}

// What a parent gives a child: the child's role and box depend on it.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
struct Place {
    parent: Parent,
    // What its window and scroll areas show, in pixels.
    clip: Option<Rect>,
    // Inside a closed menu of the menu bar.
    closed: bool,
}

// What an element gives its children.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
struct Inner {
    place: Place,
    // A table or an outline: its children are its rows and its header, never its columns.
    rows: bool,
}

// A chunk of a parent's children, read with one call.
struct Chunk<E> {
    parent: E,
    place: Place,
    lists: Vec<&'static str>,
    list: usize,
    start: usize,
    items: Vec<E>,
    more: bool,
}

#[derive(Clone)]
pub struct Node<E> {
    pub element: E,
    pid: i32,
    place: Place,
    inner: Inner,
    at: Option<(Rc<Chunk<E>>, usize)>,
}

// One read of an element.
struct Read {
    props: Props<Detail>,
    inner: Inner,
    pid: i32,
    frame: Option<Frame>,
    modal: bool,
}

// What one probe of an app element gives.
struct Probe<E> {
    windows: Vec<E>,
    menu_bar: Option<E>,
    children: Vec<E>,
    focused: Option<E>,
    focused_window: Option<E>,
}

enum Focus<E> {
    App(E, i32),
    Nobody,
    // AXFocusedApplication did not answer within the probe's time.
    Unanswered,
}

pub struct AxSource<S: System> {
    system: S,
    uid: u32,
    user: String,
    deadline: Instant,
    // The elements this request may still read.
    left: u32,
    offscreen: bool,
    scale: f64,
    points: (f64, f64),
    focused: Option<S::Element>,
}

fn fatal(code: i32) -> bool {
    matches!(
        code,
        error::INVALID_ELEMENT | error::CANNOT_COMPLETE | error::API_DISABLED
    )
}

fn fault(code: i32) -> Fault {
    match code {
        error::INVALID_ELEMENT => Fault::Gone,
        error::CANNOT_COMPLETE => Fault::TimedOut,
        error::API_DISABLED => Fault::Refused(RpcError::permission_missing()),
        error::ACTION_UNSUPPORTED | error::ATTRIBUTE_UNSUPPORTED | error::NOT_IMPLEMENTED => {
            Fault::Unsupported
        }
        code => Fault::Other(format!("macOS answered AX error {code}")),
    }
}

fn first<E>(values: Vec<Value<E>>) -> Value<E> {
    values
        .into_iter()
        .next()
        .unwrap_or(Value::Missing(error::NO_VALUE))
}

type Found<E> = (Node<E>, Props<Detail>);
type RootOf<E> = Root<Node<E>, Detail>;
// A root at its window's index in the list, an app's open menus (0) just in front of its windows (1).
type Placed<E> = ((usize, u8), RootOf<E>);

impl<S: System> AxSource<S> {
    pub fn new(system: S, uid: u32, user: String) -> AxSource<S> {
        let mut system = system;
        let deadline = system.now();
        AxSource {
            system,
            uid,
            user,
            deadline,
            left: u32::MAX,
            offscreen: false,
            scale: 1.0,
            points: (0.0, 0.0),
            focused: None,
        }
    }

    #[cfg(test)]
    pub fn system(&mut self) -> &mut S {
        &mut self.system
    }

    // Before every call: AX waits for an app no longer than the time left.
    fn arm(&mut self) -> Result<(), Fault> {
        let left = self.deadline.saturating_duration_since(self.system.now());
        if left.is_zero() {
            return Err(Fault::TimedOut);
        }
        self.system.set_timeout(timeout(left));
        Ok(())
    }

    // A first message to an app, or to the system-wide element, waits a quarter of a second at most.
    fn arm_probe(&mut self) -> Result<(), Fault> {
        let left = self.deadline.saturating_duration_since(self.system.now());
        if left.is_zero() {
            return Err(Fault::TimedOut);
        }
        self.system.set_timeout(timeout(left.min(PROBE)));
        Ok(())
    }

    fn read(&mut self, element: &S::Element, place: Place) -> Result<Read, Fault> {
        self.arm()?;
        let values = self.system.read(element, &super::ELEMENT).map_err(fault)?;
        let (raw, title_element) = raw(values);
        self.arm()?;
        let actions = match self.system.actions(element) {
            Ok(actions) => actions,
            Err(code) if fatal(code) => return Err(fault(code)),
            Err(_) => Vec::new(),
        };
        let mut settable = Settable::default();
        for checked in settable_checks(&raw, place.parent) {
            self.arm()?;
            let can = match self.system.settable(element, checked) {
                Ok(can) => can,
                Err(code) if fatal(code) => return Err(fault(code)),
                Err(_) => false,
            };
            match checked {
                attribute::VALUE => settable.value = can,
                attribute::SELECTED => settable.selected = can,
                attribute::DISCLOSING => settable.disclosing = can,
                attribute::EXPANDED => settable.expanded = can,
                _ => settable.focused = can,
            }
        }
        let label = match title_element.filter(|_| needs_title_element(&raw)) {
            Some(label) => {
                self.arm()?;
                self.system
                    .read(&label, &[attribute::VALUE])
                    .ok()
                    .and_then(|values| first(values).text().map(str::to_string))
            }
            None => None,
        };
        let pid = self.system.pid(element).unwrap_or_default();
        let rect = raw.frame.map(|frame| to_pixels(frame, self.scale));
        let clipped = match (rect, place.clip) {
            (Some(rect), Some(clip)) if !rect.is_empty() => intersect(rect, clip).is_none(),
            _ => false,
        };
        let closed = place.closed || (raw.role == "AXMenu" && place.parent == Parent::ClosedMenu);
        let hidden = clipped || closed;
        let clip = match rect.filter(|rect| clips(&raw) && !rect.is_empty()) {
            Some(own) => Some(
                place
                    .clip
                    .map_or(own, |clip| intersect(own, clip).unwrap_or_default()),
            ),
            None => place.clip,
        };
        let inner = Inner {
            place: Place {
                parent: parent_of(&raw),
                clip,
                closed,
            },
            rows: matches!(raw.role.as_str(), "AXTable" | "AXOutline"),
        };
        let detail = detail(&raw, place.parent, actions, settable);
        let props = Props {
            role: role(&raw, place.parent),
            native: native(&raw),
            name: name(&raw, label.as_deref()),
            id: raw.identifier.clone(),
            rect,
            enabled: raw.enabled,
            offscreen: false,
            hidden,
            focusable: settable.focused,
            has_keyboard_focus: raw.focused,
            password: is_password(&raw),
            process: pid as u32,
            handle: 0,
            marks: marks(&raw, &settable),
            takes: takes(&detail),
            content: content(&raw),
            closes_on_focus: closes_on_focus(&raw),
            condition: None,
            blocks_parent: raw.role == "AXSheet",
            detail,
        };
        Ok(Read {
            props,
            inner,
            pid,
            frame: raw.frame,
            modal: raw.modal,
        })
    }

    fn lists(&self, inner: &Inner) -> Vec<&'static str> {
        if !inner.rows {
            vec![attribute::CHILDREN]
        } else if self.offscreen {
            vec![attribute::ROWS, attribute::HEADER]
        } else {
            vec![attribute::VISIBLE_ROWS, attribute::HEADER]
        }
    }

    fn chunk(
        &mut self,
        parent: &S::Element,
        place: Place,
        lists: Vec<&'static str>,
        mut list: usize,
        mut start: usize,
    ) -> Result<Option<Rc<Chunk<S::Element>>>, Fault> {
        while let Some(&listed) = lists.get(list) {
            let most = CHUNK.min(self.left.max(1) as usize);
            self.arm()?;
            let found = if listed == attribute::HEADER {
                self.system
                    .read(parent, &[attribute::HEADER])
                    .map(|values| first(values).into_element().into_iter().collect())
            } else {
                self.system.children(parent, listed, start, most)
            };
            match found {
                Ok(items) if !items.is_empty() => {
                    let more = listed != attribute::HEADER && items.len() >= most;
                    return Ok(Some(Rc::new(Chunk {
                        parent: parent.clone(),
                        place,
                        lists,
                        list,
                        start,
                        items,
                        more,
                    })));
                }
                Err(code) if fatal(code) => return Err(fault(code)),
                _ => {}
            }
            list += 1;
            start = 0;
        }
        Ok(None)
    }

    // A child that is gone, or a column, is passed over: the chunk still holds its siblings.
    fn child(
        &mut self,
        mut chunk: Rc<Chunk<S::Element>>,
        mut index: usize,
    ) -> Result<Option<Found<S::Element>>, Fault> {
        loop {
            if index >= chunk.items.len() {
                let (list, start) = if chunk.more {
                    (chunk.list, chunk.start + chunk.items.len())
                } else {
                    (chunk.list + 1, 0)
                };
                let next = self.chunk(
                    &chunk.parent.clone(),
                    chunk.place,
                    chunk.lists.clone(),
                    list,
                    start,
                )?;
                match next {
                    Some(next) => {
                        chunk = next;
                        index = 0;
                        continue;
                    }
                    None => return Ok(None),
                }
            }
            let element = chunk.items[index].clone();
            match self.read(&element, chunk.place) {
                Ok(read) if read.props.detail.role == "AXColumn" => index += 1,
                Ok(read) => {
                    self.left = self.left.saturating_sub(1);
                    let node = Node {
                        element,
                        pid: read.pid,
                        place: chunk.place,
                        inner: read.inner,
                        at: Some((chunk, index)),
                    };
                    return Ok(Some((node, read.props)));
                }
                Err(Fault::Gone) => index += 1,
                Err(fault) => return Err(fault),
            }
        }
    }

    fn focused_app(&mut self) -> Result<Focus<S::Element>, Fault> {
        self.arm_probe()?;
        let system_wide = self.system.system_wide();
        match self
            .system
            .read(&system_wide, &[attribute::FOCUSED_APPLICATION])
        {
            Ok(values) => Ok(match first(values).into_element() {
                Some(app) => {
                    let pid = self.system.pid(&app).unwrap_or_default();
                    Focus::App(app, pid)
                }
                None => Focus::Nobody,
            }),
            Err(error::CANNOT_COMPLETE) => Ok(Focus::Unanswered),
            Err(error::API_DISABLED) => Err(fault(error::API_DISABLED)),
            Err(_) => Ok(Focus::Nobody),
        }
    }

    fn focused_element(&mut self) -> Result<Option<S::Element>, Fault> {
        let Focus::App(app, pid) = self.focused_app()? else {
            return Ok(None);
        };
        if !self.ours(pid) {
            return Ok(None);
        }
        self.arm_probe()?;
        Ok(self
            .system
            .read(&app, &[attribute::FOCUSED_ELEMENT])
            .ok()
            .and_then(|values| first(values).into_element()))
    }

    fn probe(&mut self, pid: i32) -> Result<Probe<S::Element>, Fault> {
        let app = self.system.application(pid);
        self.arm_probe()?;
        let values = self
            .system
            .read(
                &app,
                &[
                    attribute::WINDOWS,
                    attribute::MENU_BAR,
                    attribute::CHILDREN,
                    attribute::FOCUSED_ELEMENT,
                    attribute::FOCUSED_WINDOW,
                ],
            )
            .map_err(fault)?;
        let mut values = values.into_iter();
        let mut next = || values.next().unwrap_or(Value::Missing(error::NO_VALUE));
        Ok(Probe {
            windows: next().into_elements(),
            menu_bar: next().into_element(),
            children: next().into_elements(),
            focused: next().into_element(),
            focused_window: next().into_element(),
        })
    }

    // setValue carries passwords, so another user's app is never messaged.
    fn ours(&mut self, pid: i32) -> bool {
        self.system.user_of(pid) == Some(self.uid)
    }

    fn listed(windows: &[CgWindow], pid: i32) -> Vec<usize> {
        (0..windows.len())
            .filter(|&index| windows[index].pid == pid && shows_windows(windows[index].layer))
            .collect()
    }

    // A window listed as macOS shows it, without its controls.
    fn shown(&self, window: &CgWindow, check: Check) -> RootOf<S::Element> {
        Root {
            handle: 0,
            process: window.pid as u32,
            title: String::new(),
            frame: to_pixels(window.frame, self.scale),
            native: "AXWindow",
            node: None,
            popup: false,
            check: Some(check),
        }
    }

    fn walked(
        &self,
        element: S::Element,
        read: Read,
        check: Check,
        popup: bool,
    ) -> RootOf<S::Element> {
        let frame = read.props.rect.unwrap_or_default();
        let node = Node {
            element,
            pid: read.pid,
            place: Place::default(),
            inner: read.inner,
            at: None,
        };
        Root {
            handle: 0,
            process: read.pid as u32,
            title: read.props.name.clone(),
            frame,
            native: "AXWindow",
            node: Some((node, read.props)),
            popup,
            check: Some(check),
        }
    }

    // An element that is a root of its own: a menu bar, an open menu, the Dock's list.
    fn element_root(&mut self, element: S::Element) -> Result<Option<RootOf<S::Element>>, Fault> {
        match self.read(&element, Place::default()) {
            Ok(read) => Ok(Some(self.walked(element, read, Check::Walk, false))),
            Err(Fault::Refused(error)) => Err(Fault::Refused(error)),
            Err(_) => Ok(None),
        }
    }

    // The app's open menus: children of its element that are neither its windows nor its menu bar.
    fn menus(&mut self, probe: &Probe<S::Element>) -> Result<Vec<RootOf<S::Element>>, Fault> {
        let mut menus = Vec::new();
        for child in &probe.children {
            let known = probe
                .windows
                .iter()
                .any(|window| self.system.same(window, child))
                || probe
                    .menu_bar
                    .as_ref()
                    .is_some_and(|bar| self.system.same(bar, child));
            if known {
                continue;
            }
            match self.read(child, Place::default()) {
                Ok(read) if read.props.detail.role == "AXMenu" => {
                    menus.push(self.walked(child.clone(), read, Check::Walk, true));
                }
                Err(Fault::Refused(error)) => return Err(Fault::Refused(error)),
                _ => {}
            }
        }
        Ok(menus)
    }

    // The app's AX windows matched to its on-screen windows by frame, in the window list's order, and those the list
    // does not show.
    #[expect(clippy::type_complexity)]
    fn matched(
        &mut self,
        windows: &[CgWindow],
        pid: i32,
        probe: &Probe<S::Element>,
    ) -> Result<(Vec<(usize, S::Element, Read)>, Vec<(S::Element, Read)>), Fault> {
        let mut used = HashSet::new();
        let mut matched = Vec::new();
        let mut unmatched = Vec::new();
        for window in &probe.windows {
            let read = match self.read(window, Place::default()) {
                Ok(read) => read,
                Err(Fault::Gone) => continue,
                Err(fault) => return Err(fault),
            };
            let place = read.frame.and_then(|frame| {
                (0..windows.len()).find(|&index| {
                    windows[index].pid == pid
                        && !used.contains(&index)
                        && same_frame(windows[index].frame, frame)
                })
            });
            match place {
                Some(index) => {
                    used.insert(index);
                    matched.push((index, window.clone(), read));
                }
                None => unmatched.push((window.clone(), read)),
            }
        }
        matched.sort_by_key(|(index, _, _)| *index);
        Ok((matched, unmatched))
    }

    // The window that holds the focused element: its AXWindow, else the app's focused window, else its front one.
    fn focused_window(
        &mut self,
        probe: &Probe<S::Element>,
        matched: &[(usize, S::Element, Read)],
    ) -> Option<usize> {
        let mut window = None;
        if let Some(focused) = &probe.focused
            && self.arm().is_ok()
        {
            window = self
                .system
                .read(focused, &[attribute::WINDOW])
                .ok()
                .and_then(|values| first(values).into_element());
        }
        let window = window.or_else(|| probe.focused_window.clone())?;
        matched
            .iter()
            .position(|(_, element, _)| self.system.same(element, &window))
    }

    // A window behind a modal window of its app is blocked, and walked.
    fn app_roots(
        &mut self,
        matched: Vec<(usize, S::Element, Read)>,
        focused: Option<usize>,
    ) -> Vec<(usize, RootOf<S::Element>)> {
        let mut behind_modal = false;
        matched
            .into_iter()
            .enumerate()
            .map(|(position, (index, element, read))| {
                let check = if behind_modal {
                    Check::Blocked
                } else {
                    Check::Walk
                };
                behind_modal |= read.modal;
                let popup = focused.is_some_and(|focused| position < focused);
                (index, self.walked(element, read, check, popup))
            })
            .collect()
    }

    fn menu_open(windows: &[CgWindow], pid: i32, menus: &[RootOf<S::Element>]) -> bool {
        menus.is_empty()
            && windows
                .iter()
                .any(|window| window.pid == pid && window.layer == super::POP_UP_MENU_LEVEL)
    }

    fn focused_roots(
        &mut self,
        windows: &[CgWindow],
        pid: i32,
    ) -> Result<Vec<RootOf<S::Element>>, Fault> {
        let only_shown = |source: &Self, check: Check| {
            Self::listed(windows, pid)
                .into_iter()
                .map(|index| source.shown(&windows[index], check))
                .collect()
        };
        if !self.ours(pid) {
            return Ok(only_shown(self, Check::Denied));
        }
        let unresponsive = |source: &Self| only_shown(source, Check::Unresponsive);
        let probe = match self.probe(pid) {
            Ok(probe) => probe,
            Err(Fault::TimedOut) => return Ok(unresponsive(self)),
            Err(Fault::Gone) => return Ok(Vec::new()),
            Err(fault) => return Err(fault),
        };
        self.focused = probe.focused.clone();
        let (matched, _) = match self.matched(windows, pid, &probe) {
            Ok(matched) => matched,
            Err(Fault::TimedOut) => return Ok(unresponsive(self)),
            Err(fault) => return Err(fault),
        };
        let focused = self.focused_window(&probe, &matched);
        let taken = focused.map_or(matched.len().min(1), |focused| focused + 1);
        let matched: Vec<_> = matched.into_iter().take(taken).collect();
        let mut roots = self.menus(&probe)?;
        let open = Self::menu_open(windows, pid, &roots);
        roots.extend(
            self.app_roots(matched, focused)
                .into_iter()
                .map(|(_, root)| root),
        );
        if let Some(bar) = probe.menu_bar.clone()
            && let Some(bar) = self.element_root(bar)?
        {
            if open {
                roots.insert(0, bar);
            } else {
                roots.push(bar);
            }
        }
        Ok(roots)
    }

    fn screen_roots(
        &mut self,
        windows: &[CgWindow],
        front: Option<i32>,
    ) -> Result<Vec<RootOf<S::Element>>, Fault> {
        let mut pids: Vec<i32> = Vec::new();
        for window in windows {
            if !pids.contains(&window.pid) {
                pids.push(window.pid);
            }
        }
        let dock = windows
            .iter()
            .find(|window| window.owner == "Dock")
            .map(|window| window.pid);
        let mut placed: Vec<Placed<S::Element>> = Vec::new();
        let mut hidden = Vec::new();
        let mut front_app: Option<(i32, Option<S::Element>, bool)> = None;
        for pid in pids {
            if Some(pid) == dock {
                continue;
            }
            let listed = Self::listed(windows, pid);
            let first = (0..windows.len())
                .find(|&index| windows[index].pid == pid)
                .unwrap_or_default();
            if !self.ours(pid) {
                for index in listed {
                    placed.push(((index, 1), self.shown(&windows[index], Check::Denied)));
                }
                continue;
            }
            let probe = match self.probe(pid) {
                Ok(probe) => probe,
                Err(Fault::TimedOut) => {
                    for index in listed {
                        placed.push(((index, 1), self.shown(&windows[index], Check::Unresponsive)));
                    }
                    continue;
                }
                Err(Fault::Refused(error)) => return Err(Fault::Refused(error)),
                Err(_) => continue,
            };
            let is_front = front == Some(pid);
            if is_front {
                self.focused = probe.focused.clone();
            }
            let (matched, unmatched) = match self.matched(windows, pid, &probe) {
                Ok(matched) => matched,
                Err(Fault::TimedOut) => {
                    for index in listed {
                        placed.push(((index, 1), self.shown(&windows[index], Check::Unresponsive)));
                    }
                    continue;
                }
                Err(fault) => return Err(fault),
            };
            let focused = if is_front {
                self.focused_window(&probe, &matched)
            } else {
                None
            };
            let menus = self.menus(&probe)?;
            let open = Self::menu_open(windows, pid, &menus);
            let first_window = matched.first().map_or(first, |(index, _, _)| *index);
            placed.extend(menus.into_iter().map(|menu| ((first_window, 0), menu)));
            placed.extend(
                self.app_roots(matched, focused)
                    .into_iter()
                    .map(|(index, root)| ((index, 1), root)),
            );
            if self.offscreen {
                for (element, mut read) in unmatched {
                    read.props.rect = None;
                    read.props.offscreen = true;
                    hidden.push(self.walked(element, read, Check::Walk, false));
                }
            }
            if is_front || front_app.is_none() {
                front_app = Some((pid, probe.menu_bar.clone(), open));
            }
        }
        placed.sort_by_key(|(place, _)| *place);
        let mut roots: Vec<_> = placed.into_iter().map(|(_, root)| root).collect();
        roots.extend(hidden);
        if let Some((_, Some(bar), open)) = front_app
            && let Some(bar) = self.element_root(bar)?
        {
            if open {
                roots.insert(0, bar);
            } else {
                roots.push(bar);
            }
        }
        if let Some(dock) = dock
            && let Some(list) = self.dock_list(dock)?
        {
            roots.push(list);
        }
        Ok(roots)
    }

    fn dock_list(&mut self, pid: i32) -> Result<Option<RootOf<S::Element>>, Fault> {
        let app = self.system.application(pid);
        if self.arm_probe().is_err() {
            return Ok(None);
        }
        let Ok(values) = self.system.read(&app, &[attribute::CHILDREN]) else {
            return Ok(None);
        };
        for child in first(values).into_elements() {
            match self.read(&child, Place::default()) {
                Ok(read) if read.props.detail.role == "AXList" => {
                    return Ok(Some(self.walked(child, read, Check::Walk, false)));
                }
                Err(Fault::Refused(error)) => return Err(Fault::Refused(error)),
                _ => {}
            }
        }
        Ok(None)
    }

    fn container(&mut self, element: &S::Element) -> Container {
        let Some(parent) = self
            .arm()
            .ok()
            .and_then(|()| self.system.read(element, &[attribute::PARENT]).ok())
            .and_then(|values| first(values).into_element())
        else {
            return Container::default();
        };
        let settable = |source: &mut Self, name: &'static str| {
            source.arm().is_ok() && source.system.settable(&parent, name) == Ok(true)
        };
        Container {
            rows: settable(self, attribute::SELECTED_ROWS),
            children: settable(self, attribute::SELECTED_CHILDREN),
        }
    }

    fn set(
        &mut self,
        element: &S::Element,
        attribute: &'static str,
        value: Setting<S::Element>,
    ) -> Result<(), Fault> {
        self.arm()?;
        self.system.set(element, attribute, value).map_err(fault)
    }
}

impl<S: System> Source for AxSource<S> {
    type Node = Node<S::Element>;
    type Detail = Detail;
    type Call = Call;

    fn now(&mut self) -> Instant {
        self.system.now()
    }

    fn set_deadline(&mut self, deadline: Instant) {
        self.deadline = deadline;
        self.focused = None;
        self.left = u32::MAX;
    }

    fn set_budget(&mut self, elements: u32) {
        self.left = elements;
    }

    fn names_rows(&self) -> bool {
        true
    }

    fn display(&mut self) -> Result<Option<Bounds>, Fault> {
        let screen = self
            .system
            .screen()
            .ok_or_else(|| Fault::Other("macOS names no display".to_string()))?;
        let (scale, (width, height)) = pixels(&screen);
        self.scale = scale;
        self.points = screen.points;
        Ok(Some(Bounds {
            x: 0,
            y: 0,
            width,
            height,
        }))
    }

    // The lock screen covers every app: no scope reads and no action reaches what is behind it.
    fn require_unlocked(&mut self) -> Result<(), Fault> {
        let points = self
            .system
            .screen()
            .map_or(self.points, |screen| screen.points);
        let windows = self.system.windows();
        let shielding = self.system.shielding_level();
        if locked(&windows, points, shielding) {
            return Err(Fault::Refused(RpcError::screen_locked(&self.user)));
        }
        Ok(())
    }

    fn roots(
        &mut self,
        scope: Scope,
        _: Option<&Bounds>,
        offscreen: bool,
    ) -> Result<(Vec<Root<Self::Node, Detail>>, Scope), Fault> {
        self.offscreen = offscreen;
        let windows = self.system.windows();
        let focus = self.focused_app()?;
        match (scope, focus) {
            (Scope::Focused, Focus::App(_, pid)) => {
                Ok((self.focused_roots(&windows, pid)?, Scope::Focused))
            }
            // The owner of the front window, which AX would wait on.
            (Scope::Focused, Focus::Unanswered) => {
                let owner = windows
                    .iter()
                    .find(|window| window.layer == 0)
                    .map(|window| window.pid);
                let roots = owner.map_or_else(Vec::new, |pid| {
                    Self::listed(&windows, pid)
                        .into_iter()
                        .map(|index| self.shown(&windows[index], Check::Unresponsive))
                        .collect()
                });
                Ok((roots, Scope::Focused))
            }
            (_, focus) => {
                let front = match focus {
                    Focus::App(_, pid) => Some(pid),
                    _ => None,
                };
                Ok((self.screen_roots(&windows, front)?, Scope::Screen))
            }
        }
    }

    fn read_focus(&mut self) {
        self.focused = self.focused_element().ok().flatten();
    }

    fn app(&mut self, process: u32) -> Option<String> {
        self.system
            .path_of(process as i32)
            .map(|path| super::app_name(&path))
    }

    fn first_child(&mut self, node: &Self::Node) -> Result<Option<Found<S::Element>>, Fault> {
        let lists = self.lists(&node.inner);
        match self.chunk(&node.element, node.inner.place, lists, 0, 0)? {
            Some(chunk) => self.child(chunk, 0),
            None => Ok(None),
        }
    }

    fn next_sibling(&mut self, node: &Self::Node) -> Result<Option<Found<S::Element>>, Fault> {
        match &node.at {
            Some((chunk, index)) => self.child(Rc::clone(chunk), index + 1),
            None => Ok(None),
        }
    }

    fn is_focused(&mut self, node: &Self::Node) -> bool {
        match self.focused.clone() {
            Some(focused) => self.system.same(&focused, &node.element),
            None => false,
        }
    }

    fn has_focus(&mut self, node: &Self::Node) -> Result<bool, Fault> {
        Ok(match self.focused_element()? {
            Some(focused) => self.system.same(&focused, &node.element),
            None => false,
        })
    }

    // AX gives a field's text with the element's other attributes.
    fn text(&mut self, _: &Self::Node, _: usize) -> Result<String, Fault> {
        Err(Fault::Unsupported)
    }

    fn value(&mut self, node: &Self::Node) -> Result<String, Fault> {
        self.arm()?;
        let values = self
            .system
            .read(&node.element, &[attribute::VALUE])
            .map_err(fault)?;
        Ok(match first(values) {
            Value::Text(text) | Value::Url(text) => text,
            Value::Number(number) => crate::accessibility::walk::number(number),
            _ => String::new(),
        })
    }

    fn refresh(&mut self, node: &Self::Node) -> Result<Found<S::Element>, Fault> {
        let read = self.read(&node.element, node.place)?;
        let fresh = Node {
            inner: read.inner,
            ..node.clone()
        };
        Ok((fresh, read.props))
    }

    fn choose(
        &mut self,
        node: &Self::Node,
        props: &Props<Detail>,
        action: Action,
        value: Option<&str>,
    ) -> Result<(Call, Pattern), Refusal> {
        choose(action, &props.detail, value, || {
            self.container(&node.element)
        })
    }

    fn perform(&mut self, node: &Self::Node, call: &Call, focus_first: bool) -> Result<(), Fault> {
        let element = &node.element;
        match call {
            Call::Perform(name) => {
                self.arm()?;
                self.system.perform(element, name).map_err(fault)
            }
            Call::Set(name, flag) => self.set(element, name, Setting::Flag(*flag)),
            Call::SetText { text, focus } => {
                if *focus && focus_first {
                    let _ = self.set(element, attribute::FOCUSED, Setting::Flag(true));
                }
                self.set(element, attribute::VALUE, Setting::Text(text.clone()))
            }
            Call::SetNumber { number, focus } => {
                if *focus && focus_first {
                    let _ = self.set(element, attribute::FOCUSED, Setting::Flag(true));
                }
                self.set(element, attribute::VALUE, Setting::Number(*number))
            }
            Call::SelectIn(selection) => {
                self.arm()?;
                let parent = self
                    .system
                    .read(element, &[attribute::PARENT])
                    .map_err(fault)?;
                let parent = first(parent).into_element().ok_or(Fault::Unsupported)?;
                self.set(&parent, selection, Setting::Elements(vec![element.clone()]))
            }
            Call::Raise => {
                self.arm()?;
                self.system.perform(element, action::RAISE).map_err(fault)?;
                let _ = self.set(element, attribute::MAIN, Setting::Flag(true));
                let app = self.system.application(node.pid);
                let _ = self.set(&app, attribute::FRONTMOST, Setting::Flag(true));
                Ok(())
            }
        }
    }
}
